# The transport seam (a request in; a status, headers and a body out) and the built-in transport on libcurl, through
# the Downloads standard library.

"""
    TransportRequest

One HTTP attempt, as the SDK hands it to a transport. Fields:

- `method`, `url`: e.g. `"POST"`, `"https://api.email-validation.org/v1/validate"` (the URL never holds the key or an
  address)
- `headers::Vector{Pair{String,String}}`: lower-case names; they include `authorization`
- `body::Union{Nothing,Vector{UInt8}}`: the body, the same object on every attempt (send it with its
  `Content-Length`, never chunked)
- `timeout::Float64`: seconds; for a JSON call the bound of the whole attempt, for a transfer (`transfer == true`: a
  file upload or a results download) the longest time without a byte sent or received. The SDK enforces both itself
  as well.
- `transfer::Bool`
- `abort::Base.Event`: notified when the SDK gives up on this attempt (a timeout or a cancellation): stop, and close
  the connection
- `progress::Function`: call `progress(bytes)` with the number of body bytes handed to the network so far, as the
  upload moves (optional; it keeps a slow upload's idle timer alive)

Printing a request never shows its headers or body (they hold the key and the checked address).
"""
struct TransportRequest
    method::String
    url::String
    headers::Vector{Pair{String,String}}
    body::Union{Nothing,Vector{UInt8}}
    timeout::Float64
    transfer::Bool
    abort::Base.Event
    progress::Function
end

function Base.show(io::IO, r::TransportRequest)
    bytes = r.body === nothing ? 0 : length(r.body)
    print(io, "TransportRequest(", r.method, " ", r.url, ", headers hidden, body ", bytes, " bytes hidden)")
    return nothing
end

"""
    TransportResponse(status, headers, body)

What a transport returns: the HTTP `status`, the response `headers` (`Vector{Pair{String,String}}`, names in any case)
and the `body`, either the whole body as `Vector{UInt8}` or an `IO` the SDK reads with `eof` and `readavailable`
(and closes). An `IO` lets a large results download stream instead of sitting in memory.
"""
struct TransportResponse
    status::Int
    headers::Vector{Pair{String,String}}
    body::Union{Vector{UInt8},IO}
end

function TransportResponse(status::Integer, headers, body::Union{AbstractVector{UInt8},IO})
    hs = Pair{String,String}[String(k) => String(v) for (k, v) in headers]
    return TransportResponse(Int(status), hs, body isa IO ? body : Vector{UInt8}(body))
end

Base.show(io::IO, r::TransportResponse) = print(io, "TransportResponse(", r.status, ", body hidden)")

"""
    Transport

Supertype of transports. A transport is a `Transport` with a method of `send_request(transport, request)`, or any
function `request -> TransportResponse`. It sends one `TransportRequest` and returns a `TransportResponse`, or throws
`TransportError` when no answer arrived. It must not follow redirects, must not retry by itself, must send every
request that is not a GET on a fresh connection it never reuses, and must close a connection whose answer it did not
read to the end.
"""
abstract type Transport end

"""
    send_request(transport::Transport, request::TransportRequest) -> TransportResponse

Sends one attempt. Add a method for your own `Transport` subtype.
"""
function send_request end

call_transport(t::Transport, req::TransportRequest) = send_request(t, req)
call_transport(f::Function, req::TransportRequest) = f(req)
call_transport(t, ::TransportRequest) = throw(ArgumentError("not a transport: $(typeof(t))"))

header_value(headers, name::AbstractString) = begin
    for (k, v) in headers
        lowercase(k) == name && return String(v)
    end
    nothing
end

# --- the built-in transport ---

const UPLOAD_PIECE = 64 * 1024
const BODY_QUEUE = 8

# An upload body read in 64 KiB pieces (never copied whole), reporting each piece libcurl has taken. It cannot seek, so
# libcurl can never rewind and send a body again.
mutable struct SliceReader <: IO
    data::Vector{UInt8}
    pos::Int
    progress::Function
    state::Any
end

function Base.eof(r::SliceReader)
    done = r.pos > length(r.data)
    r.progress(r.pos - 1)
    return done
end

function Base.readavailable(r::SliceReader)
    r.progress(r.pos - 1)
    stop = min(length(r.data), r.pos + UPLOAD_PIECE - 1)
    piece = r.data[r.pos:stop]
    r.pos = stop + 1
    return piece
