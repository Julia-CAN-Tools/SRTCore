#!/usr/bin/env bash
# Run from the sibling checkout. No SocketCAN interfaces are opened.
set -euo pipefail
cd "$(dirname "$0")"
julia --startup-file=no SystemSimulator.jl/deps/build.jl
julia --startup-file=no --project=SystemSimulator.jl SystemSimulator.jl/tutorials/first-loop/check.jl
julia --startup-file=no --threads=4 --project=SystemSimulator.jl SystemSimulator.jl/tutorials/first-loop/loop.jl --sil
projects=(
  SystemSimulator.jl
  IO/CAN/SRTCANGateway.jl IO/File/SRTLogger.jl IO/TCP/SRTMonitor.jl
  ../DroneExample/DroneExperiment.jl ../AcrobotExample/AcrobotExperiment.jl
)
for project in "${projects[@]}"; do
    printf '\nTesting %s\n' "$project"
    if [[ $project == *Experiment.jl ]]; then
        # Load the local shared package first on a cold Julia depot.
        julia --startup-file=no --project="$project" -e 'using SRTExperiments'
    fi
    julia --startup-file=no --threads=4 --project="$project" "$project/test/runtests.jl"
done
julia --startup-file=no --project=SystemSimulator.jl SystemSimulator.jl/benchmark/exchange.jl
