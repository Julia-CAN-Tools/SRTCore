# SystemSimulator Agent Instructions

Follow the workspace `../AGENTS.md`. This is the deterministic runtime used by Phase 4 model adapters.

- Preserve the `AbstractSystem` hooks, signal namespacing,
  lifecycle behavior, logger ordering, and TCP handshake/frame ordering.
- Run runtimes with multiple Julia threads. Keep driver, logging and TCP work in
  independent services.
- Keep steady-state loops allocation-free: bind names to slots at setup,
  preallocate buffers, avoid closure-based locking, and do not log in hot paths.
- Run offline tick and transaction tests here. Use the independent services for local TCP regression tests.
- Verify with `julia --threads=auto --project=. test/runtests.jl`.
