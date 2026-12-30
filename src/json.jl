# A small strict JSON reader and writer (RFC 8259), so the SDK needs nothing beyond Julia's standard library.
#
# Reading: objects become `Dict{String,Any}`, arrays `Vector{Any}`, strings `String`, integers `Int64` (a larger
# integer becomes `Float64`), other numbers `Float64`, `true`/`false` `Bool` and `null` `nothing`. Anything that is not
# exactly one JSON value (trailing bytes, a lone surrogate, a control character in a string, a leading zero) raises
# `JSONError`, whose message never quotes the input.
#
# Writing: `Dict`s, vectors of pairs (written in their order), vectors, strings, integers, floats, `Bool` and
# `nothing`, compact (no spaces), UTF-8.

"""
    JSONError

Raised by the internal JSON reader for input that is not one valid JSON value. Its message names the position only,
never the input (it can hold a checked address or result rows).
"""
struct JSONError <: Exception
    message::String
end

Base.showerror(io::IO, e::JSONError) = print(io, "JSONError: ", e.message)

mutable struct JSONReader
    data::Vector{UInt8}
    pos::Int
end

json_fail(r::JSONReader, what::AbstractString) = throw(JSONError(string(what, " at byte ", r.pos)))

function json_parse(data::AbstractVector{UInt8})
    r = JSONReader(data isa Vector{UInt8} ? data : Vector{UInt8}(data), 1)
    # a UTF-8 byte order mark is not JSON text (RFC 8259 §8.1)
    json_skip_space!(r)
    value = json_value!(r, 0)
    json_skip_space!(r)
    r.pos <= length(r.data) && json_fail(r, "trailing data")
    return value
end

json_parse(text::AbstractString) = json_parse(codeunits(String(text)))

function json_skip_space!(r::JSONReader)
    data = r.data
    while r.pos <= length(data)
        b = data[r.pos]
        (b == 0x20 || b == 0x09 || b == 0x0a || b == 0x0d) || break
        r.pos += 1
    end
    return nothing
end

const JSON_MAX_DEPTH = 512

function json_value!(r::JSONReader, depth::Int)
    depth > JSON_MAX_DEPTH && json_fail(r, "nesting too deep")
    r.pos > length(r.data) && json_fail(r, "unexpected end")
    b = r.data[r.pos]
    if b == UInt8('{')
        return json_object!(r, depth)
    elseif b == UInt8('[')
        return json_array!(r, depth)
    elseif b == UInt8('"')
        return json_string!(r)
    elseif b == UInt8('t')
        json_literal!(r, "true")
        return true
    elseif b == UInt8('f')
        json_literal!(r, "false")
        return false
    elseif b == UInt8('n')
        json_literal!(r, "null")
        return nothing
    elseif b == UInt8('-') || UInt8('0') <= b <= UInt8('9')
        return json_number!(r)
    end
    return json_fail(r, "unexpected character")
end

function json_literal!(r::JSONReader, word::String)
    n = ncodeunits(word)
    if r.pos + n - 1 > length(r.data) || view(r.data, r.pos:(r.pos + n - 1)) != codeunits(word)
        json_fail(r, "invalid literal")
    end
    r.pos += n
    return nothing
end

function json_object!(r::JSONReader, depth::Int)
    r.pos += 1
    out = Dict{String,Any}()
    json_skip_space!(r)
    if r.pos <= length(r.data) && r.data[r.pos] == UInt8('}')
        r.pos += 1
        return out
    end
    while true
        json_skip_space!(r)
        (r.pos <= length(r.data) && r.data[r.pos] == UInt8('"')) || json_fail(r, "expected a key")
        key = json_string!(r)
        json_skip_space!(r)
        (r.pos <= length(r.data) && r.data[r.pos] == UInt8(':')) || json_fail(r, "expected ':'")
        r.pos += 1
        json_skip_space!(r)
        out[key] = json_value!(r, depth + 1)
        json_skip_space!(r)
        r.pos > length(r.data) && json_fail(r, "unexpected end")
        b = r.data[r.pos]
        r.pos += 1
        b == UInt8('}') && return out
        b == UInt8(',') || json_fail(r, "expected ',' or '}'")
    end
