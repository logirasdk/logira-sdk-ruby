# CLAUDE.md — logira-sdk-ruby

Ruby client library for the Logira logging API.

## Package

- Gem: `logira-sdk-ruby`
- Require: `require 'logira'`
- Entry point: `lib/logira.rb` (requires the three sub-files)

## Commands

```bash
bundle install                # install dependencies (rspec)
bundle exec rspec             # run all 76 tests
ruby scripts/consume-test.rb  # send 80 test logs across 4 services (needs LOGIRA_API_KEY)
gem build logira-sdk-ruby.gemspec  # build .gem file
```

If `bundle` is not on `PATH` (system Ruby), run tests directly:

```bash
ruby -Ilib -Ispec -e "require 'rspec/autorun'; require 'logger_spec'"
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
  logger_spec.rb        # 76 RSpec examples using a send_batch-overriding subclass
CHANGELOG.md
Gemfile
logira-sdk.gemspec
```

## Architecture

### Constructor parameters

`api_key:` (required), `endpoint:` (default `ENV.fetch('LOGIRA_ENDPOINT', 'https://api.logirasdk.com')`), `batch_size:` (default 20, must be an Integer 1–100), `flush_interval:` (default 5 s, must be positive Numeric), `service:`, `environment:`

`service` and `environment` are stripped of surrounding whitespace and normalized to `nil` if blank (empty or whitespace-only). They must not exceed 256 characters each. Blank strings passed explicitly (e.g. `service: ''`) are treated identically to `nil`. `api_key` is converted to String and frozen; it must not be nil, empty, or whitespace-only. `endpoint` has any trailing `/v1` suffix stripped automatically before appending `/v1/logs/batch`; its scheme must be `http` or `https`. Set `LOGIRA_ENDPOINT` to point at a staging or self-hosted instance without changing code.

`@api_key`, `@service`, `@environment`, and `@hostname` are all frozen after assignment. Do not add new shared string fields without freezing them.

The `environment` parameter falls back to the first non-blank value among `ENV['APP_ENV']`, `ENV['RACK_ENV']`, `ENV['RAILS_ENV']` when not explicitly provided. Empty-string env vars are ignored (not treated as a valid environment name).

### Constants

| Constant | Value | Purpose |
|---|---|---|
| `MAX_QUEUE_SIZE` | 10,000 | Hard in-memory queue cap |
| `MAX_ENTRY_RETRIES` | 5 | Total send attempts before permanent drop |
| `MAX_MESSAGE_BYTES` | 65,536 | Message truncation threshold |
| `MAX_METADATA_BYTES` | 65,536 | Metadata serialized-JSON size limit |
| `MAX_TRACE_ID_LENGTH` | 512 | trace_id character limit |
| `MAX_LEVEL_LENGTH` | 64 | Custom level string character limit |
| `MAX_SERVICE_LENGTH` | 256 | service string character limit |
| `MAX_ENVIRONMENT_LENGTH` | 256 | environment string character limit |
| `SHUTDOWN_THREAD_TIMEOUT` | 15 | Seconds to wait for flush thread to exit gracefully before force-kill |
| `DRAIN_TIMEOUT` | 30 | Maximum wall-clock seconds the shutdown drain loop may run before giving up |
| `TRANSPORT_ERRORS` | (array) | Socket-level errors that close the connection |

### Public API

- `info(message, metadata = nil, trace_id: nil)`
- `warn(message, metadata = nil, trace_id: nil)`
- `error(message, metadata = nil, trace_id: nil)`
- `debug(message, metadata = nil, trace_id: nil)`
- `custom(level, message, metadata = nil, trace_id: nil)` — arbitrary level string; normalized to lowercase + stripped; max `MAX_LEVEL_LENGTH` characters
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

`Logira` module maintains a registry of live loggers. A single `at_exit` hook (registered once at load time) calls `shutdown` on each logger in a `begin/rescue StandardError/end` block. `shutdown` sets `@shutdown = true`, then signals `@stop_cv` (waking the flush thread immediately), joins the thread with a `SHUTDOWN_THREAD_TIMEOUT`-second timeout, and only force-kills if the join times out. After the thread stops, `@flushing` is unconditionally cleared (the thread may have been killed mid-flush), the queue is drained in batch-size chunks, then the HTTP connection is torn down under `@flush_mutex`.

Drain loop termination conditions (whichever fires first):
1. Queue is empty.
2. `no_progress >= 2` consecutive non-advancing iterations (network failure path).
3. `DRAIN_TIMEOUT` wall-clock seconds have elapsed — prevents indefinitely long process exits when the queue is large and the network is slow. Uses `Process.clock_gettime(Process::CLOCK_MONOTONIC)` (immune to system clock adjustments). If entries remain unsent when the deadline fires, a warning is emitted to stderr.

Drain loop `no_progress` counter: resets to `1` (not `0`) after any successful batch so that one subsequent failure immediately triggers the break — bounding drain time under alternating success/failure network conditions.

### Queue management

