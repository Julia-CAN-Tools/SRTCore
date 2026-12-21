# Coordinated dashboards

Supply `AppConfig.endpoints` in startup order and set `endpoint` on each
`ParamDef` and `TraceDef`. Each trace reads its own endpoint's x signal.
Use `x_signal="elapsed"` for overlays aligned to experiment start. The
single-runtime port fields and immediate parameter updates still work when
the endpoint list is empty.

Named endpoints use synchronized lifecycle commands. Slider edits are staged
until Start or Reset. A duration parameter overrides `ExperimentConfig.duration`
for every endpoint. Use `ready_when` and `stopped_when` dictionaries for
application-specific signal checks. Stop runs in reverse order and continues
to the remaining endpoints even when confirmation fails.

The V2 schema must support writable `duration` and `requested_id`, commands
`reset`, `start`, `stop`, and lifecycle telemetry from SystemSimulator.
The coordinator checks acknowledgements, session continuity, receive age and
the shared ID. Server-side supervision ends a run on the first completion,
fault or stale endpoint. It cannot guarantee simultaneous starts, hard
deadlines or delivery to an unreachable endpoint.