end

Base.bytesavailable(r::SliceReader) = length(r.data) - r.pos + 1
Base.isopen(r::SliceReader) = r.pos <= length(r.data) + 1

# Downloads closes the input when a request is interrupted, then wakes its upload loop: clearing the easy handle's
# input ends that loop, so the request returns and nothing it holds (headers, body) stays behind.
function Base.close(r::SliceReader)
    r.pos = length(r.data) + 2
    state = r.state
    if state !== nothing && state.easy !== nothing
        state.easy.input = nothing
    end
    return nothing
end

# The state of one request on the built-in transport.
mutable struct CurlState
    req::TransportRequest
    easy::Any
    head::Union{Nothing,Tuple{Int,Vector{Pair{String,String}}}}
    failure::Union{Nothing,TransportError}
    headready::Base.Event
    chunks::Channel{Vector{UInt8}}
    @atomic aborted::Bool
    multi_lock::ReentrantLock
end

"""
    CurlBody <: IO

The streamed body of an answer on the built-in transport. When the reader falls behind, libcurl is paused, so a
large download never piles up in memory. `close` drops the connection.
"""
mutable struct CurlBody <: IO
    state::CurlState
    pending::Union{Nothing,Vector{UInt8}}
end

"""
    CurlTransport(; grace = 30)

The built-in transport: libcurl through Julia's Downloads standard library, with TLS certificate and host checks on,
redirects never followed, a fresh connection for every request that is not a GET (so libcurl can never resend one by
itself), and streamed answers that pause libcurl while the reader is behind. `grace` is how long, in seconds, idle
connections stay open for the next GET.
"""
mutable struct CurlTransport <: Transport
    downloader::Downloads.Downloader
    lock::ReentrantLock
    states::IdDict{Any,CurlState}
    function CurlTransport(; grace::Real = 30)
        t = new(Downloads.Downloader(; grace = grace), ReentrantLock(), IdDict{Any,CurlState}())
        t.downloader.easy_hook = (easy, info) -> configure_easy!(t, easy, info)
        return t
    end
end

Base.show(io::IO, ::CurlTransport) = print(io, "CurlTransport()")
Base.close(::CurlTransport) = nothing

function configure_easy!(t::CurlTransport, easy, info)
    state = lock(t.lock) do
        get(t.states, info.headers, nothing)
    end
    state === nothing && return nothing
    Curl = Downloads.Curl
    Curl.setopt(easy, Curl.CURLOPT_FOLLOWLOCATION, false)
    Curl.setopt(easy, Curl.CURLOPT_NETRC, Curl.CURL_NETRC_IGNORED)
    Curl.setopt(easy, Curl.CURLOPT_SSL_VERIFYPEER, true)
    Curl.setopt(easy, Curl.CURLOPT_SSL_VERIFYHOST, 2)
    # the SDK bounds every attempt itself; libcurl bounds the connect phase
    Curl.setopt(easy, Curl.CURLOPT_LOW_SPEED_TIME, 0)
    Curl.setopt(easy, Curl.CURLOPT_CONNECTTIMEOUT_MS, max(1, ceil(Int, state.req.timeout * 1000)))
    if state.req.method != "GET"
        # never on a reused connection, and never kept: libcurl resends a request by itself when a reused
        # connection dies, even after the server read it
        Curl.setopt(easy, Curl.CURLOPT_FRESH_CONNECT, true)
        Curl.setopt(easy, Curl.CURLOPT_FORBID_REUSE, true)
    end
    # a key sent to this machine in clear never goes through a proxy from the environment
    if occursin(LOOPBACK, state.req.url)
        Curl.setopt(easy, Curl.CURLOPT_NOPROXY, "*")
    end
    state.easy = easy
    return nothing
end

const LOOPBACK = r"^http://(?:localhost|127\.0\.0\.1|\[::1\])(?:[:/]|\z)"

function parse_head(lines::Vector{String})
    start = findlast(l -> startswith(l, "HTTP/"), lines)
    start === nothing && return nothing
    parts = split(strip(lines[start]))
    length(parts) >= 2 || return nothing
    status = tryparse(Int, parts[2])
    status === nothing && return nothing
    headers = Pair{String,String}[]
    for line in lines[(start + 1):end]
        l = rstrip(line, ['\r', '\n'])
        isempty(l) && break
        i = findfirst(':', l)
        i === nothing && continue
        push!(headers, lowercase(strip(l[1:prevind(l, i)])) => String(strip(l[nextind(l, i):end])))
    end
    return (status, headers)
