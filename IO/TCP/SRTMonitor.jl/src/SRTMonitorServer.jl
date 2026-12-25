"""
Own listening sockets, active and handshaking client sockets, and spawned
service tasks. The telemetry producer and writer exchange frame slots through
middle. Each socket direction has a lock for replacing or detaching clients.
"""
mutable struct TcpMonitor
    v2::V2Server
    in_server::Union{Sockets.TCPServer,Nothing}
    in_client::Union{Sockets.TCPSocket,Nothing}
    in_lock::ReentrantLock
    param_names::Vector{String}

    out_server::Union{Sockets.TCPServer,Nothing}
    out_client::Union{Sockets.TCPSocket,Nothing}
    out_lock::ReentrantLock
    out_names::Vector{String}
    session::Threads.Atomic{Int}
    next_session::Int
    frames::NTuple{3,Vector{Float64}}
    frame_sessions::Vector{Int}
    producer::Int
    middle::Threads.Atomic{Int}
    consumer::Int
    monitorflag::Base.AsyncCondition
    wake_lock::ReentrantLock

    stride::Int
    countdown::Int
    last_session::Int
    published::Threads.Atomic{Int}
    overwritten::Threads.Atomic{Int}
    disconnected::Threads.Atomic{Int}
    decimated::Threads.Atomic{Int}
    sent::Threads.Atomic{Int}

    tasks::Vector{Task}
    pending_in::Union{Nothing,Sockets.TCPSocket}
    pending_out::Union{Nothing,Sockets.TCPSocket}
    closed::Threads.Atomic{Bool}
end

"""
Validate monitor schema and sampling options, open enabled listening ports and allocate
transport buffers. Zero disables a direction; cleanup partially opened resources on failure.
"""
function TcpMonitor(
    host::AbstractString,
    in_port::Integer,
    out_port::Integer,
    param_names::Vector{String},
    out_names::Vector{String};
    stride::Int=1,
    period_ms::Int=1,
    params::SignalBuffer=SignalBuffer(param_names),
    options=(batch_size=1, queue_capacity=256, command_capacity=32, metadata=Dict()),
)
    stride > 0 && period_ms > 0 || throw(ArgumentError("invalid sampling interval"))
    _validate_names(param_names)
    all(in(out_names), param_names) || throw(ArgumentError("writable signal missing from schema"))
    v2 = _v2_server(options,period_ms,stride,out_names,param_names,params)
    h = String(host)
    in_srv = nothing
    out_srv = try
        if in_port > 0
            in_srv = Sockets.listen(Sockets.getaddrinfo(h), UInt16(in_port))
        end
        out_port > 0 ? Sockets.listen(Sockets.getaddrinfo(h), UInt16(out_port)) : nothing
    catch
        isnothing(in_srv) || close(in_srv)
        close(v2.reply_ready)
        rethrow()
    end

    n_out = length(out_names)
    return TcpMonitor(
        v2,
        in_srv, nothing, ReentrantLock(), copy(param_names),
        out_srv, nothing, ReentrantLock(), copy(out_names),
        Threads.Atomic{Int}(0), 0,
        ntuple(_ -> zeros(Float64, n_out), 3), zeros(Int, 3),
        1, Threads.Atomic{Int}(2), 3, Base.AsyncCondition(), ReentrantLock(),
        stride, 0, 0,
        Threads.Atomic{Int}(0), Threads.Atomic{Int}(0), Threads.Atomic{Int}(0),
        Threads.Atomic{Int}(0), Threads.Atomic{Int}(0),
        Task[], nothing, nothing, Threads.Atomic{Bool}(false),
    )
end

