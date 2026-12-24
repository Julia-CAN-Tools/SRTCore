# SRTExperiments

Shared experiment orchestration above SystemSimulator, SRTCANGateway,
SRTLogger and SRTMonitor. Models, signal contracts, CAN catalogs and limits
remain in the application packages.

`experiment_clock(duration, dt; policy)` requires `:range` (Julia endpoint
range semantics) or `:floor` (floor(duration/dt)+1 samples).
`run_experiment` accepts an explicit clock, model factories, worker entry,
registry, catalogs, command limits and `can_dt`. It supports MIL, SIL and
in-memory offline CAN. Build the native helper before all modes and start Julia with
`--threads=4`. Each successful controller release copies its actual input and
command into one native trace record. The relay maintains observer history.
A missing trace record fails the run. The logger drains history after success.
The finite clock counts successful controller updates and `releases` records
scheduler indices. Separate plant releases may repeat or skip commands.
A SIL child receives startup configuration once and runs independently.
Timeout is a wall-clock allowance added to the nominal trace duration.

`gateway_routes` and `run_gateway!` require role mapping, catalogs and limits.
`run_model!` accepts the application's runtime builder. Physical CAN and
actuation require separate authorization; offline results do not authorize them.

The examples expose `clock_policy` and `can_dt` in `simulate`, and `can_dt` in
`build_model`. Defaults preserve their existing clocks and 100 Hz CAN catalogs.
Changing `can_dt` requires a matching catalog; it does not retime CAN messages.
