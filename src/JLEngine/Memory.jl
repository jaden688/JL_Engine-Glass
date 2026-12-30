mutable struct HybridMemorySystem
    shared::Dict{String, Any}
    agent_store::Dict{String, Dict{String, Any}}
    db::Union{Nothing, SQLite.DB}    # nothing: memory lasts only as long as the process
end

"""Working memory. Given a database, it starts from what was saved there and saves every change."""
function HybridMemorySystem(db::Union{Nothing, SQLite.DB}=nothing)
    memory = HybridMemorySystem(
        Dict{String, Any}(
            "last_active_agent" => nothing,
            "recent_events" => Any[],
            "engine_flags" => Dict{String, Any}(),
            "user_profile" => Dict{String, Any}(),
            "breadcrumbs" => Any[],
        ),
        Dict{String, Dict{String, Any}}(),
        db,
    )
    db === nothing || _restore_memory!(memory)
    return memory
end

"""One row for what the agents share, plus one row per agent."""
init_engine_memory_table!(db::SQLite.DB) = SQLite.execute(db,
    "CREATE TABLE IF NOT EXISTS engine_memory (scope TEXT PRIMARY KEY, data_json TEXT, updated_at TEXT)")

# Losing a save must never cost the user their turn, so failures warn and carry on.
function _save_memory!(memory::HybridMemorySystem, scope::AbstractString, data::AbstractDict)
    memory.db === nothing && return
    try
        SQLite.execute(memory.db, "INSERT OR REPLACE INTO engine_memory (scope, data_json, updated_at) VALUES (?, ?, ?)",
            (String(scope), JSON.json(data), string(now())))
    catch e
        @warn "Engine memory could not be saved" scope exception=(e, catch_backtrace())
    end
    return
end

_save_shared!(memory::HybridMemorySystem) = _save_memory!(memory, "shared", memory.shared)

function _restore_memory!(memory::HybridMemorySystem)
    rows = try
        [(String(row.scope), String(row.data_json)) for row in SQLite.DBInterface.execute(memory.db, "SELECT scope, data_json FROM engine_memory")]
    catch e
        @warn "Engine memory could not be read, starting fresh" exception=(e, catch_backtrace())
        return
    end
    for (scope, text) in rows
        try
            data = JSON.parse(text; dicttype=Dict{String, Any})
            merge!(scope == "shared" ? memory.shared : _ensure_agent!(memory, chopprefix(scope, "agent:")), data)
        catch e
            @warn "Skipped a damaged engine memory row" scope exception=(e, catch_backtrace())
        end
    end
    return
end

function _normalize_intent(value)
    value === nothing && return "general"
    normalized = lowercase(strip(String(value)))
    return isempty(normalized) ? "general" : normalized
end

function _ensure_agent!(memory::HybridMemorySystem, agent_id::AbstractString)
    haskey(memory.agent_store, agent_id) && return memory.agent_store[agent_id]
    memory.agent_store[agent_id] = Dict{String, Any}(
        "recent_interactions" => Any[],
        "mood" => "neutral",
        "notes" => Dict{String, Any}(),
        "dynamic_state" => Dict{String, Any}(),
    )
    return memory.agent_store[agent_id]
end

function get_context(memory::HybridMemorySystem, agent_id::AbstractString)
    agent_memory = _ensure_agent!(memory, agent_id)
    return Dict{String, Any}(
        "shared_memory" => memory.shared,
        "agent_memory" => agent_memory,
    )
end

function note_event!(memory::HybridMemorySystem, agent_id::AbstractString, event_type::AbstractString, payload::Union{Nothing, AbstractDict}=nothing)
    _ensure_agent!(memory, agent_id)
    events = memory.shared["recent_events"]
    push!(events, Dict{String, Any}("agent" => String(agent_id), "event_type" => String(event_type), "payload" => payload === nothing ? Dict{String, Any}() : Dict{String, Any}(string(key) => value for (key, value) in pairs(payload))))
    length(events) > 32 && deleteat!(events, 1:(length(events) - 32))
    _save_shared!(memory)
    return memory
end

function add_breadcrumb!(memory::HybridMemorySystem, agent_id::AbstractString, intent, kind::AbstractString, payload::Union{Nothing, AbstractDict}=nothing)
    _ensure_agent!(memory, agent_id)
    breadcrumbs = memory.shared["breadcrumbs"]
    push!(breadcrumbs, Dict{String, Any}(
        "agent" => String(agent_id),
        "intent" => _normalize_intent(intent),
        "kind" => String(kind),
        "payload" => payload === nothing ? Dict{String, Any}() : Dict{String, Any}(string(key) => value for (key, value) in pairs(payload)),
    ))
    length(breadcrumbs) > 200 && deleteat!(breadcrumbs, 1:(length(breadcrumbs) - 200))
    _save_shared!(memory)
    return memory
end

function get_breadcrumbs(memory::HybridMemorySystem; intent=nothing, limit::Integer=40)
    items = memory.shared["breadcrumbs"]
    filtered = intent === nothing ? items : [item for item in items if get(item, "intent", nothing) == _normalize_intent(intent)]
    limit <= 0 && return filtered
    start_index = max(1, length(filtered) - limit + 1)
    return filtered[start_index:end]
end

function get_intent_context(memory::HybridMemorySystem; intent=nothing, limit::Integer=24)
    return Dict{String, Any}(
        "intent" => _normalize_intent(intent),
        "breadcrumbs" => get_breadcrumbs(memory; intent=intent, limit=limit),
    )
end

function update_after_turn!(
    memory::HybridMemorySystem,
    agent_id::AbstractString,
    user_message::AbstractString,
    output::AbstractString,
    engine_state::AbstractDict,
)
    agent_memory = _ensure_agent!(memory, agent_id)
    interactions = agent_memory["recent_interactions"]
    push!(interactions, Dict{String, Any}(
        "user_message" => first(user_message, 400),
        "output" => first(output, 400),
        "engine_snapshot" => Dict{String, Any}(
            "gait" => get(engine_state, "gait", nothing),
            "rhythm" => get(engine_state, "rhythm", nothing),
            "aperture" => get(engine_state, "aperture_mode", nothing),
            "dynamic" => get(engine_state, "dynamic", nothing),
        ),
    ))
    length(interactions) > 20 && deleteat!(interactions, 1:(length(interactions) - 20))

    memory.shared["last_active_agent"] = String(agent_id)
    flags = get(engine_state, "flags", nothing)
    if flags isa AbstractDict
        merge!(memory.shared["engine_flags"], Dict{String, Any}(string(key) => value for (key, value) in pairs(flags)))
    end

    dynamic_state = get(engine_state, "dynamic", nothing)
    dynamic_state isa AbstractDict && (agent_memory["dynamic_state"] = Dict{String, Any}(string(key) => value for (key, value) in pairs(dynamic_state)))
    _save_memory!(memory, "agent:$(agent_id)", agent_memory)
    _save_shared!(memory)
    return memory
end
