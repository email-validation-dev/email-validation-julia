# email-validation.org Julia SDK

The official Julia client for the [email-validation.org](https://email-validation.org) API: validate addresses, read
credits, usage and service status, run bulk jobs and verify webhooks. It uses Julia's standard library only (HTTP
through `Downloads`, which wraps libcurl; HMAC through `SHA`), and needs Julia 1.13 or later (tested on Julia 1.13.4).
The tests run on macOS and Linux, not on Windows. On Windows, use version 1.0.1 or later: 1.0.0 does not load there.

Documentation: https://email-validation.org/docs/sdks/julia/

## Install

In the Julia REPL, press `]` for the package mode, then:

```text
pkg> add https://github.com/email-validation-dev/email-validation-julia#v1.0.3
```

## Quick start

```julia
using EmailValidationSDK

client = Client(ENV["EV_API_KEY"])
result = validate(client, "accepted@sandbox.email-validation.org")
println(result.status)  # "valid"
println(result.reason)  # "accepted"
println(result.action)  # "send"
```

Every result has one of five statuses: `valid`, `invalid`, `catch_all`, `unknown` or `disposable`. Addresses at
`sandbox.email-validation.org` are free and answer with the reason in their local part (`sandbox_address`).

Keep the API key on your server: read it from the environment, never from source code others can read.

## Client options

```julia
client = Client(
    ENV["EV_API_KEY"];
    base_url = EU_BASE_URL,  # default DEFAULT_BASE_URL; EU_BASE_URL validates and stores in the EU
    timeout = 30,            # seconds per attempt (a number or a Dates period)
    max_retries = 2,         # retries after the first attempt
    max_retry_wait = 10,     # the longest single wait (seconds) the client accepts before giving up
)
```

- `timeout` bounds each attempt. For JSON calls it bounds the whole attempt (connect, send, the whole answer); for
  transfers (a file upload, a results download) it is an idle timeout: the longest time without a byte sent or
  received, with no cap on the whole transfer. A check may take up to 15 s on our side, so keep it a few seconds above
  the `timeout` you pass to `validate`.
- `request_timeout`: every call takes it; it replaces `timeout` for that call only.
- `transport`: your own HTTP stack (see "Bring your own HTTP client"); default `CurlTransport()`.
- Build the client once and share it between tasks.

## Validate an address

```julia
result = validate(
    client,
    "accepted@sandbox.email-validation.org";
    ip_address = "203.0.113.7",  # where the signup came from (optional)
    timeout = 10,                # seconds the service may spend on the check (5 to 15)
    fresh = false,               # true: check again instead of reusing a result from the last 12 months
)
if result.action == "remove" || result.disposable === true  # disposable: a throwaway address, its check finished or not
    println("refuse this address: ", result.reason)
end
result.did_you_mean === nothing || println("did you mean ", result.did_you_mean, "?")
```

