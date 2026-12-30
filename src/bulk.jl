# Bulk jobs: upload a list, start, wait, and download the results. Needs a key with the `bulk` scope.

const JOB_ID = r"^job_[0-9A-Za-z]{22}\z"
const CONTENT_RANGE = r"^bytes ([0-9]+)-([0-9]+)/([0-9]+)\z"

"""
    FilePath(path)

Marks `path` as a file to upload with `bulk_create(client; file = FilePath("list.csv"))`. A plain string passed as
`file` is the file's content, never a path.
"""
struct FilePath
    path::String
    FilePath(path::AbstractString) = new(String(path))
end

function job_path(job_id, suffix::String = "")
    (job_id isa AbstractString && occursin(JOB_ID, job_id)) ||
        throw(EmailValidationError(:invalid_request, 0, "invalid_request", MSG_BAD_JOB_ID))
    return string("/v1/bulk/", job_id, suffix)
end

# "all", one status, or a non-empty vector of statuses (no "all" in it), checked before any request.
function results_filter(value)
    value === nothing && return nothing
    if value isa AbstractVector
        isempty(value) && throw(ArgumentError("filter must not be an empty vector (leave it out, or use \"all\")"))
        parts = String[]
        for v in value
            v isa AbstractString || throw(ArgumentError("filter values must be strings"))
            push!(parts, String(v))
        end
        "all" in parts && throw(ArgumentError("filter \"all\" cannot be combined with statuses"))
        for part in parts
            part in STATUSES || throw(ArgumentError("unknown filter: $(repr(part)) (use \"all\" or a status)"))
        end
        return join(parts, ",")
    end
    value isa AbstractString || throw(ArgumentError("filter must be \"all\", a status or a vector of statuses"))
    String(value) in BULK_RESULTS_FILTERS ||
        throw(ArgumentError("unknown filter: $(repr(value)) (use \"all\" or a status)"))
    return String(value)
end

function upload_bytes(file)
    file isa Vector{UInt8} && return file
    file isa AbstractVector{UInt8} && return Vector{UInt8}(file)
    file isa AbstractString && return Vector{UInt8}(String(file))
    file isa FilePath && return read(file.path)
    file isa IO && return read(file)
    throw(ArgumentError("file must be bytes, a string (the content), an IO or a FilePath"))
end

# The caller's Idempotency-Key, checked, or a new random one for this call.
function list_key(given)
    given === nothing && return bytes2hex(Libc.getrandom!(Vector{UInt8}(undef, 16)))
    (given isa AbstractString && occursin(r"^[!-~]{1,255}\z", given)) ||
        throw(ArgumentError("idempotency_key must be 1 to 255 visible ASCII characters without spaces"))
    return String(given)
end

