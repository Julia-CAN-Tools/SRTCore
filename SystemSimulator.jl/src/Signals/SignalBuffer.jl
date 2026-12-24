"""
    SignalSchema

Ordered signal layout used by the runtime. Names are resolved to integer slots once during
setup; steady-state code should use the integer slots directly.
"""
struct SignalSchema
    names::Vector{String}
    index::Dict{String,Int}
end

"""
Return the schema of an existing buffer or construct an ordered name-to-slot schema. Name-
vector construction warns and keeps the first occurrence of duplicate names.
"""
function SignalSchema(names::Vector{String})
    ordered = String[]
    seen = Set{String}()
    for name in names
        if name in seen
            @warn "SignalSchema: duplicate signal name ignored" name
            continue
        end
        push!(ordered, name)
        push!(seen, name)
    end
    return SignalSchema(ordered, Dict(name => i for (i, name) in enumerate(ordered)))
end

"""
    SignalBuffer

Dense runtime signal storage. The runtime owns and moves raw `Vector{Float64}` payloads;
name-based lookup exists only for setup and non-hot-path helpers.
"""
mutable struct SignalBuffer
    schema::SignalSchema
    values::Vector{Float64}
end

"""
Allocate zeroed Float64 signal storage using the supplied schema, names, group or bus
handle. The schema fixes slot ordering.
"""
SignalBuffer(schema::SignalSchema) = SignalBuffer(schema, zeros(Float64, length(schema.names)))
"""
Allocate zeroed Float64 signal storage using the supplied schema, names, group or bus
handle. The schema fixes slot ordering.
"""
SignalBuffer(names::Vector{String}) = SignalBuffer(SignalSchema(names))

"""
    NamedSignalView <: AbstractDict{String,Float64}

Dictionary adapter over a `SignalBuffer`. Used only at API boundaries where slower
name-based access is still convenient (custom IO implementations, tests, debugging).
The core runtime uses integer slots on `SignalBuffer` directly.
"""
struct NamedSignalView <: AbstractDict{String,Float64}
    buffer::SignalBuffer
end

"""
Return the schema of an existing buffer or construct an ordered name-to-slot schema. Name-
vector construction warns and keeps the first occurrence of duplicate names.
"""
SignalSchema(buffer::SignalBuffer) = buffer.schema
"""
Return the schema's ordered name vector without copying it. Treat the returned vector as
immutable after binding.
"""
signal_names(schema::SignalSchema) = schema.names
"""
Return the schema's ordered name vector without copying it. Treat the returned vector as
immutable after binding.
"""
signal_names(buffer::SignalBuffer) = buffer.schema.names
"""
Resolve a signal name to its one-based slot; throw KeyError when absent. Cache the result
before entering a hot loop.
"""
signal_slot(schema::SignalSchema, name::AbstractString) = schema.index[String(name)]
"""
Resolve a signal name to its one-based slot; throw KeyError when absent. Cache the result
before entering a hot loop.
"""
signal_slot(buffer::SignalBuffer, name::AbstractString) = signal_slot(buffer.schema, name)

"""
Resolve a signal name to its one-based slot, returning zero when absent.
"""
function try_signal_slot(schema::SignalSchema, name::AbstractString)
    return get(schema.index, String(name), 0)
end

"""
Resolve a signal name to its one-based slot, returning zero when absent.
"""
try_signal_slot(buffer::SignalBuffer, name::AbstractString) = try_signal_slot(buffer.schema, name)

"""
Return the number of stored signal values or retained history samples.
"""
Base.length(buffer::SignalBuffer) = length(buffer.values)
"""
Return a signal value by slot/name, or a retained history value by chronological index. Name
and history lookups validate their bounds; signal integer slots are intended to be
prevalidated.
"""
Base.getindex(buffer::SignalBuffer, slot::Int) = (@inbounds buffer.values[slot])
"""
Store a value in the selected signal slot, converting storage to Float64, and return the
supplied value.
"""
function Base.setindex!(buffer::SignalBuffer, value, slot::Int)
    @inbounds buffer.values[slot] = Float64(value)
    return value
