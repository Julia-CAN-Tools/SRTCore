# SRTExperiments

Shared experiment orchestration above SystemSimulator, SRTCANGateway,
SRTLogger and SRTMonitor. Models, signal contracts, CAN catalogs and limits
remain in the application packages.

`experiment_clock(duration, dt; policy)` requires `:range` (Julia endpoint
range semantics) or `:floor` (floor(duration/dt)+1 samples).
`run_experiment` accepts an explicit clock, model factories, worker entry,
registry, catalogs, command limits and `can_dt`. It supports MIL, SIL and
in-memory offline CAN. Telemetry pairs state and command at each step;
logging retains the full history in memory and writes after successful completion.

`gateway_routes` and `run_gateway!` require role mapping, catalogs and limits.
`run_model!` accepts the application's runtime builder. Physical CAN and
actuation require separate authorization; offline results do not authorize them.

The examples expose `clock_policy` and `can_dt` in `simulate`, and `can_dt` in
`build_model`. Defaults preserve their existing clocks and 100 Hz CAN catalogs.
Changing `can_dt` requires a matching catalog; it does not retime CAN messages.