"""
    bulk_create(client; emails = nothing, file = nothing, content_type = "text/csv", column = nothing,
                has_header = nothing, start = nothing, webhook_endpoint_id = nothing, idempotency_key = nothing,
                request_timeout = nothing, cancel = nothing) -> BulkJob

Creates a job (HTTP 202). Pass exactly one of:
- `emails`: a vector of addresses, sent as JSON (up to 100,000 addresses / 4 MB);
- `file`: the CSV or plain-text file as bytes (`Vector{UInt8}`, sent as is), a string (its content, sent as UTF-8),
  an `IO` (read whole once, so a retry can send it again) or a `FilePath` (up to 100 MB), with `content_type`
  `"text/csv"` (default) or `"text/plain"`.

Options: `column` (1–512 or a header name), `has_header`, `start` (server default true; with `false` the job waits in
`"ready"` until `bulk_start`), `webhook_endpoint_id`. A file upload is a transfer: the timeout is an idle timeout, so
a slow but progressing upload is never cut.

`idempotency_key` (1 to 255 visible ASCII characters, no personal data) is your own key for this list, the same each
time you send the same list, such as the SHA-256 of the file: within 24 hours the API answers with the first job and
charges nothing again. Without it each call sends a new random key, which protects only that call's own retries.

An upload that still ends without an answer (a timeout, a network failure, a cancellation) may have created the job,
and with `start` true it runs and is charged. Create it again with the same key of your own; without one, look first
under Bulk lists in the dashboard (`/app/bulk/`), where an API job is an "Untitled list" with its upload time.
"""
function bulk_create(
    client::Client;
    emails = nothing,
    file = nothing,
    content_type = "text/csv",
    column = nothing,
    has_header = nothing,
    start = nothing,
    webhook_endpoint_id = nothing,
    idempotency_key = nothing,
    request_timeout = nothing,
    cancel::Union{Nothing,CancelToken} = nothing,
)
    (emails === nothing) == (file === nothing) && throw(ArgumentError("pass exactly one of emails or file"))
    content_type in ("text/csv", "text/plain") ||
        throw(ArgumentError("content_type must be \"text/csv\" or \"text/plain\""))
    query = [
        "column" => column,
        "has_header" => has_header,
        "start" => start,
        "webhook_endpoint_id" => webhook_endpoint_id,
    ]
    key = list_key(idempotency_key)
    if emails !== nothing
        emails isa AbstractString && throw(ArgumentError("emails must be a vector of addresses, not a string"))
        (emails isa AbstractVector && all(e -> e isa AbstractString, emails)) ||
            throw(ArgumentError("emails must be a vector of address strings"))
        body = Pair{String,Any}["emails" => String[String(e) for e in emails]]
        p = prepare(
            client,
            "POST",
            "/v1/bulk";
            query = query,
            json = body,
            request_timeout = request_timeout,
            idempotency_key = key,
        )
        return request_json(BulkJob, client, p, cancel)
    end
    p = prepare(
        client,
        "POST",
        "/v1/bulk";
        query = query,
        body = upload_bytes(file),
        content_type = String(content_type),
        transfer = true,
        request_timeout = request_timeout,
        idempotency_key = key,
    )
    return decode_answer(obj -> decode_model(BulkJob, obj), perform_stream(client, p, cancel))
end

"""
    bulk_get(client, job_id; request_timeout = nothing, cancel = nothing) -> BulkJob

The job's current state.
"""
function bulk_get(client::Client, job_id; request_timeout = nothing, cancel::Union{Nothing,CancelToken} = nothing)
    p = prepare(client, "GET", job_path(job_id); request_timeout = request_timeout)
    return request_json(BulkJob, client, p, cancel)
end

"""
    bulk_start(client, job_id; request_timeout = nothing, cancel = nothing) -> BulkJob

Starts a job waiting in `"ready"`; its credits are held now.
"""
function bulk_start(client::Client, job_id; request_timeout = nothing, cancel::Union{Nothing,CancelToken} = nothing)
    p = prepare(client, "POST", job_path(job_id, "/start"); request_timeout = request_timeout)
    return request_json(BulkJob, client, p, cancel)
end

"""
    bulk_cancel(client, job_id; request_timeout = nothing, cancel = nothing) -> BulkJob

Cancels a job; unused credits are returned.
"""
function bulk_cancel(client::Client, job_id; request_timeout = nothing, cancel::Union{Nothing,CancelToken} = nothing)
    p = prepare(client, "DELETE", job_path(job_id); request_timeout = request_timeout)
    return request_json(BulkJob, client, p, cancel)
end

function results_request(client::Client, job_id, filter, columns, escape_formulas, range, request_timeout)
    path = job_path(job_id, "/results")
    query = ["filter" => results_filter(filter), "columns" => columns, "escape_formulas" => escape_formulas]
    extra = range === nothing ? Pair{String,String}[] : ["range" => String(range)]
    return prepare(
        client,
        "GET",
        path;
        query = query,
        accept = "text/csv",
        extra = extra,
        transfer = true,
        request_timeout = request_timeout,
    )
end

function refuse_whole_file(head::Head)
    abandon!(head.reader)
    throw(
        EmailValidationError(
            :invalid_request,
            head.status,
            "invalid_request",
            MSG_NOT_RANGEABLE;
            request_id = header_value(head.headers, "x-request-id"),
        ),
    )
end

