# The client: settings, the retry loop, and the bound of every attempt.

const USER_AGENT = "email-validation-julia/$(SDK_VERSION) (julia $(VERSION))"
const JSON_TYPE = "application/json"
const DRAIN_RATE = 128 * 1024
const DRAIN_CAP = 4 * 1024 * 1024
const BASE_URL_SHAPE = r"^(?:https://|http://(?:localhost|127\.0\.0\.1|\[::1\])(?::[0-9]*)?(?:/|\z))"

# A monotonic clock in seconds (never stepped by a change of the wall clock).
monotonic() = time_ns() / 1.0e9

seconds_of(x::Dates.FixedPeriod) = Dates.value(convert(Dates.Nanosecond, x)) / 1.0e9
seconds_of(x::Real) = Float64(x)
seconds_of(x) = throw(ArgumentError("expected a number of seconds, got $(typeof(x))"))

function check_timeout(value, name::AbstractString)
    ok = (value isa Real && !(value isa Bool)) || value isa Dates.FixedPeriod
    s = ok ? seconds_of(value) : NaN
    (isfinite(s) && s > 0) || throw(ArgumentError("$name must be a finite number of seconds greater than 0"))
    return s
end

valid_key(key) = key isa AbstractString && !isempty(key) && all(c -> '!' <= c <= '~', key)

# Whether a base URL names a host: its host (after "://" up to the first "/", "\", "?" or "#", without user info and
# port, or the inside of its "[...]"), percent-decoded, holds a byte other than "." and ":", and no ASCII space or
# control character.
function names_host(url::String)
    bytes = codeunits(url)
    i = findfirst("://", url)
    i === nothing && return false
    rest = Vector{UInt8}(bytes[(last(i) + 1):end])
    stop = findfirst(b -> b in (UInt8('/'), UInt8('\\'), UInt8('?'), UInt8('#')), rest)
    authority = stop === nothing ? rest : rest[1:(stop - 1)]
    at = findlast(==(UInt8('@')), authority)
    host = at === nothing ? authority : authority[(at + 1):end]
    if !isempty(host) && host[1] == UInt8('[')
        close = findfirst(==(UInt8(']')), host)
        close === nothing && return false
        host = host[2:(close - 1)]
    else
        colon = findfirst(==(UInt8(':')), host)
        colon === nothing || (host = host[1:(colon - 1)])
    end
    decoded = UInt8[]
    k = 1
    hexval(b) = UInt8('0') <= b <= UInt8('9') ? b - UInt8('0') :
        UInt8('a') <= b <= UInt8('f') ? b - UInt8('a') + 0x0a :
        UInt8('A') <= b <= UInt8('F') ? b - UInt8('A') + 0x0a : nothing
    while k <= length(host)
        b = host[k]
        if b == UInt8('%')
            k + 2 <= length(host) || return false
            hi, lo = hexval(host[k + 1]), hexval(host[k + 2])
            (hi === nothing || lo === nothing) && return false
            push!(decoded, (hi << 4) | lo)
            k += 3
        else
            push!(decoded, b)
            k += 1
        end
    end
    any(b -> b != UInt8('.') && b != UInt8(':'), decoded) || return false
    any(b -> b <= 0x20 || b == 0x7f, decoded) && return false
    return true
end

"""
    Config

The client's checked settings: `base_url`, `timeout`, `max_retries`, `max_retry_wait`. The API key is held but never
shown.
"""
struct Config
    api_key::String
    base_url::String
    timeout::Float64
    max_retries::Int
    max_retry_wait::Float64
end

function checked_config(api_key, base_url, timeout, max_retries, max_retry_wait)
    valid_key(api_key) || throw(ArgumentError("api_key is required (visible ASCII characters, without whitespace)"))
    url = base_url isa AbstractString ? String(base_url) : ""
    # plain http only to this machine: anywhere else the key would cross the network in clear; and the URL must name
    # a host (https:///v1 would otherwise send every call to the host v1)
    if !(isvalid(url) && occursin(BASE_URL_SHAPE, url) && names_host(url))
        throw(ArgumentError("base_url must be an https:// URL (plain http:// only to localhost)"))
    end
    t = check_timeout(timeout, "timeout")
    (max_retries isa Integer && !(max_retries isa Bool)) || throw(ArgumentError("max_retries must be an integer"))
    wait = max_retry_wait isa Dates.FixedPeriod ? seconds_of(max_retry_wait) : max_retry_wait
    (wait isa Real && !(wait isa Bool) && !isnan(wait)) ||
        throw(ArgumentError("max_retry_wait must be a number of seconds"))
    return Config(String(api_key), rstrip(url, '/'), t, max(Int(max_retries), 0), max(Float64(wait), 0.0))
