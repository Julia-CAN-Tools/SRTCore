"""
TCP client for SystemSimulator TcpMonitor binary protocol.

Connects to a Julia SystemSimulator runtime over two TCP ports:
  - stream port: receives all simulator data (inputs, outputs, params)
  - param port: sends tunable parameter updates

Both sockets use SRT2 session headers. Telemetry arrives in batches and
control requests receive acknowledgements keyed by session and request ID.
"""

"""Fixed-capacity signal history with monotonically increasing sample sequence."""
mutable struct HistoryBuffer <: AbstractVector{Float64}
    data::Vector{Float64}
    first::Int
    count::Int
    total::UInt64
end

"""
Allocate bounded chronological history storage with positive capacity, initially empty.
"""
HistoryBuffer(capacity::Int) = begin
    capacity > 0 || throw(ArgumentError("history capacity must be positive"))
    HistoryBuffer(Vector{Float64}(undef, capacity), 1, 0, UInt64(0))
end

"""
Declare linear indexing for the chronological history vector interface.
"""
Base.IndexStyle(::Type{HistoryBuffer}) = IndexLinear()
"""
Return the one-dimensional shape of currently retained history.
"""
Base.size(history::HistoryBuffer) = (history.count,)
"""
Return the number of stored signal values or retained history samples.
"""
Base.length(history::HistoryBuffer) = history.count

"""
Return a signal value by slot/name, or a retained history value by chronological index. Name
and history lookups validate their bounds; signal integer slots are intended to be
prevalidated.
"""
function Base.getindex(history::HistoryBuffer, index::Int)
    checkbounds(history, index)
    physical = mod1(history.first + index - 1, length(history.data))
    return @inbounds history.data[physical]
end

"""
Append a Float64 history value, overwriting the oldest retained value when full. Advance the
lifetime sample counter and return the history buffer.
"""
function Base.push!(history::HistoryBuffer, value::Float64)
    capacity = length(history.data)
    if history.count < capacity
        physical = mod1(history.first + history.count, capacity)
        @inbounds history.data[physical] = value
        history.count += 1
    else
        @inbounds history.data[history.first] = value
        history.first = mod1(history.first + 1, capacity)
    end
    history.total += UInt64(1)
    return history
end

struct PendingConnection
    sock::Sockets.TCPSocket
    task::Task
end

mutable struct TcpClient
    host::String
    stream_port::Int
    param_port::Int
    telemetry::Union{V2Connection,Nothing}
    control::Union{V2Connection,Nothing}

    signal_names::Vector{String}
    param_names::Vector{String}

    # History: ring buffer via Vector + manual truncation
    history::Dict{String, HistoryBuffer}
    maxlen::Int
    lock::ReentrantLock
    running::Bool
    received_ns::UInt64

    stream_sock::Union{Sockets.TCPSocket, Nothing}
    param_sock::Union{Sockets.TCPSocket, Nothing}
    pending::Dict{Bool,PendingConnection}
    send_lock::ReentrantLock
    param_task::Union{Task,Nothing}
    reader_task::Union{Task, Nothing}
end

"""
Allocate client connection state and bounded signal histories. Configure zero ports to
disable a direction; connection attempts happen separately.
"""
function TcpClient(; host="localhost", stream_port=9101, param_port=9100, maxlen=3000)
    return TcpClient(
        host, stream_port, param_port, nothing, nothing,
        String[], String[],
        Dict{String,HistoryBuffer}(), maxlen,
        ReentrantLock(), false, 0,
        nothing, nothing, Dict{Bool,PendingConnection}(), ReentrantLock(), nothing, nothing,
    )
end

"""
Request a telemetry connection asynchronously and return the current stream socket when available.
"""
function connect_stream!(client::TcpClient)
    _connect_side!(client, false)
    return nothing
end

"""
Request a control connection asynchronously and return the current parameter socket when available.
"""
function connect_params!(client::TcpClient)
    _connect_side!(client, true)
    return nothing
end

# Reserve a socket synchronously, before scheduling network work. A queued
# submission or connector can therefore never silently follow a reconnect.
"""
Return an active socket or schedule one connection attempt for the selected direction.
Return nothing while disabled, closed or connecting.
"""
function _request_connection!(client, parameters)
    port = parameters ? client.param_port : client.stream_port
    port == 0 && return nothing
    @lock client.lock begin
        current = parameters ? client.param_sock : client.stream_sock
        current !== nothing && isopen(current) && return current
        haskey(client.pending, parameters) && return client.pending[parameters].sock
        sock = Sockets.TCPSocket()
        task = @async _handshake!(client, parameters, port, sock)
        client.pending[parameters] = PendingConnection(sock, task)
        return sock
    end
end

"""
Attempt a TCP connection for one direction, then perform its handshake. Clear connecting
state on completion and retire failed sockets.
"""
function _connect_side!(client, parameters)
    sock = _request_connection!(client, parameters)
    isnothing(sock) && return false
    pending = @lock client.lock get(client.pending, parameters, nothing)
    if pending !== nothing && pending.sock === sock
        wait(pending.task)
    end
    return @lock client.lock (parameters ? client.param_sock : client.stream_sock) === sock
end