end

function json_array!(r::JSONReader, depth::Int)
    r.pos += 1
    out = Any[]
    json_skip_space!(r)
    if r.pos <= length(r.data) && r.data[r.pos] == UInt8(']')
        r.pos += 1
        return out
    end
    while true
        json_skip_space!(r)
        push!(out, json_value!(r, depth + 1))
        json_skip_space!(r)
        r.pos > length(r.data) && json_fail(r, "unexpected end")
        b = r.data[r.pos]
        r.pos += 1
        b == UInt8(']') && return out
        b == UInt8(',') || json_fail(r, "expected ',' or ']'")
    end
end

function json_hex4!(r::JSONReader)
    r.pos + 3 > length(r.data) && json_fail(r, "short \\u escape")
    v = UInt32(0)
    for i in 0:3
        b = r.data[r.pos + i]
        d = if UInt8('0') <= b <= UInt8('9')
            b - UInt8('0')
        elseif UInt8('a') <= b <= UInt8('f')
            b - UInt8('a') + 0x0a
        elseif UInt8('A') <= b <= UInt8('F')
            b - UInt8('A') + 0x0a
        else
            json_fail(r, "invalid \\u escape")
        end
        v = (v << 4) | UInt32(d)
    end
    r.pos += 4
    return v
end

function json_string!(r::JSONReader)
    data = r.data
    r.pos += 1
    out = IOBuffer()
    while true
        r.pos > length(data) && json_fail(r, "unterminated string")
        b = data[r.pos]
        if b == UInt8('"')
            r.pos += 1
            break
        elseif b == UInt8('\\')
            r.pos += 1
            r.pos > length(data) && json_fail(r, "unterminated string")
            e = data[r.pos]
            r.pos += 1
            if e == UInt8('"') || e == UInt8('\\') || e == UInt8('/')
                write(out, e)
            elseif e == UInt8('b')
                write(out, 0x08)
            elseif e == UInt8('f')
                write(out, 0x0c)
            elseif e == UInt8('n')
                write(out, 0x0a)
            elseif e == UInt8('r')
                write(out, 0x0d)
            elseif e == UInt8('t')
                write(out, 0x09)
            elseif e == UInt8('u')
                cp = json_hex4!(r)
                if 0xd800 <= cp <= 0xdbff
                    # a high surrogate must be followed by an escaped low surrogate
                    if r.pos + 1 <= length(data) && data[r.pos] == UInt8('\\') && data[r.pos + 1] == UInt8('u')
                        r.pos += 2
                        lo = json_hex4!(r)
                        0xdc00 <= lo <= 0xdfff || json_fail(r, "invalid surrogate pair")
                        cp = 0x10000 + ((cp - 0xd800) << 10) + (lo - 0xdc00)
                    else
                        json_fail(r, "lone surrogate")
                    end
                elseif 0xdc00 <= cp <= 0xdfff
                    json_fail(r, "lone surrogate")
                end
                print(out, Char(cp))
            else
                json_fail(r, "invalid escape")
            end
        elseif b < 0x20
            json_fail(r, "control character in a string")
        else
            # copy one whole UTF-8 sequence, checking it
            n = b < 0x80 ? 1 : b < 0xc2 ? 0 : b < 0xe0 ? 2 : b < 0xf0 ? 3 : b < 0xf5 ? 4 : 0
            n == 0 && json_fail(r, "invalid UTF-8")
            r.pos + n - 1 > length(data) && json_fail(r, "invalid UTF-8")
            for i in 1:(n - 1)
                (data[r.pos + i] & 0xc0) == 0x80 || json_fail(r, "invalid UTF-8")
            end
            s = String(data[r.pos:(r.pos + n - 1)])
            isvalid(s) || json_fail(r, "invalid UTF-8")
            write(out, s)
            r.pos += n
        end
    end
    return String(take!(out))