end

function Base.show(io::IO, c::Config)
    print(io, "Config(base_url=", repr(c.base_url), ", timeout=", c.timeout, ", max_retries=", c.max_retries)
    print(io, ", max_retry_wait=", c.max_retry_wait, ", api_key=[hidden])")
    return nothing
end

"""
    Client(api_key; base_url = DEFAULT_BASE_URL, timeout = 30, max_retries = 2, max_retry_wait = 10,
           transport = nothing, sleep = nothing, clock = nothing)

A client of the email-validation.org API. Build it once and share it between tasks.

- `api_key`: your key (`ev_live_…`); keep it on the server. It goes only into the `Authorization` header.
- `base_url`: `DEFAULT_BASE_URL`, or `EU_BASE_URL` for EU data residency (addresses validated and stored in the EU).
- `timeout`: seconds per attempt (a number or a `Dates` period). For JSON calls it bounds the whole attempt; for
  transfers (a file upload, a results download) it is an idle timeout: the longest time without a byte sent or
  received, with no cap on the whole transfer. A check may take up to 15 s on our side, so keep it a few seconds above
  the `timeout` you pass to `validate`. Every call also takes `request_timeout`, which replaces it for that call.
- `max_retries`: retries after the first attempt, default 2 (negative counts as 0).
- `max_retry_wait`: the longest single wait in seconds the client accepts before giving up, default 10.
- `transport`: replaces the HTTP stack (see `Transport`); default `CurlTransport()`.
- `sleep`, `clock`: for tests: `sleep(seconds)` replaces the waits between attempts, `clock()` returns the current UTC
  `DateTime` (used for `Retry-After` dates).

Our answers 429 and 503 are never charged, so they are retried for every method (honouring `Retry-After`), except
`key_daily_cap`. Network failures and timeouts are retried only for GET: a check that reached the service may already
have been charged.
"""
struct Client
    config::Config
    transport::Any
    sleep::Any
    clock::Any
end

function Client(
    api_key;
    base_url = DEFAULT_BASE_URL,
    timeout = 30,
    max_retries = 2,
    max_retry_wait = 10,
    transport = nothing,
    sleep = nothing,
    clock = nothing,
)
    config = checked_config(api_key, base_url, timeout, max_retries, max_retry_wait)
    t = transport === nothing ? CurlTransport() : transport
    (t isa Transport || t isa Function) || throw(ArgumentError("transport must be a Transport or a function"))
    return Client(config, t, sleep, clock === nothing ? (() -> Dates.now(Dates.UTC)) : clock)
end

function Base.show(io::IO, c::Client)
    print(io, "Client(base_url=", repr(c.config.base_url), ", timeout=", c.config.timeout)
    print(io, ", max_retries=", c.config.max_retries, ", api_key=[hidden])")
    return nothing
end

# --- requests ---

const UNRESERVED = UInt8['-', '.', '_', '~']

function percent_encode(s::AbstractString)
    io = IOBuffer()
    for b in codeunits(String(s))
        alnum = (UInt8('A') <= b <= UInt8('Z')) || (UInt8('a') <= b <= UInt8('z')) || (UInt8('0') <= b <= UInt8('9'))
        if alnum || b in UNRESERVED
            write(io, b)
        else
            write(io, '%', uppercase(string(b; base = 16, pad = 2)))
        end
    end
    return String(take!(io))
end

query_value(v::Bool) = v ? "true" : "false"
query_value(v::Integer) = string(v)
query_value(v::AbstractString) = String(v)
query_value(v::Dates.Date) = Dates.format(v, "yyyy-mm-dd")
query_value(v) = throw(ArgumentError("cannot send a value of type $(typeof(v)) in a query"))

function encode_query(query)
    parts = String[]
    for (k, v) in query
        v === nothing && continue
        push!(parts, string(percent_encode(k), "=", percent_encode(query_value(v))))
    end
    return join(parts, "&")
end

