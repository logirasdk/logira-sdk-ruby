# CLAUDE.md — logira-sdk-ruby

Ruby client library for the Logira logging API.

## Package

- Gem: `logira-sdk`
- Require: `require 'logira'`
- Entry point: `lib/logira.rb` (requires the three sub-files)

## Commands

```bash
bundle install                # install dependencies (rspec)
bundle exec rspec             # run all 50 tests
ruby scripts/consume-test.rb  # send 80 test logs across 4 services (needs LOGIRA_API_KEY)
gem build logira-sdk.gemspec  # build .gem file
```

If `bundle` is not on `PATH` (system Ruby), run tests directly:

```bash
ruby -Ilib -e "require 'rspec/autorun'" spec/logger_spec.rb
```

## Structure

```
lib/
  logira.rb             # module-level registry + single at_exit hook
  logira/
    logger.rb           # Logger class — batching, threading, HTTP
    log_entry.rb        # LogEntry value object (level, message, metadata, retries)
    log_level.rb        # constants: INFO, WARN, ERROR, DEBUG + valid? helper
scripts/
  consume-test.rb       # 80 logs across 4 services using sandbox key
spec/
  logger_spec.rb        # 50 RSpec examples using a send_batch-overriding subclass
CHANGELOG.md
Gemfile
logira-sdk.gemspec
```

## Architecture

### Constructor parameters

`api_key:` (required), `endpoint:` (default `ENV.fetch('LOGIRA_ENDPOINT', 'https://api.logira.com')`), `batch_size:` (default 20, clamped 1–100), `flush_interval:` (default 5 s, must be positive Numeric), `service:`, `environment:`

`service` and `environment` are stripped of surrounding whitespace at construction time. `api_key` is converted to String and frozen. `endpoint` has any trailing `/v1` suffix stripped automatically before appending `/v1/logs/batch`. Set `LOGIRA_ENDPOINT` to point at a staging or self-hosted instance without changing code.

### Constants

| Constant | Value | Purpose |
|---|---|---|
| `MAX_QUEUE_SIZE` | 10,000 | Hard in-memory queue cap |
| `MAX_ENTRY_RETRIES` | 5 | Retries before permanent drop |
| `MAX_MESSAGE_BYTES` | 65,536 | Message truncation threshold |
| `SHUTDOWN_THREAD_TIMEOUT` | 15 | Seconds to wait for flush thread to exit gracefully before force-kill |
| `TRANSPORT_ERRORS` | (array) | Socket-level errors that close the connection |

### Public API

- `info(message, metadata = nil, trace_id: nil)`
- `warn(message, metadata = nil, trace_id: nil)`
- `error(message, metadata = nil, trace_id: nil)`
- `debug(message, metadata = nil, trace_id: nil)`
- `custom(level, message, metadata = nil, trace_id: nil)` — arbitrary level string; normalized to lowercase + stripped
- `flush` — sends the next batch immediately; no-op after shutdown
- `shutdown` — drains queue, tears down HTTP connection, deregisters from module registry

### Threading model

- One background `Thread` runs the flush loop. Each iteration waits on a `ConditionVariable` (`@stop_cv`) with a `@flush_interval` timeout rather than bare `sleep`, so `shutdown` can wake the thread immediately. `abort_on_exception = false`; the loop body rescues `StandardError` (logs to stderr and continues); `SignalException`/`SystemExit` are re-raised so they propagate normally.
- Two mutexes: `@mutex` protects the queue and `@flushing`/`@shutdown` flags; `@flush_mutex` serializes all `send_batch` calls and shutdown's HTTP teardown — prevents a data race between an application-thread inline flush and `shutdown`'s connection teardown.
- `@stop_cv` / `@stop_mutex` / `@stop_flag`: the CV wakes the flush thread on shutdown. `@stop_flag` is set atomically with the signal under `@stop_mutex` to prevent the signal-before-wait race (thread may not have entered `wait` yet when shutdown fires).
- `@flushing` flag (read/set inside `@mutex`) prevents concurrent flushes. The public `flush` checks `@shutdown` inside `@mutex` so a post-shutdown inline flush returns immediately.

