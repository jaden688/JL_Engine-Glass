# The engine's browser. browser_host.py owns one real Chrome; this file is the pipe to it.
# The Browser tab and the agents' browser tools both go through here, so the person can
# watch, take over, or hand a page to an agent.
const _BROWSER = Ref{Any}(nothing)
const _BROWSER_READY = Ref(false)
const _BROWSER_REPLIES = Dict{Int,Channel{Any}}()
const _BROWSER_NEXT = Ref(0)
const _BROWSER_START_LOCK = ReentrantLock()
const _BROWSER_INBOX = Channel{String}(1024)

_browser_state_path(name) = joinpath(Main.JLEngine.state_root(_engine_project_root()), name)

function _browser_python()
    chosen = strip(get(ENV, "SPARKBYTE_PYTHON", ""))
    isempty(chosen) || return String(chosen)
    found = something(Sys.which("python"), Sys.which("python3"), "")
    isempty(found) && error("Python was not found, so the browser can't start.")
    return found
end

function _send_everyone(line::AbstractString)
    lock(_WS_CLIENTS_LOCK) do
        for (id, ws) in collect(_WS_CLIENTS)
            try WebSockets.send(ws, line) catch; delete!(_WS_CLIENTS, id) end
        end
    end
end

# Playwright ends its log with clean-up notes and a blank line, so the last line never says what went wrong.
function _browser_why(lines)
    lines = filter(!isempty, strip.(lines))
    for l in lines
        part = match(r"error while loading shared libraries: ([^\s:]+)", l)
        part === nothing || return "this computer is missing $(part[1]), which every browser needs. Installing Chrome or Chromium brings it along."
    end
    i = findlast(l -> occursin(r"^[\w.]*(Error|Exception): ", l), lines)
    return isempty(lines) ? "no details" : String(first(lines[something(i, lastindex(lines))], 400))
end

function _browser_start!()
    lock(_BROWSER_START_LOCK) do
        proc = _BROWSER[]
        proc !== nothing && process_running(proc) && _BROWSER_READY[] && return proc
        _BROWSER_READY[] = false
        log_file = _browser_state_path("browser.log")
        cmd = `$(_browser_python()) -u $(joinpath(@__DIR__, "browser_host.py")) $(_browser_state_path("browser_profile"))`
        proc = open(pipeline(cmd; stderr=log_file), "r+")
        _BROWSER[] = proc
        @async try
            for line in eachline(proc)
                # Frames are big and frequent: pass them on untouched and never log them.
                if startswith(line, "{\"type\": \"browser_frame\"")
                    _send_everyone(line)
                    continue
                end
                d = JSON.parse(line)
                kind = get(d, "type", "")
                if kind == "browser_ready"
                    _BROWSER_READY[] = true
                elseif kind == "browser_reply"
                    box = pop!(_BROWSER_REPLIES, Int(d["id"]), nothing)
                    box === nothing || put!(box, d["result"])
                else
                    _send_everyone(line)
                end
            end
        catch e
            @warn "Browser pipe closed" exception=e
        finally
            _BROWSER_READY[] = false
            for (id, box) in collect(_BROWSER_REPLIES)
                put!(box, Dict{String,Any}("error" => "The browser closed."))
                delete!(_BROWSER_REPLIES, id)
            end
            _broadcast(Dict("type"=>"browser_closed"))
        end
        # Usually ready in seconds. On a PC with no Chrome or Edge the first start downloads one.
        timedwait(() -> _BROWSER_READY[] || !process_running(proc), 300)
        if !_BROWSER_READY[]
            process_running(proc) && kill(proc)
            why = try _browser_why(readlines(log_file)) catch; "no details" end
            error("The browser didn't start: $why")
        end
        return proc
    end
end

function _browser_stop!()
    proc = _BROWSER[]
    proc === nothing && return
    try close(proc.in) catch end                       # it saves its profile and exits on its own
    timedwait(() -> !process_running(proc), 4)
    process_running(proc) && kill(proc)
    _BROWSER[] = nothing
end

# Each command goes out in one write. println writes the text and the line end separately, so two commands
# sent at the same moment came out glued on one line, and the browser could read neither.
_browser_write(proc, cmd::AbstractDict) = (write(proc, JSON.json(cmd) * "\n"); nothing)

_browser_send(cmd::AbstractDict) = _browser_write(_browser_start!(), cmd)

function _browser_call(cmd::AbstractDict; timeout_s::Real=100)
    try
        proc = _browser_start!()
        id = (_BROWSER_NEXT[] += 1)
        box = _BROWSER_REPLIES[id] = Channel{Any}(1)
        _browser_write(proc, merge(Dict{String,Any}(cmd), Dict{String,Any}("id"=>id)))
        if timedwait(() -> isready(box), timeout_s) === :timed_out
            delete!(_BROWSER_REPLIES, id)
            return Dict{String,Any}("error" => "The browser took longer than $(round(Int, timeout_s))s.")
        end
        return Dict{String,Any}(take!(box))
    catch e
        return Dict{String,Any}("error" => sprint(showerror, e))
    end
end

# Clicks and typing from the Browser tab, in order. These can hold passwords, so nothing here is logged.
function _browser_listen!()
    @async for raw in _BROWSER_INBOX
        try
            cmd = Dict{String,Any}(JSON.parse(raw))
            delete!(cmd, "type"); delete!(cmd, "id")
            # Leaving the tab must not wake a browser that was never opened.
            get(cmd, "cmd", "") == "watch" && get(cmd, "on", false) != true && !_BROWSER_READY[] && continue
            _browser_send(cmd)
        catch e
            _broadcast(Dict("type"=>"browser_error", "text"=>sprint(showerror, e)))
        end
    end
end