"""
    bulk_results(client, job_id; filter = nothing, columns = nothing, escape_formulas = nothing, range = nothing,
                 request_timeout = nothing, cancel = nothing) -> String
    bulk_results(f, client, job_id; ...) -> nothing

Downloads the result CSV (UTF-8, returned unchanged, never parsed).

- `filter`: `"all"`, one status, or a vector of statuses.
- `columns`: `"original"` (default) or `"email_only"`.
- `escape_formulas`: server default true.
- `range`: e.g. `"bytes=0-1048575"`, one part of the file. Only `filter = "all"` (or `valid`, `invalid` or
  `unknown` alone with `escape_formulas = false`) and `columns = "original"` can be served in parts; any other shape
  raises an `:invalid_request` error (status = the answer's) instead of returning the whole file, and that body is
  dropped unread.

With a function `f` (a `do` block) the body is streamed: `f` is called with each chunk (`Vector{UInt8}`) as it
arrives, so a large file never sits in memory (`bulk_download` writes it to a file):

```julia
open("results.csv", "w") do io
    bulk_results(client, job_id) do chunk
        write(io, chunk)
    end
end
```

A download is a transfer: each read may wait up to the timeout (never while `f` runs). It is retried after a
network failure only before the answer arrived.
"""
function bulk_results(
    client::Client,
    job_id;
    filter = nothing,
    columns = nothing,
    escape_formulas = nothing,
    range = nothing,
    request_timeout = nothing,
    cancel::Union{Nothing,CancelToken} = nothing,
)
    out = IOBuffer()
    bulk_results(
        chunk -> write(out, chunk),
        client,
        job_id;
        filter = filter,
        columns = columns,
        escape_formulas = escape_formulas,
        range = range,
        request_timeout = request_timeout,
        cancel = cancel,
    )
    return String(take!(out))
end

function bulk_results(
    f::Function,
    client::Client,
    job_id;
    filter = nothing,
    columns = nothing,
    escape_formulas = nothing,
    range = nothing,
    request_timeout = nothing,
    cancel::Union{Nothing,CancelToken} = nothing,
)
    p = results_request(client, job_id, filter, columns, escape_formulas, range, request_timeout)
    head = perform_stream(client, p, cancel)
    range !== nothing && head.status != 206 && refuse_whole_file(head)
    try
        while (chunk = next_chunk!(head.reader)) !== nothing
            f(chunk)
        end
    finally
        abandon!(head.reader)
    end
    return nothing
end

function shape_key(filter, columns, escape_formulas)
    f = filter === nothing ? "all" : filter isa AbstractVector ? join(String.(filter), "+") : String(filter)
    c = columns === nothing || columns == "original" ? "original" : "email_only"
    return string(f, "-", c, "-", escape_formulas === false ? "raw" : "escaped")
end

# Of the single statuses the API serves only these in parts: catch_all and disposable share one stored file, so either
# alone is answered with the whole file, built on the fly.
const RANGED_STATUSES = ("valid", "invalid", "unknown")

function resumable(filter, columns, escape_formulas)
    (columns === nothing || columns == "original") || return false
    parts = filter === nothing ? String[] : filter isa AbstractVector ? String.(filter) : [String(filter)]
    (isempty(parts) || parts == ["all"]) && return true
    return length(parts) == 1 && parts[1] in RANGED_STATUSES && escape_formulas === false
end

# The destination: `path`, or the file a symbolic link there resolves to. A link that does not resolve, or a
# destination that is not a regular file, is an error before any request.
function destination(path::String)
    dest = islink(path) ? realpath(path) : path
    ispath(dest) || return dest
    isfile(dest) || throw(Base.IOError("not a regular file: $(dest)", Base.UV_EINVAL))
    return dest
end

function discard(file::String)
    try
        rm(file; force = true)
    catch
        nothing
    end
    return nothing
end

# ---- the partial file: never opened through a link, continued only when it is this user's own ----
#
# The partial file is checked with `lstat` before any request: a symbolic link, directory, FIFO or anything else but a
# regular file at its name is refused, and nothing it points to is read or written. Only a partial file this user owns
# with one name (one hard link) is continued; any other regular file there is replaced. Every open carries
# `O_NOFOLLOW`; a new partial file is created by this call alone (`O_CREAT | O_EXCL`, mode `0600`), one left by an older
# version is set to `0600` through its open descriptor when continued, and after the writes and before the move the
# file is checked to be the same one (device and inode, one name). On Windows there is no owner check and no permission
# change (the files get default permissions).

