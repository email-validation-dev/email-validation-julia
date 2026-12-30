"""
    EmailValidationSDK

The official Julia client of the email-validation.org API: validate addresses, read credits, usage and the service
status, run bulk jobs and verify webhooks. Standard library only.

```julia
using EmailValidationSDK
client = Client(ENV["EV_API_KEY"])
result = validate(client, "accepted@sandbox.email-validation.org")
result.status  # "valid"
```
"""
module EmailValidationSDK

using Base64: base64decode, base64encode
using Dates
using Downloads
using SHA: hmac_sha256

export Client, Config, CancelToken, cancel!, is_cancelled
export validate, credits, usage, status
export bulk_create, bulk_get, bulk_start, bulk_cancel, bulk_results, bulk_download, bulk_wait, FilePath
export verify_webhook, sign_webhook
export EmailValidationError, WebhookVerificationError, TransportError, ERROR_KINDS
export Transport, TransportRequest, TransportResponse, CurlTransport, send_request
export Model, ValidationResult, Credits, CreditLot, UsageResponse, UsageTotals, UsageDay, UsageByKey, StatusCounts
export BulkJob, ServiceStatus, ServiceComponents, WebhookEvent, is_terminal, to_dict, to_json, from_dict
export SDK_VERSION, DEFAULT_BASE_URL, EU_BASE_URL, SANDBOX_DOMAIN, DEFAULT_WEBHOOK_TOLERANCE
export STATUSES, REASONS, REASONS_BY_STATUS, REASON_INFO, ACTIONS, SMTP_PROVIDERS, BULK_JOB_STATUSES
export TERMINAL_BULK_JOB_STATUSES, BULK_JOB_ERROR_CODES, ERROR_CODES, CLIENT_ERROR_CODES, WEBHOOK_EVENTS
export BULK_RESULTS_FILTERS, is_status, is_reason, sandbox_address

include("vocabulary.jl")
include("json.jl")
include("errors.jl")
include("cancel.jl")
include("transport.jl")
include("client.jl")
include("models.jl")
include("bulk.jl")
include("webhooks.jl")

end
