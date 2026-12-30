using Test
using HTTP
using JSON
using SQLite
using JLEngine

if !isdefined(Main, :BYTE)
    @eval Main const BYTE = JLEngine.BYTE
end

# Claude and GPT turn down the whole message over one badly written tool, any tool, at any depth. Until
# 2026-12-30 every message to them failed on the browser tool's list of actions. DeepSeek and Gemini never minded.
const _REAL_TYPES = ("string", "number", "integer", "boolean", "array", "object")
function _schema_faults(s, at)
    s isa AbstractDict || return ["$at is not a schema"]
    faults = String[]
    kind = get(s, "type", "none")
    kind in _REAL_TYPES || push!(faults, "$at has type $kind")
    kind == "array" && append!(faults, haskey(s, "items") ? _schema_faults(s["items"], "$at[]") : ["$at doesn't say what is in the list"])
    props = get(s, "properties", Dict())
    foreach(p -> append!(faults, _schema_faults(p[2], "$at.$(p[1])")), collect(props))
    needs = get(s, "required", String[])
    (needs isa AbstractVector && all(n -> haskey(props, n), needs)) || push!(faults, "$at needs something it doesn't have")
    return faults
end

@testset "Every tool is written in a way every model accepts" begin
    for tool in BYTE.TOOLS_SCHEMA[1]["function_declarations"]
        @test _schema_faults(BYTE._tool_parameters_schema(tool), tool["name"]) == String[]
    end

    # The kind of thing agents write when they forge a tool
    clean(p) = BYTE._tool_parameters_schema(Dict("name" => "forged", "parameters" => p))
    messy = clean(Dict("type" => "OBJECT", "required" => ["path", "gone"], "properties" => Dict(
        "path" => Dict("type" => "STRING", "required" => true),
        "tags" => Dict("type" => "list"),
        "size" => Dict("type" => "float"),
        "maybe" => Dict("type" => ["string", "null"]),
        "note" => "free text about it",
        "rows" => Dict("type" => "ARRAY", "items" => Dict("type" => "OBJECT", "properties" => Dict("n" => Dict("type" => "INT")))))))
    @test _schema_faults(messy, "messy") == String[]
    @test messy["required"] == ["path"]
    @test messy["properties"]["size"]["type"] == "number"
    @test messy["properties"]["maybe"]["type"] == "string"
    @test messy["properties"]["rows"]["items"]["properties"]["n"]["type"] == "integer"
    @test occursin("free text", messy["properties"]["note"]["description"])
    @test _schema_faults(clean(nothing), "nothing") == String[]
    itself = Dict{String,Any}("type" => "object")
    itself["properties"] = Dict{String,Any}("again" => itself)
    @test _schema_faults(clean(itself), "itself") == String[]
end

# Forged on 2026-12-30 with (args::Dict). It passed its trial run, then every real call failed: the model's
# arguments arrive as JSON's own type, not a Dict.
@testset "A tool gets a plain Dict, however the call arrived" begin
    BYTE.TOOL_MAP["dict_only"] = (a::Dict) -> Dict("who" => (a["who"]::Dict)["name"], "x" => (a["list"]::Vector)[2]["x"])
    try
        res = BYTE.dispatch("dict_only", JSON.parse("""{"who": {"name": "Byte"}, "list": [1, {"x": 2}]}"""))
        @test !haskey(res, "error")
        @test get(res, "who", "") == "Byte"
        @test get(res, "x", 0) == 2
    finally
        delete!(BYTE.TOOL_MAP, "dict_only")
    end
end

# Gemini sent the new tool's parameters as a piece of text, and the forge fell over.
@testset "A tool's parameters can arrive as text" begin
    as_text = BYTE._forge_parameters("""{"type": "object", "properties": {"path": {"type": "string"}}, "required": ["path"]}""")
    @test as_text["properties"]["path"]["type"] == "string"
    @test BYTE._forge_parameters("not json at all")["properties"] == Dict()
    @test BYTE._forge_parameters(nothing)["type"] == "OBJECT"
end

# Gemini also described each parameter in plain words where a type belongs. The trial run fell over on it, so
# a good tool was thrown out over how it was described.
@testset "A tool gets its trial run however its parameters are described" begin
    saw = nothing
    try_out(p) = (saw = nothing; BYTE._first_try(a -> (saw = a; Dict("ok" => true)), p))
    @test !try_out(Dict("type" => "OBJECT", "required" => ["path"],
        "properties" => Dict("path" => "just a description of the file"))).broken
    @test saw == Dict("path" => "test")
    @test !try_out(Dict("type" => "OBJECT", "properties" => Dict("n" => Dict("type" => ["integer", "null"])), "required" => true)).broken
    @test saw == Dict("n" => 1)
    @test !try_out(Dict("type" => "OBJECT", "properties" => "none", "required" => "none")).broken
    @test saw == Dict()