# One call's request, built once and sent on every attempt (the body is the same object each time).
struct Prepared
    method::String
    url::String
    headers::Vector{Pair{String,String}}
    body::Union{Nothing,Vector{UInt8}}
    timeout::Float64
    transfer::Bool
    keyed::Bool # sent with an Idempotency-Key (bulk_create): sending it again is safe
end

resendable(p::Prepared) = p.method == "GET" || p.keyed

function prepare(
    client::Client,
    method::String,
    path::String;
    query = (),
    json = nothing,
    body::Union{Nothing,Vector{UInt8}} = nothing,
    content_type::Union{Nothing,String} = nothing,
    accept::String = JSON_TYPE,
    extra::Vector{Pair{String,String}} = Pair{String,String}[],
    transfer::Bool = false,
    request_timeout = nothing,
    idempotency_key::Union{Nothing,String} = nothing,
)
    timeout = request_timeout === nothing ? client.config.timeout : check_timeout(request_timeout, "request_timeout")
    url = client.config.base_url * path
    q = encode_query(query)
    isempty(q) || (url = string(url, "?", q))
    headers = [
        "authorization" => "Bearer " * client.config.api_key,
        "accept" => accept,
        "user-agent" => USER_AGENT,
    ]
    if json !== nothing
        body = Vector{UInt8}(json_string(json))
        push!(headers, "content-type" => JSON_TYPE)
    elseif body !== nothing && content_type !== nothing
        push!(headers, "content-type" => content_type)
    end
    append!(headers, extra)
    idempotency_key === nothing || push!(headers, "idempotency-key" => idempotency_key)
    return Prepared(method, url, headers, body, timeout, transfer, idempotency_key !== nothing)
end

Base.show(io::IO, p::Prepared) = print(io, "Prepared(", p.method, " ", p.url, ", headers and body hidden)")

# Allowance for an upload's bytes still draining from the send buffer: min(size, 4 MiB) at 128 KiB/s.
drain_allowance(body) = body === nothing ? 0.0 : min(length(body), DRAIN_CAP) / DRAIN_RATE

struct NoAnswer
    kind::Symbol
end

struct Answer
    status::Int
    headers::Vector{Pair{String,String}}
    body::Vector{UInt8}
end

# A response head whose body is still to be read (a transfer).
struct Head
    status::Int
    headers::Vector{Pair{String,String}}
    reader::Any
end

struct StopSignal <: Exception
    kind::Symbol
end

function read_all(body::Vector{UInt8})
    return body
end

function read_all(io::IO)
    out = IOBuffer()
    try
        while !eof(io)
            write(out, readavailable(io))
        end
    finally
        close(io)
    end
    return take!(out)
end

function close_quietly(io::IO)
    @async try
        close(io)
    catch
        nothing
    end
    return nothing
end
close_quietly(::Any) = nothing

# Runs one attempt. `stream = false`: the whole answer within `timeout` (+ the drain allowance of its body) and returns
# an `Answer`; `stream = true` (a transfer): returns a `Head` once the response head arrived, the upload idle-bounded
# by the progress the transport reports. Returns `NoAnswer` when no answer arrived; throws `aborted` on cancellation.
function run_attempt(client::Client, p::Prepared, stream::Bool, cancel)
    is_cancelled(cancel) && throw(aborted_error())
    abort = Base.Event()
    started = monotonic()
    activity = Ref(started)
    reported = Ref(false)
    progress = (n::Integer) -> begin
        activity[] = monotonic()
        reported[] = true
        nothing
    end
    req = TransportRequest(p.method, p.url, p.headers, p.body, p.timeout, p.transfer, abort, progress)
    events = Channel{Any}(Inf)
    gave_up = Threads.Atomic{Bool}(false)
    transport = client.transport
    @async begin
        try
            resp = call_transport(transport, req)
            resp isa TransportResponse || throw(ArgumentError("a transport must return a TransportResponse"))
            if gave_up[]
                close_quietly(resp.body)
            elseif stream
                put!(events, (:head, resp))
            else
                put!(events, (:done, resp.status, resp.headers, read_all(resp.body)))
            end
        catch e
            put!(events, (:fail, e))
        end
    end
    allowance = drain_allowance(p.body)
    deadline = if !stream
        () -> started + p.timeout + allowance
    elseif p.body === nothing
        () -> started + p.timeout
    else
        size = length(p.body)
        () -> reported[] ? activity[] + p.timeout + allowance : started + p.timeout + size / DRAIN_RATE + allowance
    end
    listener = listen(() -> put!(events, (:cancel,)), cancel)
    try
        while true
            remaining = deadline() - monotonic()
            # an answer that has arrived is always taken, even at the deadline
            if remaining <= 0 && !isready(events)
                gave_up[] = true
                notify(abort)
                return NoAnswer(:timeout)
            end
            timer = Timer(_ -> put!(events, (:tick,)), max(remaining, 0.0))
            ev = take!(events)
            close(timer)
            tag = ev[1]
            if tag === :tick
                continue
            elseif tag === :cancel
                gave_up[] = true
                notify(abort)
                throw(aborted_error())
            elseif tag === :fail
                e = ev[2]
                return NoAnswer(e isa TransportError ? e.kind : :connection)
            elseif tag === :done
                return Answer(ev[2], without_key(client, ev[3]), ev[4])
            else
                resp = ev[2]::TransportResponse
                reader = BodyReader(resp.body, p.timeout, cancel, abort)
                return Head(resp.status, without_key(client, resp.headers), reader)
            end
        end
    finally
        unlisten(cancel, listener)
    end
