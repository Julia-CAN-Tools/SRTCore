#import "/tutorials/style.typ": tutorial, excerpt
#show: tutorial.with("J1939Parser.jl · Identifiers and message catalogs")
#let src = "CAN/Protocols/J1939Parser.jl/src/"

= Introduction

J1939 gives meaning to the 29-bit extended identifiers used with CAN. This package separates the identifier into fields and lets you associate a known identifier pattern with an eight-byte payload layout. The layout lives in a catalog, a collection of message definitions built by the caller. This tutorial follows one simulated speed reading from an identifier and physical value through encoding and back into a dictionary.

= Prerequisites

Use Julia with the checkout's J1939Parser project, which depends on the local CANUtils package. You should know how to read hex literals and use a dictionary. The speed example runs entirely in memory.

= Read an identifier

Split `0x0cf00400` into priority 3, two page bits equal to zero, PDU format (PF) `0xf0`, PDU specific (PS) `0x04`, and source address (SA) `0x00`. PDU stands for protocol data unit. A source address identifies the sender within the network. A smaller numerical priority means higher priority. Page bits extend the range of message types.

#table(columns: (auto, auto, 1fr),
  [Bits], [Field], [Meaning],
  [28–26], [Priority], [Arbitration priority],
  [25–24], [EDP, DP], [Extended data page and data page],
  [23–16], [PF], [Format that determines the meaning of PS],
  [15–8], [PS], [Destination or group extension],
  [7–0], [SA], [Sender address],
)

#excerpt(src + "types/CanId.jl", "@inline function encode_can_id(")

`CanId(raw)` reverses these shifts using masks. The four-argument constructor sets both page bits to zero. Use the six-field constructor if you need either page bit set. The resulting `UInt32` leaves the three bits above the J1939 identifier free of transport flags.

= Compute the message type and choose a catalog entry

The Parameter Group Number (PGN) identifies a message type. For PDU1, PF is below `0xf0` and PS names the destination. Two destinations can therefore share a PGN. For PDU2, PF is at least `0xf0` and PS extends the message type. In both formats the source address is outside the PGN.

#excerpt(src + "types/CanId.jl", "@inline function pgn(canid::CanId)")
#excerpt(src + "decoding.jl", "@inline function CU.message_match_key(")

For the example, the PGN is `0xf004`. The match key used by this implementation is `0xf00400`. It includes PF, PS and the source, and ignores priority and both page bits. The vector matching method walks entries in order and decodes the first matching PF/PS/SA triple. The dictionary overload masks the incoming identifier and looks up the key directly. If building an index, use unambiguous keys so entries do not replace each other. When neither search finds a match, it returns `false` and leaves the destination dictionary alone.

= Encode and decode one measurement

A `CanMessage` combines a name, `CanId`, and a vector of `Signal` fields. The constructor copies the signal vector and rejects duplicate names within one message. Check for overlapping fields when assembling the layout. Here the speed begins at byte four and occupies sixteen bits. Encoding looks up the field name, subtracts the offset, divides by the scaling, and rounds to a raw integer. A missing dictionary name, invalid conversion parameters, or a value outside the field range fails encoding. The encoder constructs the payload before returning a frame. Values outside the intermediate `Int64` conversion range can fail at rounding.

#excerpt(src + "encoding.jl", "@inline function CU.encode(")
#excerpt(src + "decoding.jl", "@inline function CU.decode!(")

Notice the difference between matching and decoding. The low-level `decode!` trusts the message argument and overwrites only the names present in that message. Use matching when the received frame's type has yet to be established. `create_signal_dict` seeds one dictionary from all known names, allowing several message types to update different portions of the same dictionary. A retained value by itself gives no indication of when it was updated. `create_signal_dict_storage` instead creates empty vectors for appending successive values in offline analysis.

```julia
using J1939Parser
id = CanId(3, 0xf0, 0x04, 0x00)
speed = Signal("EngineRPM", 4, 1, 16, 0.125, 0.0)
catalog = [CanMessage("ExampleSpeed", id, [speed])]
frame = encode(only(catalog), Dict("EngineRPM" => 1500.0))
values = create_signal_dict(catalog)
@assert frame.canid == 0x0cf00400
@assert pgn(id) == 0xf004
@assert frame.data[4:5] == (0xe0, 0x2e)
@assert match_and_decode!(frame, catalog, values)
@assert values["EngineRPM"] == 1500.0
```

= Verification

```bash
julia --project=IO/CAN/Protocols/J1939Parser.jl \
  IO/CAN/Protocols/J1939Parser.jl/test/runtests.jl
```

Run from `SRTCore`. In the exercise, 1500 divided by 0.125 is 12000, or `0x2ee0`, giving the two asserted payload bytes. For a PDU1 comparison evaluate `pgn(CanId(6, 0xea, 0xff, 0x00))`. Expect `0xea00` because the destination byte is excluded from the PGN.

= Recap

Use `CanId` to assemble or inspect the identifier, `pgn` to compute its message type, and a catalog to match it to a payload layout. Check the match-key rules whenever a new sender, destination, or data page is introduced.