For a sign-up form, follow the
[sign-up guide's rules](https://email-validation.org/docs/guides/signup-form-validation/#decide). They also
refuse a throwaway address whose check did not finish: its action is `retry_later`, but `disposable` is true.

A result holds `email`, `status`, `reason`, `action`, `account`, `domain`, `did_you_mean`, `free_email`,
`role_account`, `disposable`, `catch_all_domain`, `mx_found`, `mx_record`, `smtp_provider`, `domain_age_days`,
`processed_at`, `credits_used` and `request_id`; fields the API sends as `null` are `nothing`. Values from the API's
lists are plain strings, so a reason or provider added later arrives as it is. `to_json(result)` gives back the API's
JSON. A check costs 1 credit unless the result is `unknown` or the address is malformed or a sandbox address.

## Credits, usage and status

```julia
balance = credits(client)
println(balance.balance, " credits; next lot expires ", balance.lots[1].expires_at)

report = usage(client; from = "2026-10-01", to = "2026-10-31", group_by = "day")
for day in report.items
    println(day.date, ": ", day.credits_used)
end
by_key = usage(client; group_by = "key")  # items are UsageByKey: key_id, name, last4, credits_used

println(status(client).status)  # "operational", "degraded" or "outage"
```

## Bulk jobs

```julia
job = bulk_create(client; emails = ["accepted@sandbox.email-validation.org", "catch_all@sandbox.email-validation.org"])
job = bulk_wait(client, job.id; on_progress = j -> println(j.status, " ", j.processed))

if job.status == "completed"
    # all rows, to a file, resumed after an interruption: mail only the rows whose ev_action is "send"
    bytes = bulk_download(client, job.id, "results.csv")
    println(bytes, " bytes in results.csv")
else
    # failed, cancelled or expired; or still ready: it could not start, e.g. insufficient_credits
    # (buy credits, then bulk_start(client, job.id))
    error("job $(job.id): $(job.status) ($(something(job.error_code, "-")))")
end
```

Each example creates one job: copy one of them, not several (every create is a new job, and a job that starts uses
credits). Or from a file (bytes, a string with the content, an IO, or `FilePath("list.csv")`), reviewed before it
starts:

```julia
job = bulk_create(client; file = FilePath("list.csv"), column = "email", start = false)

# start = false: the job is analyzed first, and a start before it is ready answers 409. Poll until it is ready.
# In a function: in a file, a loop outside one would not change the `job` above it.
function wait_until_ready(client, job)
    deadline = time() + 600
    while job.status == "analyzing" && time() < deadline
        sleep(5)
        job = bulk_get(client, job.id)
    end
    job.status == "ready" || error("not ready: $(job.status)")  # still analyzing at the deadline, or failed
    return job
end
job = wait_until_ready(client, job)
println(job.id, ": ", job.unique_emails, " addresses to check")
```

Stop here and look at the number: nothing has started, and nothing is charged yet. Starting a list of your own spends
credits, at most one for each address counted. To start it, use the id printed above:

```julia
id = "job_3Fv8QpL2xM7nC1rT9kW4yB"  # the id printed above
bulk_start(client, id)

# poll until it is finished
job = bulk_wait(client, id; interval = 5, timeout = 3600, on_progress = j -> println(j.status, " ", j.processed))

if job.status == "completed"
    csv = bulk_results(client, job.id; filter = ["valid", "catch_all"])  # the whole CSV as a String

    open("results.csv", "w") do io  # or streamed, chunk by chunk
        bulk_results(client, job.id) do chunk
            write(io, chunk)
        end
    end

    part = bulk_results(client, job.id; range = "bytes=0-1048575")  # one part of the file

    bytes = bulk_download(client, job.id, "results.csv")  # to a file, resumed after an interruption
end
```

- `bulk_download` writes into the job's own partial file beside the path, `<path>.<job_id>.<shape>.part` (`<shape>`
  names the filter, the columns and the escaping, e.g. `results.csv.job_….all-original-escaped.part`), and moves it
  onto the path once complete. A file already at the path is never read, appended to or returned as this job's
  results: it is replaced only then, and left as it was if the call fails, so one path can be reused across jobs.
- With `resume = true` (the default) the next call continues that partial file (`Range: bytes=<size>-`), only for the
  shapes the API serves in parts: `filter` `"all"` (or `valid`, `invalid` or `unknown` alone with
  `escape_formulas = false`) and `columns` `"original"`. Others download from byte 0. `resume = false` starts over; call with it after an
  `unexpected_response` error that says the partial download does not match the result file.
- A symbolic link at the path is followed (its target is replaced) and the file keeps its permission bits. A link
  that does not resolve, or a directory or other non-file at the path, raises an `IOError` before any request.
- The partial file is never opened through a link: a symbolic link, directory or other non-file at its name raises an
  `IOError` before any request and is left there. Only your own partial file with one name (no other hard link) is
  continued; any other is replaced, never appended to. A new partial file is readable only by its owner (`0600`), and
  so is a new file at the path. On Windows there is no
  owner check and the files get default permissions.
- Run one download per path at a time. Leftover `*.part` files of other jobs or filters hold result rows and can be
  deleted.
- `range` works only for the shapes above: any other answers with the whole file, which the SDK refuses (an
  `:invalid_request` error) without reading it.
- `cancel` works for every bulk call too.

## Handle errors

