using Test
using JSON
using JLEngine

if !isdefined(Main, :BYTE)
    @eval Main const BYTE = JLEngine.BYTE
end

function _event_file(events)
    path = tempname()
    open(io -> foreach(e -> println(io, JSON.json(e)), events), path, "w")
    return path
end

@testset "Events view reads the saved session" begin
    reply = Dict("choices" => [Dict("message" => Dict("content" => "Found it.", "reasoning" => "hmm"^50,
        "tool_calls" => [Dict("function" => Dict("name" => "browse_url", "arguments" => "{}"))]))],
        "usage" => Dict("prompt_tokens" => 900, "completion_tokens" => 40))
    path = _event_file([
        Dict("event" => "ws_in_full", "message" => JSON.json(Dict("type" => "user_msg", "text" => "look it up"))),
        Dict("event" => "http_request_full", "transaction" => "api_1", "body" => "x"^90_000),
        Dict("event" => "http_response_full", "transaction" => "api_1", "body" => JSON.json(reply)),
        Dict("event" => "tool_result_full", "tool_name" => "browse_url", "result" => "é🔥"^5_000),
    ])

    @testset "rows are short but say what happened" begin
        page = BYTE._events_page(path)
        @test [r["event"] for r in page["rows"]] == ["ws_in_full", "http_request_full", "http_response_full", "tool_result_full"]
        @test page["rows"][1]["text"] == "look it up"
        @test page["rows"][3]["tools"] == ["browse_url"]
        @test page["rows"][3]["thinking_len"] == 150
        @test page["rows"][3]["tokens_in"] == 900
        @test ncodeunits(JSON.json(page)) < 4_000
    end

    @testset "opening a row gives back every byte" begin
        row = BYTE._events_page(path)["rows"][2]
        @test length(BYTE._event_at(path, row["at"])["body"]) == 90_000
    end

    @testset "only new events come back after the first look" begin
        seen = BYTE._events_page(path)["next"]
        @test isempty(BYTE._events_page(path; from=seen)["rows"])
        open(io -> println(io, JSON.json(Dict("event" => "turn_complete"))), path, "a")
        @test [r["event"] for r in BYTE._events_page(path; from=seen)["rows"]] == ["turn_complete"]
    end

    @testset "a half-written line waits for the rest" begin
        seen = BYTE._events_page(path)["next"]
        open(io -> print(io, "{\"event\":\"half"), path, "a")
        @test BYTE._events_page(path; from=seen)["next"] == seen
        open(io -> println(io, "_done\"}"), path, "a")
        @test [r["event"] for r in BYTE._events_page(path; from=seen)["rows"]] == ["half_done"]
    end

    @testset "older events can be paged back to the very first one" begin
        long = _event_file([Dict("event" => "e$n", "pad" => "p"^500) for n in 1:50])
        page = BYTE._events_page(long; limit=20)
        @test page["rows"][end]["event"] == "e50"
        older = BYTE._events_page(long; before=page["first"], limit=20)
        @test older["rows"][end]["event"] == "e30"
        oldest = BYTE._events_page(long; before=older["first"], limit=20)
        @test oldest["rows"][1]["event"] == "e1"
        @test oldest["first"] == 0
    end
end

@testset "Saving an edited tool keeps its label" begin
    had = copy(BYTE.DYNAMIC_SCHEMA)
    try
        label = Dict{String,Any}("name" => "label_test", "description" => "Says hi",
            "parameters" => Dict{String,Any}("type" => "object", "properties" => Dict{String,Any}("who" => Dict("type" => "string"))))
        push!(BYTE.DYNAMIC_SCHEMA, label)
        args = BYTE._resubmit_args("label_test", "code")
        @test args["description"] == "Says hi"
        @test haskey(args["parameters"]["properties"], "who")
        @test !haskey(BYTE._resubmit_args("brand_new", "code"), "parameters")
    finally
        empty!(BYTE.DYNAMIC_SCHEMA); append!(BYTE.DYNAMIC_SCHEMA, had)
    end
end

# SparkByte forged a good word counter on 2026-12-30. The engine tried it on a file called "test", the tool
# rightly said there was no such file, and the engine told her the tool was broken.
@testset "A new tool is judged on its code, not on made-up input" begin
    takes(name, type; listed=true) = Dict{String,Any}("properties" => Dict{String,Any}(name => Dict("type" => type)),
        (listed ? ("required" => [name],) : ())...)
    path = takes("path", "STRING")
    picky = BYTE._first_try(a -> isfile(a["path"]) ? Dict("ok" => true) : Dict("error" => "No file at $(a["path"])"), path)
    @test !picky.broken
    @test picky.said == "No file at test"
    @test !BYTE._first_try(a -> Dict("text" => read(a["path"], String)), path).broken
    @test !BYTE._first_try(a -> Dict("double" => 2 * a["n"]), takes("n", "number")).broken
    @test BYTE._first_try(a -> Dict("saw" => a["path"]), takes("path", "string"; listed=false)).said == ""
    @test BYTE._first_try(a -> Dict("ok" => true), path).said == ""

    @test BYTE._first_try(a -> Dict("x" => nothing_by_that_name(a)), path).broken
    @test BYTE._first_try(a -> try nothing_by_that_name(a) catch e; Dict("error" => string(e)) end, path).broken
    @test BYTE._first_try(a -> "just text", path).broken
end
