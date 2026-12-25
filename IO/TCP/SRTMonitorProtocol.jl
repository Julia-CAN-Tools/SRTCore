const _MAX_SIGNAL_COUNT = 10_000
const _MAX_SIGNAL_NAME_LEN = 256

"""
Validate bounded, unique signal names for the monitor protocol and return the names. Throw
for invalid names or dimensions.
"""
function _validate_names(names)
    length(names) <= _MAX_SIGNAL_COUNT || throw(ArgumentError("too many signals"))
    allunique(names) || throw(ArgumentError("duplicate signal name"))
    for name in names
        isvalid(name) || throw(ArgumentError("invalid UTF-8 signal name"))
        # The limit applies to encoded bytes, which can outnumber characters.
        ncodeunits(name) <= _MAX_SIGNAL_NAME_LEN || throw(ArgumentError("signal name too long"))
    end
    return names
end

# Base.close drains queued libuv writes, which can wait forever for a stalled
# peer. Use Julia's abortive close path only when retiring a monitor session.
# As in Base.close, synchronize the handle and status with libuv callbacks.
"""
Interrupt blocked socket I/O and close the connection, tolerating an already closed socket.
"""
function _interrupt_socket!(sock::Sockets.TCPSocket)
    Base.iolock_begin()
    try
        if sock.status != Base.StatusClosing && sock.status != Base.StatusClosed
            ccall(:jl_forceclose_uv, Cvoid, (Ptr{Cvoid},), sock.handle)
            sock.status = Base.StatusClosing
        end
    finally
        Base.iolock_end()
    end
    close(sock)
end