part_flag(name::Symbol) = isdefined(Base.Filesystem, name) ? getfield(Base.Filesystem, name) : 0
const O_NOFOLLOW = part_flag(:JL_O_NOFOLLOW)
const O_NONBLOCK = part_flag(:JL_O_NONBLOCK)
const O_CLOEXEC = part_flag(:JL_O_CLOEXEC)

const MSG_PART_NOT_FILE = "the download's partial file is not a regular file (remove it)"
const MSG_PART_REPLACED = "the download's partial file was replaced during the download"

# Another user id for the owner check (tests only; `nothing`: this process's effective user id).
const PART_USER = Ref{Union{Nothing,UInt64}}(nothing)

part_user() = something(PART_USER[], UInt64(ccall(:geteuid, Cuint, ())))

# A partial file that may be continued: a regular file with one name, of this user (no owner check on Windows).
part_continuable(st::Base.Filesystem.StatStruct) =
    isfile(st) && st.nlink == 1 && (Sys.iswindows() || UInt64(st.uid) == part_user())

struct PartId
    device::UInt64
    inode::UInt64
end

part_id(st::Base.Filesystem.StatStruct) = PartId(UInt64(st.device), UInt64(st.inode))

# The same file as `id`, with one name.
same_part(st::Base.Filesystem.StatStruct, id::PartId) =
    isfile(st) && UInt64(st.device) == id.device && UInt64(st.inode) == id.inode && st.nlink == 1

part_error(msg, part) = Base.IOError("$(msg): $(part)", Base.UV_EINVAL)

# The partial file's own lstat before any request (`nothing` when there is none); anything but a regular file at its
# name is refused.
function find_part(part::String)
    st = lstat(part)
    ispath(st) || return nothing
    isfile(st) || throw(part_error(MSG_PART_NOT_FILE, part))
    return st
end

# Sets the permission bits through the open file (never by name); not on Windows. `@static`, because the types of a
# `ccall` are looked up when the package loads, and Windows has no `Base.Cmode_t`.
@static if Sys.iswindows()
    restrict!(::Base.Filesystem.File, ::Integer) = nothing
else
    function restrict!(file::Base.Filesystem.File, mode::Integer)
        ccall(:fchmod, Cint, (RawFD, Base.Cmode_t), fd(file), mode) == 0 ||
            throw(Base.IOError("fchmod", -Libc.errno()))
        return nothing
    end
end

# Runs `check` on the file just opened, closing it when the check throws.
function checked_open(check, part::String, flags::Integer, mode::Integer = 0)
    file = Base.Filesystem.open(part, flags, mode)
    try
        check(file)
    catch
        close(file)
        rethrow()
    end
    return file
end

# The checked partial file, opened to append: never through a link (`O_NOFOLLOW`; `O_NONBLOCK` so a FIFO put there
# cannot block the open), and only the very file checked before the request, still of the size checked.
function open_append(part::String, id::PartId, size::Int)
    flags = Base.Filesystem.JL_O_WRONLY | Base.Filesystem.JL_O_APPEND | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
    return checked_open(part, flags) do file
        st = stat(file)
        same_part(st, id) && st.size == size || throw(part_error(MSG_PART_REPLACED, part))
        restrict!(file, 0o600) # a partial file left by an older version: readable by its owner only from now on
    end
end

# A new partial file of this call's own, readable by its owner only: whatever sits at its name is removed first (a link
# itself, never what it points to), and the exclusive create fails rather than open a name that came back.
function open_create(part::String)
    rm(part; force = true)
    fs = Base.Filesystem
    flags = fs.JL_O_WRONLY | fs.JL_O_CREAT | fs.JL_O_EXCL | O_NOFOLLOW | O_CLOEXEC
    id = Ref{PartId}()
    file = checked_open(part, flags, 0o600) do file
        id[] = part_id(stat(file))
    end
    return file, id[]
