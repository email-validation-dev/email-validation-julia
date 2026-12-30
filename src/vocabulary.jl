# The API's closed lists. Values that arrive in answers are kept as plain strings, so a value added to the API later
# (a new reason, provider or job status) never breaks decoding: compare with these constants.

"""The SDK's version, sent in the `User-Agent` header."""
const SDK_VERSION = "1.0.1"

"""The API's base URL (data validated and stored in the United States)."""
const DEFAULT_BASE_URL = "https://api.email-validation.org"

"""The same API with EU data residency: addresses are validated and stored in the EU."""
const EU_BASE_URL = "https://api-eu.email-validation.org"

"""Free test addresses: `<reason>@sandbox.email-validation.org` answers that reason and costs nothing."""
const SANDBOX_DOMAIN = "sandbox.email-validation.org"

"""How far (in seconds) a webhook's timestamp may be from now before `verify_webhook` refuses it: 300."""
const DEFAULT_WEBHOOK_TOLERANCE = 300

"""The five result statuses."""
const STATUSES = ["valid", "invalid", "catch_all", "unknown", "disposable"]

"""The reasons of each status, in the order of `STATUSES`."""
const REASONS_BY_STATUS = [
    "valid" => [
        "accepted",
        "alias",
        "normalized",
        "low_engagement",
        "high_engagement",
        "trusted_catch_all",
        "ai_agent",
        "role_account",
        "abuse_linked",
        "suppressed",
        "trap_pattern",
        "spamtrap",
        "complainer",
    ],
    "invalid" => [
        "no_mailbox",
        "no_inbound_mail",
        "invalid_syntax",
        "likely_typo",
        "no_dns",
        "mailbox_full",
        "unroutable",
        "unspecified",
    ],
    "catch_all" => ["catch_all", "role_catch_all", "forwarding_domain"],
    "unknown" => [
        "server_unavailable",
        "temporary_error",
        "greylisted",
        "anti_spam_block",
        "timeout",
        "internal_error",
    ],
    "disposable" => ["disposable"],
]

"""Every reason, in the API's order (the `unknown` reasons last)."""
const REASONS = [
    reduce(vcat, [r for (s, r) in REASONS_BY_STATUS if s != "unknown"])
    reduce(vcat, [r for (s, r) in REASONS_BY_STATUS if s == "unknown"])
]

"""The four actions: what to do with an address."""
const ACTIONS = ["send", "send_with_caution", "remove", "retry_later"]

const REASON_ACTIONS = Dict(
    "low_engagement" => "send_with_caution",
    "ai_agent" => "send_with_caution",
    "role_account" => "send_with_caution",
    "abuse_linked" => "remove",
    "suppressed" => "remove",
    "trap_pattern" => "remove",
    "spamtrap" => "remove",
    "complainer" => "remove",
)

function reason_action(status::String, reason::String)
    status == "valid" && return get(REASON_ACTIONS, reason, "send")
    status == "invalid" && return "remove"
    status == "catch_all" && return "send_with_caution"
    status == "disposable" && return "remove"
    return "retry_later"
end

"""
The status and the fixed action of every reason: `REASON_INFO["no_mailbox"] == (status = "invalid", action =
"remove")`.
"""
const REASON_INFO = Dict(
    reason => (status = status, action = reason_action(status, reason)) for
    (status, reasons) in REASONS_BY_STATUS for reason in reasons
)

"""The mailbox providers `smtp_provider` names (`other` for the rest)."""
const SMTP_PROVIDERS = [
    "google",
    "microsoft",
    "yahoo",
    "apple",
    "zoho",
    "proton",
    "fastmail",
    "gmx",
    "yandex",
    "mailru",
    "amazon",
    "mimecast",
    "proofpoint",
    "barracuda",
    "other",
]

"""The states of a bulk job."""
const BULK_JOB_STATUSES = [
    "analyzing",
    "ready",
    "queued",
    "running",
    "cancelling",
    "finalizing",
    "completed",
    "failed",
    "cancelled",
    "expired",
]

"""The states a bulk job never leaves."""
const TERMINAL_BULK_JOB_STATUSES = ["completed", "failed", "cancelled", "expired"]

"""Why a job `failed`, or why it waits in `ready` (its start was refused), with that job status."""
const BULK_JOB_ERROR_CODES = [
    "invalid_csv" => "failed",
    "too_many_rows" => "failed",
    "empty_file" => "failed",
    "email_column_not_found" => "failed",
    "upload_missing" => "failed",
    "pipeline_mismatch" => "failed",
    "missing_results" => "failed",
    "internal_error" => "failed",
    "insufficient_credits" => "ready",
    "upstream_capacity" => "ready",
    "account_suspended" => "ready",
    "billing_hold" => "ready",
    "invalid_key" => "ready",
    "forbidden_scope" => "ready",
    "key_daily_cap" => "ready",
    "upload_expired" => "ready",
]

"""The API's error codes, in its order."""
const ERROR_CODES = [
    "invalid_request",
    "unauthorized",
    "insufficient_credits",
    "forbidden",
    "forbidden_origin",
    "not_found",
    "conflict",
    "length_required",
    "payload_too_large",
    "rate_limited",
    "abuse_throttled",
    "key_daily_cap",
    "internal_error",
    "service_unavailable",
    "upstream_capacity",
]

"""The codes of failures that happen on the client side (no API answer, or not a JSON one)."""
const CLIENT_ERROR_CODES = ["connection_error", "timeout", "unexpected_response", "aborted"]

"""The webhook event types."""
const WEBHOOK_EVENTS = ["bulk.completed", "bulk.failed", "credits.low", "credits.expiring", "webhook.test"]

"""What `bulk_results` and `bulk_download` take as `filter`: `"all"` or a status (or a vector of statuses)."""
const BULK_RESULTS_FILTERS = ["all"; STATUSES]

"""
    is_status(value) -> Bool

True when `value` is one of the five result statuses.
"""
is_status(value) = value isa AbstractString && value in STATUSES

"""
    is_reason(value) -> Bool

True when `value` is a reason this SDK version knows.
"""
is_reason(value) = value isa AbstractString && value in REASONS

"""
    sandbox_address(reason) -> String

`<reason>@sandbox.email-validation.org`: a free test address that answers `reason`. Throws `ArgumentError` for an
unknown reason.
"""
function sandbox_address(reason)
    is_reason(reason) || throw(ArgumentError("unknown reason: $(repr(string(reason)))"))
    return string(reason, "@", SANDBOX_DOMAIN)
end
