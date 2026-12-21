function gather_inputs!(inputs::SignalBuffer, io_states::Vector{IOState{IO,RAW}}) where {IO,RAW}
    for state in io_states
        is_read_enabled(state.config) || continue
        while true
            seq1 = state.input_seq[]
            isodd(seq1) && continue
            copy_by_pairs!(inputs.values, state.input_snapshot.values, state.gather_pairs)
            seq2 = state.input_seq[]
            seq1 == seq2 && break
        end
    end
    return inputs
end

function split_outputs!(outputs::SignalBuffer, io_states::Vector{IOState{IO,RAW}}) where {IO,RAW}
    for state in io_states
        is_write_enabled(state.config) || continue
        seq = state.output_seq[]
        state.output_seq[] = seq + UInt64(1)
        copy_by_pairs!(state.output_shared.values, outputs.values, state.split_pairs)
        state.output_seq[] = seq + UInt64(2)
        notify(state.outflag)
    end
    return nothing
end

function _write_logger_row!(runtime::SystemRuntime, row::AbstractVector{Float64})
    fill!(row, 0.0)
    copy_by_pairs!(row, runtime.inputs.values, runtime._logger_input_pairs)
    copy_by_pairs!(row, runtime.outputs.values, runtime._logger_output_pairs)
    copy_by_pairs!(row, runtime.params.values, runtime._logger_param_pairs)
    runtime._logger_time_idx > 0 && (@inbounds row[runtime._logger_time_idx] = runtime.timestamp)
    return nothing
end

function push_logger_snapshot!(runtime::SystemRuntime)
    push_logger_row!(runtime.logger, row -> _write_logger_row!(runtime, row))
    return nothing
end

function publish_monitor_snapshot!(runtime::SystemRuntime)
    mon = runtime.monitor
    mon === nothing && return nothing

    mon.out_server === nothing && return nothing
    session = mon.session[]
    if session == 0
        mon.disconnected[] += 1
        return nothing
    end
    v = mon.v2
    eligible = session != mon.last_session || mon.countdown == 0
    if !eligible
        mon.countdown -= 1
        mon.decimated[] += 1
        isempty(v.averages) && return nothing
    else
        if mon.last_session != session
            fill!(v.sums,0.0)
            v.accumulated = 0
        end
        mon.last_session = session
        mon.countdown = mon.stride - 1
    end
    frame = mon.frames[mon.producer]
    fill!(frame, 0.0)
    copy_by_pairs!(frame, runtime.inputs.values, runtime._monitor_input_pairs)
    copy_by_pairs!(frame, runtime.outputs.values, runtime._monitor_output_pairs)
    copy_by_pairs!(frame, runtime.params.values, runtime._monitor_param_pairs)
    runtime._monitor_time_idx > 0 && (@inbounds frame[runtime._monitor_time_idx] = runtime.timestamp)
    _publish_v2!(mon,v,frame,session,UInt64(runtime.step_count[]),runtime.timestamp,eligible)
    return nothing
end

function apply_monitor_params!(runtime::SystemRuntime)
    mon = runtime.monitor
    mon === nothing && return false
    _apply_request!(runtime,mon.v2) || return false
    # A failed callback may already have mutated the model. Never retry it
    # or run another control step with partially applied state.
    try
        parameters_updated!(runtime.system, runtime.params)
    catch
        request_stop!(runtime.stop_signal)
        rethrow()
    end
    return true
end