end
"""
Return a signal value by slot/name, or a retained history value by chronological index. Name
and history lookups validate their bounds; signal integer slots are intended to be
prevalidated.
"""
Base.getindex(buffer::SignalBuffer, name::AbstractString) = buffer.values[signal_slot(buffer, name)]
"""
Store a value in the selected signal slot, converting storage to Float64, and return the
supplied value.
"""
function Base.setindex!(buffer::SignalBuffer, value, name::AbstractString)
    buffer.values[signal_slot(buffer, name)] = Float64(value)
    return value
end

"""
Return a named signal value or the supplied default converted to Float64 when the name is absent.
"""
function Base.get(buffer::SignalBuffer, name::AbstractString, default)
    idx = try_signal_slot(buffer, name)
    return idx == 0 ? Float64(default) : buffer.values[idx]
end

"""
Fill all signal values with the supplied value converted to Float64 and return the buffer.
"""
function Base.fill!(buffer::SignalBuffer, value)
    fill!(buffer.values, Float64(value))
    return buffer
end

"""
Copy signal values into independent storage while retaining the same schema object.
"""
Base.copy(buffer::SignalBuffer) = SignalBuffer(buffer.schema, copy(buffer.values))

# NamedSignalView dictionary interface
"""
Return the number of stored signal values or retained history samples.
"""
Base.length(view::NamedSignalView) = length(view.buffer)
"""
Return the ordered signal names underlying this dictionary view without copying them.
"""
Base.keys(view::NamedSignalView) = signal_names(view.buffer)
"""
Return the underlying signal value vector; mutations affect the original buffer.
"""
Base.values(view::NamedSignalView) = view.buffer.values
"""
Return whether a signal name has a slot in the underlying buffer.
"""
Base.haskey(view::NamedSignalView, key::AbstractString) = try_signal_slot(view.buffer, key) > 0
"""
Return a signal value by slot/name, or a retained history value by chronological index. Name
and history lookups validate their bounds; signal integer slots are intended to be
prevalidated.
"""
Base.getindex(view::NamedSignalView, key::AbstractString) = view.buffer[key]
"""
Store a value in the selected signal slot, converting storage to Float64, and return the
supplied value.
"""
Base.setindex!(view::NamedSignalView, value, key::AbstractString) = (view.buffer[key] = value)

"""
Return a named signal value or the supplied default converted to Float64 when the name is absent.
"""
function Base.get(view::NamedSignalView, key::AbstractString, default)
    return get(view.buffer, key, default)
end

"""
Iterate named signal/value pairs in schema order; return nothing after the last slot.
"""
function Base.iterate(view::NamedSignalView, i::Int=1)
    i > length(view.buffer) && return nothing
    names = signal_names(view.buffer)
    return (names[i] => view.buffer.values[i], i + 1)
end

"""
    sync_values!(dest, src)

Fast bulk copy for matching `SignalBuffer`s.
"""
function sync_values!(dest::SignalBuffer, src::SignalBuffer)
    copyto!(dest.values, src.values)
    return dest
end

"""
    IndexPair

Pre-computed source-to-destination slot mapping.
"""
struct IndexPair
    src::Int
    dst::Int
end

"""
Resolve names present in both schemas into source/destination slot pairs. Omit names absent
from either schema; allocate this mapping during setup.
"""
function compute_index_pairs(
    src_schema::SignalSchema,
    dst_schema::SignalSchema,
    names::Vector{String},
)::Vector{IndexPair}
    pairs = IndexPair[]
    for name in names
        si = get(src_schema.index, name, 0)
        di = get(dst_schema.index, name, 0)
        si > 0 && di > 0 && push!(pairs, IndexPair(si, di))
    end
    return pairs
end

"""
Copy values through precomputed source/destination slot pairs without name lookup or
allocation. The caller must provide valid indices; return nothing.
"""
@inline function copy_by_pairs!(
    dst_values::AbstractVector{Float64},
    src_values::Vector{Float64},
    pairs::Vector{IndexPair},
)
    @inbounds for p in pairs
        dst_values[p.dst] = src_values[p.src]
    end
    return nothing
end