### flush vs flush_once

`flush` is the public no-param wrapper — calls `flush_once(draining: false)` and returns immediately after shutdown. `flush_once(draining:)` is the private implementation; the shutdown drain loop calls it with `draining: true` to bypass the `@shutdown` guard and drain remaining entries after the flag is set.

### Shutdown

`Logira` module maintains a registry of live loggers. A single `at_exit` hook (registered once at load time) calls `shutdown` on each logger in a `begin/rescue StandardError/end` block. `shutdown` sets `@shutdown = true`, then signals `@stop_cv` (waking the flush thread immediately), joins the thread with a `SHUTDOWN_THREAD_TIMEOUT`-second timeout, and only force-kills if the join times out. After the thread stops, `@flushing` is unconditionally cleared (the thread may have been killed mid-flush), the queue is drained in batch-size chunks with a `no_progress >= 2` counter to abort on consecutive network failures, then the HTTP connection is torn down under `@flush_mutex`.

Drain loop `no_progress` counter: resets to `1` (not `0`) after any successful batch so that one subsequent failure immediately triggers the break — bounding drain time under alternating success/failure network conditions.

### Queue management

- Hard cap: `MAX_QUEUE_SIZE = 10_000`. On overflow, the oldest entry is dropped (`shift`) during enqueue; a warning is emitted outside the mutex.
- On flush failure, failed entries are prepended back (`unshift`) with `retries` incremented via `increment_retries!`. Entries that reach `MAX_ENTRY_RETRIES` are permanently dropped.
- If re-queuing after failure causes the queue to exceed `MAX_QUEUE_SIZE`, the newest excess entries are popped.

### Message validation (enqueue)

- `nil` or empty string → `ArgumentError`
- Non-string values are coerced with `.to_s` before length check
- Exceeds `MAX_MESSAGE_BYTES` bytes → truncated with `byteslice` + `Kernel.warn`

### Metadata validation (enqueue)

- Non-`Hash`, non-`nil` → `ArgumentError`
- `JSON.generate` called at enqueue time; raises `ArgumentError` on non-serializable values (e.g. `Float::INFINITY`)
- `nil` metadata is passed through without error

### HTTP

- Persistent `Net::HTTP` connection reused across flushes via `connection` helper (called inside `@flush_mutex`).
- `connection` finishes any stale non-started `@http` before creating a replacement (avoids socket leaks when the server closes the persistent connection).
- Timeouts: `open_timeout`, `read_timeout`, `write_timeout` all 10 s.
- SSL: `VERIFY_PEER` enforced.
- 4xx responses: batch permanently dropped (client error, retrying never helps).
- 5xx / network errors: batch re-queued up to `MAX_ENTRY_RETRIES` times. Transport errors (`TRANSPORT_ERRORS` constant) close and nil `@http`; clean HTTP errors leave the connection open.

### send_batch

- Private method — tests subclass `Logger` and override it.
- Before the HTTP call, `batch.reject!` validates each entry's serialized form; unserializable entries are dropped permanently rather than retried.
- API endpoint: `POST /v1/logs/batch` with `x-api-key` header and `Content-Type: application/json`. Request path uses `@uri.request_uri` (not `@uri.path`) so any query string in the URI is preserved.
- Note: each entry's metadata is currently serialized twice — once during validation and once for the request body. This is intentional for correctness; the overhead is negligible at typical batch sizes.
- Credential safety: `sanitize_endpoint` (private) strips `user:password@` from the endpoint URI before including it in `ArgumentError` messages, preventing credential leakage in error output.

### LogEntry

Value object. All fields are `attr_reader`. `level` is stored as-is (already a normalized String from `enqueue`). `metadata` is shallow-duped at construction time. `retries` is incremented via `increment_retries!` only — no public setter. `to_h` omits nil and empty optional fields.

