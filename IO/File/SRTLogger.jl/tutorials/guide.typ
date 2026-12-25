#import "/tutorials/style.typ": tutorial, excerpt
#show: tutorial.with("SRTLogger.jl · From bus history to CSV")
#let src = "File/SRTLogger.jl/src/"

= Introduction

A simulator model publishes samples at its own cadence. A file recorder can run separately and collect recent samples for analysis. Because history is bounded, the file recorder can miss older records when it falls behind. SRTLogger records the remaining numeric rows and writes a companion index so a reader can tell where losses and invalid records occurred.

= Prerequisites

Use Julia with the checkout's SRTLogger project. You should know how to read a CSV (comma-separated values) file. Commands run from `SRTCore`. The exercise creates its files in a temporary directory and uses a bus in the same process.

= Understand the cursor and output schema

A signal group gives an ordered list of named values. A writer publishes one group's values together. The bus assigns a sequence number to track publication order, which is distinct from the step and simulation time supplied by the publisher. A history reader has its own cursor, the position it has consumed. A history buffer with capacity two can retain only two published records at once. If four have arrived before the drain starts, the oldest two are already lost. A dedicated reader allows recording without consuming another service's history position.

The CSV starts with signal names in schema order and writes numeric values for each valid sample. Supply a nonempty schema with names that can be written literally as CSV column names. In particular, commas and newlines would change the apparent column and row boundaries. The destination directory must already exist. Opening a recording replaces both the CSV and its companion `.index` file.

#table(columns: (auto, 1fr),
  [Index column], [Meaning],
  [session], [Identity of the bus publication session],
  [sequence], [Position assigned by the bus],
  [step and time], [The producer's simulation step and time],
  [valid], [Whether a numeric row accompanies the index record],
  [dropped], [Lost publications reported by this read],
)

= Follow the drain

#excerpt(src + "SRTLogger.jl", "function drain_history!(")

The function allocates a signal buffer once and uses it for every read. A successful or invalid history result gets an index record. Only a successful valid result writes a numeric row. A dropped count reports missing records; the logger cannot reconstruct their values. To align the two files, advance the numeric CSV only for index records with `valid=true`.

When no record is ready, the loop checks for a stop request and waits briefly before trying again. Other bus statuses end the drain. `record_history!` supplies a finite timeout and a target sequence. Its completion flag requires an exact target cursor, zero drops, and zero invalid records. `run_logger!` uses a stop predicate and an open-ended timeout. It checks the predicate when history is temporarily unavailable, so a producer that keeps it continuously busy can delay shutdown. Stop production before joining a recorder that should drain outstanding records. I/O failures propagate to the caller, and the cleanup blocks close handles even on an error.

= Watch retention limit the recorded rows

#excerpt("File/SRTLogger.jl/test/runtests.jl", "bus = LocalSignalBus",
  until: "\n@testset", suffix: "")

The writer publishes values 1 through 4 with a two-record capacity. The recorder therefore sees values 3 and 4. It reaches sequence 4 but reports incomplete because two publications were lost. The second test uses a capacity large enough for its three publications and a separate recorder task. It demonstrates how to signal stop and wait for the result before the temporary directory is removed.

= Understand the CSV writer internals

#excerpt(src + "SRTCSVLogger.jl", "function writerow(")
#excerpt(src + "SRTCSVLogger.jl", "function _swap_logger_buffers!(")

`writerow` prints numeric columns and a newline. The public history drain calls it directly, relying on stream closure to finish output. The same file contains lower-level double-buffer helpers. Double buffering means the producer can write into one matrix while a separate worker handles the other. The handoff swaps references under a lock, clears the active count, marks the flush buffer pending, and signals an event. `push_logger_row!` counts abandoned active rows if the producer fills its buffer while a previous flush is pending. `drain_logger!` expects a worker to clear the pending flag; without a worker it can wait indefinitely. The public history APIs handle their own file lifecycle.

= Verification

```bash
julia --project=IO/File/SRTLogger.jl \
  IO/File/SRTLogger.jl/test/runtests.jl
```

The tests check the row values, loss count and completion result for the bounded history example, and check continuous draining through a graceful stop.

= Recap

Read history using a dedicated cursor, keep the column order fixed, and interpret the numeric CSV alongside the index and returned statistics. Reaching the final sequence and recording every sequence are separate observations.
