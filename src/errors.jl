# One error family for every failed call: `EmailValidationError`, with a `kind` to branch on.

"""
The kinds of `EmailValidationError`, each with the HTTP answers or failures it stands for:

- `:error`: a 2xx answer that is not JSON (`unexpected_response`), and a partial download that does not match the
  result file
- `:invalid_request`: 400, 411, 413, any other 4xx without its own kind, a malformed bulk job id (status 0), a range
  download answered without 206
- `:authentication` (401), `:insufficient_credits` (402, nothing charged), `:permission_denied` (403),
  `:not_found` (404), `:conflict` (409), `:rate_limit` (429), `:service_unavailable` (503)
- `:server`: 500, any other status of 500 or more, and any other status that is not 2xx (e.g. a 3xx redirect)
- `:connection`: no HTTP answer: the network failed (`connection_error`), the attempt timed out (`timeout`), the
  call was cancelled (`aborted`), or `bulk_wait` reached its deadline (`timeout`)
"""
const ERROR_KINDS = [
    :error,
    :invalid_request,
    :authentication,
    :insufficient_credits,
    :permission_denied,
    :not_found,
    :conflict,
    :rate_limit,
    :service_unavailable,
    :server,
    :connection,
]

"""
    EmailValidationError <: Exception

Every failure of an SDK call. Branch on `kind` (see `ERROR_KINDS`) or on `code`, never on `message` (it is for people
and may change).

Fields:
- `kind::Symbol`: `:rate_limit`, `:connection`, … (`ERROR_KINDS`)
- `status::Int`: the HTTP status, or `0` when no answer arrived (or the SDK refused the call before sending it)
- `code::String`: an API error code (`ERROR_CODES`) or a client code (`CLIENT_ERROR_CODES`)
- `message::String`: the API's message, or the SDK's
- `request_id::Union{Nothing,String}`: the request id, to quote to support
- `retry_after::Union{Nothing,Int}`: whole seconds from the `Retry-After` header, if any

Its printed form shows kind, status, code and request id, never the API key, a request body or a checked address.
"""
struct EmailValidationError <: Exception
    kind::Symbol
    status::Int
    code::String
    message::String
    request_id::Union{Nothing,String}
    retry_after::Union{Nothing,Int}
    headers::Vector{Pair{String,String}}
end

function EmailValidationError(
    kind::Symbol,
    status::Integer,
    code::AbstractString,
    message::AbstractString;
    request_id = nothing,
    retry_after = nothing,
    headers = Pair{String,String}[],
)
    kind in ERROR_KINDS || throw(ArgumentError("unknown error kind: $(repr(kind))"))
    return EmailValidationError(kind, Int(status), String(code), String(message), request_id, retry_after, headers)
end

function Base.showerror(io::IO, e::EmailValidationError)
    print(io, "EmailValidationError(", e.kind, ", status ", e.status, ", ", e.code)
    e.request_id === nothing || print(io, ", request ", e.request_id)
    print(io, "): ", e.message)
    return nothing
end

Base.show(io::IO, e::EmailValidationError) = showerror(io, e)

"""
    WebhookVerificationError <: Exception

A webhook delivery that failed `verify_webhook`; `message` says why (missing headers, a timestamp outside the
tolerance, no matching signature, …). Answer such a request with 400 and do not process it.
"""
struct WebhookVerificationError <: Exception
    message::String
end

Base.showerror(io::IO, e::WebhookVerificationError) = print(io, "WebhookVerificationError: ", e.message)

"""
    TransportError(kind, message)

What a transport throws when no HTTP answer arrived: `kind` is `:timeout` (the attempt took too long) or
`:connection` (the connection failed). The SDK turns it into an `EmailValidationError` of kind `:connection`.
"""
struct TransportError <: Exception
    kind::Symbol
    message::String
    function TransportError(kind::Symbol, message::AbstractString)
        kind in (:timeout, :connection) || throw(ArgumentError("TransportError kind must be :timeout or :connection"))
        return new(kind, String(message))
    end
end

Base.showerror(io::IO, e::TransportError) = print(io, "TransportError(", e.kind, "): ", e.message)

const KIND_BY_STATUS = Dict(
    401 => :authentication,
    402 => :insufficient_credits,
    403 => :permission_denied,
    404 => :not_found,
    409 => :conflict,
    429 => :rate_limit,
    503 => :service_unavailable,
)

function kind_for_status(status::Integer)
    k = get(KIND_BY_STATUS, Int(status), nothing)
    k === nothing || return k
    400 <= status <= 499 && return :invalid_request
    return :server
end

const MSG_NOT_JSON = "The API answered with something other than JSON."
const MSG_UNREACHABLE = "The API could not be reached."
const MSG_TIMEOUT = "The request timed out."
const MSG_ABORTED = "The request was aborted."
const MSG_BAD_JOB_ID = "Not a bulk job id (expected job_ followed by 22 letters and digits)."
const MSG_NOT_RANGEABLE = string(
    "This download cannot be fetched in parts: use filter \"all\" (or valid, invalid or unknown alone with ",
    "escape_formulas = false) and columns \"original\" with a range.",
)
const MSG_PART_MISMATCH = "The partial download does not match the result file."

timeout_error() = EmailValidationError(:connection, 0, "timeout", MSG_TIMEOUT)
aborted_error() = EmailValidationError(:connection, 0, "aborted", MSG_ABORTED)
unreachable_error() = EmailValidationError(:connection, 0, "connection_error", MSG_UNREACHABLE)