## Test suite

50 examples in `spec/logger_spec.rb`. Uses `TestLogger < Logira::Logger` which overrides private `send_batch` to capture batches in `@sent_batches` and can simulate transport failures via `simulate_error(exception)`. Individual tests that need different behaviour use `define_singleton_method(:send_batch)` directly on the instance.

All inline `TestLogger` instantiation (outside the `let` block) wraps in `begin/ensure l&.shutdown rescue nil/end` for deterministic thread cleanup.

## Gotchas

- **Ruby 2.7 compatibility**: no endless methods (`def foo() = expr`), no pattern matching. All method bodies use traditional `def`/`end`.
- **Mutex acquisition order**: `@mutex` is always acquired first (or alone). Never acquire `@mutex` while holding `@flush_mutex` — deadlock. `@stop_mutex` is independent of both; never acquire it while holding either. This order is enforced throughout the codebase.
- **`send_batch` runs under `@flush_mutex`**: all `@http` reads/writes happen under `@flush_mutex`. The only other holder of `@flush_mutex` is `shutdown`'s teardown.
- **`Kernel.warn` outside `@mutex`**: always emit warnings after releasing `@mutex` — `$stderr` may be backed by a slow or mutex-protected IO.
- **`at_exit` lock sequencing**: the hook snapshots the registry inside `@registry_mutex`, releases it, then calls `shutdown` per logger. `shutdown` calls `Logira.deregister` which re-acquires `@registry_mutex` — safe because the outer lock was already released.
- **Shallow-dup metadata**: `LogEntry` shallow-dups the caller's hash at construction. Nested mutable objects (Arrays, inner Hashes) are still shared; callers must not mutate nested values after logging.
- **`flush_interval` must be positive Numeric**: zero or negative would spin the flush thread at 100% CPU.
- **`no_progress` resets to 1, not 0**: in the shutdown drain loop, resetting to 1 after a successful batch means one further failure immediately breaks the loop — intentional to prevent indefinite drain under alternating conditions.
- **`at_exit` rescue is `StandardError` only**: `SignalException` and `SystemExit` are not caught so they propagate normally.
- **Inline `rescue` in blocks requires Ruby 2.5+**: the `at_exit` block uses an explicit `begin/rescue StandardError => e/end` form for Ruby 2.3 compatibility. Do not convert to `call rescue StandardError` inline syntax.
- **Graceful shutdown requires `@stop_flag`**: `shutdown` signals `@stop_cv` to wake the flush thread immediately, but it also sets `@stop_flag = true` under `@stop_mutex` before signaling. Without the flag, a signal sent before the thread has entered `ConditionVariable#wait` is silently lost, leaving the thread to sleep for the full `flush_interval` before noticing `@shutdown`. The flag is checked inside the same `@stop_mutex` lock so the thread either sees the flag before waiting (skips the wait) or is woken by the signal (races resolved by the flag check on the next iteration).
- **Flush thread rescues `StandardError` only**: the loop body uses `rescue StandardError` (not `rescue Exception`). Fatal errors like `NoMemoryError` propagate naturally and terminate the thread; `SignalException`/`SystemExit` are re-raised explicitly. Do not widen this to `rescue Exception`.
- **`LOGIRA_ENDPOINT` env var**: set this to override the default API endpoint at the process level (e.g. for staging). The constructor default is `ENV.fetch('LOGIRA_ENDPOINT', 'https://api.logira.com')`.
- **`sanitize_endpoint` strips credentials before error messages**: any `ArgumentError` about a bad endpoint uses `sanitize_endpoint` to remove `user:password@` from the URI. Do not remove this call when adding new endpoint-related error messages.
- **Test auto-flush interference**: tests that install a `define_singleton_method(:send_batch)` override must use a `batch_size` larger than the number of enqueued entries. If `batch_size` ≤ entry count, the inline auto-flush triggers during `enqueue` (before the override is installed) using the original `TestLogger#send_batch`, populating `@sent_batches` unexpectedly.
