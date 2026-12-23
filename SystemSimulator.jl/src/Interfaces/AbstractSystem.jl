abstract type AbstractSystem end

parameter_names(::AbstractSystem)::Vector{String} = String[]
monitor_parameter_names(system::AbstractSystem)::Vector{String} = parameter_names(system)

function initialize_parameters!(::AbstractSystem, _params)::Nothing
    return nothing
end

function bind!(::AbstractSystem, _runtime)::Nothing
    return nothing
end

function parameters_updated!(::AbstractSystem, _params)::Nothing
    return nothing
end

function control_step!(system::AbstractSystem, inputs, outputs, params, dt)
    error("control_step! not implemented for system type: $(typeof(system))")
end

"""Check a finite monitor candidate using only writable slots and immutable bindings.
The control task calls this once for a queued
candidate. Keep it bounded and allocation-free. Do not mutate the system.
"""
valid_monitor_parameters(::AbstractSystem, candidate) = true


# A simulated plant may explicitly choose safe replacement inputs when the
# peer is unavailable. Controllers default to invalid zero output.
fallback_inputs!(::AbstractSystem, inputs) = false
