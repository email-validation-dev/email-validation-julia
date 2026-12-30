# Response models. Fields carry the API's names, in the API's order. Values from the API's closed lists (`status`,
# `reason`, `action`, `smtp_provider`, a job's `status` and `error_code`) are plain strings, so a value added to the API
# later is kept as it came. `to_dict` and `to_json` give back the API's JSON (with `nothing` as `null`).

"""Supertype of the response models; `to_dict(model)` and `to_json(model)` re-encode one."""
abstract type Model end

"""
    ValidationResult

The result of `validate`: `email`, `status` (one of `STATUSES`), `reason`, `action`, `account`, `domain`,
`did_you_mean`, `free_email`, `role_account`, `disposable`, `catch_all_domain`, `mx_found`, `mx_record`,
`smtp_provider`, `domain_age_days`, `processed_at` (when this result was produced: a reused result can come from a
check up to 12 months old), `credits_used` (0 or 1) and `request_id`. Fields the API may send as `null` are
`nothing` then.
"""
struct ValidationResult <: Model
    email::String
    status::String
    reason::String
    action::String
    account::Union{Nothing,String}
    domain::Union{Nothing,String}
    did_you_mean::Union{Nothing,String}
    free_email::Union{Nothing,Bool}
    role_account::Union{Nothing,Bool}
    disposable::Union{Nothing,Bool}
    catch_all_domain::Union{Nothing,Bool}
    mx_found::Union{Nothing,Bool}
    mx_record::Union{Nothing,String}
    smtp_provider::Union{Nothing,String}
    domain_age_days::Union{Nothing,Int64}
    processed_at::String
    credits_used::Int64
    request_id::String
end

"""
    CreditLot

`remaining` credits of one purchase and when they expire (`expires_at`).
"""
struct CreditLot <: Model
    remaining::Int64
    expires_at::String
end

"""
    Credits

`balance`, `debt` and `pending` credits, and `lots` (a vector of `CreditLot`, soonest-expiring first).
"""
struct Credits <: Model
    balance::Int64
    debt::Int64
    pending::Int64
    lots::Vector{CreditLot}
end

"""
    StatusCounts

Counts by result status: `valid`, `invalid`, `catch_all`, `unknown`, `disposable`, and `extra` (a status this SDK
version does not know yet, with its count).
"""
struct StatusCounts <: Model
    valid::Int64
    invalid::Int64
    catch_all::Int64
    unknown::Int64
    disposable::Int64
    extra::Dict{String,Int64}
end

"""
    UsageTotals

`credits_used` and `by_status` (`StatusCounts`) over the whole period.
"""
struct UsageTotals <: Model
    credits_used::Int64
    by_status::StatusCounts
end

"""
    UsageDay

One day of usage: `date` (`"YYYY-MM-DD"`), `credits_used`, `by_status` (`StatusCounts`, approximate).
"""
struct UsageDay <: Model
    date::String
    credits_used::Int64
    by_status::StatusCounts
end

"""
    UsageByKey

One API key's usage: `key_id`, `name` (`nothing` for a deleted key), `last4`, `credits_used`.
"""
struct UsageByKey <: Model
    key_id::String
    name::Union{Nothing,String}
    last4::Union{Nothing,String}
    credits_used::Int64
end

"""
    UsageResponse

The result of `usage`: `from`, `to`, `group_by` (`"day"` or `"key"`), `totals` (`UsageTotals`) and `items`: a vector
of `UsageDay` when `group_by == "day"`, of `UsageByKey` when `"key"`.
"""
struct UsageResponse <: Model
    from::String
    to::String
    group_by::String
    totals::UsageTotals
    items::Vector{Any}
end

"""
    BulkJob

A bulk job: `id`, `status` (one of `BULK_JOB_STATUSES`), `filename`, `total_rows`, `unique_emails`, `duplicates`,
`syntax_invalid`, `local_answered` (these five are `nothing` while `analyzing`), `processed`, `credits_reserved`,
`credits_charged`, `counts` (a `Dict` of the statuses seen so far to their counts), `error_code` (why a job failed or
waits in `ready`), `webhook_endpoint_id`, `created_at`, `started_at`, `finished_at` and `expires_at`.
"""
struct BulkJob <: Model
    id::String
    status::String
    filename::Union{Nothing,String}
    total_rows::Union{Nothing,Int64}
    unique_emails::Union{Nothing,Int64}
    duplicates::Union{Nothing,Int64}
    syntax_invalid::Union{Nothing,Int64}
    local_answered::Union{Nothing,Int64}
    processed::Int64
    credits_reserved::Int64
    credits_charged::Int64
    counts::Dict{String,Int64}
    error_code::Union{Nothing,String}
    webhook_endpoint_id::Union{Nothing,String}
    created_at::String
    started_at::Union{Nothing,String}
    finished_at::Union{Nothing,String}
    expires_at::String