- Hard cap: `MAX_QUEUE_SIZE = 10_000`. On overflow, the oldest entry is dropped (`shift`) during enqueue; a warning is emitted outside the mutex.
- On flush failure, failed entries are prepended back (`unshift`) with `retries` incremented via `increment_retries!`. Entries that reach `MAX_ENTRY_RETRIES` total failed attempts are permanently dropped.
- If re-queuing after failure causes the queue to exceed `MAX_QUEUE_SIZE`, the newest excess entries are popped.

### Message validation (enqueue)

- `nil` or empty string → `ArgumentError`
- Non-string values are coerced with `.to_s` before length check
- Exceeds `MAX_MESSAGE_BYTES` bytes → truncated with `byteslice` + `scrub('')`; a warning is emitted reporting the original threshold and the actual final byte count (which may be slightly less than `MAX_MESSAGE_BYTES` after `scrub` removes any broken multi-byte tail). The stored string is always valid UTF-8 and ≤ `MAX_MESSAGE_BYTES` bytes.

### Metadata validation (enqueue)

- Non-`Hash`, non-`nil` → `ArgumentError`
- `JSON.generate` called at enqueue time; raises `ArgumentError` on non-serializable values (e.g. `Float::INFINITY`)
- Serialized JSON exceeding `MAX_METADATA_BYTES` bytes → `ArgumentError`; the generated JSON string is reused for the size check (no double allocation)
- `nil` metadata is passed through without error

### HTTP

- Persistent `Net::HTTP` connection reused across flushes via `connection` helper (called inside `@flush_mutex`).
- `connection` finishes any stale non-started `@http` before creating a replacement (avoids socket leaks when the server closes the persistent connection).
- Timeouts: `open_timeout`, `read_timeout`, `write_timeout` all 10 s. `keep_alive_timeout` 30 s — aligns with common server idle-connection timeouts and avoids unnecessary TCP reconnects at the default 5 s flush interval.
- SSL: `VERIFY_PEER` enforced; endpoint scheme must be `http` or `https` (validated at construction — `ftp://`, `file://`, etc. are rejected).
- 4xx responses (except 429): batch permanently dropped — client errors that retrying will never fix.
- 429 Too Many Requests: treated as transient, same as 5xx — batch re-queued up to `MAX_ENTRY_RETRIES` total attempts. Do not add 429 to the permanent-drop condition.
- 5xx / network errors: batch re-queued up to `MAX_ENTRY_RETRIES` total attempts. Transport errors (`TRANSPORT_ERRORS` constant) close and nil `@http`; clean HTTP errors leave the connection open.
- Error messages from server responses are sanitized with `scrub('')` before being emitted via `Kernel.warn` to prevent control-character injection from a malicious server.

### send_batch

- Private method — tests subclass `Logger` and override it.
- Before the HTTP call, `batch.reject!` validates each entry's serialized form; unserializable entries are dropped permanently rather than retried.
- API endpoint: `POST /v1/logs/batch` with `x-api-key` header and `Content-Type: application/json`. Request path uses `@uri.request_uri` (not `@uri.path`) so any query string in the URI is preserved.
- Note: each entry's metadata is currently serialized twice — once during validation and once for the request body. This is intentional for correctness; the overhead is negligible at typical batch sizes.
- Credential safety: `sanitize_endpoint` (private) strips `user:password@` from the endpoint URI before including it in `ArgumentError` messages, preventing credential leakage in error output.

### LogEntry

Value object. All fields are `attr_reader`. `level` is stored as-is (already a normalized String from `enqueue`). `metadata` is shallow-duped at construction time. `retries` is incremented via `increment_retries!` only — no public setter. `to_h` omits nil and empty optional fields.

## Test suite

76 examples in `spec/logger_spec.rb`. Uses `TestLogger < Logira::Logger` which overrides private `send_batch` to capture batches in `@sent_batches` and can simulate transport failures via `simulate_error(exception)`. Individual tests that need different behaviour use `define_singleton_method(:send_batch)` directly on the instance.

All inline `TestLogger` instantiation (outside the `let` block) wraps in `begin/ensure l&.shutdown rescue nil/end` for deterministic thread cleanup.

## Gotchas