end

# Reads a streamed body chunk by chunk, each read bounded by `timeout` (the timer runs only while a read waits).
mutable struct BodyReader
    io::Any
    chunks::Channel{Any}
    timeout::Float64
    cancel::Any
    abort::Base.Event
    done::Bool
    @atomic generation::Int
end

function BodyReader(body, timeout::Float64, cancel, abort::Base.Event)
    chunks = Channel{Any}(2)
    r = BodyReader(body, chunks, timeout, cancel, abort, false, 0)
    if body isa Vector{UInt8}
        isempty(body) || put!(chunks, body)
        put!(chunks, :eof)
    else
        @async begin
            try
                while !eof(body)
                    chunk = readavailable(body)
                    isempty(chunk) || put!(chunks, chunk)
                end
                put!(chunks, :eof)
            catch e
                isopen(chunks) && try
                    put!(chunks, e)
                catch
                    nothing
                end
            end
        end
    end
    return r
end

Base.show(io::IO, ::BodyReader) = print(io, "BodyReader()")

# Gives up on the body: the transport is told to stop and the body is closed off the caller's task.
function abandon!(r::BodyReader)
    r.done && return nothing
    r.done = true
    notify(r.abort)
    close(r.chunks)
    close_quietly(r.io)
    return nothing
end

# The next chunk, or `nothing` at the end of the body. Throws the SDK's timeout, connection or aborted error.
function next_chunk!(r::BodyReader)
    r.done && return nothing
    if is_cancelled(r.cancel)
        abandon!(r)
        throw(aborted_error())
    end
    gen = (@atomic r.generation += 1)
    chunks = r.chunks
    timer = Timer(r.timeout) do _
        if (@atomic r.generation) == gen && !isready(chunks)
            close(chunks, StopSignal(:timeout))
        end
    end
    listener = listen(() -> close(chunks, StopSignal(:aborted)), r.cancel)
    item = try
        take!(chunks)
    catch e
        e
    finally
        # a timer that fired just now finds another generation and leaves the stream alone
        @atomic r.generation += 1
        close(timer)
        unlisten(r.cancel, listener)
    end
    item isa Vector{UInt8} && return item
    if item === :eof
        r.done = true
        r.io isa IO && close_quietly(r.io)
        return nothing
    end
    abandon!(r)
    item isa StopSignal && throw(item.kind === :timeout ? timeout_error() : aborted_error())
    is_cancelled(r.cancel) && throw(aborted_error())
    item isa TransportError && item.kind === :timeout && throw(timeout_error())
    throw(unreachable_error())
end

function read_rest!(r::BodyReader)
    out = IOBuffer()
    while (chunk = next_chunk!(r)) !== nothing
        write(out, chunk)
    end
    return take!(out)
end

# --- answers and errors ---

