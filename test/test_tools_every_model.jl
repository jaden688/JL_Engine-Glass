using Test
using HTTP
using JSON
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

# OpenRouter lists batch-only versions right beside the real ones, cheaper and otherwise the same. Every message
# to one of those fails. On 2026-12-30 that was 93 of the 491 models on offer.
@testset "The model list only has models you can talk to" begin
    list = Dict("data" => [Dict("id" => "a/good", "endpoints" => ["/api/v1/chat/completions", "/api/v1/responses"]),
        Dict("id" => "a/good:batch", "endpoints" => ["/api/v1/batches"]), Dict("id" => "a/says-nothing")])
    server = HTTP.serve!(req -> HTTP.Response(200, JSON.json(list)), "127.0.0.1", 18993; listenany=true, verbose=-1)
    try
        backend = JLEngine.OpenRouterBackend(Dict{String,Any}("api_key" => "k", "models_endpoint" => "http://127.0.0.1:$(HTTP.port(server))/"))
        @test [m.id for m in JLEngine.fetch_model_catalog(backend)] == ["a/good", "a/says-nothing"]
    finally
        close(server)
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