```julia
try
    validate(client, "accepted@sandbox.email-validation.org")
catch e
    e isa EmailValidationError || rethrow()
    if e.kind == :insufficient_credits
        println("buy credits")
    elseif e.code == "key_daily_cap"
        println("the key's daily cap is used: wait until 00:00 UTC or raise it")
    elseif e.kind == :rate_limit && e.retry_after === nothing
        println("slow down; no Retry-After: wait a few seconds, then retry")
    elseif e.kind == :rate_limit
        println("slow down; retry after ", e.retry_after, " s")
    elseif e.code == "timeout"
        println("no answer in time")
    else
        println(e.kind, " ", e.status, " ", e.code, " ", e.request_id)
    end
end
```

Every failed call throws an `EmailValidationError` with `kind`, `status` (0 when no answer arrived), `code`,
`message`, `request_id` and `retry_after`. The kinds (`ERROR_KINDS`): `:invalid_request` (400, 411, 413, other 4xx, a
malformed job id), `:authentication` (401), `:insufficient_credits` (402), `:permission_denied` (403), `:not_found`
(404), `:conflict` (409), `:rate_limit` (429), `:service_unavailable` (503), `:server` (500, other 5xx and any other
status, e.g. a redirect), `:connection` (no answer: `connection_error`, `timeout` or `aborted`) and `:error` (a 2xx
that is not JSON). Branch on `kind` or `code`, never on `message`. Wrong arguments (both `emails` and `file`, an
unknown `filter`, a bad option) throw `ArgumentError` before anything is sent.

## Retries, timeouts and cancellation

- A `429` or `503` answer of the API is never charged, so it is retried for every call (except `key_daily_cap`, which
  resets the next day), after its `Retry-After` (seconds or an HTTP date) or else a backoff with jitter (0.25 to 0.5 s,
  then 0.5 to 1 s, doubling up to 4 to 8 s), at most `max_retries` times and only when the wait is at most
  `max_retry_wait`.
- A `429` or `503` of something in between (a proxy, a gateway) does not say whether the API got the request: after it
  only a read, and a list with its `Idempotency-Key`, are sent again. A check sent twice could be charged twice.
  Starting a list again yourself is safe: a list that has begun is returned as it is and charged once, so do not cancel
  it because of such an answer.
- Results are taken only from an answer that says `text/csv`. A web page in its place (a company proxy, the sign-in page
  of a hotel network) is an error that names the status and the type, and an older results file stays as it was. If you
  put an HTTP client of your own into the SDK, it has to pass the answer's `Content-Type` on: without it, results are
  refused.
- A call that got no answer (network failure or timeout) is retried only when it is a GET or `bulk_create`. A
  validate, a bulk start or cancel may already have been charged or applied, so it is never sent twice.
- Nothing else is retried (other 4xx, 500, 502, 504). A results stream or download is never retried once its answer
  has arrived.
- `timeout` bounds each attempt (see "Client options"); `request_timeout` bounds one call's attempts.
- `bulk_create` sends an `Idempotency-Key`, the same on every attempt of one call, so a list whose answer was lost is
  sent again and still makes one job, charged once. That key is random and ends with the call. **If your program may
  run twice** (a cron job, a queue, a restart), pass your own `idempotency_key`, the same for the same list, such as
  the SHA-256 of the file: within 24 hours the API answers with the first job, also when that one failed or was
  canceled. The API does not compare the content: another list of the same size under the same key gets the first job.
  The same key with another size, type or option is a conflict (`409`). A conflict with a `Retry-After` means the
  first upload is still being stored: look for its job before you send the list without that key.
- A bulk upload that still ends in a timeout, connection error or cancellation may still have created the job (and,
  unless `start` was false, started it and charged its eligible checks). Call it again with the same key of your own;
  without one, look first under **Bulk lists** in the dashboard (`/app/bulk/`, where an API job is an "Untitled list"
  with its upload time). A webhook cannot tell you: an API job sends `bulk.completed` or `bulk.failed` only to the
  endpoint passed as `webhook_endpoint_id`, and only when it ends.
