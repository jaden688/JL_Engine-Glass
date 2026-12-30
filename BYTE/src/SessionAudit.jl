# Local append-only diagnostic stream for each SparkByte engine run.
const _audit_session_root = Ref{String}("")
const _audit_session_file = Ref{String}("")
const _audit_counter = Ref{Int}(0)

function init_session_audit(state_root::String)
    dir = joinpath(state_root, "sessions",
        "session_" * _session_id[] * "_pid_" * string(getpid()))
    mkpath(joinpath(dir, "transactions"))
    _audit_session_root[] = dir
    _audit_session_file[] = joinpath(dir, "events.jsonl")
    _audit_counter[] = 0
    return dir
end

function append_session_event(event::String, info::Dict{String,Any})
    isempty(_audit_session_file[]) && return
    try
        line = _redact_sensitive_text(JSON.json(merge(Dict{String,Any}(
           "timestamp"=>string(now()),"session_id"=>_session_id[],
           "event"=>event), info)))
        lock(_telem_lock) do
            open(_audit_session_file[], "a") do f
                println(f, line)
            end
        end
    catch e
        @warn "Session diagnostic write failed" exception=(e, catch_backtrace())
    end
end

function audit_api_request(model::String, provider::String, endpoint::String, body::String)
    isempty(_audit_session_root[]) && return ""
    try
        _audit_counter[] += 1
        tag = "api_" * lpad(string(_audit_counter[]), 6, '0')
        dir = joinpath(_audit_session_root[], "transactions", tag)
        mkpath(dir)
        write(joinpath(dir, "request.json"), body)
        append_session_event("http_request_full", Dict{String,Any}(
            "transaction"=>tag, "model"=>model, "provider"=>provider,
            "endpoint"=>endpoint, "bytes"=>ncodeunits(body),
            "body"=>body))
        return tag
    catch e
        @warn "Request recording failed" exception=(e, catch_backtrace())
        return ""
    end
end

function audit_api_response(tag::String, status::Int, body::String)
    isempty(tag) && return
    try
        dir = joinpath(_audit_session_root[], "transactions", tag)
        write(joinpath(dir, "response.json"), body)
        append_session_event("http_response_full", Dict{String,Any}(
            "transaction"=>tag, "status"=>status,
            "bytes"=>ncodeunits(body), "body"=>body))
    catch e
        @warn "Response recording failed" exception=(e, catch_backtrace())
    end
end

function audit_api_error(tag::String, err)
    isempty(tag) && return
    text = _redact_sensitive_text(sprint(showerror,err))
    try
        dir = joinpath(_audit_session_root[], "transactions", tag)
        write(joinpath(dir, "error.json"), JSON.json(Dict("error"=>text)))
        append_session_event("http_error", Dict{String,Any}(
            "transaction"=>tag, "error"=>text))
    catch e
        @warn "HTTP error recording failed" exception=(e, catch_backtrace())
    end
end

# ── Reading it back, for the Events view ─────────────────────────────────────
_parsed(text) = try JSON.parse(string(text)) catch; Dict{String,Any}() end

# One short row per saved event. The full line stays on disk and is read when the row is opened.
function _event_row(line::AbstractString, at::Integer)
    saved = try JSON.parse(line) catch; return nothing end
    saved isa AbstractDict || return nothing
    row = Dict{String,Any}(string(k) => (v isa Union{Number,Bool,Nothing} ? v : _clip(v, 240))
        for (k, v) in saved if !(k in ("session_id", "body", "message")))
    row["at"] = at
    kind = get(saved, "event", "")
    if kind in ("ws_in_full", "ws_out_full")
        msg = _parsed(get(saved, "message", ""))
        row["ui_type"] = get(msg, "type", "")
        haskey(msg, "cmd") && (row["cmd"] = msg["cmd"])
        kind == "ws_in_full" && haskey(msg, "text") && (row["text"] = _clip(msg["text"], 240))
    elseif kind == "http_response_full"
        answer = _parsed(get(saved, "body", ""))
        choices = get(answer, "choices", Any[])
        msg = isempty(choices) ? Dict{String,Any}() : choices[1]["message"]
        usage = something(get(answer, "usage", nothing), Dict{String,Any}())
        row["tools"] = [string(c["function"]["name"]) for c in something(get(msg, "tool_calls", nothing), Any[])]
        row["thinking_len"] = length(string(something(get(msg, "reasoning", nothing), "")))
        row["reply"] = _clip(string(something(get(msg, "content", nothing), "")), 240)
        row["tokens_in"] = get(usage, "prompt_tokens", nothing)
        row["tokens_out"] = get(usage, "completion_tokens", nothing)
    elseif kind == "tool_result_full"
        row["is_error"] = get(saved, "result", nothing) isa AbstractDict && haskey(saved["result"], "error")
    end
    return row
end

"""
    _events_page(path; from, before, limit)

`from` returns what was saved after that byte, `before` the page just older than it, neither the newest page.
A line still being written is left for the next look.
"""
function _events_page(path::AbstractString; from=nothing, before=nothing, limit::Int=300)
    page(rows, first, next) = Dict{String,Any}("session"=>_session_id[], "rows"=>rows, "first"=>first, "next"=>next)
    isfile(path) || return page(Any[], 0, 0)
    size = filesize(path)
    stop = before === nothing ? size : clamp(Int(before), 0, size)
    from !== nothing && Int(from) > size && (from = nothing)
    window = 4_000_000
    open(path, "r") do io
        while true
            start = from === nothing ? max(0, stop - window) : Int(from)
            seek(io, start)
            from === nothing && start > 0 && readline(io)      # landed mid-line
            rows = Any[]; next = position(io)
            while position(io) < stop
                at = position(io)
                line = readline(io; keep=true)
                endswith(line, '\n') || break
                next = position(io)
                row = _event_row(line, at)
                row === nothing || push!(rows, row)
            end
            if from === nothing && isempty(rows) && start > 0
                window *= 4
                continue
            end
            from === nothing && (rows = last(rows, limit))
            return page(rows, isempty(rows) ? start : rows[1]["at"], next)
        end
    end
end

_event_at(path::AbstractString, at::Integer) = open(path, "r") do io
    seek(io, clamp(at, 0, filesize(path)))
    _parsed(readline(io))
end
