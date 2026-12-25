import { Play, Square, RotateCcw } from "lucide-react";
import { useState } from "react";
import type { Profile, Ring } from "./data";
const owner = crypto.randomUUID();
export function Controls({
  p,
  r,
  enabled,
  playback,
}: {
  p: Profile;
  r: Ring;
  enabled: boolean;
  playback?: string;
}) {
  const gain = r.value(r.last(), "gain"),
    running = r.value(r.last(), "running") === 1;
  const [edit, set] = useState(String(gain)),
    [state, status] = useState(""),
    [busy, wait] = useState(false);
  async function send(op: string) {
    if (
      op === "reset" &&
      !confirm(
        playback
          ? "Reset the simulation to time zero and clear the current plots?"
          : "Reset simulated response to zero?",
      )
    )
      return;
    wait(true);
    status("Pending");
    const id = crypto.randomUUID();
    try {
      const res = await fetch("/api/v1/command", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        signal: AbortSignal.timeout(playback ? 20000 : 3000),
        body: JSON.stringify({
          id,
          session: r.schema.session,
          token: p.token,
          owner,
          op,
          value: Number(edit),
          unit: "1",
        }),
      });
      const reply = await res.json();
      if (reply.id !== id) throw Error();
      status(
        reply.applied
          ? "Acknowledged " + op + (op === "gain" ? " " + edit : "")
          : res.status === 409
            ? "Conflict • check writer lease or session"
            : "Rejected • check limits or state",
      );
    } catch {
      status(
        "Unknown outcome • reload and check observed state before retrying",
      );
      return;
    }
    wait(false);
  }
  if (playback)
    return (
      <div className="tools">
        <fieldset disabled={!enabled || busy}>
          <button
            style={{ color: "#52e5b3" }}
            disabled={playback !== "Stopped"}
            onClick={() => send("start")}
          >
            <Play />
            Start
          </button>
          <button
            style={{ color: "#ff9089" }}
            disabled={playback !== "Running"}
            onClick={() => send("stop")}
          >
            <Square />
            Stop
          </button>
          <button
            disabled={playback === "Running"}
            onClick={() => send("reset")}
          >
            <RotateCcw />
            Reset
          </button>
        </fieldset>
        <strong>{playback}</strong>
        <small aria-live="polite">
          {state || (playback === "Complete" ? "Reset to start a new run" : "")}
        </small>
      </div>
    );
  return (
    <section>
      <h3>Simulator controls</h3>
      <p>
        Observed gain {gain} · {running ? "Running" : "Stopped"}
      </p>
      <fieldset disabled={!enabled || busy}>
        <label>
          Requested gain{" "}
          <input
            aria-label="Requested gain"
            type="number"
            value={edit}
            min="0"
            max="5"
            step=".1"
            onChange={(e) => set(e.target.value)}
          />
        </label>
        <button onClick={() => set(String(gain))}>Discard</button>
        <button
          disabled={!edit || +edit < 0 || +edit > 5 || +edit === gain}
          onClick={() => send("gain")}
        >
          Apply
        </button>
        <button onClick={() => send(running ? "stop" : "start")}>
          {running ? "Stop" : "Start"}
        </button>
        <button disabled={running} onClick={() => send("reset")}>
          Reset
        </button>
      </fieldset>
      <p aria-live="polite">{state}</p>
    </section>
  );
}