"""
Accept clients for one direction and complete their header before replacing the active
socket. Retire the previous connection and interrupt pending handshakes on shutdown.
"""
function _monitor_accept_loop!(mon::TcpMonitor, side::Symbol)
    server = side === :in ? mon.in_server : mon.out_server
    lck = side === :in ? mon.in_lock : mon.out_lock

    while !mon.closed[]
        new_sock = try
            Sockets.accept(server)
        catch
            mon.closed[] && return nothing
            sleep(0.01)
            continue
        end

        lock(lck)
        try
            if !mon.closed[]
                if side === :in
                    mon.pending_in = new_sock
                else
                    mon.pending_out = new_sock
                end
            end
        finally
            unlock(lck)
        end

        # Commit the replacement socket only after its header is ready.
        session_id = max(UInt64(1),rand(UInt64))
        ready = false
        try
            if !mon.closed[]
                _write_v2_header(new_sock, side === :in ? 1 : 2, session_id,
                                 length(mon.out_names), mon.v2.metadata)
                ready = true
            end
        catch err
            err isa Base.IOError || err isa EOFError || rethrow()
        finally
            detached = new_sock
            lock(lck)
            try
                if side === :in
                    mon.pending_in = nothing
                    if ready && !mon.closed[]
                        detached, mon.in_client = mon.in_client, new_sock
                        mon.v2.session[] = session_id
                    end
                else
                    mon.pending_out = nothing
                    if ready && !mon.closed[]
                        detached, mon.out_client = mon.out_client, new_sock
                        mon.next_session += 1
                        mon.session[] = mon.next_session
                    end
                end
            finally
                unlock(lck)
            end
            if side === :in && ready
                _wake_session!(mon,mon.v2)
            end
            isnothing(detached) || _interrupt_socket!(detached)
        end
    end
    return nothing
end

"""
Detach failed only if it is still the active socket for side, preserving a newer replacement
connection. Retire the session and interrupt blocked socket operations.
"""
function _monitor_disconnect!(mon::TcpMonitor, side::Symbol, failed)
    lck = side === :in ? mon.in_lock : mon.out_lock
    lock(lck)
    try
        if side === :in
            mon.in_client === failed || return
            mon.in_client = nothing
            mon.v2.session[] = 0
        else
            mon.out_client === failed || return
            mon.out_client = nothing
            mon.session[] = 0
        end
    finally
        unlock(lck)
    end
    if side === :in
        _wake_session!(mon,mon.v2)
    end
    _interrupt_socket!(failed)
end

"""
Read validated commands from the current control session until stopped or closed. Disconnect
failed sessions and wait for a replacement.
"""
function monitor_reader_loop(mon::TcpMonitor, stop_signal::StopSignal)
    @info "Monitor reader started" params = mon.param_names
    while !mon.closed[] && !stop_requested(stop_signal)
        sock, session = @lock mon.in_lock begin
            mon.in_client, mon.v2.session[]
        end
        if sock === nothing
            sleep(0.01)
            continue
        end

        try
            _read_v2_session!(mon,sock,session)
        catch err
            _monitor_disconnect!(mon, :in, sock)
            err isa InterruptException && rethrow()
        end
    end

    @info "Monitor reader exiting"
    return nothing
end

"""Read independent cumulative counters outside the control loop."""
function monitor_stats(mon::TcpMonitor)
    stats = (; published=mon.published[], overwritten=mon.overwritten[],
            disconnected=mon.disconnected[], decimated=mon.decimated[], sent=mon.sent[])
    return (; stats..., dropped=mon.v2.ring.dropped[], queue_full=mon.v2.requests.dropped[])
end

# Slots 1..3 use the low two bits. The single producer sets the fresh
# bit, and only the single consumer clears it. Both exchanges acquire
# the returned buffer and release all stores to the relinquished buffer.
const _FRESH = 4
const _SLOT = 3

# Session changes can interrupt an old reply task waiting for a control
# step. They never take the producer's lock or suppress a telemetry wake.
"""
Wake pending reply waiters under the session shutdown lock. Never acquire the telemetry
producer lock.
"""
function _wake_session!(mon,v)
    @lock v.session_lock begin
        mon.closed[] || ccall(:uv_async_send, Cint, (Ptr{Cvoid},), v.reply_ready)
    end
    return nothing
