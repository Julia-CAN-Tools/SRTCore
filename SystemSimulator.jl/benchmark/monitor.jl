# Run with four threads from SystemSimulator.jl. All TCP traffic is loopback.
using Sockets
import SystemSimulator as SS
import CANInterface as CI
import CANUtils as CU
import J1939Parser as CP
include("../test/support/MockIO.jl")

const PERIOD = 1_000_000
const N = 3000
const WARM = 1000
const HOST = ip"127.0.0.1"

function stats(samples)
    a = sort(samples)
    return Tuple(a[ceil(Int, p * length(a))] for p in (0.5, 0.99, 0.999, 1))
end

function cycle!(r)
    SS.apply_monitor_params!(r)
    SS.gather_inputs!(r.inputs, r.io_states)
    SS.control_step!(r.system, r.inputs, r.outputs, r.params, r.dt_seconds)
    SS.split_outputs!(r.outputs, r.io_states)
    SS.push_logger_snapshot!(r)
    SS.publish_monitor_snapshot!(r)
    r.timestamp += r.dt_seconds
    r.step_count[] += 1
end

function measure(r, n)
    duration, jitter, bytes = zeros(Int,n), zeros(Int,n), zeros(Int,n)
    last = time_ns()
    for i in 1:n
        start = time_ns()
        jitter[i] = abs(Int(start - last) - PERIOD)
        last = start
        bytes[i] = @allocated cycle!(r)
        duration[i] = time_ns() - start
        while time_ns() - start < PERIOD
            GC.safepoint()
        end
    end
    return duration, jitter[2:end], bytes
end

function trial(mode)
    listener = listen(HOST, 0)
    port = Int(getsockname(listener)[2])
    close(listener)
    cfg = mode == :disabled ? nothing : SS.MonitorConfig(string(HOST), 0, port)
    io = MockIO(["Speed"; string.("x", 1:252)], ["Command"])
    r = SS.SystemRuntime(SS.SystemConfig(1, [SS.IOConfig(:io, io, 32)], tempname(), cfg),
                         SS.StopSignal(), EchoSystem())
    logger = Threads.@spawn SS.logger_loop(r.stop_signal, r.logger)
    mon = r.monitor
    peer = reader = nothing
    if mon !== nothing
        push!(mon.tasks, Threads.@spawn SS._monitor_accept_loop!(mon, :out))
        push!(mon.tasks, Threads.@spawn SS.monitor_writer_loop(mon, r.stop_signal))
        if mode != :idle
            peer = connect(HOST, port)
            @assert SS._read_v2_header(peer,false)[3] == 256
            if mode == :stream
                reader = Threads.@spawn begin
                    frame = zeros(UInt8,24 + 8*256)
                    try
                        while true
                            read!(peer, frame)
                        end
                    catch e
                        e isa EOFError || rethrow()
                    end
                end
            end
        end
    end
    try
        measure(r, WARM)
        elapsed = @elapsed d,j,b = measure(r, N)
        println(mode," seconds=",round(elapsed,digits=3)," cycle_ns=",stats(d),
                " jitter_ns=",stats(j)," misses=",count(>=(PERIOD),d)," bytes=",stats(b))
    finally
        SS.request_stop!(r.stop_signal)
        notify(r.logger.flushflag)
        isnothing(mon) || SS.close_monitor!(mon)
        isnothing(reader) || wait(reader)
        isnothing(peer) || close(peer)
        wait(logger)
        close(r.logger.filehandle)
        rm(r.logger.filepath)
    end
end

println(VERSION," ",gethostname()," ",Sys.CPU_NAME," threads=",Threads.nthreads(),
        " period_ns=",PERIOD," warm=",WARM," cycles=",N)
foreach(trial, (:disabled, :idle, :stream, :stalled))

function sample_ns(f)
    for _ in 1:1000
        f()
    end
    samples = zeros(Int, 5000)
    for i in eachindex(samples)
        t = time_ns()
        f()
        samples[i] = time_ns() - t
    end
    return stats(samples)
end

function operations()
    srv = listen(HOST, 0)
    peer = connect(getsockname(srv)...)
    sock = accept(srv)
    frame = htol.(collect(1.0:256.0))
    bytes = zeros(UInt8, sizeof(frame))
    reader = Threads.@spawn begin
        received = similar(frame)
        for _ in 1:12000
            read!(peer, received)
            @assert received == frame
        end
    end
    println("copy_write_ns=", sample_ns() do
        GC.@preserve frame bytes begin
            unsafe_copyto!(pointer(bytes), Ptr{UInt8}(pointer(frame)), length(bytes))
            unsafe_write(sock, pointer(bytes), UInt(length(bytes)))
        end
        flush(sock)
    end)
    println("direct_write_ns=", sample_ns() do
        write(sock, frame)
        flush(sock)
    end)
    wait(reader)
    foreach(close, (sock,peer,srv))

    mon = SS.TcpMonitor(string(HOST), 0, 0, String[], ["x"])
    println("wake_enqueue_ns=",sample_ns(() -> SS._wake_writer!(mon)))
    SS.close_monitor!(mon)
end
operations()
