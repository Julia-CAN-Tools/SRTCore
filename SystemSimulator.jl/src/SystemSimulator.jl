"""
Run models that exchange named signals through a bus. Follow the source in
include order to see how schemas map names to slots, how buses publish
snapshots, and how the runtime calls model hooks on each tick. The worked
cart example is in `tutorials/first-loop/guide.typ`. The native protocol
walkthrough is in `deps/native-ipc-tutorial/tutorial.typ`.
"""
module SystemSimulator

using Mmap
using Serialization

# Signal contracts, buffers and the local backend form the shared foundation.
include("Signals/SignalBuffer.jl")
include("Signals/StopSignal.jl")
include("Signals/SPSCQueue.jl")
include("Signals/Signals.jl")
include("Signals/Commands.jl")

# The shared-memory backend extends the same bus functions.
include("Communication/SharedMemoryBus.jl")
include("Communication/ControlBus.jl")

# Model hooks and lifecycle must be defined before the runtime.
include("Interfaces/AbstractSystem.jl")
include("Lifecycle/SystemLifecycle.jl")
include("Runtime/SimulationRuntime.jl")
include("Runtime/RemoteControl.jl")
include("Runtime/Periodic.jl")
include("Runtime/Process.jl")

export require_ok, run_control_workers!
"""
Return `nothing` for `SNAPSHOT_OK` and throw with the status otherwise.
Use at a boundary where the caller requires a successful bus operation.
"""
require_ok(status) = status == SNAPSHOT_OK ? nothing : error("experiment failed: $status")

export AbstractSystem, parameter_names, initialize_parameters!, bind!,
       parameters_updated!, control_step!, fallback_inputs!, SystemLifecycle, ExperimentState,
       fault_lifecycle!, LifecycleSlots, bind_lifecycle, update_lifecycle!

end
