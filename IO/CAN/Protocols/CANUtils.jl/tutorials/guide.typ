#import "/tutorials/style.typ": tutorial, excerpt
#show: tutorial.with("CANUtils.jl · From values to payload bits")
#let src = "CAN/Protocols/CANUtils.jl/src/"

= Introduction

A Controller Area Network (CAN) frame carries an identifier and payload bytes. The identifier gives the receiver information about how to handle the frame. The bytes carry the encoded measurements or commands. To recover a measurement, the receiver needs to know where its bits start, how many bits it occupies, and how to convert the stored integer into an engineering value. CANUtils provides those building blocks for eight-byte payloads. J1939Parser adds protocol-specific identifiers and message matching, while SRTCANGateway uses the same bit operations to exchange simulator signals.

= Prerequisites

You need Julia, the local checkout, and familiarity with arrays and functions. Hexadecimal literals start with `0x`. Each hex digit represents four bits. Run shell commands from `SRTCore`. The exercise uses only Julia values and opens no device.

= Describe one signal

Use a simulated shaft speed of 1000 revolutions per minute (RPM). A `Signal` describes one field. Its start byte and start bit count from one. Bit one is the least significant bit of its byte. Width counts the consecutive bits owned by the field. The conversion for an unsigned raw integer is

$ "physical" = "raw" times "scaling" + "offset". $

With scaling 0.125 and offset zero, raw 8000 represents 1000 RPM. An increment of one raw count changes the decoded speed by 0.125 RPM. To encode values between those steps, a caller must decide how to round. For a width of 16, raw values range from 0 to 65535. An offset can represent negative engineering values while the stored integer stays unsigned.

#excerpt(src + "types/Signal.jl", "struct Signal")

Read the field definitions before the constructor. The argument-taking constructor checks the name, width and coordinates. For a field that crosses bytes, the final bit must still fit in the eight-byte payload. The no-argument constructor creates a zero-width sentinel that consumes no bits. The same constructor works for unrelated signals, so the caller assembling a catalog is responsible for checking that fields do not overlap.

= Pack and recover the field

#excerpt(src + "encoding.jl", "@inline function add_signal(")
#excerpt(src + "encoding.jl", "@inline function add_bits(")

The wrapper turns byte and bit coordinates into a zero-based position. At byte one, bit one, that position is zero. At byte two, bit three, it is ten. A bit mask is an integer whose set bits select a region of the payload. `add_bits` builds a mask with one set bit per field bit, shifts it into place, clears the old field, and inserts the shifted raw value. It returns a new word, so assign the result before inserting another field. Width 64 needs a special case because its mask occupies the whole word.

#excerpt(src + "decoding.jl", "@inline function extract_bits(")
#excerpt(src + "decoding.jl", "@inline function _accumulate_bytes(")

Extraction reverses the selection. The bitwise AND keeps the field and the right shift brings its first bit back to position zero. `extract_signal` calculates the same global position as `add_signal`. At the byte level, little-endian order places the first payload byte in the lowest eight bits of the packed word. For raw 8000, hexadecimal `0x1f40`, byte one is `0x40` and byte two is `0x1f`. `uint_to_payload` shifts and masks each byte independently to convert the word back.

= Build a frame and verify

The following exercise builds the field, verifies byte order and decodes the result. Use the package environment in the shell command below, or paste the exercise into a Julia REPL started with that project.

```julia
using CANUtils
speed = Signal("ShaftRPM", 1, 1, 16, 0.125, 0.0)
word = add_signal(UInt64(0), UInt64(8000), speed)
frame = CanFrame(UInt32(0x123), uint_to_payload(word))
@assert frame.data[1:2] == (0x40, 0x1f)
raw = extract_signal(data_to_int(frame.data), speed)
@assert raw * speed.scaling + speed.offset == 1000.0
```

```bash
julia --project=IO/CAN/Protocols/CANUtils.jl \
  IO/CAN/Protocols/CANUtils.jl/test/runtests.jl
```

The assertions complete silently on success. Try inserting 65536 into the 16-bit field in the REPL. `add_bits` should report an `ArgumentError` because that integer needs a seventeenth bit. The package tests also exercise boundary cases and round trips.

= Extend the representation

`CanFrame` groups a numeric identifier with an eight-byte tuple. `AbstractCanMessage` is the extension point for protocols that give that identifier meaning. A concrete message type can implement `encode`, `decode!`, and catalog matching. The exclamation mark signals mutation, which in this case is writing decoded values into a caller-provided dictionary. Protocol implementations can supply `message_match_key` and a dictionary lookup overload to avoid scanning a catalog on every frame. `store_sigdict!` appends named values to vectors for offline use. Each append grows the recorded series, so choose bounded storage for long-running services.

= Recap

The frame carries bytes. The signal describes how to interpret a region of those bytes. Pack the engineering value as a bounded raw integer, extract with the same coordinates, and apply scaling and offset to recover the engineering value.
