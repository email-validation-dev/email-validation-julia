# Changelog

All notable changes to the Julia SDK (`EmailValidationSDK`). The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the SDK uses [Semantic Versioning](https://semver.org/):
a new vocabulary value, option or operation is a minor release; a removed or renamed public symbol is a major one.

## [1.0.3] - 2026-12-31

### Security

- Security fixes. Please update to 1.0.3.

## [1.0.2] - 2026-12-30

### Changed

- The README's first bulk example waits for the job, saves the results and stops with an error when the job did not
  complete. Only the version number changes in the code.

## [1.0.1] - 2026-12-30

### Fixed

- On Windows, `using EmailValidationSDK` stopped with an error (`Cmode_t` not defined in `Base`), so the SDK did not
  load there. Nothing changes on macOS and Linux. The tests run on macOS and Linux, not on Windows.

## [1.0.0]

The first version.

### Added

- `bulk_create` sends an `Idempotency-Key`, the same on every attempt of one call, so a list sent again after a lost
  answer makes one job and is charged once. It is retried after a network failure or a timeout, and after a `409` with
  `Retry-After` (the first upload is still being stored). `idempotency_key` sets your own key, for a program that may
  run twice.
- `Client` with `validate`, `credits`, `usage` and `status`, the `EmailValidationError` family with its `kind`, and
  the sandbox helper.
- Bulk jobs: `bulk_create` from a list or a file, `bulk_get`, `bulk_start`, `bulk_cancel`, `bulk_wait`,
  `bulk_results` (whole or streamed in chunks) and `bulk_download`, which resumes its partial file beside the path.
- `verify_webhook` and `sign_webhook` (the Standard Webhooks scheme).
- The statuses, reasons, actions, providers, job statuses, error codes and base URLs as constants.
- `CancelToken` and `cancel!` to stop a call from another task.
- The built-in `CurlTransport` on Julia's Downloads library, which never follows redirects, and the seam for your
  own transport.