const MONTHS = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
const IMF_DATE = r"^(?:Mon|Tue|Wed|Thu|Fri|Sat|Sun), (\d{2}) ([A-Z][a-z]{2}) (\d{4}) (\d{2}):(\d{2}):(\d{2})(?: GMT)?\z"
const RFC850_DATE = Regex(
    "^(?:Monday|Tuesday|Wednesday|Thursday|Friday|Saturday|Sunday), " *
    raw"(\d{2})-([A-Z][a-z]{2})-(\d{2}) (\d{2}):(\d{2}):(\d{2})(?: GMT)?\z",
)
const ASCTIME_DATE = r"^(?:Mon|Tue|Wed|Thu|Fri|Sat|Sun) ([A-Z][a-z]{2}) ( \d|\d{2}) (\d{2}):(\d{2}):(\d{2}) (\d{4})\z"

function http_date(day, month, year, hh, mm, ss)
    m = findfirst(==(month), MONTHS)
    m === nothing && return nothing
    try
        return Dates.DateTime(year, m, day, hh, mm, ss)
    catch
        return nothing
    end
end

"""
    parse_retry_after(value, now::DateTime) -> Union{Nothing,Int}

Whole seconds from a `Retry-After` value: ASCII digits as seconds (a value too large saturates), or an HTTP date as
the seconds from `now` to it, rounded up and at least 0. Anything else gives `nothing`; it never throws.
"""
function parse_retry_after(value, now::Dates.DateTime)
    value === nothing && return nothing
    v = strip(String(value), ' ')
    isempty(v) && return nothing
    if all(c -> '0' <= c <= '9', v)
        n = tryparse(Int, v)
        return n === nothing ? typemax(Int) : n
    end
    at = nothing
    m = match(IMF_DATE, v)
    if m !== nothing
        day, year, hh, mm, ss = parse.(Int, (m[1], m[3], m[4], m[5], m[6]))
        at = http_date(day, m[2], year, hh, mm, ss)
    elseif (m = match(RFC850_DATE, v)) !== nothing
        yy = parse(Int, m[3])
        # a two-digit year more than 50 years ahead is the most recent past year with those digits (RFC 9110)
        year = 100 * div(Dates.year(now), 100) + yy
        year > Dates.year(now) + 50 && (year -= 100)
        day, hh, mm, ss = parse.(Int, (m[1], m[4], m[5], m[6]))
        at = http_date(day, m[2], year, hh, mm, ss)
    elseif (m = match(ASCTIME_DATE, v)) !== nothing
        day, hh, mm, ss, year = parse.(Int, (strip(m[2]), m[3], m[4], m[5], m[6]))
        at = http_date(day, m[1], year, hh, mm, ss)
    end
    at === nothing && return nothing
    ms = Dates.value(at - now)
    return max(0, cld(ms, 1000))
end

# Whether a text holds 12 characters of the key in a row, a shorter key as a whole, or an address (an @, or the %40 a
# URL has for it): a proxy in front of the API can repeat the request, and an error's text ends in logs.
function quotes_request(client::Client, text::AbstractString)
    (occursin('@', text) || occursin("%40", text)) && return true
    key = collect(client.config.api_key)
    run = min(12, length(key))
    return any(i -> occursin(String(key[i:(i + run - 1)]), text), 1:(length(key) - run + 1))
end

# The headers that quote neither the key nor an address: they go into errors.
without_key(client::Client, headers) = filter(h -> !any(t -> quotes_request(client, t), h), headers)

# The error of a non-2xx answer. A message or request id that quotes the key or an address is left out.
function error_from(client::Client, status::Int, headers, body::Vector{UInt8})
    request_id = header_value(headers, "x-request-id")
    retry_after = parse_retry_after(header_value(headers, "retry-after"), client.clock())
    envelope = try
        json_parse(body)
    catch
        nothing
    end
    err = envelope isa Dict ? get(envelope, "error", nothing) : nothing
    if err isa Dict && get(err, "code", nothing) in ERROR_CODES
        code = err["code"]::String
        msg = get(err, "message", nothing)
        message = msg isa String && !quotes_request(client, msg) ? msg : code
        rid = get(err, "request_id", nothing)
        rid isa String && !quotes_request(client, rid) && (request_id = rid)
    else
        code = "unexpected_response"
        message = "Unexpected HTTP $(status) from the API."
    end
    return EmailValidationError(
        kind_for_status(status),
        status,
        code,
        message;
        request_id = request_id,
        retry_after = retry_after,
        headers = Pair{String,String}[lowercase(k) => v for (k, v) in headers],
    )
end

