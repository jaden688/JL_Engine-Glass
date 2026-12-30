using Test
using HTTP
using JSON
using SQLite
using JLEngine

if !isdefined(Main, :BYTE)
    @eval Main const BYTE = JLEngine.BYTE
end

# Replies SparkByte really gave on 2026-12-29. Three acted the work out, one stopped to ask, one is plain banter.
_reply(name) = read(joinpath(@__DIR__, "fixtures", "replies", name * ".txt"), String)
const _TOOL_NAMES = ["browse_url", "playwright_interact", "run_command", "get_os_info"]
const _ENGINE_ROOT = normpath(joinpath(@__DIR__, ".."))

struct FakeSocket
    sent::Vector{String}
end
HTTP.WebSockets.send(ws::FakeSocket, msg) = (push!(ws.sent, String(msg)); nothing)

_says(text) = Dict("content" => text)
_calls(tool, args=Dict()) = Dict("tool_calls" => [Dict("index" => 0, "id" => "call_1", "type" => "function",
    "function" => Dict("name" => tool, "arguments" => JSON.json(args)))])
_verdict(done, missing="") = JSON.json(Dict("done" => done, "missing" => missing))
_last_text(r) = r.history[end]["parts"][1]["text"]
_tools_used(h) = [t["name"] for t in h["tools"]]

"""
Run one real turn against a scripted model. `script` is the agent's replies in order, or a function of
(step, request). `verdicts` is what the work check answers, in order. `before` is the chat so far.
"""
function _turn(script, message; verdicts=[_verdict(true)], before=Any[])
    asked, checks = Any[], Any[]
    server = HTTP.serve!("127.0.0.1", 18990; listenany=true, verbose=-1) do req
        body = JSON.parse(String(req.body))
        checking = startswith(body["messages"][1]["content"], "You check an agent's work")
        push!(checking ? checks : asked, body)
        delta = checking ? _says(verdicts[min(length(checks), length(verdicts))]) :
            script isa Function ? script(length(asked), body) : script[min(length(asked), length(script))]
        line = JSON.json(Dict("model" => "fake", "choices" => [Dict("index" => 0, "delta" => delta, "finish_reason" => "stop")]))
        return HTTP.Response(200, ["Content-Type" => "text/event-stream"], "data: $line\n\ndata: [DONE]\n\n")
    end
    db = withenv(() -> JLEngine._open_memory_db(_ENGINE_ROOT), "SPARKBYTE_STATE_DIR" => mktempdir())
    before_db, before_model = BYTE._state[:db], BYTE._current_model
    history = copy(before)
    try
        BYTE._state[:db] = db
        BYTE._set_backend_model!("ollama:fake")
        BYTE._generation_abort[] = false   # the server clears this before every message
        engine = JLEngine.JLEngineCore(JLEngine.EngineConfig(root_dir=joinpath(_ENGINE_ROOT, "data")))
        withenv("OLLAMA_OPENAI_ENDPOINT" => nothing, "OLLAMA_BASE_URL" => "http://127.0.0.1:$(HTTP.port(server))") do
            BYTE.process_message(FakeSocket(String[]), JSON.json(Dict("type" => "user_msg", "text" => message)), history, engine)
        end
        return (; asked, checks, history, reloaded=BYTE._load_recent_conversation_history())
    finally
        BYTE._state[:db] = before_db
        BYTE._set_backend_model!(before_model)
        SQLite.close(db)
        close(server)
    end
end

