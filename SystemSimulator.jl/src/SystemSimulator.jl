module SystemSimulator

import CANInterface as CI
import CANUtils as CU
import Dates
import Sockets

include("Signals/SignalBuffer.jl")
include("Concurrency/StopSignal.jl")
include("Concurrency/SPSCQueue.jl")
include("Interfaces/AbstractSystem.jl")
include("Interfaces/AbstractIO.jl")
include("../../IO/File/SRTCSVLogger.jl")
include("../../IO/CAN/SRTCanAdapter.jl")
include("Runtime/Configuration.jl")
include("../../IO/TCP/SRTMonitorProtocol.jl")
include("../../IO/TCP/V2Protocol.jl")
include("../../IO/TCP/V2Server.jl")
include("../../IO/TCP/SRTMonitorServer.jl")
include("Runtime/Runtime.jl")
include("Runtime/DataFlow.jl")
include("Runtime/Loops.jl")
include("Lifecycle/SystemLifecycle.jl")

export AbstractSystem,
       AbstractIO,
       CanIO,
       SignalSchema,
       SignalBuffer,
       signal_names,
       signal_slot,
       try_signal_slot,
       IO_MODE_READWRITE,
       IO_MODE_READONLY,
       IO_MODE_WRITEONLY,
       IOConfig,
       MonitorConfig,
       SystemConfig,
       IOState,
       SystemRuntime,
       sample_period_seconds,
       is_read_enabled,
       is_write_enabled,
       StopSignal,
       request_stop!,
       stop_requested,
       cancel_stop!,
       Logger,
       global_key,
       build_keymap,
       raw_payload_type,
       read_raw,
       decode_raw!,
       encode_raw,
       encode_and_write!,
       write_raw,
       input_signal_names,
       output_signal_names,
       bind_io!,
       TcpMonitor,
       monitor_stats,
       parameter_names,
       monitor_parameter_names,
       initialize_parameters!,
       bind!,
       parameters_updated!,
       control_step!,
       SystemLifecycle,
       ExperimentState, bind_experiment!, fault_lifecycle!,
       LifecycleSlots,
       bind_lifecycle,
       update_lifecycle!,
       drain_logger!,
       start!,
       stop!

end # module SystemSimulator
