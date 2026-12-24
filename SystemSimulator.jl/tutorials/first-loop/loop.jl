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

mutable struct Cart <: AbstractSystem
    position::Float64
end
function SystemSimulator.fallback_inputs!(::Cart, v)
    v[1] = 0.0
    true
end
function SystemSimulator.control_step!(cart::Cart, v, x, p, dt)
    cart.position += dt * v[1]
    x[1] = cart.position
    nothing
end

function started(model, bus, owner, input, output)
    rt = SimulationRuntime(model, bus, owner, (input,), output, 0.02;
                           max_age_ns=100_000_000)
    start = Request(bus.session, owner, 1, :start)
    @assert submit!(rt, start) == :pending
    rt
end

function feedback(bus, done)
    rt = started(Feedback(), bus, :controller, :plant_state, :controller_command)
    count = Ref(0)
    function verify(rt, step, t)
        @assert rt.outputs[1] == -2 * rt.inputs[1]
        count[] += 1
    end
    SystemSimulator.run!(rt; stop=() -> done() || count[] == 25, on_sample=verify)
    @assert count[] == 25
end

function child()
    path, session = SystemSimulator.endpoint_config()
    bus = attach_control(path, registry, session)
    try
        feedback(bus, () -> false)
    finally
        close!(bus)
    end
end

function experiment(split)
    bus = ControlBus(registry)
    try
        cart = Cart(1.0)
        plant = started(cart, bus, :plant, :controller_command, :plant_state)
        deadline = monotonic_ns() + 30_000_000_000
        entry = "include(" * repr(@__FILE__) * "); child()"
        function controller(done)
            split || return feedback(bus, done)
            SystemSimulator.run_endpoint(entry, (bus.path, bus.session), done)
        end
        stats = run_control_workers!(bus, done -> SystemSimulator.run!(plant; stop=done),
                                     controller; stop=() -> monotonic_ns() > deadline)
        require_ok(stats.telemetry)
        @assert !plant.fault && abs(cart.position) < 1
        @assert all(iszero, stats.dropped)
        println("Final position (m) = ", cart.position)
    finally
        close!(bus)
    end
end

if abspath(PROGRAM_FILE) == @__FILE__
    experiment(false)
    "--sil" in ARGS && experiment(true)
end
