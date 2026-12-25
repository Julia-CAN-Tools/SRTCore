#import "/tutorials/style.typ": tutorial, excerpt
#show: tutorial.with("CANInterface.jl · The Linux CAN boundary")
#let src = "CAN/Drivers/CANInterface.jl/src/socketcaninterface.jl"

= Introduction

SocketCAN is the Linux socket interface for Controller Area Network devices. CANInterface binds a socket to a named Linux interface and moves classic CAN frame records between Julia and the kernel. Higher layers interpret identifiers, scale measurements, and decide when to send data. This tutorial follows a raw frame through the driver using an in-memory example.

= Prerequisites and safety

Use Julia and the CANInterface package project. The offline exercise needs no interface. Live use depends on Linux SocketCAN and an existing, appropriately configured interface. Before running the transport test suite, independently verify both `vcan0` and `vcan1` with `ip -details link show dev` for each name. Require the kernel device kind to be `vcan` and the interface to be UP. A friendly name alone cannot establish the device kind. Physical transmission, interface changes, and hardware-in-the-loop (HIL) operation require separate authorization and bench preparation. An offline pass provides no authorization to energize equipment.

= Understand the kernel record

An application binary interface (ABI) specifies the sizes and offsets used when two programs exchange binary records. Here the programs are Julia and the Linux kernel. Julia uses `ccall` to call the operating-system library and passes pointers to Julia records that match the kernel layout.

#excerpt(src, "struct CanFrameRaw")
#excerpt(src, "struct SockAddrCAN")

The identifier occupies four bytes. The data length code (DLC) gives the number of meaningful payload bytes for the classic CAN frames used here. Three additional bytes separate it from the eight-byte payload tuple. The record has a fixed size of 16 bytes even for a DLC of two. SocketCAN also stores flags in high bits of `can_id`. The extended-format flag distinguishes a 29-bit identifier from a standard 11-bit identifier even when the numeric identifier would fit in both.

= Open and read

The constructor obtains a file descriptor (a kernel handle represented by an integer), resolves the interface name to its index, and binds using a pointer to `SockAddrCAN`. If name lookup or bind fails after opening a descriptor, it closes the partial resource before throwing. The driver retains reusable references for poll, read, write and socket options. Serialize concurrent calls that share the same scratch record.

#excerpt(src, "function read(sc::SocketCanDriver;")

A timed read first uses `poll` to ask whether the descriptor is ready. Zero milliseconds means check immediately, a positive value allows a bounded wait, and the default negative timeout goes straight to the blocking read. A timeout, a recognized interruption, or a short record returns `nothing`. A successful read returns a raw record. Inspect DLC and the identifier flags before passing the bytes to a protocol decoder. `isopen` reports whether the driver has been marked closed and does not measure the health of the wire or its peers.

= Write, filter, and close

#excerpt(src, "function _validate_canid(")

The write API takes the numeric identifier with its transport flags clear. It validates the width, then adds the extended flag when requested. A tuple write always represents eight meaningful bytes. A vector write accepts zero through eight bytes and keeps the actual length even though it pads the record. The tuple overload can request a nonblocking send, which reports a full transmit queue as an error rather than waiting. A successful send reports the kernel accepted the frame record. Applications still need their own confirmation when they care whether a peer processed a command.

#excerpt(src, "function set_filters!(")
#excerpt(src, "function _close_fd(")

A `CanFilter` supplies an identifier and mask so the kernel can discard unrelated frames before Julia reads them. For ordinary frame filters, each set mask bit selects a bit to compare. Include the format flag in the mask when matching only extended traffic. The receive-own-messages option can deliver a socket's own transmissions to its receive path. Close explicitly in a `finally` block. The atomic flag protects descriptor cleanup from duplicate calls. Use bounded waits in service readers so shutdown does not depend on an indefinite read returning promptly.

#pagebreak()

= Verify with an in-memory frame

```julia
using CANInterface
raw = CanFrameRaw(CAN_EFF_FLAG | UInt32(0x123), UInt8(2),
                  0x00, 0x00, 0x00,
                  (0x40, 0x1f, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00))
@assert sizeof(CanFrameRaw) == 16
@assert raw.can_dlc == 2
@assert raw.can_id & CAN_EFF_MASK == 0x123
@assert raw.can_id & CAN_EFF_FLAG != 0
```

```bash
julia --project=IO/CAN/Drivers/CANInterface.jl -e 'using CANInterface'
```

Run the load command from `SRTCore`. It loads the module without opening a device. The assertions teach the difference between identifier, flags, and payload length using data created in Julia. The gated transport tests separately cover kernel socket behavior.

= Recap

CANInterface owns the Linux descriptor and preserves the shape of the kernel frame record. The application interprets the payload, sets timing and ownership rules, and checks whether the execution environment permits any live operation.