function retry_wait(client::Client, e::EmailValidationError, attempt::Int, p::Prepared)
    # a 409 with Retry-After: the first upload with this key is still being stored
    arriving = p.keyed && e.status == 409 && e.retry_after !== nothing
    # a 429 or 503 of a proxy or gateway does not say whether the API got the request: like no answer
    ours = e.code != "unexpected_response" && startswith(something(e.request_id, ""), "req_")
    busy = e.status in (429, 503) && (ours || resendable(p))
    arriving || busy || return nothing
    (e.code == "key_daily_cap" || attempt >= client.config.max_retries) && return nothing
    wait = e.retry_after === nothing ? backoff(attempt) : Float64(e.retry_after)
    return wait <= client.config.max_retry_wait ? wait : nothing
end

# Exponential backoff with jitter: 0.25–0.5 s, 0.5–1 s, 1–2 s … capped at 4–8 s.
function backoff(attempt::Int)
    base = min(8.0, 0.5 * 2.0^attempt)
    return base / 2 + rand() * base / 2
end

# Waits `seconds` (the client's `sleep` when given); a cancellation stops the wait at once.
function pause(client::Client, seconds::Real, cancel)
    is_cancelled(cancel) && throw(aborted_error())
    if client.sleep !== nothing
        client.sleep(seconds)
    elseif cancel === nothing
        sleep(seconds)
    else
        ch = Channel{Symbol}(Inf)
        timer = Timer(_ -> put!(ch, :timer), seconds)
        id = listen(() -> put!(ch, :cancel), cancel)
        try
            take!(ch)
        finally
            close(timer)
            unlisten(cancel, id)
        end
    end
    is_cancelled(cancel) && throw(aborted_error())
    return nothing
end

no_answer_error(n::NoAnswer) = n.kind === :timeout ? timeout_error() : unreachable_error()

# Sends a JSON call with the retry policy and returns the 2xx `Answer`.
function perform(client::Client, p::Prepared, cancel)
    attempt = 0
    while true
        outcome = run_attempt(client, p, false, cancel)
        if outcome isa NoAnswer
            is_cancelled(cancel) && throw(aborted_error())
            if resendable(p) && attempt < client.config.max_retries
                pause(client, backoff(attempt), cancel)
                attempt += 1
                continue
            end
            throw(no_answer_error(outcome))
        end
        answer = outcome::Answer
        200 <= answer.status <= 299 && return answer
        e = error_from(client, answer.status, answer.headers, answer.body)
        wait = retry_wait(client, e, attempt, p)
        wait === nothing && throw(e)
        pause(client, wait, cancel)
        attempt += 1
    end
end

# Refuses a results answer that is not CSV, unread: a proxy's web page must never be taken for the results file.
function only_csv(head::Head)
    value = something(header_value(head.headers, "content-type"), "")
    type = lowercase(strip(first(split(value, ';'))))
    type == "text/csv" && return nothing
    abandon!(head.reader)
    said = if type in ("text/html", "text/plain", "application/json")
        type
    else # any other header text is a stranger's and is not quoted
        isempty(type) ? "no content type" : "another type"
    end
    throw(
        EmailValidationError(
            :error,
            head.status,
            "unexpected_response",
            "The API answered with something other than CSV (HTTP $(head.status), $(said)).";
            request_id = header_value(head.headers, "x-request-id"),
        ),
    )
end

# Sends a transfer with the retry policy and returns the 2xx `Head` with its body unread. Error answers are read
# whole (each read idle-bounded) to build the error. A create (`keyed`) returns its 2xx `Answer` read whole: a body cut
# part-way is no answer, so it is sent again.
function perform_stream(client::Client, p::Prepared, cancel)
    attempt = 0
    while true
        outcome = run_attempt(client, p, true, cancel)
        if outcome isa Head
            ok = 200 <= outcome.status <= 299
            if ok && !p.keyed
                only_csv(outcome)
                return outcome
            end
            body = try
                read_rest!(outcome.reader)
            catch e
                (e isa EmailValidationError && e.code != "aborted") || rethrow()
                NoAnswer(e.code == "timeout" ? :timeout : :connection)
            end
            if body isa Vector{UInt8}
                ok && return Answer(outcome.status, outcome.headers, body)
                e = error_from(client, outcome.status, outcome.headers, body)
                wait = retry_wait(client, e, attempt, p)
                wait === nothing && throw(e)
                pause(client, wait, cancel)
                attempt += 1
                continue
            end
            outcome = body
        end
        is_cancelled(cancel) && throw(aborted_error())
        if resendable(p) && attempt < client.config.max_retries
            pause(client, backoff(attempt), cancel)
            attempt += 1
            continue
        end
        throw(no_answer_error(outcome::NoAnswer))
    end
