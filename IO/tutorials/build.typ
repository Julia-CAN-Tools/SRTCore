#import "style.typ": tutorial
#show: tutorial.with("SRTCore I/O tutorials")

Start with CANUtils to learn how CAN payload bits become physical values.
J1939Parser adds the conventions that identify which message layout to use.
CANInterface explains how Linux exposes raw frames, and SRTCANGateway shows
how a service maps those frames to SystemSimulator signal groups. SRTLogger
follows a group's retained history into files, while SRTMonitor follows its
latest snapshots to a TCP client and explains how commands return to the
runtime.

Run these commands from `SRTCore`. The `--root IO` flag lets the guides read
Julia excerpts directly from package sources and load the common Typst style.
Choose an output path outside the checkout if you only want to preview a guide.

```bash
typst compile --root IO IO/CAN/Protocols/CANUtils.jl/tutorials/guide.typ
typst compile --root IO IO/CAN/Protocols/J1939Parser.jl/tutorials/guide.typ
typst compile --root IO IO/CAN/Drivers/CANInterface.jl/tutorials/guide.typ
typst compile --root IO IO/CAN/SRTCANGateway.jl/tutorials/guide.typ
typst compile --root IO IO/File/SRTLogger.jl/tutorials/guide.typ
typst compile --root IO IO/TCP/SRTMonitor.jl/tutorials/guide.typ
```