end

# An agent is no use on a model that can't call tools, answers in pictures, or has no room for what the agent is
# told, which is about 12,000 tokens before anyone says a word. On 2026-12-30 that was 152 of the 491 on offer,
# and 93 of those couldn't chat at all.
_listed(id; tools=true, out=["text"], room=128_000, reach=["/api/v1/chat/completions"]) = Dict("id" => id, "context_length" => room,
    "endpoints" => reach, "supported_parameters" => tools ? ["temperature", "tools"] : ["temperature"], "architecture" => Dict("output_modalities" => out))
function _with_server(f, answer)
    asked = String[]
    server = HTTP.serve!(req -> (push!(asked, req.target); answer(req)), "127.0.0.1", 18993; listenany=true, verbose=-1)
    try
        f("http://127.0.0.1:$(HTTP.port(server))", asked)
    finally
        close(server)
    end
end
_ids(backend) = [m.id for m in JLEngine.fetch_model_catalog(backend)]

@testset "The model list only has models that can do the job" begin
    everything = JSON.json(Dict("data" => [_listed("a/good"), _listed("a/good:batch"; reach=["/api/v1/batches"]), _listed("a/only-talks"; tools=false),
        _listed("a/draws"; out=["image", "text"]), _listed("a/tiny"; room=16_384), _listed("openrouter/auto"; out=["text", "image"]),
        _listed("a/fine:free"), _listed("a/gone:free"), _listed("a/unused:free")]))
    # OpenRouter's own pickers list all that the models behind them can do. A free one that hasn't answered anybody
    # for half an hour is left out: they come and go, and one was still listed hours after it was taken down.
    works = ["a/good", "openrouter/auto", "a/fine:free", "a/unused:free"]
    lately = Dict("a/fine:free" => [(0, 100), (-5, 0)], "a/gone:free" => [(-5, 0), (-5, 0)], "a/unused:free" => [(0, nothing)])
    answers(list) = function (req)
        about = match(r"^/models/(.+)/endpoints$", req.target)
        about === nothing ? list(req) : HTTP.Response(200, JSON.json(Dict("data" => Dict("endpoints" => [Dict("status" => s, "uptime_last_30m" => u) for (s, u) in lately[about[1]]]))))
    end
    lists_asked(asked) = filter(!endswith("/endpoints"), asked)
    openrouter(at, key) = JLEngine.OpenRouterBackend(Dict{String,Any}("api_key" => key, "models_endpoint" => "$at/models"))
    withenv("OPENROUTER_API_KEY" => nothing) do
        # With a key it asks which models that key may use, and only falls back to everyone's when that fails.
        _with_server(answers(req -> HTTP.Response(200, everything))) do at, asked
            @test _ids(openrouter(at, "k")) == works
            @test lists_asked(asked) == ["/models/user"]
            @test count(endswith("/endpoints"), asked) == 3      # only the free ones get checked
        end
        _with_server(answers(req -> endswith(req.target, "/user") ? HTTP.Response(401, "{}") : HTTP.Response(200, everything))) do at, asked
            @test _ids(openrouter(at, "wrong")) == works
            @test lists_asked(asked)[end] == "/models"
        end
        _with_server(answers(req -> HTTP.Response(200, everything))) do at, asked
            @test _ids(openrouter(at, "")) == works
            @test lists_asked(asked) == ["/models"]
        end
    end

    # The copy kept for when OpenRouter can't be reached loses what is gone, too.
    db = SQLite.DB()
    JLEngine.init_model_catalog_table!(db)
    kept(ids) = [JLEngine.ModelInfo(id, id, "openrouter", 128_000, 0.0, 0.0, true, true, false, false, "") for id in ids]
    JLEngine._persist_model_catalog_sqlite(kept(["a/old", "a/good"]), db)
    JLEngine._persist_model_catalog_sqlite(kept(["a/good"]), db)
    @test [m.id for m in JLEngine._load_model_catalog_sqlite(db)] == ["a/good"]
end

# The list had six Ollama names baked in, whether Ollama was there or not, and two of them couldn't use tools.
@testset "Ollama's own models are listed when it's running and they can do the job" begin
    about = Dict("qwen3:0.6b" => (["completion", "tools", "thinking"], 40_960), "gemma3:270m" => (["completion"], 32_768), "old:7b" => (["completion", "tools"], 8_192))
    ollama(at) = JLEngine.OllamaBackend(Dict{String,Any}("base_url" => at))
    answer(says_what_it_can) = function (req)
        req.target == "/api/tags" && return HTTP.Response(200, JSON.json(Dict("models" => [Dict("name" => n) for n in sort(collect(keys(about)))])))
        can, room = about[JSON.parse(String(req.body))["model"]]
        HTTP.Response(200, JSON.json(merge(Dict{String,Any}("model_info" => Dict("general.architecture" => "x", "x.context_length" => room)), says_what_it_can ? Dict("capabilities" => can) : Dict())))
    end
    gone = Ref("")
    _with_server(answer(true)) do at, _
        found = JLEngine.fetch_model_catalog(ollama(at))
        @test [m.id for m in found] == ["qwen3:0.6b"]
        @test found[1].context_length == 40_960 && found[1].supports_reasoning
        gone[] = at
    end
    _with_server(answer(false)) do at, _      # an older Ollama
        @test _ids(ollama(at)) == ["gemma3:270m", "qwen3:0.6b"]
    end
    @test isempty(_ids(ollama(gone[])))
