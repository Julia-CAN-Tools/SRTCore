"""One server-side owner for all dashboard sessions of an experiment."""
mutable struct ExperimentCoordinator
    endpoints::Vector{EndpointConfig}
    clients::Dict{Symbol,TcpClient}
    config::ExperimentConfig
    lock::ReentrantLock
    status::Symbol
    id::Float64
    generation::Int
    sessions::Dict{Symbol,Tuple{Sockets.TCPSocket,Sockets.TCPSocket}}
    cancel::Bool
    closed::Bool
end

"""
Validate coordinated endpoint names, ports and timing and allocate one TCP client per
endpoint. Connections are established separately; start in Idle state.
"""
function ExperimentCoordinator(endpoints, config=ExperimentConfig())
    config.synchronized || throw(ArgumentError("named endpoints require coordination"))
    all(x -> isfinite(x) && x > 0, (config.timeout,config.duration,config.stale_after)) ||
        throw(ArgumentError("invalid experiment timing"))
    clients = Dict{Symbol,TcpClient}()
    ports = Set{Tuple{String,Int}}()
    isempty(endpoints) && throw(ArgumentError("missing endpoints"))
    for e in endpoints
        haskey(clients,e.name) && throw(ArgumentError("duplicate endpoint"))
        for port in (e.stream_port,e.param_port)
            1 <= port <= 65535 && !in((e.host,port),ports) ||
                throw(ArgumentError("invalid or duplicate port"))
            push!(ports,(e.host,port))
        end
        clients[e.name] = TcpClient(host=e.host,stream_port=e.stream_port,param_port=e.param_port)
    end
    ExperimentCoordinator(endpoints,clients,config,ReentrantLock(),:Idle,0,0,Dict(),false,false)
end

"""
Request asynchronous connection attempts for enabled client endpoints. Reuse active
connections and avoid duplicate in-flight attempts.
"""
function ensure_connected!(co::ExperimentCoordinator)
    co.closed && return
    for c in values(co.clients), side in (true,false)
        _request_connection!(c,side)
    end
end

"""
Return whether the endpoint has received telemetry within the coordinator's stale_after
interval in seconds.
"""
_fresh(co,c) = connection_health(c; stale_after=co.config.stale_after).fresh
"""Return whether every requested field exactly matches the latest telemetry value."""
_matches(c,fields) = all(get_latest(c,k) == v for (k,v) in fields)
"""
Return the current control and telemetry socket pair used to detect endpoint replacement.
"""
_session(c) = (c.param_sock,c.stream_sock)
"""
Return whether coordination is uncancelled and every endpoint remains fresh on its captured
socket pair.
"""
function _valid(co)
    !co.cancel && all(_fresh(co,c) && _session(c) == co.sessions[name]
                      for (name,c) in co.clients)
end

"""
Wait up to the configured timeout for predicate while monitoring endpoint freshness and
session identity. Return false on cancellation or invalidation.
"""
function _await(predicate,co)
    timedwait(() -> !_valid(co) || predicate(),co.config.timeout; pollint=0.01) == :ok &&
        _valid(co) && predicate()
end

# A stop is best effort on every reachable control socket, even if telemetry
# is down. Require a post-ack sample before considering output safe.
"""
Attempt stop commands in reverse endpoint order and wait for fresh post-ack stopped
telemetry. Return whether all endpoints confirmed; attempt every endpoint even after a
failure.
"""
function _stop_all!(co)
    confirmed = true
    for e in Iterators.reverse(co.endpoints)
        c = co.clients[e.name]
        previous = get_latest(c,"stop_cmd")
        sock = c.param_sock
        if isnothing(sock) || !send_command!(c,:stop; session=sock)
            confirmed = false
            continue
        end
        before = c.received_ns
        """
        Return whether a fresh post-ack sample confirms this endpoint's stopped predicates
        and running equals zero.
        """
        stopped() = _fresh(co,c) && c.received_ns > before &&
                    (isnothing(previous) || something(get_latest(c,"stop_cmd"),0.0) > previous) &&
                    get_latest(c,"running") == 0 && _matches(c,e.stopped_when)
        confirmed &= timedwait(stopped,co.config.timeout; pollint=0.01) == :ok
    end
    return confirmed
end

