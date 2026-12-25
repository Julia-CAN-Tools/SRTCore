"""
    CanIO <: AbstractIO

Include-time adapter for a module providing AbstractIO and bindings CI
(CANInterface) and CU (CANUtils). It connects raw transport frames to named
value dictionaries using receive and transmit message catalogs.
"""
struct CanIO{D<:CI.AbstractCanDriver,R<:CU.AbstractCanMessage,T<:CU.AbstractCanMessage} <: AbstractIO
    driver::D
    rx_catalog::Vector{R}
    tx_catalog::Vector{T}
    _rx_index::Dict{UInt32,R}
end

"""
Wrap a CAN driver with copied receive/transmit catalogs and a precomputed receive index. The
receive-only overload uses an empty transmit catalog.
"""
function CanIO(
    driver::D,
    rx_catalog::AbstractVector{R},
    tx_catalog::AbstractVector{T},
) where {D<:CI.AbstractCanDriver,R<:CU.AbstractCanMessage,T<:CU.AbstractCanMessage}
    rx_vec = collect(rx_catalog)
    tx_vec = collect(tx_catalog)
    # Construct the protocol-specific key once per catalog entry. Duplicate keys
    # resolve to the last entry, so use unambiguous catalogs.
    index = Dict{UInt32,R}(CU.message_match_key(msg) => msg for msg in rx_vec)
    return CanIO{D,R,T}(driver, rx_vec, tx_vec, index)
end

"""
Wrap a CAN driver with copied receive/transmit catalogs and a precomputed receive index. The
receive-only overload uses an empty transmit catalog.
"""
function CanIO(
    driver::D,
    rx_catalog::AbstractVector{R},
) where {D<:CI.AbstractCanDriver,R<:CU.AbstractCanMessage}
    return CanIO(driver, rx_catalog, R[])
end

"""
Return the SocketCAN raw-frame type accepted by this adapter.
"""
raw_payload_type(::Type{<:CanIO}) = CI.CanFrameRaw

"""
Read one raw frame from the wrapped driver, returning nothing when unavailable. SocketCAN
reads use a 10 ms timeout.
"""
function read_raw(io::CanIO{<:CI.SocketCanDriver})::Union{CI.CanFrameRaw,Nothing}
    return CI.read(io.driver; timeout_ms=10)
end

"""
Read one raw frame from the wrapped driver, returning nothing when unavailable. SocketCAN
reads use a 10 ms timeout.
"""
function read_raw(io::CanIO)::Union{CI.CanFrameRaw,Nothing}
    return CI.read(io.driver)
end

"""
Decode a matching eight-byte frame into local_inputs. Return false for an empty catalog,
wrong DLC or unmatched identifier.
"""
function decode_raw!(io::CanIO, raw::CI.CanFrameRaw, local_inputs::AbstractDict{String,Float64})::Bool
    isempty(io._rx_index) && return false
    raw.can_dlc != UInt8(8) && return false
    frame = CU.CanFrame(raw.can_id, raw.data)
    return CU.match_and_decode!(frame, io._rx_index, local_inputs)
end

"""
Encode local_outputs using every transmit catalog entry and return newly allocated CAN frames.
"""
function encode_raw(io::CanIO, local_outputs::AbstractDict{String,<:Real})::Vector{CU.CanFrame}
    isempty(io.tx_catalog) && return CU.CanFrame[]
    payloads = Vector{CU.CanFrame}(undef, length(io.tx_catalog))
    for (i, message) in enumerate(io.tx_catalog)
        payloads[i] = CU.encode(message, local_outputs)
    end
    return payloads
end

"""
Write one encoded CAN frame through the wrapped driver and return nothing. Driver failures
propagate.
"""
function write_raw(io::CanIO, payload::CU.CanFrame)::Nothing
    CI.write(io.driver, payload.canid, payload.data)
    return nothing
end

"""
Encode and send each transmit catalog entry from local_outputs. Return nothing; driver and
encoding errors propagate.
"""
function encode_and_write!(io::CanIO, local_outputs::AbstractDict{String,<:Real})::Nothing
    for message in io.tx_catalog
        frame = CU.encode(message, local_outputs)
        CI.write(io.driver, frame.canid, frame.data)
    end
    return nothing
end

"""
Collect unique catalog signal names in first-seen order, ignoring entries without a signals
property.
"""
function _collect_signal_names(catalog)::Vector{String}
    names = String[]
    seen = Set{String}()
    for message in catalog
        if hasproperty(message, :signals)
            for sig in getproperty(message, :signals)
                sig_name = getproperty(sig, :name)
                sig_name in seen && continue
                push!(names, sig_name)
                push!(seen, sig_name)
            end
        end
    end
    return names
end

"""
Return ordered unique receive-catalog names for this adapter.
"""
input_signal_names(io::CanIO)::Vector{String} = _collect_signal_names(io.rx_catalog)
"""
Return ordered unique transmit-catalog names for this adapter.
"""
output_signal_names(io::CanIO)::Vector{String} = _collect_signal_names(io.tx_catalog)

"""
Close the wrapped driver and return nothing. The adapter delegates descriptor
cleanup to the driver.
"""
function Base.close(io::CanIO)::Nothing
    CI.close(io.driver)
    return nothing
end