end

"""
    is_terminal(job::BulkJob) -> Bool

Whether the job is `completed`, `failed`, `cancelled` or `expired` (it never changes again).
"""
is_terminal(job::BulkJob) = job.status in TERMINAL_BULK_JOB_STATUSES

"""
    ServiceComponents

The state (`"operational"`, `"degraded"` or `"outage"`) of `website`, `api`, `bulk`, `sign_in`, `payments` and
`support`.
"""
struct ServiceComponents <: Model
    website::String
    api::String
    bulk::String
    sign_in::String
    payments::String
    support::String
end

"""
    ServiceStatus

The result of `status`: the overall `status`, `components` (`ServiceComponents`) and `updated_at`.
"""
struct ServiceStatus <: Model
    status::String
    components::ServiceComponents
    updated_at::String
end

"""
    WebhookEvent

A verified webhook delivery: `type` (one of `WEBHOOK_EVENTS`, or a newer one), `timestamp`, `data` (the event's
fields, a `Dict`) and `raw` (the whole JSON object). `type` and `timestamp` are `nothing` when the body lacks them.
"""
struct WebhookEvent <: Model
    type::Union{Nothing,String}
    timestamp::Union{Nothing,String}
    data::Any
    raw::Dict{String,Any}
end

# --- decoding ---

function field(d::Dict{String,Any}, k::String)
    haskey(d, k) || throw(DecodeError())
    return d[k]
end

req_string(d, k) = (v = field(d, k); v isa String ? v : throw(DecodeError()))
opt_string(d, k) = (v = field(d, k); v === nothing || v isa String ? v : throw(DecodeError()))
req_int(d, k) = (v = field(d, k); v isa Int64 ? v : throw(DecodeError()))
opt_int(d, k) = (v = field(d, k); v === nothing || v isa Int64 ? v : throw(DecodeError()))
opt_bool(d, k) = (v = field(d, k); v === nothing || v isa Bool ? v : throw(DecodeError()))
req_object(d, k) = (v = field(d, k); v isa Dict{String,Any} ? v : throw(DecodeError()))
req_array(d, k) = (v = field(d, k); v isa Vector{Any} ? v : throw(DecodeError()))

function int_map(v)
    v isa Dict{String,Any} || throw(DecodeError())
    out = Dict{String,Int64}()
    for (k, n) in v
        n isa Int64 || throw(DecodeError())
        out[k] = n
    end
    return out
end

decode_model(::Type{ValidationResult}, d::Dict{String,Any}) = ValidationResult(
    req_string(d, "email"),
    req_string(d, "status"),
    req_string(d, "reason"),
    req_string(d, "action"),
    opt_string(d, "account"),
    opt_string(d, "domain"),
    opt_string(d, "did_you_mean"),
    opt_bool(d, "free_email"),
    opt_bool(d, "role_account"),
    opt_bool(d, "disposable"),
    opt_bool(d, "catch_all_domain"),
    opt_bool(d, "mx_found"),
    opt_string(d, "mx_record"),
    opt_string(d, "smtp_provider"),
    opt_int(d, "domain_age_days"),
    req_string(d, "processed_at"),
    req_int(d, "credits_used"),
    req_string(d, "request_id"),
)

decode_model(::Type{CreditLot}, d::Dict{String,Any}) = CreditLot(req_int(d, "remaining"), req_string(d, "expires_at"))

function decode_model(::Type{Credits}, d::Dict{String,Any})
    lots = [decode_model(CreditLot, x isa Dict{String,Any} ? x : throw(DecodeError())) for x in req_array(d, "lots")]
    return Credits(req_int(d, "balance"), req_int(d, "debt"), req_int(d, "pending"), lots)
end

function decode_model(::Type{StatusCounts}, d::Dict{String,Any})
    counts = int_map(d)
    known = Dict(s => get(counts, s, 0) for s in STATUSES)
    extra = Dict{String,Int64}(k => v for (k, v) in counts if !(k in STATUSES))
    for s in STATUSES
        haskey(counts, s) || throw(DecodeError())
    end
    return StatusCounts(
        known["valid"],
        known["invalid"],
        known["catch_all"],
        known["unknown"],
        known["disposable"],
        extra,
    )
end

decode_model(::Type{UsageTotals}, d::Dict{String,Any}) =
    UsageTotals(req_int(d, "credits_used"), decode_model(StatusCounts, req_object(d, "by_status")))

decode_model(::Type{UsageDay}, d::Dict{String,Any}) = UsageDay(
    req_string(d, "date"),
    req_int(d, "credits_used"),
    decode_model(StatusCounts, req_object(d, "by_status")),
)

