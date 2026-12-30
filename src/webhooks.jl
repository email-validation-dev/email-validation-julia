# Webhook verification (the Standard Webhooks scheme: HMAC-SHA256 over "<id>.<timestamp>.<body>").

const WH_MISSING_HEADERS = "Missing webhook headers."
const WH_INVALID_TIMESTAMP = "Invalid webhook timestamp."
const WH_OUT_OF_TOLERANCE = "Webhook timestamp is outside the allowed tolerance."
const WH_MISSING_SECRET = "Missing webhook secret."
const WH_INVALID_SECRET = "The webhook secret is not valid (expected whsec_ followed by base64)."
const WH_NO_MATCH = "No webhook signature matched."
const WH_INVALID_BODY = "The webhook body is not JSON."
const BASE64_STRICT = r"^(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?\z"

# Strict standard base64 (RFC 4648 §4): only the alphabet, padding required, no whitespace. `nothing` otherwise.
function strict_base64(s::AbstractString)
    (isvalid(s) && occursin(BASE64_STRICT, s)) || return nothing
    return try
        base64decode(s)
    catch
        nothing
    end
end

# Equal bytes, compared in constant time (for equal lengths).
function constant_time_equal(a::AbstractVector{UInt8}, b::AbstractVector{UInt8})
    length(a) == length(b) || return false
    acc = 0x00
    @inbounds for i in eachindex(a, b)
        acc |= a[i] ⊻ b[i]
    end
    return acc == 0x00
end

header_text(v::AbstractString) = String(v)
function header_text(v)
    (v isa AbstractVector || v isa Tuple) && all(x -> x isa AbstractString, v) && return join(String.(v), " ")
    return nothing
end

# The values of every header named `name` (any case), joined with one space; `nothing` if a value has a wrong type.
function webhook_header(headers, name::String)
    found = String[]
    pairs = headers isa AbstractDict ? collect(headers) : headers
    for entry in pairs
        (entry isa Pair || (entry isa Tuple && length(entry) == 2)) || return nothing
        k, v = entry
        k isa Union{AbstractString,Symbol} || return nothing
        lowercase(String(k)) == name || continue
        text = header_text(v)
        text === nothing && return nothing
        push!(found, text)
    end
    return join(found, " ")
end

payload_bytes(p::AbstractString) = Vector{UInt8}(String(p))
payload_bytes(p::AbstractVector{UInt8}) = Vector{UInt8}(p)
payload_bytes(_) = throw(ArgumentError("payload must be the raw body as bytes or a string"))

unix_seconds(now::Real) = Float64(now)
unix_seconds(now::Dates.DateTime) = Dates.datetime2unix(now)

"""
    verify_webhook(payload, headers, secret; tolerance = DEFAULT_WEBHOOK_TOLERANCE, now = time()) -> WebhookEvent

Checks a webhook delivery and returns its event, or throws `WebhookVerificationError`.

- `payload`: the raw request body, as bytes or a string (exactly as received: never parse and re-encode it first).
- `headers`: the request headers: a `Dict` of name to a string or a vector of strings, or any collection of
  `name => value` pairs (repeated names allowed). Names match in any case; several values of one name are joined.
- `secret`: the endpoint's signing secret (`whsec_…`).
- `tolerance`: the most seconds the `webhook-timestamp` may be from `now` (default 300).
- `now`: the current time, as Unix seconds or a UTC `DateTime` (for tests).

Deliveries are retried with the same `webhook-id`: deduplicate on it, and answer 2xx quickly. `webhook.test` events
come from "Send test" in the dashboard.
"""
function verify_webhook(
    payload,
    headers,
    secret;
    tolerance = DEFAULT_WEBHOOK_TOLERANCE,
    now = time(),
)
    body = payload_bytes(payload)
    id = webhook_header(headers, "webhook-id")
    ts = webhook_header(headers, "webhook-timestamp")
    sig = webhook_header(headers, "webhook-signature")
    (id === nothing || ts === nothing || sig === nothing || isempty(id) || isempty(ts) || isempty(sig)) &&
        throw(WebhookVerificationError(WH_MISSING_HEADERS))
    occursin(r"^[0-9]{1,12}\z", ts) || throw(WebhookVerificationError(WH_INVALID_TIMESTAMP))
    tol = tolerance === nothing ? Float64(DEFAULT_WEBHOOK_TOLERANCE) : seconds_of(tolerance)
    abs(unix_seconds(now) - parse(Int, ts)) <= tol || throw(WebhookVerificationError(WH_OUT_OF_TOLERANCE))
    key = webhook_key(secret)
    expected = hmac_sha256(key, vcat(Vector{UInt8}(string(id, ".", ts, ".")), body))
    for entry in split(sig, ' '; keepempty = false)
        e = endswith(entry, ",") ? chop(entry) : entry
        i = findfirst(',', e)
        i === nothing && continue
        e[1:prevind(e, i)] == "v1" || continue
        signature = SubString(e, nextind(e, i))
        ncodeunits(signature) == 44 || continue # a signature is 32 bytes: a longer one is wrong, whatever it holds
        given = strict_base64(signature)
        given === nothing && continue
        if constant_time_equal(given, expected)
            parsed = try
                json_parse(body)
            catch
                nothing
            end
            parsed isa Dict{String,Any} || throw(WebhookVerificationError(WH_INVALID_BODY))
            return decode_model(WebhookEvent, parsed)
        end
    end
    throw(WebhookVerificationError(WH_NO_MATCH))
end

function webhook_key(secret)
    (secret === nothing || (secret isa AbstractString && isempty(secret))) &&
        throw(WebhookVerificationError(WH_MISSING_SECRET))
    secret isa AbstractString || throw(WebhookVerificationError(WH_INVALID_SECRET))
    s = String(secret)
    startswith(s, "whsec_") && (s = s[7:end])
    key = strict_base64(s)
    (key === nothing || isempty(key)) && throw(WebhookVerificationError(WH_INVALID_SECRET))
    return key
end

"""
    sign_webhook(msg_id, timestamp, payload, secret) -> String

The `webhook-signature` value (`"v1,<base64>"`) for a delivery: for testing your endpoint locally. `timestamp` is
Unix seconds.
"""
function sign_webhook(msg_id::AbstractString, timestamp::Integer, payload, secret)
    key = webhook_key(secret)
    mac = hmac_sha256(key, vcat(Vector{UInt8}(string(msg_id, ".", timestamp, ".")), payload_bytes(payload)))
    return "v1," * base64encode(mac)
end
