export type Panel = {
  id: string;
  kind: "metric" | "series" | "scene" | "xy" | "parameter";
  title: string;
  signals: string[];
  options: {
    model?: string;
    target?: number;
    lengths?: number[];
    lo?: number;
    hi?: number;
  };
};
export type Profile = {
  version: number;
  id: string;
  title: string;
  units: Record<string, string>;
  panels: Panel[];
  endpoint?: string;
  endpoints?: string[];
  mode?: string;
  token?: string;
  writable?: boolean;
};
export type Schema = {
  kind: "schema";
  version: number;
  schema: string;
  session: string;
  endpoint: string;
  stride: number;
  period_ms: number;
  limit: number;
  signals: { name: string; unit: string }[];
};
export type Batch = {
  kind: "batch" | "snapshot";
  schema: string;
  session: string;
  endpoint: string;
  stride: number;
  first: string;
  times: number[];
  columns: (number | null)[][];
};
export type Status = {
  kind: "status";
  connected: boolean;
  age: number | null;
  gaps: number;
  drops: number;
  problem?: string;
  playback?: string;
};
export type Message = Schema | Batch | Status;
export type Row = { t: number; step: bigint; v: Float64Array; gap: boolean };
export type Send = (m: Message) => void;
export type Source = (send: Send) => () => void;
export function validate(p: Profile) {
  if (
    p.version !== 1 ||
    typeof p.id !== "string" ||
    typeof p.title !== "string" ||
    !Array.isArray(p.panels) ||
    p.panels.length > 128 ||
    new Set(p.panels.map((a) => a.id)).size !== p.panels.length
  )
    throw Error("Invalid profile");
  for (const a of p.panels) {
    if (
      typeof a.title !== "string" ||
      typeof a.id !== "string" ||
      !Array.isArray(a.signals) ||
      a.signals.some((n: string) => typeof n !== "string") ||
      a.signals.length > 512
    )
      throw Error("Invalid panel fields");
    if (
      a.kind === "scene" &&
      !(
        (a.options.model === "rotor" &&
          a.signals.length === 6 &&
          Number.isFinite(a.options.target)) ||
        (a.options.model === "links" &&
          a.signals.length === 2 &&
          Array.isArray(a.options.lengths) &&
          a.options.lengths.length === 2 &&
          a.options.lengths.every((l: number) => Number.isFinite(l) && l > 0))
      )
    )
      throw Error("Invalid scene");
    if (
      !["series", "scene", "metric", "xy", "parameter"].includes(a.kind) ||
      !a.signals.length ||
      a.signals.some((n: string) => typeof p.units[n] !== "string")
    )
      throw Error("Invalid panel");
  }
  return p;
}
export function checkSchema(s: Schema) {
  if (
    s.version !== 1 ||
    typeof s.session !== "string" ||
    typeof s.schema !== "string" ||
    !/^[A-Za-z0-9_-]{1,48}$/.test(s.endpoint) ||
    !Number.isSafeInteger(s.stride) ||
    s.stride < 1 ||
    !(s.period_ms > 0) ||
    !Number.isInteger(s.limit) ||
    s.limit < 1 ||
    s.limit > 12500 ||
    !s.signals.length ||
    s.signals.length > 512 ||
    s.signals.some(
      (x) => typeof x.name !== "string" || typeof x.unit !== "string",
    ) ||
    new Set(s.signals.map((x) => x.name)).size !== s.signals.length
  )
    throw Error("Invalid schema");
}
export class Ring {
  schema: Schema;
  data: Row[] = [];
  count = 0;
  index: Map<string, number>;
  constructor(s: Schema) {
    checkSchema(s);
    this.schema = s;
    this.index = new Map(s.signals.map((x, i) => [x.name, i]));
  }
  get size() {
    return this.data.length;
  }
  at(i: number) {
    return this.data[(this.count - this.size + i) % this.schema.limit];
  }
  last() {
    return this.at(this.size - 1);
  }
  value(r: Row, n: string) {
    return r?.v[this.index.get(n) ?? -1] ?? NaN;
  }
  metric(r: Row, a: Panel) {
    return (
      this.value(r, a.signals[0]) -
      (a.signals.length > 1 ? this.value(r, a.signals[1]) : 0)
    );
  }
  lower(t: number, inclusive = false) {
    let lo = 0,
      hi = this.size;
    while (lo < hi) {
      const mid = (lo + hi) >>> 1;
      const v = this.at(mid).t;
      if (v < t || (inclusive && v === t)) lo = mid + 1;
      else hi = mid;
    }
    return lo;
  }
  slice(from = -Infinity, to = Infinity) {
    const i = this.lower(from),
      end = this.lower(to, true);
    return Array.from({ length: end - i }, (_, j) => this.at(i + j));
  }
  push(b: Batch) {
    const s = this.schema,
      n = b.times.length;
    if (
      !["batch", "snapshot"].includes(b.kind) ||
      b.session !== s.session ||
      b.schema !== s.schema ||
      b.endpoint !== s.endpoint ||
      b.stride !== s.stride ||
      !/^\d{1,20}$/.test(b.first) ||
      !n ||
      n > 12500 ||
      b.columns.length !== s.signals.length ||
      b.columns.some(
        (c) =>
          c.length !== n || c.some((v) => v !== null && !Number.isFinite(v)),
      )
    )
      throw Error("Bad telemetry dimensions");
    const first = BigInt(b.first),
      stride = BigInt(s.stride);
    if (
      (this.size && first <= this.last().step) ||
      b.times.some(
        (t, i) =>
          !Number.isFinite(t) ||
          t < (i ? b.times[i - 1] : (this.last()?.t ?? -Infinity)),
      )
    )
      throw Error("Out of order");
    for (let i = 0; i < n; i++) {
      const step = first + BigInt(i) * stride;
      const gap = !!this.size && step !== this.last().step + stride;
      this.data[this.count % s.limit] = {
        step,
        gap,
        t: b.times[i],
        v: Float64Array.from(b.columns, (c) => c[i] ?? NaN),
      };
      this.count++;
    }
  }
}
export function mock(p: Profile, scenario: string): Source {
  return (send) => {
    let k = 0;
    const s: Schema = {
      kind: "schema",
      version: 1,
      endpoint: "main",
      session: "demo",
      schema: p.id,
      limit: 12500,
      stride: 1,
      period_ms: 10,
      signals: Object.entries(p.units).map(([name, unit]) => ({ name, unit })),
    };
    send(s);
    function tick(n = 5) {
      if (scenario === "restart" && k === 1200) {
        send({ ...s, session: "second" });
        s.session = "second";
        k = 0;
        scenario = "normal";
      }
      if (scenario === "gap" && k === 1200) k += 80;
      if (k >= 1200 && ["stale", "offline", "complete"].includes(scenario)) {
        send({
          kind: "status",
          connected: scenario !== "offline",
          age: 2000,
          gaps: 0,
          drops: 0,
        });
        return;
      }
      const times = Array.from({ length: n }, (_, i) => (k + i) / 100);
      const columns = s.signals.map(({ name }) =>
        times.map((t) => {
          const a = Math.sin(2 * t),
            decay = Math.exp(-0.61 * t),
            osc = Math.sin(1.3 * t);
          const v: Record<string, number> = {
            elapsed: t,
            y: 1 - decay * Math.cos(t) + 0.14 * osc,
            z: 5 - 5 * decay * Math.cos(1.1 * t) + 0.08 * a,
            z_ref: 5,
            theta: 0.12 * osc,
            vy: 0.18 * Math.cos(1.3 * t),
            vz:
              5 * decay * (0.61 * Math.cos(1.1 * t) + 1.1 * Math.sin(1.1 * t)) +
              0.16 * Math.cos(2 * t),
            omega: 0.156 * Math.cos(1.3 * t),
            T1: 4.9 + 0.45 * a + 0.1 * osc,
            T2: 4.9 - 0.31 * a + 0.13 * osc,
            theta1: osc,
            theta2: 2 * a,
            running: scenario === "complete" && t >= 11.99 ? 0 : 1,
            duration: 12,
          };
          return scenario === "missing" && name === "z" ? null : (v[name] ?? 0);
        }),
      );
      send({
        kind: "batch",
        schema: s.schema,
        endpoint: "main",
        session: s.session,
        first: String(k),
        stride: 1,
        times,
        columns,
      });
      k += n;
      send({
        kind: "status",
        connected: true,
        age: 0,
        gaps: scenario === "gap" && k > 1200 ? 1 : 0,
        drops: 0,
      });
    }
    tick(1000);
    const timer = setInterval(tick, 50);
    return () => clearInterval(timer);
  };
}
export const selectedSource =
  new URLSearchParams(globalThis.location?.search).get("source") ?? "main";
export const sourceQuery = "?source=" + encodeURIComponent(selectedSource);
export const live: Source = (send) => {
  let stopped = false,
    timer: ReturnType<typeof setTimeout>,
    socket: WebSocket;
  function open() {
    socket = new WebSocket(
      "ws://" + location.host + "/api/v1/stream" + sourceQuery,
    );
    socket.onmessage = (e) => {
      if (stopped || e.target !== socket) return;
      try {
        if (e.data.length > 2_000_000) throw Error();
        const msg = JSON.parse(e.data);
        if (msg.kind === "schema" && msg.endpoint !== selectedSource)
          throw Error("Unexpected endpoint");
        send(msg);
      } catch {
        socket.close(4000, "Invalid telemetry");
      }
    };
    socket.onclose = () => {
      if (!stopped) {
        send({
          kind: "status",
          connected: false,
          age: null,
          gaps: 0,
          drops: 0,
          problem: "Reconnecting",
        });
        timer = setTimeout(open, 1000);
      }
    };
  }
  open();
  return () => {
    stopped = true;
    clearTimeout(timer);
    socket.close();
  };
};