end

@testset "Typing in a model that can't do the job changes nothing" begin
    before = BYTE._MODELS[]
    BYTE._MODELS[] = [Dict{String,Any}("id" => "a/good"), Dict{String,Any}("id" => "ollama:qwen3:latest")]
    cant_pick(model; now_listed=BYTE._MODELS[], down=false) = BYTE._cant_pick(model, () -> now_listed, _ -> down)
    try
        @test cant_pick("a/good") == ""
        @test cant_pick("ollama:qwen3") == ""
        @test occursin("a/only-talks", cant_pick("a/only-talks"))
        @test occursin("Ollama doesn't have phi4", cant_pick("ollama:phi4"))
        @test cant_pick("a/brand-new"; now_listed=[Dict{String,Any}("id" => "a/brand-new")]) == ""
        @test occursin("a/good is down", cant_pick("a/good"; down=true))
        @test cant_pick("ollama:qwen3"; down=true) == ""       # that's OpenRouter's count, not Ollama's
        BYTE._MODELS[] = Dict{String,Any}[]
        @test cant_pick("a/anything") == ""      # no list to go by, so let the model answer for itself
    finally
        BYTE._MODELS[] = before
    end
end

# The first stand-in for a full free model was taken down by its maker on 2026-12-30, hours after it had been working.
@testset "Only free models that are still there stand in for a full one" begin
    before = BYTE._MODELS[]
    first_choice = BYTE._FREE_BACKUPS[1]
    try
        BYTE._MODELS[] = [Dict{String,Any}("id" => id) for id in BYTE._FREE_BACKUPS]
        @test BYTE._free_standins() == BYTE._FREE_BACKUPS
        BYTE._DEAD[first_choice] = time()
        @test !(first_choice in BYTE._free_standins())
        delete!(BYTE._DEAD, first_choice)
        BYTE._MODELS[] = [Dict{String,Any}("id" => BYTE._FREE_BACKUPS[2])]
        @test BYTE._free_standins() == [BYTE._FREE_BACKUPS[2]]
    finally
        delete!(BYTE._DEAD, first_choice)
        BYTE._MODELS[] = before
    end
end

# Every Grok model was kept from its tools by a list in the code, and neither the user nor the agent was told.
@testset "Whether a model can use tools comes from the live list" begin
    before = (BYTE._OR_CAPS[], BYTE._OR_CAPS_AT[])
    BYTE._OR_CAPS[], BYTE._OR_CAPS_AT[] = Dict("x-ai/grok-4.5" => Set(["tools"]), "some/talker" => Set(["temperature"])), time()
    try
        @test BYTE._no_tools_because(false, "x-ai/grok-4.5") == ""
        @test BYTE._no_tools_because(false, "ollama:llama3.3") == ""
        @test occursin("some/talker can't use tools", BYTE._no_tools_because(false, "some/talker"))
        @test occursin("Just talking", BYTE._no_tools_because(true, "x-ai/grok-4.5"))
    finally
        BYTE._OR_CAPS[], BYTE._OR_CAPS_AT[] = before
    end
end

# A free model forged a good tool on 2026-12-30, then spent over twenty calls looking for a way to run it.
# The forge had told it the tool was "registered in dispatch".
@testset "After forging, an agent is told how to use its new tool" begin
    root = BYTE._project_root[]
    BYTE._project_root[] = ""      # keeps the test's tool out of the saved ones
    try
        made = BYTE.tool_forge_new_tool(Dict("name" => "say_twice", "code" => "function tool_say_twice(args)\n    Dict(\"said\" => args[\"word\"]^2)\nend",
            "parameters" => Dict("type" => "object", "properties" => Dict("word" => Dict("type" => "string")), "required" => ["word"])))
        @test occursin("Call say_twice", made["result"])
        @test occursin("\"word\"", made["result"])
        @test !occursin("dispatch", made["result"])
        @test BYTE.dispatch("say_twice", Dict("word" => "ha"))["said"] == "haha"
    finally
        BYTE._project_root[] = root
        delete!(BYTE.TOOL_MAP, "say_twice")
        filter!(d -> d["name"] != "say_twice", BYTE.DYNAMIC_SCHEMA)
    end
end