decode_model(::Type{UsageByKey}, d::Dict{String,Any}) = UsageByKey(
    req_string(d, "key_id"),
    opt_string(d, "name"),
    opt_string(d, "last4"),
    req_int(d, "credits_used"),
)

function decode_model(::Type{UsageResponse}, d::Dict{String,Any})
    group_by = req_string(d, "group_by")
    item_type = group_by == "day" ? UsageDay : group_by == "key" ? UsageByKey : nothing
    items = Any[]
    for x in req_array(d, "items")
        x isa Dict{String,Any} || throw(DecodeError())
        # a grouping this SDK version does not know keeps its items as they came
        push!(items, item_type === nothing ? x : decode_model(item_type, x))
    end
    return UsageResponse(
        req_string(d, "from"),
        req_string(d, "to"),
        group_by,
        decode_model(UsageTotals, req_object(d, "totals")),
        items,
    )
end

decode_model(::Type{BulkJob}, d::Dict{String,Any}) = BulkJob(
    req_string(d, "id"),
    req_string(d, "status"),
    opt_string(d, "filename"),
    opt_int(d, "total_rows"),
    opt_int(d, "unique_emails"),
    opt_int(d, "duplicates"),
    opt_int(d, "syntax_invalid"),
    opt_int(d, "local_answered"),
    req_int(d, "processed"),
    req_int(d, "credits_reserved"),
    req_int(d, "credits_charged"),
    int_map(field(d, "counts")),
    opt_string(d, "error_code"),
    opt_string(d, "webhook_endpoint_id"),
    req_string(d, "created_at"),
    opt_string(d, "started_at"),
    opt_string(d, "finished_at"),
    req_string(d, "expires_at"),
)

decode_model(::Type{ServiceComponents}, d::Dict{String,Any}) = ServiceComponents(
    req_string(d, "website"),
    req_string(d, "api"),
    req_string(d, "bulk"),
    req_string(d, "sign_in"),
    req_string(d, "payments"),
    req_string(d, "support"),
)

decode_model(::Type{ServiceStatus}, d::Dict{String,Any}) = ServiceStatus(
    req_string(d, "status"),
    decode_model(ServiceComponents, req_object(d, "components")),
    req_string(d, "updated_at"),
)

function decode_model(::Type{WebhookEvent}, d::Dict{String,Any})
    t = get(d, "type", nothing)
    ts = get(d, "timestamp", nothing)
    return WebhookEvent(t isa String ? t : nothing, ts isa String ? ts : nothing, get(d, "data", nothing), d)
end

"""
    from_dict(T, dict) -> T

Decodes one model (`ValidationResult`, `BulkJob`, …) from the API's JSON object, parsed into a `Dict{String,Any}`.
Throws `ArgumentError` when a field is missing or has the wrong type.
"""
function from_dict(::Type{T}, d::AbstractDict) where {T<:Model}
    dict = Dict{String,Any}(String(k) => v for (k, v) in d)
    try
        return decode_model(T, dict)
    catch e
        e isa DecodeError && throw(ArgumentError("not a $(T) object"))
        rethrow()
    end
end

# --- encoding ---

"""
    to_dict(model) -> Vector{Pair{String,Any}}

The API's JSON object of a model as ordered pairs (the API's field names and order; `nothing` for `null`).
"""
function to_dict(m::Model)
    out = Pair{String,Any}[]
    for name in fieldnames(typeof(m))
        push!(out, String(name) => encode_value(getfield(m, name)))
    end
    return out
end

function to_dict(c::StatusCounts)
    out = Pair{String,Any}[s => getfield(c, Symbol(s)) for s in STATUSES]
    for k in sort!(collect(keys(c.extra)))
        push!(out, k => c.extra[k])
    end
    return out
end

to_dict(e::WebhookEvent) = Pair{String,Any}[k => v for (k, v) in e.raw]

encode_value(m::Model) = to_dict(m)
encode_value(v::AbstractVector) = Any[encode_value(x) for x in v]
encode_value(d::AbstractDict) = Pair{String,Any}[String(k) => encode_value(d[k]) for k in sort!(collect(keys(d)))]
encode_value(v) = v

"""
    to_json(model) -> String

The API's JSON of a model (compact, the API's field names and order).
"""
to_json(m::Model) = json_string(to_dict(m))

function Base.show(io::IO, m::Model)
    print(io, nameof(typeof(m)), "(")
    first = true
    for name in fieldnames(typeof(m))
        name === :raw && continue
        first || print(io, ", ")
        first = false
        print(io, name, "=")
        show(io, getfield(m, name))
    end
    print(io, ")")
    return nothing
end
