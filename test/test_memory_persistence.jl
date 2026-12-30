using Test
using JLEngine
using SQLite

const _MEMORY_ROOT = normpath(joinpath(@__DIR__, ".."))

_memory_db(dir) = withenv(() -> JLEngine._open_memory_db(_MEMORY_ROOT), "SPARKBYTE_STATE_DIR" => dir)

"""Run `before` on one database connection, close it, then run `after` on a fresh one."""
function _across_restart(before, after)
    mktempdir() do dir
        for step in (before, after)
            db = _memory_db(dir)
            try
                step(db)
            finally
                SQLite.close(db)
            end
        end
    end
end

_turn_state() = Dict{String, Any}(
    "gait" => "trot", "rhythm" => "flop", "aperture_mode" => "OPEN",
    "dynamic" => Dict{String, Any}("last_sentiment" => 0.4, "turn_count" => 3),
    "flags" => Dict{String, Any}("laser_ready" => true),
)

_agent_memory(memory, agent) = JLEngine.get_context(memory, agent)["agent_memory"]
_recent(memory, agent) = _agent_memory(memory, agent)["recent_interactions"]

@testset "Memory: a turn is recorded when an emoji sits on the 400 mark" begin
    memory = HybridMemorySystem()
    reply = "x"^398 * "🔥" * " and the rest of it"
    JLEngine.update_after_turn!(memory, "SparkByte", reply, reply, _turn_state())
    @test startswith(reply, _recent(memory, "SparkByte")[1]["output"])
    @test length(_recent(memory, "SparkByte")[1]["output"]) == 400
    @test length(_recent(memory, "SparkByte")[1]["user_message"]) == 400
end

@testset "Memory: recent turns and state come back after a restart" begin
    _across_restart(
        db -> JLEngine.update_after_turn!(HybridMemorySystem(db), "SparkByte", "cut me a sign", "on it 🔥", _turn_state()),
        db -> begin
            memory = HybridMemorySystem(db)
            @test [(t["user_message"], t["output"]) for t in _recent(memory, "SparkByte")] == [("cut me a sign", "on it 🔥")]
            @test _agent_memory(memory, "SparkByte")["dynamic_state"]["last_sentiment"] == 0.4
            @test memory.shared["last_active_agent"] == "SparkByte"
            @test memory.shared["engine_flags"]["laser_ready"] == true
        end,
    )
end

@testset "Memory: each agent gets back only its own turns" begin
    _across_restart(
        db -> begin
            memory = HybridMemorySystem(db)
            JLEngine.update_after_turn!(memory, "SparkByte", "hey spark", "hey", _turn_state())
            JLEngine.update_after_turn!(memory, "Slappy", "hey slappy", "yo", _turn_state())
        end,
        db -> begin
            memory = HybridMemorySystem(db)
            @test [t["user_message"] for t in _recent(memory, "SparkByte")] == ["hey spark"]
            @test [t["user_message"] for t in _recent(memory, "Slappy")] == ["hey slappy"]
        end,
    )
end

@testset "Memory: events and breadcrumbs come back after a restart" begin
    _across_restart(
        db -> begin
            memory = HybridMemorySystem(db)
            JLEngine.note_event!(memory, "SparkByte", "tool_forged", Dict("tool" => "kerf"))
            JLEngine.add_breadcrumb!(memory, "SparkByte", "Laser", "job", Dict("file" => "sign.svg"))
        end,
        db -> begin
            memory = HybridMemorySystem(db)
            @test memory.shared["recent_events"][1]["payload"]["tool"] == "kerf"
            @test JLEngine.get_breadcrumbs(memory; intent="laser")[1]["payload"]["file"] == "sign.svg"
        end,
    )
end

@testset "Memory: restored memory keeps growing and keeps its limit" begin
    _across_restart(
        db -> begin
            memory = HybridMemorySystem(db)
            foreach(n -> JLEngine.update_after_turn!(memory, "SparkByte", "turn $n", "ok", _turn_state()), 1:20)
        end,
        db -> begin
            memory = HybridMemorySystem(db)
            JLEngine.update_after_turn!(memory, "SparkByte", "turn 21", "ok", _turn_state())
            @test length(_recent(memory, "SparkByte")) == 20
            @test _recent(memory, "SparkByte")[end]["user_message"] == "turn 21"
            @test _recent(memory, "SparkByte")[1]["user_message"] == "turn 2"
        end,
    )
end

@testset "Memory: one damaged row never stops the engine or the other agents" begin
    _across_restart(
        db -> begin
            memory = HybridMemorySystem(db)
            JLEngine.update_after_turn!(memory, "SparkByte", "lost", "ok", _turn_state())
            JLEngine.update_after_turn!(memory, "Slappy", "kept", "ok", _turn_state())
            SQLite.execute(db, "UPDATE engine_memory SET data_json = '{broken' WHERE scope = 'agent:SparkByte'")
        end,
        db -> begin
            memory = @test_logs (:warn,) match_mode=:any HybridMemorySystem(db)
            @test isempty(_recent(memory, "SparkByte"))
            @test _recent(memory, "Slappy")[1]["user_message"] == "kept"
        end,
    )
end

@testset "Memory: a failed save warns but the turn still counts" begin
    mktempdir() do dir
        db = _memory_db(dir)
        memory = HybridMemorySystem(db)
        SQLite.execute(db, "DROP TABLE engine_memory")
        @test_logs (:warn,) match_mode=:any JLEngine.update_after_turn!(memory, "SparkByte", "still here", "ok", _turn_state())
        @test _recent(memory, "SparkByte")[1]["user_message"] == "still here"
        SQLite.close(db)
    end
end

@testset "Memory: the engine wakes up with what it had" begin
    _across_restart(
        db -> record_turn!(JLEngine._build_engine(_MEMORY_ROOT; db=db), "cut me a sign", "on it"),
        db -> begin
            snapshot = analyze_turn!(JLEngine._build_engine(_MEMORY_ROOT; db=db), "what was I asking for?")
            recent = snapshot["memory_context"]["agent_memory"]["recent_interactions"]
            @test [t["user_message"] for t in recent] == ["cut me a sign"]
        end,
    )
end
