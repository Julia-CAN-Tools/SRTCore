module SRTLogger
using SystemSimulator
include("SRTCSVLogger.jl")
export record_history!, run_logger!

"""Drain a dedicated history cursor until the requested sequence or a deadline.
The caller owns the destination directory and runs this outside the model tick."""
function record_history!(reader,path,last_sequence;timeout=5.)
    isfinite(timeout) && timeout > 0 && last_sequence >= 0 || throw(ArgumentError("drain limits"))
    drain_history!(reader,path,last_sequence;timeout,stop=()->false)
end

"""Continuously drain one group until stopped or its shared region closes."""
function run_logger!(reader,path;stop=()->false)
    drain_history!(reader,path,nothing;timeout=Inf,stop)
end

"""
Drain valid history rows to CSV and record every consumed record in a companion .index file.
Return row, drop, invalid and completion counts; always close the CSV handle.
"""
function drain_history!(reader,path,last_sequence;timeout,stop)
    sample = SignalBuffer(reader)
    logger = Logger(path,1,signal_names(sample))
    dropped = invalid = rows = 0
    start = monotonic_ns()
    try
        writeheader(logger)
        open(path*".index","w") do index
            println(index,"session,sequence,step,time,valid,dropped")
            while (last_sequence === nothing || reader.cursor < last_sequence) &&
                  monotonic_ns()-start < timeout*1e9
                result = read_history!(sample,reader)
                if result.status in (NO_DATA,UNCHANGED,BUSY)
                    # Drain everything already available before honoring stop.
                    stop() && break
                    sleep(0.001)
                    continue
                end
                result.status in (SNAPSHOT_OK,INVALID) || break
                m = result.metadata
                dropped += result.dropped
                valid = result.status == SNAPSHOT_OK
                println(index,join((m.session_id,m.sequence,m.step,m.simulation_time,valid,result.dropped),","))
                if valid
                    writerow(logger,sample.values)
                    rows += 1
                else
                    invalid += 1
                end
            end
        end
    finally
        close(logger.filehandle)
    end
    (;rows,dropped,invalid,complete=(last_sequence === nothing ? stop() : reader.cursor==last_sequence) && dropped==0 && invalid==0)
end
end