- **Ruby 2.7 compatibility**: no endless methods (`def foo() = expr`), no pattern matching. All method bodies use traditional `def`/`end`.
- **Mutex acquisition order**: `@mutex` is always acquired first (or alone). Never acquire `@mutex` while holding `@flush_mutex` — deadlock. `@stop_mutex` is independent of both; never acquire it while holding either. This order is enforced throughout the codebase.
- **`send_batch` runs under `@flush_mutex`**: all `@http` reads/writes happen under `@flush_mutex`. The only other holder of `@flush_mutex` is `shutdown`'s teardown.
- **`Kernel.warn` outside `@mutex`**: always emit warnings after releasing `@mutex` — `$stderr` may be backed by a slow or mutex-protected IO.
- **`at_exit` lock sequencing**: the hook snapshots the registry inside `@registry_mutex`, releases it, then calls `shutdown` per logger. `shutdown` calls `Logira.deregister` which re-acquires `@registry_mutex` — safe because the outer lock was already released.
- **Shallow-dup metadata**: `LogEntry` shallow-dups the caller's hash at construction. Nested mutable objects (Arrays, inner Hashes) are still shared; callers must not mutate nested values after logging.
- **`batch_size` must be an Integer**: `(1..100).cover?` returns true for Floats and Rationals, but `Array#slice!` truncates them to int silently. Always pass an Integer; the constructor validates `batch_size.is_a?(Integer)` explicitly.
- **`flush_interval` must be positive Numeric**: zero or negative would spin the flush thread at 100% CPU.
- **`no_progress` resets to 1, not 0**: in the shutdown drain loop, resetting to 1 after a successful batch means one further failure immediately breaks the loop — intentional to prevent indefinite drain under alternating conditions.
- **`at_exit` rescue is `StandardError` only**: `SignalException` and `SystemExit` are not caught so they propagate normally.
- **Inline `rescue` in blocks requires Ruby 2.5+**: the `at_exit` block uses an explicit `begin/rescue StandardError => e/end` form for Ruby 2.3 compatibility. Do not convert to `call rescue StandardError` inline syntax.
- **Graceful shutdown requires `@stop_flag`**: `shutdown` signals `@stop_cv` to wake the flush thread immediately, but it also sets `@stop_flag = true` under `@stop_mutex` before signaling. Without the flag, a signal sent before the thread has entered `ConditionVariable#wait` is silently lost, leaving the thread to sleep for the full `flush_interval` before noticing `@shutdown`. The flag is checked inside the same `@stop_mutex` lock so the thread either sees the flag before waiting (skips the wait) or is woken by the signal (races resolved by the flag check on the next iteration).
- **Flush thread rescues `StandardError` only**: the loop body uses `rescue StandardError` (not `rescue Exception`). Fatal errors like `NoMemoryError` propagate naturally and terminate the thread; `SignalException`/`SystemExit` are re-raised explicitly. Do not widen this to `rescue Exception`.
- **`LOGIRA_ENDPOINT` env var**: set this to override the default API endpoint at the process level (e.g. for staging). The constructor default is `ENV.fetch('LOGIRA_ENDPOINT', 'https://api.logirasdk.com')`.
- **`sanitize_endpoint` strips credentials before error messages**: any `ArgumentError` about a bad endpoint uses `sanitize_endpoint` to remove `user:password@` from the URI. Do not remove this call when adding new endpoint-related error messages.
- **Endpoint scheme is validated at construction**: only `http` and `https` are accepted. `ftp://`, `file://`, and other schemes raise `ArgumentError` immediately — they would otherwise fail silently at first flush.
- **`scrub('')` not `scrub`**: message truncation and server response bodies both use `scrub('')` (removes broken bytes) rather than the default `scrub` (replaces with `\uFFFD` = 3 bytes). Using `scrub` on truncated content can produce a result slightly larger than the byte limit.
- **`MAX_ENTRY_RETRIES` counts attempts, not retries**: an entry starts with `retries = 0`; after each failure `increment_retries!` increments the counter. The entry is dropped when `retries >= MAX_ENTRY_RETRIES` (i.e. after the 5th failure). This gives 5 total send attempts, not 5 retries (which would be 6 attempts). Do not change the `>=` to `>`.
- **Test auto-flush interference**: tests that install a `define_singleton_method(:send_batch)` override must use a `batch_size` larger than the number of enqueued entries. If `batch_size` ≤ entry count, the inline auto-flush triggers during `enqueue` (before the override is installed) using the original `TestLogger#send_batch`, populating `@sent_batches` unexpectedly.
- **`trace_id` is validated but not coerced at enqueue**: the length check runs on `trace_id.to_s`, matching what `LogEntry` stores (`trace_id&.to_s`). Pass a String for clarity; non-string values are accepted as long as their `.to_s` form is within `MAX_TRACE_ID_LENGTH`.
- **Blank service/environment are normalized to `nil`**: empty strings and whitespace-only strings passed to the constructor are stored as `nil`, not `''`. Do not add logic that distinguishes `nil` from `''` for these fields — they are equivalent.
- **Empty env var values are ignored for environment fallback**: `ENV['RACK_ENV'] = ''` is not used as the environment. Only non-blank env var values are selected. This prevents Docker environments with empty-string env vars from silently stamping a blank `environment` field on every log entry.
- **429 is not a permanent drop**: HTTP 429 Too Many Requests is a transient rate-limit response and is re-queued like a 5xx. Only 4xx responses other than 429 are permanently dropped. Do not widen the permanent-drop range to include 429.
- **`DRAIN_TIMEOUT` uses `Process::CLOCK_MONOTONIC`**: always use `Process.clock_gettime(Process::CLOCK_MONOTONIC)` for the drain deadline — not `Time.now`, which is affected by NTP adjustments and can go backwards.
- **Frozen shared strings**: `@api_key`, `@service`, `@environment`, and `@hostname` are all frozen. Any new string field stored on the Logger that is shared across log entries must also be frozen to prevent accidental mutation from concurrent Ruby runtimes (JRuby, Ractors).
