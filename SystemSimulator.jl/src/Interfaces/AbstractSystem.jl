"""
Base type for models driven by `SimulationRuntime`. Subtype it to store
model state and implement `control_step!`. Use the optional parameter
and binding hooks to prepare buffers and cache slot indices at setup.
"""
abstract type AbstractSystem end

"""
Return the model's ordered parameter names. The default has no parameters; override before
runtime binding.
"""
parameter_names(::AbstractSystem)::Vector{String} = String[]
"""
Return parameter names exposed for monitoring; by default use all model parameters.
"""
monitor_parameter_names(system::AbstractSystem)::Vector{String} = parameter_names(system)

"""
Initialize the runtime's parameter buffer during setup. The default hook leaves its zero
values unchanged.
"""
function initialize_parameters!(::AbstractSystem, _params)::Nothing
    return nothing
end

"""
Cache model-specific runtime slots and bindings during setup. The default hook does nothing;
avoid name lookup in subsequent control steps.
"""
function bind!(::AbstractSystem, _runtime)::Nothing
    return nothing
end

"""
Apply a validated candidate parameter buffer to model state at a tick boundary. The default
hook does nothing; implementations must keep work bounded.
"""
function parameters_updated!(::AbstractSystem, _params)::Nothing
    return nothing
end

"""
Advance the model by dt seconds using inputs and params, writing outputs in place. Subtypes
must implement this hook; the default throws.
"""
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
"""
Optionally fill safe replacement inputs when live peer data is unavailable. Return true only
when the supplied inputs are safe to execute; the default returns false.
"""
fallback_inputs!(::AbstractSystem, inputs) = false
