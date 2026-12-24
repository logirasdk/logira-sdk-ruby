# logira-sdk

Official Ruby client library for [Logira](https://logirasdk.com) — structured logging without the complexity.

## Installation

Add to your Gemfile:

```ruby
gem 'logira-sdk', '~> 0.1'
```

Then run:

```bash
bundle install
```

Or install directly:

```bash
gem install logira-sdk
```

## Requirements

- Ruby 2.7 or later
- No runtime dependencies — uses the Ruby standard library only (`net/http`, `json`, `openssl`)

## Quick Start

```ruby
require 'logira'

logger = Logira::Logger.new(api_key: 'lgr_live_your_api_key_here')

logger.info('Application started')
logger.warn('Cache miss rate is high', { cache: 'users', miss_rate: 0.42 })
logger.error('Payment failed', { order_id: 'ord_123', reason: 'card_declined' })
logger.debug('Query executed', { sql: 'SELECT ...', duration_ms: 12 })

# Logs are batched and flushed automatically.
# The at_exit hook drains and sends all remaining logs before the process exits.
```

## Configuration

Pass keyword arguments to the constructor:

```ruby
logger = Logira::Logger.new(
  api_key:        'lgr_live_your_api_key_here',   # required
  service:        'payments-service',              # optional
  environment:    'production',                    # optional; falls back to env vars
  batch_size:     20,                              # optional; default 20
  flush_interval: 5,                               # optional; default 5 seconds
  endpoint:       'https://api.logirasdk.com'         # optional; default or LOGIRA_ENDPOINT
)
```

| Parameter | Type | Default | Description |
|---|---|---|---|
| `api_key:` | String | — | **Required.** Your project API key (`lgr_live_...` or `lgr_sandbox_...`). |
| `endpoint:` | String | `https://api.logirasdk.com` | API base URL. Also reads `LOGIRA_ENDPOINT` environment variable. Trailing `/v1` is stripped automatically. |
| `batch_size:` | Integer (1–100) | `20` | Number of log entries sent per HTTP request. |
| `flush_interval:` | Numeric (positive) | `5` | Seconds between automatic flushes. |
| `service:` | String | `nil` | Service name attached to every log entry. Blank strings are coerced to `nil`. |
| `environment:` | String | `nil` | Deployment environment. Falls back to `APP_ENV`, `RACK_ENV`, or `RAILS_ENV` when not provided. Blank values are ignored. |

### Endpoint override

Set `LOGIRA_ENDPOINT` to point at a staging or self-hosted instance without changing code:

```bash
LOGIRA_ENDPOINT=https://api-staging.logirasdk.com ruby app.rb
```

## Log Levels

Four named helpers plus a `custom` method for arbitrary levels:

```ruby
logger.info('User signed in', { user_id: 'u_42' })
logger.warn('Retry attempt', { attempt: 3, max: 5 })
logger.error('Database unreachable', { host: 'db-primary', timeout_ms: 5000 })
logger.debug('Cache lookup', { key: 'session:abc', hit: false })

# Custom level (normalized to lowercase)
logger.custom('trace', 'Entering handler', { handler: 'PaymentsController#create' })
```

All methods share the same signature:

```ruby
logger.info(message, metadata = nil, trace_id: nil)
```

- `message` — String (required, max 65,536 bytes; longer values are truncated automatically)
- `metadata` — Hash or `nil` (optional; serialized JSON must be ≤ 65,536 bytes)
- `trace_id:` — String or `nil` (optional keyword argument; max 512 characters)

## Service and Environment Tagging

Set `service:` and `environment:` once on the logger and every entry is tagged automatically:

```ruby
logger = Logira::Logger.new(
  api_key:     'lgr_live_...',
  service:     'checkout-worker',
  environment: 'production'
)

logger.info('Order processed', { order_id: 'ord_999' })
# Sent as: { level: 'info', message: 'Order processed', service: 'checkout-worker',
#             environment: 'production', metadata: { order_id: 'ord_999' } }
```

If you do not set `environment:` explicitly, the SDK checks `APP_ENV`, then `RACK_ENV`, then `RAILS_ENV`. Empty-string values in those env vars are ignored.

## Batching and Flushing

Log entries are queued in memory and sent in batches over a persistent HTTPS connection. The background flush thread wakes every `flush_interval` seconds (default 5 s) and ships up to `batch_size` entries (default 20) per request.

**Flush immediately:**

```ruby
logger.flush
```

Call this after a burst of writes when you want them delivered without waiting for the next automatic flush.

**Queue limits:**

- The in-memory queue holds up to 10,000 entries. When full, the oldest entry is dropped.
- Failed batches are re-queued and retried up to 5 total attempts before being permanently dropped.
- HTTP 4xx responses (except 429) are permanent failures — no retry. HTTP 5xx and 429 responses are retried.

## Shutdown

The SDK registers a single `at_exit` hook when the library is loaded. When your process exits normally, all loggers are drained and shut down automatically — no manual call required in most applications.

If you need explicit teardown (e.g. in a long-running worker that reinitializes loggers at runtime):

```ruby
logger.shutdown
```

`shutdown` drains the remaining queue, closes the HTTP connection, and deregisters the logger from the module registry. Subsequent log calls are silently discarded.

The SDK is thread-safe. The flush thread runs in the background and all public methods can be called concurrently from multiple threads.

## Raw HTTP API

If you prefer to send logs without the SDK, POST directly to the Logira ingest endpoint:

```bash
curl -X POST https://api.logirasdk.com/v1/logs/batch \
  -H "Content-Type: application/json" \
  -H "x-api-key: lgr_live_your_api_key_here" \
  -d '{
    "logs": [
      {
        "level": "info",
        "message": "Hello from curl",
        "service": "my-service",
        "environment": "production",
        "metadata": { "request_id": "req_abc123" }
      }
    ]
  }'
```

For single entries use `POST /v1/logs/create` with the same `x-api-key` header and a single log object as the body (no wrapping `logs` array).

## License

MIT