end

# The partial file is still the file this call wrote or checked (never a link): its lstat, else an error.
function checked_part(part::String, id::PartId)
    st = lstat(part)
    same_part(st, id) || throw(part_error(MSG_PART_REPLACED, part))
    return st
end

# Moves the complete partial file onto `dest`. It is opened without following a link and checked to be the file this
# call wrote or checked; it gets the permission bits of a regular file at `dest`, else `0600` (owner, group and
# extended attributes are not copied); and it is checked again just before the move.
function move_part(part::String, id::PartId, dest::String)
    st = stat(dest)
    mode = isfile(st) ? filemode(st) & 0o7777 : 0o600
    flags = Base.Filesystem.JL_O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
    file = checked_open(part, flags) do file
        same_part(stat(file), id) || throw(part_error(MSG_PART_REPLACED, part))
        restrict!(file, mode)
    end
    close(file)
    checked_part(part, id)
    Base.Filesystem.rename(part, dest)
    return nothing
end

"""
    bulk_download(client, job_id, path; resume = true, filter = nothing, columns = nothing,
                  escape_formulas = nothing, request_timeout = nothing, cancel = nothing) -> Int

Streams the result CSV into the file at `path` and returns its length in bytes; the body never sits in memory.

The download goes into the job's own partial file beside `path`, `<path>.<job_id>.<shape>.part` (shape:
`<filter>-<columns>-<escaping>`, e.g. `results.csv.job_….all-original-escaped.part`), which is moved onto `path` once
complete. A file already at `path` is never read, appended to or returned: it is replaced only then, and left as it
was if the call fails, so the same path can be reused across jobs. Run one download per destination at a time.

With `resume = true` (default) the job's own partial file is continued (`Range: bytes=<size>-`), never the file at
`path`, and only for a shape the API serves in parts (`filter` `"all"`, or `valid`, `invalid` or `unknown` alone with
`escape_formulas = false`, and `columns` `"original"`); any other shape always downloads from byte 0. A failure
(network, timeout, a write error, a cancellation) keeps the bytes received in the partial file, so the next call
resumes; the partial file of a shape that cannot resume is deleted instead. `resume = false` starts the partial file
over. A 206 answer that does not continue the partial file raises an `:error` (code `unexpected_response`): call
again with `resume = false`. A second call after success downloads the whole file again. Leftover `*.part` files
beside the destination (another job or filter) hold result rows and can be deleted.

A symbolic link at `path` is followed (its target is replaced) and the file keeps its permission bits. A link that
does not resolve, or a directory or other non-file at `path`, raises an `IOError` before any request.

The partial file is never opened through a link: a symbolic link, directory or other non-file at its name raises an
`IOError` before any request (and is left there), and nothing it points to is read or written. Only your own partial
file with one name (no other hard link) is continued; any other is replaced, never appended to. A new partial file is
created by the call alone and readable only by its owner (`0600`), and so is a new file at `path`; one left by an
older version is set to `0600` when continued. A partial file replaced during the call raises an `IOError`. On
Windows there is no owner check and the files get default permissions.
"""
function bulk_download(
    client::Client,
    job_id,
    path::AbstractString;
    resume::Bool = true,
    filter = nothing,
    columns = nothing,
    escape_formulas = nothing,
    request_timeout = nothing,
    cancel::Union{Nothing,CancelToken} = nothing,
)
    job_path(job_id)
    results_filter(filter)
    dest = destination(String(path))
    part = string(dest, ".", job_id, ".", shape_key(filter, columns, escape_formulas), ".part")
    can_resume = resumable(filter, columns, escape_formulas)
    found = find_part(part) # before any request: a link or other non-file there is refused (and left there)
    continued = nothing
    if found !== nothing && resume && can_resume && found.size > 0 && part_continuable(found)
        continued = part_id(found)
    end
    size = continued === nothing ? 0 : Int(found.size)
    complete = false
    try
        id, n =
            fetch_part(client, job_id, part, continued, size, filter, columns, escape_formulas, request_timeout, cancel)
        # on failure the complete partial file stays (resumable shapes): the next call moves it after one request
        move_part(part, id, dest)
        complete = true
        return n
    finally
        complete || can_resume || discard(part)
    end