end

struct DecodeError <: Exception end

function decode_object(answer::Answer)
    parsed = try
        json_parse(answer.body)
    catch
        nothing
    end
    parsed isa Dict{String,Any} || throw(not_json_error(answer))
    return parsed
end

function not_json_error(answer::Answer)
    return EmailValidationError(
        :error,
        answer.status,
        "unexpected_response",
        MSG_NOT_JSON;
        request_id = header_value(answer.headers, "x-request-id"),
    )
end

function decode_answer(f::Function, answer::Answer)
    obj = decode_object(answer)
    try
        return f(obj)
    catch e
        e isa DecodeError && throw(not_json_error(answer))
        rethrow()
    end
end

request_json(model, client::Client, p::Prepared, cancel) =
    decode_answer(obj -> decode_model(model, obj), perform(client, p, cancel))

# --- operations ---

"""
    validate(client, email; ip_address = nothing, timeout = nothing, fresh = nothing,
             request_timeout = nothing, cancel = nothing) -> ValidationResult

Checks one address. Costs 1 credit unless the result is `unknown` or the answer is local (malformed and sandbox
addresses are free).

- `ip_address`: the address the signup came from (optional).
- `timeout`: seconds the service may spend on the check (5–15, server default 10). This is not the client's
  per-attempt timeout, which should stay a few seconds above it.
- `fresh`: `true` checks the address again even when it was checked in the last 12 months (by default the earlier
  definite result may be returned; `processed_at` is when the answer was produced).
- `request_timeout`: seconds per attempt for this call only (every call takes it).
- `cancel`: a `CancelToken` (every call takes it).

A validation is never retried after a network failure or timeout: it may already have been charged.
"""
function validate(
    client::Client,
    email;
    ip_address = nothing,
    timeout = nothing,
    fresh = nothing,
    request_timeout = nothing,
    cancel::Union{Nothing,CancelToken} = nothing,
)
    email isa AbstractString || throw(ArgumentError("email must be a string"))
    body = Pair{String,Any}["email" => String(email)]
    ip_address === nothing || push!(body, "ip_address" => ip_address)
    timeout === nothing || push!(body, "timeout" => timeout)
    fresh === nothing || push!(body, "fresh" => fresh)
    p = prepare(client, "POST", "/v1/validate"; json = body, request_timeout = request_timeout)
    return request_json(ValidationResult, client, p, cancel)
end

"""
    credits(client; request_timeout = nothing, cancel = nothing) -> Credits

The balance, debt, pending credits and credit lots (soonest-expiring first).
"""
function credits(client::Client; request_timeout = nothing, cancel::Union{Nothing,CancelToken} = nothing)
    p = prepare(client, "GET", "/v1/credits"; request_timeout = request_timeout)
    return request_json(Credits, client, p, cancel)
end

"""
    usage(client; from = nothing, to = nothing, group_by = nothing,
          request_timeout = nothing, cancel = nothing) -> UsageResponse

Credit usage by day (default) or by API key (`group_by = "key"`). `from` and `to` are `"YYYY-MM-DD"` strings (UTC)
or `Dates.Date`s.
"""
function usage(
    client::Client;
    from = nothing,
    to = nothing,
    group_by = nothing,
    request_timeout = nothing,
    cancel::Union{Nothing,CancelToken} = nothing,
)
    query = ["from" => from, "to" => to, "group_by" => group_by]
    p = prepare(client, "GET", "/v1/usage"; query = query, request_timeout = request_timeout)
    return request_json(UsageResponse, client, p, cancel)
end

"""
    status(client; request_timeout = nothing, cancel = nothing) -> ServiceStatus

The service status, overall and per component.
"""
function status(client::Client; request_timeout = nothing, cancel::Union{Nothing,CancelToken} = nothing)
    p = prepare(client, "GET", "/v1/status"; request_timeout = request_timeout)
    return request_json(ServiceStatus, client, p, cancel)
end
