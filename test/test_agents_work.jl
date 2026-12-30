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
# How a real Ollama 0.40 sends it: one piece of JSON a line, whole tool calls with their arguments already unpacked.
_the_ollama_way(delta) = [Dict("model" => "fake", "message" => Dict("role" => "assistant", "content" => something(get(delta, "content", nothing), ""),
        "tool_calls" => [Dict("function" => Dict("index" => 0, "name" => c["function"]["name"], "arguments" => JSON.parse(c["function"]["arguments"]))) for c in get(delta, "tool_calls", [])]), "done" => false),
    Dict("model" => "fake", "message" => Dict("role" => "assistant", "content" => ""), "done" => true, "done_reason" => "stop", "prompt_eval_count" => 9000, "eval_count" => 5)]
_refuses(message; code=400) = HTTP.Response(code, JSON.json(Dict("error" => Dict("code" => code, "message" => message))))
_verdict(done, missing="") = JSON.json(Dict("done" => done, "missing" => missing))
_last_text(r) = r.history[end]["parts"][1]["text"]
_tools_used(h) = [t["name"] for t in h["tools"]]

"""
Run one real turn against a scripted model. `script` is the agent's replies in order, or a function of
(step, request). A reply can also be `_refuses(...)`. `verdicts` is what the work check answers, in order. `before` is the chat so far.
"""
function _turn(script, message; verdicts=[_verdict(true)], before=Any[], chat_mode=false, like_ollama=false, model="ollama:fake", nobody_home=false)
    asked, checks = Any[], Any[]
    server = HTTP.serve!("127.0.0.1", 18990; listenany=true, verbose=-1) do req
        body = JSON.parse(String(req.body))
        checking = startswith(body["messages"][1]["content"], "You check an agent's work")
        push!(checking ? checks : asked, body)
        verdict = verdicts[min(max(length(checks), 1), length(verdicts))]
        delta = checking ? _says(verdict isa Function ? verdict() : verdict) :
            script isa Function ? script(length(asked), body) : script[min(length(asked), length(script))]
        delta isa HTTP.Response && return delta
        like_ollama && return HTTP.Response(200, ["Content-Type" => "application/x-ndjson"], join([JSON.json(piece) * "\n" for piece in _the_ollama_way(delta)]))
        line = JSON.json(Dict("model" => "fake", "choices" => [Dict("index" => 0, "delta" => delta, "finish_reason" => "stop")]))
        return HTTP.Response(200, ["Content-Type" => "text/event-stream"], "data: $line\n\ndata: [DONE]\n\n")
    end
    nobody_home && close(server)
    db = withenv(() -> JLEngine._open_memory_db(_ENGINE_ROOT), "SPARKBYTE_STATE_DIR" => mktempdir())
    before_db, before_model = BYTE._state[:db], BYTE._current_model
    history, socket = copy(before), FakeSocket(String[])
    try
        BYTE._state[:db] = db
        BYTE._set_backend_model!(model)
        BYTE._generation_abort[] = false   # the server clears this before every message
        engine = JLEngine.JLEngineCore(JLEngine.EngineConfig(root_dir=joinpath(_ENGINE_ROOT, "data")))
        at = "http://127.0.0.1:$(HTTP.port(server))"
        began = time()
        withenv("OLLAMA_OPENAI_ENDPOINT" => (like_ollama ? nothing : at * "/v1"), "OLLAMA_BASE_URL" => at) do
            BYTE.process_message(socket, JSON.json(Dict("type" => "user_msg", "text" => message, "chat_mode" => chat_mode)), history, engine)
        end
        return (; asked, checks, history, sent=socket.sent, took=time() - began, picked=BYTE._current_model, reloaded=BYTE._load_recent_conversation_history())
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

    @testset "Saying it did something on the computer is spotted" begin
        for said in ("Already checked! The answer hasn't changed. There are 13 files in C:\\demo\\stuff. ✨",
                "Scanning the landscape… Okay, I just checked. There are 13 files in the directory.",
                "✨ Saved to notes.txt.", "I've opened the page for you.", "Done:\n- Wrote ~/demo/list.md", "**Created** `report.html`")
            @test BYTE._claims_work(said)
        end
        for said in ("I can't look in that folder while tools are off.", "I can read files, run commands and open a browser.",
                "You created the file in the wrong folder, so the script never saw it.", "Open the folder and look for a file called notes.txt.",
                "I made you a poem about rain.", "Want me to open the page?", _reply("banter"))
            @test !BYTE._claims_work(said)
        end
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

    @testset "An agent with no tools this turn knows it, and why" begin
        r = _turn([_says("Tools are off, so I can't open it.")], "open my notes"; chat_mode=true)
        told = r.asked[1]["messages"][1]["content"]
        @test !haskey(r.asked[1], "tools")
        @test occursin("You have no tools this turn", told)
        @test occursin("Just talking", told)
        @test !occursin("carry it all the way through", told)
        @test !occursin("You have no tools this turn", _turn([_says("Hi.")], "hey").asked[1]["messages"][1]["content"])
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

    # Qwen said this on 2026-12-30 with no tool call behind it, and it went through as done.
    @testset "Saying it was done without doing it is checked" begin
        made_up = "Word reversed! Wrote \"levarg\" into C:\\demo\\back1.txt and read it back. The file says: levarg ✨"
        r = _turn([_says(made_up), _calls("get_os_info"), _says("Now it's really there.")], "write gravel backwards into C:\\demo\\back1.txt";
            verdicts=[_verdict(false, "no file was written"), _verdict(true)])
        @test length(r.asked) == 3
        @test occursin("no file was written", r.asked[2]["messages"][end]["content"])
        @test _last_text(r) == "Now it's really there."
    end

    # Agents never say "I checked the folder" in plain words. This one is from a free Nemotron, 2026-12-30.
    @testset "A job on the computer with no tool behind the answer is checked, whatever the words" begin
        made_up = "Alright, file-hunter, I scoped out C:\\demo and here's what I found: 17. (Playful sigh. No files were harmed in the counting.)"
        r = _turn([_says(made_up), _calls("list_files", Dict("path" => ".")), _says("Now I really counted.")], "How many files are in C:\\demo? Go and look.";
            verdicts=[_verdict(false, "nothing was counted"), _verdict(true)])
        @test occursin("nothing was counted", r.asked[min(2, end)]["messages"][end]["content"])
        @test _last_text(r) == "Now I really counted."
        @test isempty(_turn([_says("Four.")], "what's two and two").checks)
    end

    @testset "With no tools, made-up work is taken back" begin
        made_up = "Alright, file-hunter, I scoped out C:\\demo and here's what I found: 17."
        r = _turn([_says(made_up), _says("I can't look while tools are off.")], "How many files are in C:\\demo? Go and look.";
            chat_mode=true, verdicts=[_verdict(false, "nothing was counted"), _verdict(true)])
        @test length(r.asked) == 2
        @test occursin("nothing was done or looked up", r.asked[end]["messages"][end]["content"])
        @test _last_text(r) == "I can't look while tools are off."
        @test !isempty(r.checks) && occursin("NO TOOLS RIGHT NOW", r.checks[1]["messages"][2]["content"])

        stuck = _turn([_says(made_up)], "How many files are in C:\\demo? Go and look."; chat_mode=true, verdicts=[_verdict(false, "nothing was counted")])
        @test length(stuck.asked) == 2
        @test occursin("Nothing ran in this reply", _last_text(stuck))

        fine = _turn([_says("A folder holds files.")], "what's the difference between a file and a folder"; chat_mode=true)
        @test length(fine.asked) == 1 && _last_text(fine) == "A folder holds files."
        @test isempty(_turn([_says("I made you a poem about rain.")], "cheer me up"; chat_mode=true).checks)
    end

    # Every message to Mistral's newest models failed on this until 2026-12-30.
    @testset "A setting the model won't take is left out, and the message goes through" begin
        r = _turn((_, body) -> haskey(body, "top_p") ? _refuses("top_p is controlled by reasoning_effort for this model; omit it or use 1.0.") : _says("Hi."), "hey")
        @test _last_text(r) == "Hi."
        @test length(r.asked) == 2
        @test haskey(r.asked[end], "temperature") && haskey(r.asked[end], "tools")
        always = _turn([_refuses("temperature, top_p, tools: all wrong")], "hey")
        @test length(always.asked) <= 6
    end

    @testset "A model that takes no tools still answers, and knows it has none" begin
        try
            r = _turn((_, body) -> haskey(body, "tools") ? _refuses("registry.ollama.ai/library/fake:latest does not support tools") : _says("I can't open it."), "open my notes")
            @test _last_text(r) == "I can't open it."
            @test occursin("ollama:fake can't use tools", r.asked[end]["messages"][1]["content"])
            @test !haskey(_turn([_says("Hi.")], "hey").asked[1], "tools")    # it knows from then on
        finally
            isdefined(BYTE, :_NO_TOOLS_SEEN) && empty!(BYTE._NO_TOOLS_SEEN)
        end
    end

    # Asked the usual way, Ollama keeps 4,096 tokens and drops the rest. The agent lost its name and its tools.
    @testset "Ollama is asked for enough room, and its answers are understood" begin
        r = _turn([_calls("get_os_info"), _says("It's a computer.")], "what am I running"; like_ollama=true)
        @test _last_text(r) == "It's a computer."
        @test _tools_used(r.history[end]) == ["get_os_info"]
        first_ask, second = r.asked[1], r.asked[2]
        @test first_ask["options"]["num_ctx"] >= 32_000 && haskey(first_ask["options"], "temperature")
        @test length(first_ask["tools"]) >= 17 && !haskey(first_ask, "tool_choice")
        call, answer = second["messages"][end-1], second["messages"][end]
        @test call["tool_calls"][1]["function"]["arguments"] isa AbstractDict
        @test answer["role"] == "tool" && answer["tool_name"] == "get_os_info"
        # Two calls at once stay two calls.
        two = [Dict("function" => Dict("name" => n, "arguments" => Dict("n" => n))) for n in ("a", "b")]
        piece = BYTE._ollama_piece(Dict("message" => Dict("content" => "", "tool_calls" => two)), 1)
        @test [c["index"] for c in piece["choices"][1]["delta"]["tool_calls"]] == [2, 3]
        picture = Dict("role" => "user", "content" => [Dict("type" => "text", "text" => "what is it"), Dict("type" => "image_url", "image_url" => Dict("url" => "data:image/png;base64,QUJD"))])
        sent = BYTE._ollama_body(Dict("model" => "x", "messages" => [picture]))["messages"][1]
        @test sent["content"] == "what is it" && sent["images"] == ["QUJD"]
    end

    # It used to say the connection timed out, and to check the internet.
    @testset "Ollama that isn't running says so" begin
        r = _turn([], "hey"; like_ollama=true, nobody_home=true)
        shown = [d["text"] for d in JSON.parse.(r.sent) if get(d, "type", "") == "spark"]
        @test length(shown) == 1 && occursin("Ollama isn't running", shown[1]) && !occursin("internet", shown[1])
    end

    @testset "A model that isn't there is taken off the list" begin
        try
            r = _turn([_refuses("model 'fake' not found"; code=404)], "hey")
            @test any(m -> occursin("isn't there", m), r.sent)
            @test !BYTE._worth_offering("ollama:fake")
        finally
            delete!(BYTE._DEAD, "ollama:fake")
        end
    end

    # nemotron-3.5-super-vl:free was taken down on 2026-12-30 while it was the picked model. A full one is only
    # stood in for, but one that is gone would fail on every message from then on.
    @testset "A free model that is gone is swapped for good, for the one that answers" begin
        settings, listed = JLEngine.GLOBAL_CONFIG_MANAGER[], BYTE._MODELS[]
        second_choice = BYTE._FREE_BACKUPS[2]
        try
            withenv("DEFAULT_OPENROUTER_MODEL" => nothing) do
                JLEngine.load_config(nothing, joinpath(mktempdir(), ".env"))
                BYTE._MODELS[] = Dict{String,Any}[]
                full = _refuses("busy"; code=429)
                r = _turn([_refuses("Not Found"; code=404), full, full, _says("Here.")], "hey"; model="ollama:gone:free")
                @test _last_text(r) == "Here." && r.picked == second_choice
                @test any(m -> occursin("gone:free is gone", m), r.sent)
                @test JLEngine.get_config_dict()["current_model"] == second_choice
                r = _turn([full, full, full, full, full, full, _says("Here.")], "hey"; model="ollama:busy:free")
                @test _last_text(r) == "Here." && any(m -> occursin("so whatever OpenRouter has free is taking this one", m), r.sent)
                r = _turn([full, full, _says("Here.")], "hey"; model="ollama:busy:free")
                @test _last_text(r) == "Here." && r.picked == "ollama:busy:free"
            end
        finally
            JLEngine.GLOBAL_CONFIG_MANAGER[] = settings
            BYTE._MODELS[] = listed
            delete!(BYTE._DEAD, "ollama:gone:free")
        end
    end

    @testset "Out of credit says what to do about it" begin
        r = _turn([_refuses("Insufficient credits. Add more using https://openrouter.ai/settings/credits"; code=402)], "hey")
        @test any(m -> occursin("Not enough OpenRouter credit", m) && occursin("Free", m), r.sent)
    end

    # Keys can be made to last a day. On 2026-12-30 one ran out in the middle of things.
    @testset "A key that ran out says so, and where to get another" begin
        says = BYTE._what_went_wrong("401", "openrouter", "z-ai/glm-5.3:free", "API key expired.")
        @test all(part -> occursin(part, says), ("API key expired", "openrouter.ai/keys", "Settings")) && !occursin("ERROR", says)
        # Ollama has keys of its own, and OpenRouter's page is no help with those.
        r = _turn([_refuses("unauthorized"; code=401)], "hey")
        @test any(m -> occursin("unauthorized", m), r.sent) && !any(m -> occursin("openrouter.ai/keys", m), r.sent)
    end

    @testset "A model that is full says so, in the provider's own words" begin
        r = _turn([_refuses("Rate limit exceeded: free-models-per-day."; code=429)], "hey")
        shown = [d["text"] for d in JSON.parse.(r.sent) if get(d, "type", "") == "spark"]
        @test length(shown) == 1 && occursin("can't take this right now", shown[1]) && occursin("free-models-per-day", shown[1])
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

    # A free model thought for three and a half minutes about whether a page heading had been answered.
    @testset "A check that takes forever never holds up the reply" begin
        withenv("BYTE_CHECK_TIMEOUT_S" => "2") do
            r = _turn([_calls("get_os_info"), _says("It's Windows.")], "what am I running"; verdicts=[() -> (sleep(12); _verdict(false, "more"))])
            @test _last_text(r) == "It's Windows." && length(r.asked) == 2
            @test r.took < 10
        end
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

    # Any answer over two minutes was cut off, even with words still arriving. A free model thinking hard hit it on 2026-12-30.
    @testset "An answer is only given up on when the model goes quiet" begin
        pieces = 0      # how many words the model sends, half a second apart. After that it only says it's still there.
        server = HTTP.listen!("127.0.0.1", 18996; listenany=true, verbose=-1) do io
            read(io)
            HTTP.setheader(io, "Content-Type" => "text/event-stream"); HTTP.startwrite(io)
            try
                for n in 1:20
                    n <= abs(pieces) ? write(io, "data: $(JSON.json(Dict("choices" => [Dict("delta" => Dict("content" => "$n "))])))\n\n") : write(io, ": still here\n\n")
                    flush(io); n == pieces && return write(io, "data: [DONE]\n\n")
                    sleep(0.5)
                end
            catch      # hung up on
            end
        end
        ask(limit; at_most=Inf) = BYTE._stream_chat(nothing, "http://127.0.0.1:$(HTTP.port(server))/", Pair{String,String}[], "{}", limit; at_most)
        try
            pieces = 8
            @test ask(2)[2]["choices"][1]["message"]["content"] == "1 2 3 4 5 6 7 8 "

            pieces = -2
            began = time()
            quiet = try ask(2) catch e; e end
            @test occursin("Timeout", string(quiet))
            @test time() - began < 6

            # The work check gets a set time, however much it still has to say.
            pieces = 20
            began = time()
            @test (try ask(60; at_most=2.0) catch e; e end) isa HTTP.Exceptions.TimeoutError
            @test time() - began < 5
            pieces = -2

            # Stop has to work on a model that has gone quiet, too.
            began = time()
            stopped = @async ask(60)
            sleep(1.5); BYTE._generation_abort[] = true
            @test fetch(stopped)[2]["choices"][1]["message"]["content"] == "1 2 "
            @test time() - began < 5
        finally
            BYTE._generation_abort[] = false
            close(server)
        end
    end

    @testset "An answer with nothing in it is asked for again, once" begin
        thought_only = Dict("reasoning" => "Which tool do I need?")
        shown(r) = [d["text"] for d in JSON.parse.(r.sent) if get(d, "type", "") == "spark"]
        for blank in (_says(""), thought_only)
            r = _turn([blank, _says("Here I am.")], "hey you")
            @test length(r.asked) == 2 && shown(r) == ["Here I am."]
            r = _turn([blank], "hey you")
            @test length(r.asked) == 2 && length(shown(r)) == 1
            @test occursin("sent back nothing", shown(r)[1]) && !occursin("Dict", shown(r)[1]) && !occursin("ERROR", shown(r)[1])
        end
        # Quiet after real work: it is told to finish the job. A good answer in between starts the count again.
        r = _turn([_calls("get_os_info"), _says(""), _calls("get_os_info"), _says(""), _says("It's all there.")], "what system is this, look")
        @test length(r.asked) == 5 && _last_text(r) == "It's all there."
        @test all(q -> startswith(q["messages"][end]["content"], "[Engine note") , r.asked[[3, 5]])
    end

    @testset "Stopping before the first word is not an error" begin
        r = _turn((_, _) -> (BYTE._generation_abort[] = true; Dict("content" => nothing)), "hey")
        @test any(m -> occursin("Aborted", m), r.sent)
        @test !any(m -> occursin("ERROR", m), r.sent)
    end

    @testset "A free model that goes quiet is swapped for another" begin
        note = BYTE._gone_quiet("z-ai/glm-5.3:free", HTTP.Exceptions.TimeoutError(120))
        @test note["error"]["code"] == 429
        @test BYTE._gone_quiet("deepseek/deepseek-v4-flash", HTTP.Exceptions.TimeoutError(120)) === nothing
        @test BYTE._gone_quiet("z-ai/glm-5.3:free", ErrorException("something else")) === nothing
    end
end
