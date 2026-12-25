# Shared v2 wire primitives.
const _V2_MAGIC = 0x32545253
const _MAX_META = 8 * 1024^2
const _MAX_PAYLOAD = 16 * 1024^2
const _COMMANDS = ("", "start", "stop", "reset", "mode")
const _COMMAND_FIELDS = ("start_cmd", "stop_cmd", "reset", "mode")

"""
Fold bytes into the supplied FNV accumulator using the given prime. Used for deterministic
wire identifiers, not authentication.
"""
function _fnv(bytes, h, prime)
    for b in bytes
        h = (h ⊻ b) * prime
    end
    return h
end
"""
Return the deterministic 32-bit identifier for a signal's UTF-8 name.
"""
_signal_id(name) = _fnv(codeunits(name), 0x811c9dc5, 0x01000193)
"""
Return the deterministic 64-bit identifier for serialized metadata bytes.
"""
_schema_id(bytes) = _fnv(bytes, 0xcbf29ce484222325, 0x00000100000001b3)
"""
Read a primitive value of type T from io and convert little-endian wire order to host order.
"""
_le(io, T) = ltoh(read(io, T))

"""
Validate positive signal and batch counts and the bounded telemetry payload size; throw
ArgumentError on invalid dimensions.
"""
function _check_batch(n, batch)
    1 <= n <= _MAX_SIGNAL_COUNT && 1 <= batch <= 65536 &&
        8 * n * batch <= _MAX_PAYLOAD || throw(ArgumentError("invalid v2 batch size"))
end

"""
Write and flush a V2 session header with direction, schema ID, session ID and metadata bytes.
"""
function _write_v2_header(io, direction, session, n, metadata)
    # Use explicit widths and little-endian order so host layout stays off the wire.
    write(io, htol(_V2_MAGIC), 0x02, UInt8(direction), htol(_schema_id(metadata)),
          htol(UInt64(session)), htol(UInt32(n)), htol(UInt32(length(metadata))), metadata)
    flush(io)
end

"""
Write and flush a telemetry batch header and already serialized payload. step/time identify
its first sample; time is seconds.
"""
function _write_batch(io, step, time, count, payload)
    write(io, htol(UInt64(step)), htol(Float64(time)), htol(UInt32(count)),
          htol(UInt32(sizeof(payload))), payload)
    flush(io)
end

"""
Serialize and flush one V2 request with schema, session, request ID, operation and numeric
field entries in little-endian order.
"""
function _write_request(io, schema, session, id, op, entries)
    buf = IOBuffer()
    write(buf, htol(UInt64(schema)), htol(UInt64(session)), htol(UInt64(id)),
          UInt8(op), htol(UInt32(length(entries))))
    for (key, value) in entries
        write(buf, htol(UInt32(key)), htol(Float64(value)))
    end
    write(io, take!(buf))
    flush(io)
end

"""
Write and flush a V2 acknowledgement containing session, request ID and status byte.
"""
function _write_reply(io, session, id, status)
    write(io, htol(UInt64(session)), htol(UInt64(id)), UInt8(status))
    flush(io)
end

"""
Read and validate V2 magic, direction, dimensions and metadata schema ID. Return (schema,
session, signal_count, metadata_bytes); malformed or truncated input throws.
"""
function _read_v2_header(io, parameters)
    _le(io,UInt32) == _V2_MAGIC || error("bad v2 magic")
    read(io,UInt8) == 2 || error("unsupported version")
    read(io,UInt8) == (parameters ? 1 : 2) || error("wrong monitor direction")
    schema, session = _le(io,UInt64), _le(io,UInt64)
    session != 0 || error("invalid session")
    n, size = Int(_le(io,UInt32)), Int(_le(io,UInt32))
    1 <= n <= _MAX_SIGNAL_COUNT && 1 <= size <= _MAX_META || error("oversized header")
    # Validate the declared size before allocating the metadata buffer.
    raw = read!(io,Vector{UInt8}(undef,size))
    _schema_id(raw) == schema || error("schema mismatch")
    return schema,session,n,raw
end