- Cancellation: pass a `CancelToken` as `cancel` and call `cancel!` from another task. A request, a retry wait, a poll
  wait or a stream being read stops at once with a `:connection` error, code `aborted`, and nothing is sent after it.

```julia
token = CancelToken()
task = @async try
    credits(client; cancel = token)
catch e
    e isa EmailValidationError && e.code == "aborted" || rethrow()
    nothing
end
cancel!(token)
fetch(task)
```

## Verify webhooks

```julia
# raw_body: the request body exactly as received (bytes or a string); request_headers: a Dict or name => value pairs
event = try
    verify_webhook(raw_body, request_headers, ENV["EV_WEBHOOK_SECRET"])
catch e
    e isa WebhookVerificationError || rethrow()
    nothing  # answer 400 and stop
end
if event !== nothing && event.type == "bulk.completed"
    println("job ", event.data["job_id"], " finished")
end
```

Pass the raw body, before any JSON parsing. Headers can be a `Dict` of name to a string or a vector of strings, or
any collection of `name => value` pairs (as most Julia HTTP servers give them); names match in any case. The
`webhook-timestamp` must be within `tolerance` seconds of now (default `DEFAULT_WEBHOOK_TOLERANCE`, 300). Deliveries
are retried with the same `webhook-id`: deduplicate on it and answer 2xx quickly. `webhook.test` events come from
"Send test" in the dashboard. `sign_webhook(msg_id, timestamp, body, secret)` signs a body for local tests.

## Constants

```julia
STATUSES                    # ["valid", "invalid", "catch_all", "unknown", "disposable"]
REASONS_BY_STATUS           # "valid" => ["accepted", …], …
REASON_INFO["no_mailbox"]   # (status = "invalid", action = "remove")
ACTIONS                     # ["send", "send_with_caution", "remove", "retry_later"]
SMTP_PROVIDERS              # ["google", "microsoft", …, "other"]
BULK_JOB_STATUSES           # ["analyzing", "ready", …]
TERMINAL_BULK_JOB_STATUSES  # ["completed", "failed", "cancelled", "expired"]
ERROR_CODES                 # the API's error codes
WEBHOOK_EVENTS              # ["bulk.completed", "bulk.failed", "credits.low", "credits.expiring", "webhook.test"]
DEFAULT_BASE_URL, EU_BASE_URL, SANDBOX_DOMAIN, DEFAULT_WEBHOOK_TOLERANCE, SDK_VERSION
is_status("valid"), is_reason("no_mailbox"), sandbox_address("no_mailbox")
```

## Bring your own HTTP client

A transport is a function (or a `Transport` subtype with a method of `send_request`) that sends one
`TransportRequest` and returns a `TransportResponse`, or throws `TransportError(:timeout | :connection, message)`
when no answer arrived:

```julia
struct LoggingTransport <: Transport
    inner::CurlTransport
end

function EmailValidationSDK.send_request(t::LoggingTransport, req::TransportRequest)
    println(req.method, " ", req.url)  # the URL never holds the key or an address
    return send_request(t.inner, req)
end

client = Client(ENV["EV_API_KEY"]; transport = LoggingTransport(CurlTransport()))
```

The request has `method`, `url`, `headers` (lower-case names, `authorization` among them), `body` (bytes or
`nothing`, the same object on every attempt), `timeout`, `transfer`, `abort` (a `Base.Event` notified when the SDK
gives up on the attempt) and `progress` (call it with the bytes uploaded so far). The response body is bytes or an
`IO` the SDK reads with `eof` and `readavailable`, so a large download can stream. Your transport must not follow
redirects (the key would travel to another host), must not retry by itself (no retrying middleware: a POST that
reached the service may already be charged), must send every request that is not a GET on a fresh connection it
never reuses, and must close a connection whose answer it did not read to the end. It needs no total timeout of its
own: the SDK bounds every attempt, even with a transport that ignores `timeout`.

## Privacy

The API key travels only in the `Authorization` header: never in a URL, and never in the printed form of the client,
its `Config`, a `TransportRequest` or an error. Errors never hold a request body or a checked address. The SDK writes
nothing to stdout or stderr and has no telemetry.

## Licence

MIT, see `LICENSE`.
