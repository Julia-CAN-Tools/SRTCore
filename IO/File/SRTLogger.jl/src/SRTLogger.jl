"""
SRTLogger

Drain a SystemSimulator group's retained history to a numeric CSV and a
companion sequence index. Run the recorder on an independent history reader
outside the model tick so disk latency stays off the model execution path.
"""
module SRTLogger
using SystemSimulator
include("SRTCSVLogger.jl")
export record_history!, run_logger!

"""
    record_history!(reader, path, last_sequence; timeout=5.0)

Drain the reader's cursor toward last_sequence within timeout seconds. Open
path and its .index companion for replacement. The directory must already
exist and signal names must be CSV-safe. Return rows, dropped, invalid and
complete. Completion requires an exact final cursor and zero losses or
invalid records. Give each concurrent drain its own reader and destination.
"""
function record_history!(reader,path,last_sequence;timeout=5.)
    isfinite(timeout) && timeout > 0 && last_sequence >= 0 || throw(ArgumentError("drain limits"))
    drain_history!(reader,path,last_sequence;timeout,stop=()->false)
end

"""
    run_logger!(reader, path; stop=()->false)

Record one group using the same two-file format as record_history!. Check stop
when history is temporarily unavailable, so available records can be drained
before returning. A bus status outside the accepted history statuses also
ends the drain. Both files close when recording exits.
"""
function run_logger!(reader,path;stop=()->false)
    drain_history!(reader,path,nothing;timeout=Inf,stop)
end

"""
Drain valid history rows to CSV and record every consumed record in a companion .index file.
Return row, drop and invalid counts plus a completion flag. Always close the
CSV handle, including when the index cannot be opened.
"""
function drain_history!(reader,path,last_sequence;timeout,stop)
    # Reuse a single buffer. The history reader advances its own cursor.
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
                # Index invalid records too so the numeric CSV can omit their values.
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