end

function set_head!(state::CurlState, head)
    state.head === nothing || return nothing
    state.head = head
    notify(state.headready)
    return nothing
end

function pause_easy!(state::CurlState, flag)
    (@atomic state.aborted) && return nothing
    easy = state.easy
    (easy === nothing || !isopen(easy.output)) && return nothing
    lock(state.multi_lock) do
        Downloads.Curl.curl_easy_pause(easy.handle, flag)
    end
    return nothing
end

function Base.write(b::CurlBody, buf::Vector{UInt8})
    state = b.state
    if state.head === nothing && state.easy !== nothing
        set_head!(state, parse_head(copy(state.easy.res_hdrs)))
    end
    isempty(buf) && return 0
    if Base.n_avail(state.chunks) >= BODY_QUEUE
        pause_easy!(state, Downloads.Curl.CURLPAUSE_RECV)
        try
            put!(state.chunks, buf)
        finally
            pause_easy!(state, Downloads.Curl.CURLPAUSE_CONT)
        end
    else
        put!(state.chunks, buf)
    end
    return length(buf)
end

Base.unsafe_write(b::CurlBody, p::Ptr{UInt8}, n::UInt) = write(b, copy(unsafe_wrap(Array, p, Int(n))))

function Base.eof(b::CurlBody)
    b.pending === nothing || return false
    while true
        chunk = try
            take!(b.state.chunks)
        catch e
            e isa InvalidStateException && return true
            rethrow()
        end
        if !isempty(chunk)
            b.pending = chunk
            return false
        end
    end
end

function Base.readavailable(b::CurlBody)
    eof(b) && return UInt8[]
    chunk = b.pending::Vector{UInt8}
    b.pending = nothing
    return chunk
end

Base.isopen(b::CurlBody) = isopen(b.state.chunks)

function Base.close(b::CurlBody)
    state = b.state
    @atomic state.aborted = true
    notify(state.req.abort)
    close(state.chunks)
    return nothing
end

function curl_failure(state::CurlState, result)
    (@atomic state.aborted) && return TransportError(:connection, "the request was abandoned")
    if result isa Downloads.RequestError
        # 28: CURLE_OPERATION_TIMEDOUT (the connect phase)
        return TransportError(result.code == 28 ? :timeout : :connection, "the request failed")
    end
    return TransportError(:connection, "the request failed")
end

function finish!(state::CurlState, result)
    if result isa Downloads.Response
        set_head!(state, (result.status, Pair{String,String}[lowercase(k) => v for (k, v) in result.headers]))
        close(state.chunks)
    else
        failure = curl_failure(state, result)
        if state.head === nothing
            state.failure = failure
            notify(state.headready)
        end
        close(state.chunks, failure)
    end
    return nothing
end

function send_request(t::CurlTransport, req::TransportRequest)
    headers = Pair{String,Union{Nothing,String}}[k => v for (k, v) in req.headers]
    # no "Expect: 100-continue" round trip before a body
    push!(headers, "Expect" => nothing)
    input = nothing
    if req.body !== nothing || req.method != "GET"
        data = req.body === nothing ? UInt8[] : req.body
        push!(headers, "Content-Length" => string(length(data)))
        input = SliceReader(data, 1, req.progress, nothing)
    end
    state = CurlState(
        req,
        nothing,
        nothing,
        nothing,
        Base.Event(),
        Channel{Vector{UInt8}}(BODY_QUEUE),
        false,
        t.downloader.multi.lock,
    )
    body = CurlBody(state, nothing)
    input === nothing || (input.state = state)
    lock(t.lock) do
        t.states[headers] = state
    end
    @async begin
        result = try
            Downloads.request(
                req.url;
                method = req.method,
                headers = headers,
                input = input,
                output = body,
                throw = false,
                downloader = t.downloader,
                interrupt = req.abort,
            )
        catch e
            e
        finally
            lock(t.lock) do
                delete!(t.states, headers)
            end
        end
        finish!(state, result)
    end
    wait(state.headready)
    head = state.head
    if head === nothing
        failure = state.failure
        throw(failure === nothing ? TransportError(:connection, "no answer") : failure)
    end
    return TransportResponse(head[1], head[2], body)
end
