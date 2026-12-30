# Cancellation: Julia has no standard cancellation token, so the SDK brings a small one.

"""
    CancelToken()

Cancels SDK calls from another task. Pass it as `cancel = token` to any call; `cancel!(token)` stops every call that
uses it at once (during a request or a retry or poll wait) with an `EmailValidationError` of kind `:connection` and
code `aborted`. Nothing is sent after a cancellation and nothing is retried. A token stays cancelled.

```julia
token = CancelToken()
task = @async validate(client, "accepted@sandbox.email-validation.org"; cancel = token)
cancel!(token)
```
"""
mutable struct CancelToken
    @atomic cancelled::Bool
    lock::ReentrantLock
    listeners::Dict{Int,Function}
    next::Int
    CancelToken() = new(false, ReentrantLock(), Dict{Int,Function}(), 0)
end

Base.show(io::IO, t::CancelToken) = print(io, "CancelToken(", is_cancelled(t) ? "cancelled" : "active", ")")

"""
    cancel!(token::CancelToken)

Cancels every call that uses `token` (and every later one). Safe to call more than once and from any task.
"""
function cancel!(token::CancelToken)
    callbacks = lock(token.lock) do
        @atomic token.cancelled = true
        cbs = collect(values(token.listeners))
        empty!(token.listeners)
        cbs
    end
    foreach(cb -> cb(), callbacks)
    return nothing
end

"""
    is_cancelled(token::CancelToken) -> Bool

Whether `cancel!` was called on `token`.
"""
is_cancelled(token::CancelToken) = @atomic token.cancelled
is_cancelled(::Nothing) = false

# Calls `f` once when the token is cancelled (at once if it already is); returns an id for `unlisten`.
function listen(f::Function, token::CancelToken)
    id = lock(token.lock) do
        is_cancelled(token) && return 0
        token.next += 1
        token.listeners[token.next] = f
        token.next
    end
    id == 0 && f()
    return id
end
listen(::Function, ::Nothing) = 0

function unlisten(token::CancelToken, id::Int)
    id == 0 && return nothing
    lock(token.lock) do
        delete!(token.listeners, id)
    end
    return nothing
end
unlisten(::Nothing, ::Int) = nothing
