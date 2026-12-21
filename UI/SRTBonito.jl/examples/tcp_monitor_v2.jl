using SRTBonito

function exercise_demo(in_port=9400,out_port=9401)
    client = TcpClient(host="127.0.0.1",param_port=in_port,stream_port=out_port)
    try
        connect_stream!(client)
        connect_params!(client)
        @assert timedwait(() -> length(get_history(client,"Time")) >= 20,5) == :ok
        info = stream_info(client)
        @assert info.metadata["batch"] == 20
        initial_resets = get_latest(client,"resets")
        @assert send_command!(client,:start)
        @assert send_command!(client,:reset)
        @assert send_params!(client,Dict("gain"=>2.0))
        @assert !send_params!(client,Dict("gain"=>9.0,"offset"=>2.0))
        @assert send_command!(client,:mode,1)
        @assert send_command!(client,:stop)
        @assert timedwait(() -> get_latest(client,"mode") == 1.0 && get_latest(client,"resets") == initial_resets + 1.0,5) == :ok
        @assert get_latest(client,"gain") == 2.0
        @assert get_latest(client,"offset") == 0.0
        @assert get_latest(client,"resets") == initial_resets + 1.0
        println("Next expected step ",stream_info(client).next_step)
    finally
        close!(client)
    end
end

if abspath(PROGRAM_FILE) == @__FILE__
    exercise_demo()
end