end

"""
Attempt a nonblocking libuv wake while protecting the async handle from shutdown. Skip the
wake when the shutdown lock is busy.
"""
function _wake_writer!(mon, flag=mon.monitorflag)
    # Only shutdown competes for this lock. Protect the libuv handle until
    # the nonblocking send completes.
    trylock(mon.wake_lock) || return nothing
    try
        if !mon.closed[]
            ccall(:uv_async_send, Cint, (Ptr{Cvoid},), flag)
        end
    finally
        unlock(mon.wake_lock)
    end
    return nothing
end

"""
Exchange producer and middle triple-buffer slots atomically, tagging the frame's session.
Count overwritten unread frames and wake on the first fresh publication.
"""
function _publish_frame!(mon, session)
    mon.frame_sessions[mon.producer] = session
    old = Threads.atomic_xchg!(mon.middle, mon.producer | _FRESH)
    mon.producer = old & _SLOT
    mon.published[] += 1
    if old & _FRESH == 0
        _wake_writer!(mon)
    else
        mon.overwritten[] += 1
    end
    return nothing
end

"""
Acquire a fresh triple-buffer frame for the single consumer. Return false when none is pending.
"""
function _take_frame!(mon)
    mon.middle[] & _FRESH == 0 && return false
    old = Threads.atomic_xchg!(mon.middle, mon.consumer)
    mon.consumer = old & _SLOT
    return true
end

"""
Wait for telemetry wakes and send current-session frames or batches until stopped. Socket
failure retires that client; transport work stays off the producer path.
"""
function monitor_writer_loop(mon::TcpMonitor, stop_signal::StopSignal)
    v = mon.v2
    batched = v.batch > 1
    payload = batched ? zeros(length(mon.out_names)*v.batch) : Float64[]
    @info "Monitor writer started" signals = length(mon.out_names)
    while !mon.closed[] && !stop_requested(stop_signal)
        try
            wait(mon.monitorflag)
        catch err
            mon.closed[] && break
            rethrow()
        end
        (mon.closed[] || stop_requested(stop_signal)) && break
        if batched
            _send_batches!(mon,v,payload)
            continue
        end
        _take_frame!(mon) || continue
        sock = @lock mon.out_lock begin
            mon.frame_sessions[mon.consumer] == mon.session[] ? mon.out_client : nothing
        end
        sock === nothing && continue

        frame = mon.frames[mon.consumer]
        frame .= htol.(frame)
        try
            _write_batch(sock,v.steps[mon.consumer],v.times[mon.consumer],1,frame)
            mon.sent[] += 1
        catch
            _monitor_disconnect!(mon, :out, sock)
        end
    end

    @info "Monitor writer exiting"
    return nothing
end

"""
Mark the monitor closed, close listeners and wake handles, interrupt active/pending sockets
and join service tasks. Return nothing after shutdown completes.
"""
function close_monitor!(mon::TcpMonitor)
    Threads.atomic_xchg!(mon.closed, true)
    @lock mon.wake_lock begin
        close(mon.monitorflag)
        @lock mon.v2.session_lock close(mon.v2.reply_ready)
    end
    for server in (mon.in_server, mon.out_server)
        isnothing(server) || close(server)
    end
    # Detach under the connection locks, then interrupt sockets outside them.
    incoming = @lock mon.in_lock begin
        sockets = (mon.in_client, mon.pending_in)
        mon.in_client = mon.pending_in = nothing
        mon.v2.session[] = 0
        sockets
    end
    outgoing = @lock mon.out_lock begin
        sockets = (mon.out_client, mon.pending_out)
        mon.session[] = 0
        mon.out_client = mon.pending_out = nothing
        sockets
    end
    for sock in (incoming..., outgoing...)
        isnothing(sock) || _interrupt_socket!(sock)
    end
    foreach(wait, mon.tasks)
    return nothing
end