end

function json_number!(r::JSONReader)
    data = r.data
    start = r.pos
    isdigit(b) = UInt8('0') <= b <= UInt8('9')
    r.pos <= length(data) && data[r.pos] == UInt8('-') && (r.pos += 1)
    (r.pos <= length(data) && isdigit(data[r.pos])) || json_fail(r, "invalid number")
    if data[r.pos] == UInt8('0')
        r.pos += 1
        r.pos <= length(data) && isdigit(data[r.pos]) && json_fail(r, "leading zero")
    else
        while r.pos <= length(data) && isdigit(data[r.pos])
            r.pos += 1
        end
    end
    integral = true
    if r.pos <= length(data) && data[r.pos] == UInt8('.')
        integral = false
        r.pos += 1
        (r.pos <= length(data) && isdigit(data[r.pos])) || json_fail(r, "invalid number")
        while r.pos <= length(data) && isdigit(data[r.pos])
            r.pos += 1
        end
    end
    if r.pos <= length(data) && (data[r.pos] == UInt8('e') || data[r.pos] == UInt8('E'))
        integral = false
        r.pos += 1
        r.pos <= length(data) && (data[r.pos] == UInt8('+') || data[r.pos] == UInt8('-')) && (r.pos += 1)
        (r.pos <= length(data) && isdigit(data[r.pos])) || json_fail(r, "invalid number")
        while r.pos <= length(data) && isdigit(data[r.pos])
            r.pos += 1
        end
    end
    text = String(data[start:(r.pos - 1)])
    if integral
        v = tryparse(Int64, text)
        v !== nothing && return v
    end
    return parse(Float64, text)
end

# --- writer ---

json_string(value) = (io = IOBuffer(); json_write(io, value); String(take!(io)))

json_write(io::IO, ::Nothing) = (print(io, "null"); nothing)
json_write(io::IO, v::Bool) = (print(io, v ? "true" : "false"); nothing)
json_write(io::IO, v::Integer) = (print(io, v); nothing)

function json_write(io::IO, v::AbstractFloat)
    isfinite(v) || throw(ArgumentError("JSON has no NaN or infinity"))
    if isinteger(v) && abs(v) < 1.0e15
        print(io, Int64(v))
    else
        print(io, repr(Float64(v)))
    end
    return nothing
end

function json_write(io::IO, s::AbstractString)
    write(io, '"')
    for c in String(s)
        if c == '"'
            write(io, "\\\"")
        elseif c == '\\'
            write(io, "\\\\")
        elseif c == '\n'
            write(io, "\\n")
        elseif c == '\r'
            write(io, "\\r")
        elseif c == '\t'
            write(io, "\\t")
        elseif c < ' ' || c == '\u7f' || c == ' ' || c == ' '
            write(io, "\\u", string(UInt32(c); base = 16, pad = 4))
        elseif isvalid(c)
            write(io, c)
        else
            throw(ArgumentError("a string to send is not valid UTF-8"))
        end
    end
    write(io, '"')
    return nothing
end

json_write(io::IO, s::Symbol) = json_write(io, String(s))

function json_write(io::IO, d::AbstractDict)
    write(io, '{')
    first = true
    for (k, v) in d
        first || write(io, ',')
        first = false
        json_write(io, string(k))
        write(io, ':')
        json_write(io, v)
    end
    write(io, '}')
    return nothing
end

function json_write(io::IO, pairs::AbstractVector{<:Pair})
    write(io, '{')
    first = true
    for (k, v) in pairs
        first || write(io, ',')
        first = false
        json_write(io, string(k))
        write(io, ':')
        json_write(io, v)
    end
    write(io, '}')
    return nothing
end

function json_write(io::IO, v::Union{AbstractVector,Tuple})
    write(io, '[')
    first = true
    for x in v
        first || write(io, ',')
        first = false
        json_write(io, x)
    end
    write(io, ']')
    return nothing
end

json_write(::IO, v) = throw(ArgumentError("cannot send a value of type $(typeof(v)) as JSON"))