"""
Validate patches and duration, capture sessions, assign a new experiment ID and reset every
endpoint. Return true only after matching ready telemetry; then clear histories and advance
generation.
"""
function _prepare!(co,patches,duration)
    isfinite(duration) && duration > 0 || return false
    all(in(keys(co.clients)),keys(patches)) || return false
    all(c -> _fresh(co,c),values(co.clients)) || return false
    # Pin both sockets: reconnecting mid-transition must invalidate the preparation.
    co.sessions = Dict(name => _session(c) for (name,c) in co.clients)
    _valid(co) || return false
    id = maximum(c -> something(get_latest(c,"experiment_id"),NaN), values(co.clients))
    isinteger(id) && 0 <= id < maxintfloat() && co.id < maxintfloat() || return false
    co.id = max(id,co.id) + 1
    for e in co.endpoints
        c = co.clients[e.name]
        patch = Dict{String,Float64}(get(patches,e.name,Dict()))
        patch["requested_id"] = co.id
        patch["duration"] = duration
        _valid(co) && send_params!(c,patch;session=co.sessions[e.name][1]) || return false
    end
    for e in co.endpoints
        _valid(co) && send_command!(co.clients[e.name],:reset;
                                    session=co.sessions[e.name][1]) || return false
    end
    ready = _await(co) do
        all(co.endpoints) do e
            c = co.clients[e.name]
            _matches(c,("experiment_id"=>co.id,"duration"=>duration,"ready"=>1,
                        "running"=>0,"faulted"=>0)) && _matches(c,e.ready_when)
        end
    end
    ready || return false
    for c in values(co.clients)
        @lock c.lock for h in values(c.history)
            h.first = 1
            h.count = 0
        end
    end
    # Plot cursors use generation to discard traces from the previous experiment.
    co.generation += 1
    return true
end

"""
Return whether telemetry identifies this experiment as running and not faulted.
"""
_active(co,c) = _matches(c,("experiment_id"=>co.id,"running"=>1,"faulted"=>0))

"""
Start endpoints in configured order, requiring fresh active telemetry after each
acknowledgement. Return false if any peer faults or session changes.
"""
function _start!(co)
    for e in co.endpoints
        c = co.clients[e.name]
        _valid(co) && all(peer -> get_latest(peer,"faulted") != 1,values(co.clients)) &&
            send_command!(c,:start;session=co.sessions[e.name][1]) || return false
        _await(() -> _active(co,c),co) || return false
    end
    return _valid(co) && all(c -> _active(co,c),values(co.clients))
end

"""Serialize lifecycle transitions. A concurrent stop cancels pending startup."""
function coordinate!(co,command; patches=Dict(),duration=co.config.duration)
    command in (:start,:stop,:reset) || throw(ArgumentError("unknown lifecycle command"))
    command == :stop && (co.cancel = true)
    command != :stop && islocked(co.lock) && return false
    lock(co.lock) do
        co.closed && return false
        co.cancel = false
        co.status = :Stopping
        if !_stop_all!(co)
            co.status = :Unconfirmed
            return false
        end
        co.status = :Idle
        command == :stop && return true
        co.status = :Preparing
        try
            if _prepare!(co,patches,duration) && (command == :reset || _start!(co))
                co.status = command == :reset ? :Ready : :Running
                return true
            end
        catch err
            @warn "Experiment transition failed" exception=err
        end
        co.status = _stop_all!(co) ? :Faulted : :Unconfirmed
        return false
    end
end

# Independent of browser refresh and session lifetime. The first completed
# runtime ends the entire experiment even when simulation clocks drift.
"""
Check coordinator health independently of browser refresh. Stop all endpoints after
completion, session loss or fault, updating status to Finished, Faulted or Unconfirmed.
"""
function supervise!(co)
    islocked(co.lock) && return
    if co.status == :Unconfirmed
        lock(co.lock) do
            _stop_all!(co) && (co.status = :Faulted)
        end
    elseif co.status == :Ready
        _valid(co) && return
        lock(co.lock) do
            co.status = _stop_all!(co) ? :Faulted : :Unconfirmed
        end
    elseif co.status == :Running
        clients = values(co.clients)
        _valid(co) && all(c -> _active(co,c),clients) && return
        finished = _valid(co) && all(c -> _matches(c,("experiment_id"=>co.id,"faulted"=>0)),clients) &&
                   any(c -> get_latest(c,"experiment_state") == 3,clients)
        lock(co.lock) do
            co.status = !_stop_all!(co) ? :Unconfirmed : finished ? :Finished : :Faulted
        end
    end
end

"""
Close this bus attachment or client and release its owned resources. Shared-bus creators
invalidate and unlink their region; attachments do not retire the creator.
"""
function close!(co::ExperimentCoordinator)
    co.cancel = true
    lock(co.lock) do
        co.status in (:Running,:Unconfirmed) && _stop_all!(co)
        co.closed = true
        foreach(close!,values(co.clients))
    end
end
