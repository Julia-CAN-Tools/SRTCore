"""
SRTMonitor

TCP service for publishing SystemSimulator snapshots and forwarding validated
V2 requests. One port offers telemetry, while a separate optional port
accepts commands. Socket tasks own network I/O. A service poller owns the
source reader and may delegate command application to a CommandClient.
"""
module SRTMonitor
import Sockets
using SystemSimulator
using SystemSimulator: StopSignal, stop_requested, SpscQueue, try_push!, try_pop!
include("../../SRTMonitorProtocol.jl")
include("../../V2Protocol.jl")
include("V2Server.jl")
include("SRTMonitorServer.jl")
export serve, forward!, stream!, close_monitor!, monitor_stats, run_monitor!

"""
Create a TCP monitor and start accept/read/write tasks for enabled ports. Return the
monitor; the caller must poll stream! or run_monitor! and eventually close_monitor!.
Ports set to zero are disabled. The default host restricts listeners to loopback.
Use one telemetry producer per monitor. batch_size=1 keeps the latest pending
frame. Larger batches use a bounded queue. parameters selects writable names
from the same telemetry schema.
"""
function serve(reader;host="127.0.0.1",in_port=0,out_port,parameters=String[],
               batch_size=1,queue_capacity=256,command_capacity=32,metadata=Dict(),
               options=(;batch_size,queue_capacity,command_capacity,metadata),kwargs...)
    mon = TcpMonitor(host,in_port,out_port,parameters,reader.schema.names;options,kwargs...)
    stop = StopSignal()
    if mon.in_server !== nothing
        push!(mon.tasks, Threads.@spawn _monitor_accept_loop!(mon,:in))
        push!(mon.tasks, Threads.@spawn monitor_reader_loop(mon,stop))
    end
    if mon.out_server !== nothing
        push!(mon.tasks, Threads.@spawn _monitor_accept_loop!(mon,:out))
        push!(mon.tasks, Threads.@spawn monitor_writer_loop(mon,stop))
    end
    mon
end

"""Forward one validated request on the service task. The owner returns a V2 status."""
function forward!(owner,mon)
    v = mon.v2
    request = try_pop!(v.requests)
    isnothing(request) && return false
    # The reply task observes this status after the service finishes forwarding.
    request.status[] = if request.session != v.session[]
        3
    else
        try
            status = owner(request)
            status in 1:6 ? status : 6
        catch
            6
        end
    end
    _wake_writer!(mon,v.reply_ready)
    true
end

"""
Forward one validated monitor request through CommandClient and wait up to timeout seconds
for its acknowledgement. Map the runtime result to a V2 reply status; return false if no
request is queued.
"""
function forward!(client::CommandClient,mon;timeout=1.)
    forward!(mon) do request
        op = request.op == 4 ? :parameters : SystemSimulator.OPERATIONS[request.op+1]
        entries = op == :parameters ? request.entries : ()
        status = issue!(client,op,entries)
        status == :pending && (status = wait_ack!(client,timeout))
        status == :applied ? 1 : status == :rejected ? 2 :
            status == :expired ? 4 : status == :full ? 5 : 6
    end
end

"""
Read one new snapshot into reusable storage and offer it to the current telemetry session
with decimation and averaging. Return a bus status; do not publish unchanged samples.
"""
function stream!(mon,reader,sample)
    session = mon.session[]
    session == 0 && return DISCONNECTED
    result = read_snapshot!(sample,reader)
    result.status == SNAPSHOT_OK || return result.status
    v = mon.v2
    # Reconnecting starts a fresh decimation and averaging window.
    if session != mon.last_session
        fill!(v.sums,0.)
        v.accumulated = 0
        mon.countdown = 0
        mon.last_session = session
    end
    eligible = mon.countdown == 0
    mon.countdown = eligible ? mon.stride-1 : mon.countdown-1
    frame = mon.frames[mon.producer]
    copyto!(frame,sample.values)
    m = result.metadata
    _publish_v2!(mon,v,frame,session,m.step,m.simulation_time,eligible)
    SNAPSHOT_OK
end


"""Poll one shared-memory group and optionally forward commands in a separate task."""
function run_monitor!(mon,reader;stop=()->false,period_ns=UInt64(10_000_000),client=nothing)
    sample = SignalBuffer(reader)
    stopped = Threads.Atomic{Bool}(false)
    """
    Return whether monitor polling should end because stop was requested, service cleanup
    began or the source bus disconnected.
    """
    done() = stopped[] || stop() || bus_status(reader.bus) != SNAPSHOT_OK
    # A command acknowledgement can take many model periods. Keep it off
    # the telemetry polling path, even inside the monitor process.
    control = client === nothing ? nothing : @async begin
        while !done()
            forward!(client,mon) || sleep(0.001)
        end
    end
    try
        run_periodic!(done,UInt64(period_ns)) do _,_
            stream!(mon,reader,sample)
        end
    finally
        stopped[] = true
        isnothing(control) || wait(control)
    end
end
end
