import {
  Ring,
  validate,
  type Profile,
  type Batch,
  type Schema,
  type Row,
} from "./data.ts";
export class Recorder {
  chunks: string[] = [];
  queue: Batch[] = [];
  bytes = 0;
  dropped = 0;
  full = false;
  cap = 32_000_000;
  rows = 0;
  limit: number;
  constructor(p: Profile, s: Schema) {
    this.limit = Math.min(500000, Math.floor(4000000 / s.signals.length));
    const { units, title, id, version, panels } = p;
    this.add({
      format: "studio-1",
      source: "monitor observations",
      mode: p.mode,
      started: new Date().toISOString(),
      profile: {
        units,
        title,
        id,
        version,
        panels: panels.filter((a) => a.kind !== "parameter"),
      },
      schema: s,
    });
  }
  add(x: unknown) {
    const str = JSON.stringify(x) + "\n",
      n = new TextEncoder().encode(str).length;
    if (this.bytes + n > this.cap) {
      this.full = true;
      return;
    }
    this.chunks.push(str);
    this.bytes += n;
  }
  put(b: Batch) {
    if (this.rows + b.times.length > this.limit) this.full = true;
    if (this.full || this.queue.length >= 100) {
      this.dropped += b.times.length;
      return;
    }
    this.rows += b.times.length;
    this.queue.push(b);
    if (this.queue.length === 1) setTimeout(() => this.flush(), 0);
  }
  flush() {
    for (const b of this.queue) {
      this.add(b);
      if (this.full) this.dropped += b.times.length;
    }
    this.queue = [];
  }
  finish() {
    this.flush();
    return [
      ...this.chunks,
      JSON.stringify({ end: true, dropped: this.dropped }) + "\n",
    ].join("");
  }
}
export function parseRun(raw: string) {
  if (raw.length > 33_000_000) throw Error("Archive too large");
  const lines = raw.trimEnd().split("\n"),
    header = JSON.parse(lines.shift()!);
  if (header.format !== "studio-1") throw Error("Unsupported recording");
  const profile = validate({
    ...header.profile,
    mode: "replay",
    writable: false,
    token: "",
  });
  const r = new Ring(header.schema);
  let partial = true,
    dropped = 0,
    gaps = 0;
  // The import budget is independent of the live rolling window.
  r.schema.limit = Math.min(
    500000,
    Math.floor(4000000 / r.schema.signals.length),
  );
  for (const [i, line] of lines.entries()) {
    let b;
    try {
      b = JSON.parse(line);
    } catch {
      if (i === lines.length - 1) break;
      throw Error("Corrupt recording");
    }
    if (b.end) {
      partial = false;
      dropped = b.dropped;
      break;
    }
    if (r.count + b.times.length > r.schema.limit)
      throw Error("Recording exceeds replay capacity");
    const start = r.count;
    r.push(b);
    if (r.at(start).gap) gaps++;
  }
  if (!r.size) throw Error("No samples");
  return { profile, r, partial, dropped, gaps };
}
export type Run = ReturnType<typeof parseRun>;
export function csv(r: Ring, rows: Row[], names: string[]) {
  const header = names.map(
    (n) => '"' + (/^[=+@-]/.test(n) ? "'" : "") + n.replaceAll('"', '""') + '"',
  );
  return [
    "step,time_s,gap," + header.join(","),
    ...rows.map((x) =>
      [
        x.step,
        x.t,
        +x.gap,
        ...names.map((n) => {
          const v = r.value(x, n);
          return Number.isFinite(v) ? v : "";
        }),
      ].join(","),
    ),
  ].join("\n");
}
export function save(text: string, ext: string) {
  const a = document.createElement("a");
  a.href = URL.createObjectURL(
    new Blob([text], { type: "application/octet-stream" }),
  );
  a.download = "studio-" + crypto.randomUUID() + "." + ext;
  a.click();
  setTimeout(() => URL.revokeObjectURL(a.href), 1000);
}
