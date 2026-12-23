using SystemSimulator

const registry = SignalRegistry([
    SignalGroup(:plant_state, :plant, ["x"], ["m"]),
    SignalGroup(:controller_command, :controller, ["v"], ["m/s"])
])

struct Feedback <: AbstractSystem end
function SystemSimulator.control_step!(::Feedback, x, v, p, dt)
    v[1] = -2 * x[1]
    nothing
end

function make_controller(bus, dt)
    rt = SimulationRuntime(Feedback(), bus, :controller,
                           (:plant_state,), :controller_command, dt)
    start = Request(bus.session, :controller, 1, :start)
    @assert submit!(rt, start) == :pending
    (k, t) -> tick!(rt, k, t)
end

function make_plant(bus, dt)
    state = bind_writer(bus, :plant_state, :plant)
    command = bind_reader(bus, :controller_command)
    x, v = SignalBuffer(state), SignalBuffer(command)
    x[1] = 1.0
    require_ok(publish!(state, x, 0, 0.0))
    function advance(k, t, next)
        result = read_snapshot!(v, command)
        require_ok(result.status)
        @assert result.metadata.step == k
        x[1] += (next - t) * v[1]
        publish!(state, x, k + 1, next)
    end
end

function experiment(mode)
    dt = 0.1
    clock = collect(0:dt:0.4)
    entry = "include(" * repr(@__FILE__) * "); worker(make_controller)"
    result = lockstep(registry, clock, dt, make_plant, make_controller,
                      entry; mode)
    @assert result.samples[1, :] ≈ 0.8 .^ (0:4)
    @assert result.samples[2, :] ≈ -2 .* result.samples[1, :]
    result.samples
end

if abspath(PROGRAM_FILE) == @__FILE__
    local_run = experiment(:mil)
    if "--sil" in ARGS
        @assert experiment(:sil) == local_run
    end
    display(local_run)
end
