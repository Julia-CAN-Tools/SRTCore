"""Run a Julia endpoint with a private startup configuration. No per-step
messages pass through this pipe. Stop the child if another worker fails."""
function run_endpoint(entry,config,stop)
    project = dirname(Base.active_project())
    cmd = `$(Base.julia_cmd()) --startup-file=no --threads=2 --project=$project -e $entry`
    # Serialize once so the child can attach to the configured bus on startup.
    child = mktemp() do _,io
        serialize(io,config)
        flush(io)
        seekstart(io)
        run(pipeline(cmd;stdin=io,stderr=stderr);wait=false)
    end
    try
        while process_running(child)
            stop() && error("controller interrupted or timed out")
            sleep(0.005)
        end
        success(child) || error("controller process failed")
    finally
        if process_running(child)
            kill(child)
            timedwait(() -> process_exited(child),2.) == :timed_out && kill(child,Base.SIGKILL)
        end
        wait(child)
    end
end
"""
Read the serialized startup configuration from standard input in a child
launched by `run_endpoint`. Call once at startup. Tick data travels over the
configured bus.
"""
endpoint_config() = deserialize(stdin)