@testset "Agents do the work" begin
    @testset "Acting out a tool is caught" begin
        @test BYTE._only_talked(_reply("faked_search"), "do a serch for Desktop commander", _TOOL_NAMES)
        @test BYTE._only_talked(_reply("faked_do_it"), "do it", _TOOL_NAMES)
        @test BYTE._only_talked(_reply("faked_why_stopping"), "why are u stopping", _TOOL_NAMES)
        @test BYTE._only_talked("*types*\n\n`Get-Process -Id 5`\n\n*waits*", "show me what it is", _TOOL_NAMES)
        @test !BYTE._only_talked(_reply("banter"), ":3", _TOOL_NAMES)
        @test !BYTE._only_talked("I've got `browse_url` and `run_command`, so I can look anything up.", "what can you do", _TOOL_NAMES)
        @test !BYTE._only_talked("You'd call `browse_url(\"https://example.com\")`.", "give me an example of using the browser", _TOOL_NAMES)
    end

    @testset "A tool call typed out as text is cut, and made for real" begin
        real = _reply("typed_call")
        @test occursin("DSML", real)
        @test endswith(BYTE._cut_typed_call(real), "not just the shell:")
        @test BYTE._cut_typed_call("<tool_call>{\"name\":\"recall\"}</tool_call>") == ""
        on_purpose = "It looks like this:\n```\n<tool_call>{}</tool_call>\n```"
        @test BYTE._cut_typed_call(on_purpose) == on_purpose
        @test BYTE._cut_typed_call("Use `<function=name>` tags.") == "Use `<function=name>` tags."
        @test BYTE._cut_typed_call("a < b, nothing to see") == "a < b, nothing to see"

        # She had already done real work, so the old check for talkers never looked at this reply.
        r = _turn([_calls("get_os_info"), _says(real), _calls("list_files", Dict("path" => "data")), _says("The file tools work too.")],
            "prove the file tools work")
        @test _tools_used(r.history[end]) == ["get_os_info", "list_files"]
        @test _last_text(r) == "The file tools work too."
        @test !occursin("DSML", JSON.json(r.asked[3]["messages"]))

        # A model that only ever types them gets told off three times, then the reply says so.
        stuck = _turn([_calls("get_os_info"), _says(real)], "prove the file tools work")
        @test !occursin("DSML", _last_text(stuck))
        @test occursin("never ran", _last_text(stuck))
    end

    @testset "Stopping to ask permission is caught" begin
        @test BYTE._stopped_to_ask(_reply("stopped_to_ask"))
        @test BYTE._stopped_to_ask("Found it. Want me to keep digging?")
        @test !BYTE._stopped_to_ask(_reply("banter"))
        @test !BYTE._stopped_to_ask("Done. The tool works and gave back 14 sessions.")
    end

    @testset "An agent holding tools always gets to think" begin
        BYTE._OR_CAPS_AT[] = time()
        BYTE._OR_CAPS[] = Dict("test/three" => Set(["reasoning"]), "test/switch" => Set(["reasoning"]))
        BYTE._OR_THINKING[] = Dict("test/three" => ["xhigh", "high", "none"])
        @test BYTE._or_thinking("test/three", "low")["effort"] == "high"
        @test BYTE._or_thinking("test/three", "low"; hands=false)["effort"] == "none"
        @test BYTE._or_thinking("test/switch", "low")["enabled"] == true
    end

    @testset "Every agent is told it is an agent, not a character" begin
        engine = JLEngine.JLEngineCore(JLEngine.EngineConfig(root_dir=joinpath(_ENGINE_ROOT, "data")))
        for name in ("SparkByte", "Balthazar", "Slappy", "The Gremlin", "Temporal")
            JLEngine.set_agent!(engine, name)
            told = BYTE._identity_close(engine, [])
            @test occursin("$name is a working JL Engine agent, not a character", told)
            @test occursin("carry it all the way through", told)
        end
    end

    @testset "A faked turn is sent back and becomes real work" begin
        r = _turn([_says(_reply("faked_do_it")), _calls("get_os_info"), _says("Done. It's Windows.")], "do it")
        @test length(r.asked) == 3
        @test occursin("no tool was called", r.asked[2]["messages"][end]["content"])
        @test _tools_used(r.history[end]) == ["get_os_info"]
        @test _last_text(r) == "Done. It's Windows."
    end

    @testset "Faking over and over ends with the truth" begin
        r = _turn([_says(_reply("faked_do_it"))], "do it")
        @test length(r.asked) == 4
        @test occursin("Nothing ran in this reply", _last_text(r))
    end

    @testset "Unfinished work is sent back with what is missing" begin
        r = _turn([_calls("get_os_info"), _says(_reply("stopped_to_ask")), _calls("list_files", Dict("path" => ".")), _says("All done.")],
            "connect yourself to Desktop Commander"; verdicts=[_verdict(false, "the tool never connected"), _verdict(true)])
        @test length(r.asked) == 4
        @test occursin("the tool never connected", r.asked[3]["messages"][end]["content"])
        @test occursin("connect yourself to Desktop Commander", r.checks[1]["messages"][2]["content"])
        @test occursin("get_os_info", r.checks[1]["messages"][2]["content"])
        @test _tools_used(r.history[end]) == ["get_os_info", "list_files"]
        @test _last_text(r) == "All done."
    end

    @testset "Sent back but nothing new happened, so it stops and says so" begin
        r = _turn([_calls("get_os_info"), _says("I think that's it.")], "connect yourself"; verdicts=[_verdict(false, "never connected")])
        @test length(r.asked) == 3
        @test occursin("Not finished: never connected", _last_text(r))
    end

    @testset "The check judges the newest message, not jobs already answered" begin
        earlier = Any[Dict("role" => "user", "parts" => [Dict("text" => "list the data folder")]),
            Dict("role" => "model", "agent" => "SparkByte", "tools" => Any[], "parts" => [Dict("text" => "There are 16 things in it.")])]
        r = _turn([_calls("get_os_info"), _says("It still works.")], "does your tool still work"; before=earlier)
        rules, sent = r.checks[1]["messages"][1]["content"], r.checks[1]["messages"][2]["content"]
        @test occursin("already been answered", rules)
        @test occursin("CHECK THIS ONE", sent)
        old, new = split(sent * "CHECK THIS ONE", "CHECK THIS ONE"; limit=2)
        @test occursin("list the data folder", old) && occursin("There are 16 things in it.", old)
        @test occursin("does your tool still work", new) && !occursin("list the data folder", new)
    end

    @testset "The check sees everything the agent said this turn" begin
        r = _turn([_calls("get_os_info"), _says("First half: it's Windows."), _calls("list_files", Dict("path" => ".")), _says("Second half: 12 files.")],
            "what am I running, and how many files"; verdicts=[_verdict(false, "no file count"), _verdict(true)])
        sent = r.checks[2]["messages"][2]["content"]
        @test occursin("First half", sent) && occursin("Second half", sent)
        @test _last_text(r) == "Second half: 12 files."
    end

    @testset "A check that is never happy can't keep an agent going forever" begin
        file = tempname()   # every round really does bring back something new
        r = _turn(function (n, _)
                write(file, "try $n")
                isodd(n) ? _calls("read_file", Dict("path" => file)) : _says("Here you go, try $n.")
            end, "read it"; verdicts=[_verdict(false, "not good enough")])
        @test length(r.checks) <= 5
        @test occursin("Not finished: not good enough", _last_text(r))
    end

    @testset "A check that answers nonsense never blocks the reply" begin
        r = _turn([_calls("get_os_info"), _says("It's Windows.")], "what am I running"; verdicts=["no idea, sorry"])
        @test _last_text(r) == "It's Windows."
    end

    @testset "Banter is left alone" begin
        r = _turn([_says(_reply("banter"))], ":3")
        @test length(r.asked) == 1
        @test isempty(r.checks)
    end

    @testset "Work is remembered when a turn ends without a reply" begin
        r = _turn([_calls("get_os_info"), Dict("content" => nothing)], "what am I running")
        @test _tools_used(r.history[end]) == ["get_os_info"]
        @test _tools_used(r.reloaded[end]) == ["get_os_info"]
    end

    @testset "A long job that keeps moving is not cut off" begin
        dir = mktempdir()
        r = _turn((n, _) -> n <= 40 ? _calls("write_file", Dict("path" => joinpath(dir, "$n.txt"), "content" => "$n")) : _says("Finished."), "write them all")
        @test _last_text(r) == "Finished."
        @test length(readdir(dir)) == 40
    end

    @testset "Going in circles stops, and the agent says why" begin
        r = _turn((_, body) -> haskey(body, "tools") ? _calls("get_os_info") : _says("I'm stuck: it keeps saying the same thing."), "find it")
        @test _last_text(r) == "I'm stuck: it keeps saying the same thing."
        @test length(r.asked) < 12
        @test any(m -> occursin("going in circles", string(m["content"])), r.asked[end]["messages"])
    end

    @testset "Asking again is fine when the answer changes" begin
        file = tempname()
        r = _turn(function (n, _)
                write(file, "progress $n")
                n <= 9 ? _calls("read_file", Dict("path" => file)) : _says("It finished.")
            end, "wait for it")
        @test _last_text(r) == "It finished."
        @test length(r.history[end]["tools"]) == 9
    end
end