"""
Validate a candidate socket's V2 schema and install it only if the client still expects that
connection. Start the corresponding reader task and retire obsolete sockets.
"""
function _handshake!(client, parameters, port, sock)
    installed = false
    try
        Sockets.connect(sock, client.host, port)
        v = _v2_handshake(sock,parameters)
        names = v.names
        @lock client.lock begin
            haskey(client.pending, parameters) && client.pending[parameters].sock === sock || return false
            if parameters
                client.control = v
                client.param_names = String[f["name"] for f in v.metadata["signals"] if f["writable"]]
                client.param_sock = sock
                client.param_task = @async _watch_params!(client, sock, v)
            else
                if isnothing(client.telemetry) || v.schema != client.telemetry.schema
                    client.history = Dict(name => HistoryBuffer(client.maxlen) for name in names)
                end
                client.telemetry = v
                client.received_ns = 0
                client.signal_names = copy(names)
                client.stream_sock = sock
                client.running = true
                client.reader_task = @async _reader_loop!(client, sock, v)
            end
            installed = true
        end
    catch err
        @debug "Monitor connection failed" port exception=err
    finally
        @lock client.lock begin
            if haskey(client.pending, parameters) && client.pending[parameters].sock === sock
                delete!(client.pending, parameters)
            end
        end
        installed || close(sock)
    end
    return installed
end

"""A missing parameter endpoint must not prevent telemetry updates."""
function ensure_connected!(client::TcpClient)
    _request_connection!(client, true)
    return _connect_side!(client, false)
end

"""
Watch acknowledgements for a control socket and detach that socket on failure without
removing a newer replacement.
"""
function _watch_params!(client, sock, v)
    try
        _watch_replies!(sock,v)
    catch err
        @debug "Parameter connection ended" exception=err
    finally
        close(v.replies)
        @lock client.lock begin
            client.param_sock === sock && (client.param_sock = nothing)
        end
        close(sock)
    end
end

"""
Read telemetry batches, update bounded histories and track missing steps under the client
lock. Detach the failing socket on malformed or disconnected input.
"""
function _reader_loop!(client::TcpClient, sock, v::V2Connection)
    names = v.names
    n = length(names)
    frame = Vector{Float64}(undef, n * v.batch)
    try
        while true
            step, time, count = _read_batch!(sock,v,frame)
            @lock client.lock begin
                client.stream_sock === sock || return
                if !isnothing(v.expected) && step > v.expected
                    v.gaps += 1
                end
                client.received_ns = time_ns()
                v.last_time = time + (count-1)*v.stride*(v.metadata["period_ms"]/1000)
                v.expected = step + UInt64(count*v.stride)
                for row in 0:count-1, (i,name) in enumerate(names)
                    push!(client.history[name], ltoh(frame[row*n+i]))
                end
            end
        end
    catch err
        @debug "Stream connection ended" exception=err
    finally
        @lock client.lock begin
            if client.stream_sock === sock
                client.running = false
                client.stream_sock = nothing
            end
        end
        close(sock)
    end
end

"""Send one acknowledged parameter patch in the selected session."""
function send_params!(client::TcpClient, params::Dict{String,Float64};
                      session=_request_connection!(client, true))
    return _submit!(client,params,session,0)
end

"""
Serialize one control submission under the send lock against the expected socket. Return
false if the session changed or the V2 operation was not applied.
"""
function _submit!(client,params,session,op)
    lock(client.send_lock) do
        isnothing(session) && return false
        pending = @lock client.lock get(client.pending, true, nothing)
        if pending !== nothing && pending.sock === session
            wait(pending.task)
        end
        return _send_v2!(client,session,params,op)
    end
end

"""Return a copy of the history buffer for a signal."""
function get_history(client::TcpClient, name::String)
    lock(client.lock) do
        buf = get(client.history, name, nothing)
        buf === nothing && return Float64[]
        return collect(buf)
    end
end

"""
    get_history_since(client, name, cursor) -> (samples, next_cursor)

Return only samples appended after `cursor`. If the cursor predates the retained
ring-buffer window, return the complete retained window.
"""
function get_history_since(client::TcpClient, name::String, cursor::UInt64)
    lock(client.lock) do
        history = get(client.history, name, nothing)
        history === nothing && return Float64[], cursor

        retained_start = history.total - UInt64(history.count)
        effective_cursor = cursor > history.total ? retained_start : max(cursor, retained_start)
        new_count = Int(history.total - effective_cursor)
        new_count == 0 && return Float64[], history.total

        first_logical = history.count - new_count + 1
        samples = Vector{Float64}(undef, new_count)
        for output_index in eachindex(samples)
            samples[output_index] = history[first_logical + output_index - 1]
        end
        return samples, history.total
    end
end

"""Return the latest value of a signal, or nothing."""
function get_latest(client::TcpClient, name::String)
    lock(client.lock) do
        buf = get(client.history, name, nothing)
        (buf === nothing || isempty(buf)) && return nothing
        return buf[end]
    end
end

"""Close all connections and stop the reader task."""
function close!(client::TcpClient)
    sockets, tasks = @lock client.lock begin
        pending = collect(values(client.pending))
        sockets = (client.stream_sock, client.param_sock, (p.sock for p in pending)...)
        empty!(client.pending)
        client.running = false
        client.stream_sock = client.param_sock = nothing
        sockets, (client.reader_task, client.param_task, (p.task for p in pending)...)
    end
    for sock in sockets
        isnothing(sock) || _interrupt_socket!(sock)
    end
    for task in tasks
        isnothing(task) || wait(task)
    end
    return nothing
end

"""Local monotonic receive age, independent of the simulator clock."""
function connection_health(client::TcpClient; stale_after=1.0)
    @lock client.lock begin
        connected = !isnothing(client.param_sock) && isopen(client.param_sock) &&
                    !isnothing(client.stream_sock) && isopen(client.stream_sock) &&
                    client.control.schema == client.telemetry.schema
        age = client.received_ns == 0 ? Inf : (time_ns() - client.received_ns) / 1e9
        return (; connected, age, fresh=connected && age <= stale_after)
    end
end