end

function part_mismatch(status::Int, headers)
    return EmailValidationError(
        :error,
        status,
        "unexpected_response",
        MSG_PART_MISMATCH;
        request_id = header_value(headers, "x-request-id"),
    )
end

# Fetches the job's file into its partial file: appended to the checked partial file `continued` of `size` bytes, or
# written into a new one. Returns the partial file's id and length.
function fetch_part(client, job_id, part, continued, size, filter, columns, escape_formulas, request_timeout, cancel)
    range = size > 0 ? "bytes=$(size)-" : nothing
    p = results_request(client, job_id, filter, columns, escape_formulas, range, request_timeout)
    head = try
        perform_stream(client, p, cancel)
    catch e
        if e isa EmailValidationError && size > 0 && e.status == 416
            # the part is already complete
            header_value(e.headers, "content-range") == "bytes */$(size)" && return continued, size
            discard(part)
        end
        rethrow()
    end
    total = nothing
    file = nothing
    id = continued
    try
        if size > 0 && head.status == 206
            m = match(CONTENT_RANGE, something(header_value(head.headers, "content-range"), ""))
            nums = m === nothing ? nothing : tryparse.(Int, (m[1], m[2], m[3]))
            if nums === nothing || any(isnothing, nums) || nums[1] != size || nums[2] < nums[1] || nums[3] <= nums[2]
                throw(part_mismatch(head.status, head.headers)) # the body is closed unread, the part untouched
            end
            total = nums[3]
            file = open_append(part, continued, size) # the very file checked before the request
        else
            # a fresh download, or the whole file answering a resume: a new partial file from byte 0, nothing appended
            file, id = open_create(part)
        end
        while (chunk = next_chunk!(head.reader)) !== nothing
            write(file, chunk)
        end
    finally
        abandon!(head.reader)
        file === nothing || close(file)
    end
    st = checked_part(part, id)
    total === nothing || st.size == total || throw(part_mismatch(head.status, head.headers))
    return id, Int(st.size)
end

"""
    bulk_wait(client, job_id; interval = 5, timeout = nothing, on_progress = nothing,
              request_timeout = nothing, cancel = nothing) -> BulkJob

Polls a job until it is completed, failed, cancelled or expired, or until it is `"ready"` with an `error_code` (its
start was refused, e.g. `insufficient_credits`: buy credits, then call `bulk_start`). Returns the last `BulkJob`;
check its `status` before downloading results.

- `interval`: seconds between polls (default 5, also when `nothing`; at least 1).
- `timeout`: seconds before giving up with a `:connection` error (code `timeout`); default none.
- `on_progress`: called with every polled `BulkJob`.
- `request_timeout`: seconds per attempt of each poll.

A job created with `start = false` waits in `"ready"` until you call `bulk_start`, so call it before `bulk_wait`.
"""
function bulk_wait(
    client::Client,
    job_id;
    interval = 5,
    timeout = nothing,
    on_progress = nothing,
    request_timeout = nothing,
    cancel::Union{Nothing,CancelToken} = nothing,
)
    job_path(job_id)
    request_timeout === nothing || check_timeout(request_timeout, "request_timeout")
    step = max(interval === nothing ? 5.0 : seconds_of(interval), 1.0)
    deadline = timeout === nothing ? nothing : monotonic() + seconds_of(timeout)
    while true
        job = bulk_get(client, job_id; request_timeout = request_timeout, cancel = cancel)
        on_progress === nothing || on_progress(job)
        is_terminal(job) && return job
        job.status == "ready" && job.error_code !== nothing && !isempty(job.error_code) && return job
        if deadline !== nothing && monotonic() + step > deadline
            # the id asked for, and the status only when it is one of ours: the answer could quote the key
            state = job.status in BULK_JOB_STATUSES ? job.status : "in an unknown state"
            throw(EmailValidationError(:connection, 0, "timeout", "Bulk job $(job_id) is still $(state)."))
        end
        pause(client, step, cancel)
    end
end
