import { sourceQuery } from "./data";
import { useState, useEffect, useRef, lazy, Suspense } from "react";
import { createRoot } from "react-dom/client";
import {
  Activity,
  LayoutDashboard,
  SlidersHorizontal,
  Pause,
  Play,
  Radio,
  Download,
  Square,
  Undo2,
  Plus,
  ArrowUp,
  ArrowDown,
  Expand,
  X,
} from "lucide-react";
import drone from "../../../../DroneExample/DroneExperiment.jl/examples/studio.json";
import arm from "../../../../AcrobotExample/AcrobotExperiment.jl/examples/studio.json";
import {
  Ring,
  validate,
  mock,
  live,
  type Profile,
  type Panel,
  type Status,
  type Source,
} from "./data";
import { Recorder, parseRun, csv, save, type Run } from "./archive";
import { Plot, Spark, fmt, colors } from "./plots";
import { journal, write, clear, pending, recover } from "./recovery";
import { Controls } from "./control";
import "./theme.css";
const Scene = lazy(() => import("./scene"));
const params = new URLSearchParams(location.search);
const demo = params.get("demo");
const idle: Status = {
  kind: "status",
  connected: false,
  age: null,
  gaps: 0,
  drops: 0,
};
const pages = ["Overview", "Engineering", "Diagnostics"];
const icons = [LayoutDashboard, SlidersHorizontal, Activity];
type Layout = Array<Panel & { wide?: boolean }>;
function Studio({
  p,
  source,
  run,
  open,
}: {
  p: Profile;
  source?: Source;
  run?: Run;
  open: (run: Run) => void;
}) {
  const bus = useRef<{
    r?: Ring;
    status: Status;
    rec?: Recorder;
    stamp: number;
  }>({ r: run?.r, status: idle, stamp: performance.now() }).current;
  const [, refresh] = useState(0),
    [page, nav] = useState(0),
    [span, range] = useState(20),
    [hover, inspect] = useState<number | null>(null),
    [markers, marks] = useState<number[]>([]);
  const [paused, pause] = useState<number | null>(run?.r.at(0).t ?? null),
    [speed, rate] = useState(1),
    [playing, play] = useState(false);
  const [compare, overlay] = useState<Run>(),
    [offset, shift] = useState(0),
    [query, search] = useState(""),
    [layout, arrange] = useState<Layout>(p.panels);
  const [note, tell] = useState(""),
    [record, recording] = useState(false);
  const db = useRef<IDBDatabase | undefined>(undefined),
    journalId = useRef(""),
    saved = useRef(0);
  const [files, list] = useState<string[]>([]);
  useEffect(() => {
    if (run) return;
    let disposed = false;
    journal()
      .then((d) => {
        if (disposed) {
          d.close();
          return;
        }
        db.current = d;
        pending(d, list);
      })
      .catch(() =>
        tell("Recovery storage unavailable. Save recordings before closing."),
      );
    const timer = setInterval(() => {
      const rec = bus.rec,
        d = db.current;
      if (!rec || !d || rec.chunks.length === saved.current) return;
      write(
        d,
        journalId.current,
        saved.current,
        rec.chunks.slice(saved.current),
        () => tell("Recovery storage full. Save recording now."),
      );
      saved.current = rec.chunks.length;
    }, 1000);
    return () => {
      disposed = true;
      clearInterval(timer);
      db.current?.close();
    };
  }, []);
  function finish() {
    if (bus.rec) {
      const rec = bus.rec;
      bus.rec = undefined;
      save(rec.finish(), "srt");
      if (db.current) clear(db.current, journalId.current);
      tell("Saved · " + rec.dropped + " samples omitted");
      recording(false);
    }
  }
  useEffect(() => {
    const close = source?.((m) => {
      if (m.kind === "schema") {
        const next = new Ring(m);
        finish();
        bus.r = next;
        bus.status = idle;
        pause(null);
        inspect(null);
        marks([]);
      } else if (m.kind === "status") {
        bus.status = m;
        bus.stamp = performance.now();
      } else if (bus.r) {
        bus.r.push(m);
        bus.rec?.put(m);
      }
    });
    const t = setInterval(
      () => {
        if (document.visibilityState === "visible") refresh((i) => i + 1);
      },
      run ? 500 : 50,
    );
    return () => {
      clearInterval(t);
      close?.();
    };
  }, [source]);
  useEffect(() => {
    if (!playing || !run) return;
    let now = performance.now();
    const timer = setInterval(() => {
      const t = performance.now(),
        dt = (t - now) / 1000;
      now = t;
      pause((prev) => Math.min(run.r.last().t, (prev ?? 0) + dt * speed));
    }, 40);
    return () => clearInterval(timer);
  }, [playing, speed, run]);
  const r = bus.r,
    s = bus.status,
    last = r?.last(),
    end = last?.t ?? 0;
  const recent = r && last ? r.lower(end - 2) : 0;
  const hz =
    r && last && r.size > recent + 1
      ? (r.size - recent - 1) / (end - r.at(recent).t)
      : NaN;
  useEffect(() => {
    if (run && paused === end) play(false);
  }, [run, end, paused]);
  const key =
    "studio:v1:" +
    (r?.schema.endpoint ?? "main") +
    ":" +
    p.id +
    ":" +
    r?.schema.schema;
  useEffect(() => {
    try {
      const stored = JSON.parse(localStorage.getItem(key) ?? "null");
      if (stored) {
        validate({ ...p, panels: stored });
        arrange(stored);
      } else arrange(p.panels);
    } catch {
      arrange(p.panels);
    }
  }, [key]);
  function change(next: Layout) {
    if (next.length > 128) {
      tell("Layout limit reached");
      return;
    }
    arrange(next);
    try {
      localStorage.setItem(key, JSON.stringify(next));
    } catch {
      tell("Unable to save layout");
    }
  }
  function move(i: number, j: number) {
    const copy = layout.slice();
    copy.splice(j, 0, ...copy.splice(i, 1));
    change(copy);
  }
  const age = s.age === null ? NaN : s.age + performance.now() - bus.stamp;
  const stale =
    !r ||
    (s.playback === "Stopped" || s.playback === "Complete"
      ? performance.now() - bus.stamp > 1000
      : !(age < Math.max(500, r.schema.period_ms * r.schema.stride * 5)));
  const completed =
    p.mode !== "fixture" &&
    r &&
    last &&
    r.value(last, "running") === 0 &&
    r.value(last, "duration") <= end + 0.02;
  const state = run
    ? "Replay"
    : completed
      ? "Complete"
      : !s.connected
        ? "Disconnected"
        : !last
          ? "Waiting"
          : stale
            ? "Stale"
            : "Connected";
  const stop = paused ?? end,
    rows = r?.slice(stop - span, stop) ?? [],
    row = rows.at(-1);
  const expired = last && paused !== null && paused < r!.at(0).t;
  const panels: Layout = page === 1 ? layout : p.panels;
  function loadFile(file: File, second: boolean) {
    if (file.size > 33000000) {
      tell("File too large");
      return;
    }
    file
      .text()
      .then(parseRun)
      .then((x) => {
        if (second) {
          if (!r || !x.r.schema.signals.some((z) => p.units[z.name] === z.unit))
            throw Error("No compatible units");
          overlay(x);
          shift(r.at(0).t - x.r.at(0).t);
        } else {
          finish();
          open(x);
        }
      })
      .catch((e) => tell(String(e)));
  }
  function file(label: string, second = false) {
    return (
      <label className="action">
        {label}
        <input
          type="file"
          accept=".srt"
          onChange={(e) => {
            const f = e.target.files?.[0];
            if (f) loadFile(f, second);
            e.target.value = "";
          }}
        />
      </label>
    );
  }
  const names =
    r?.schema.signals
      .map((x) => x.name)
      .filter((n) => n.toLowerCase().includes(query.toLowerCase())) ?? [];
  const zoom = (factor: number) =>
    range(Math.min(120, Math.max(0.5, span * factor)));
  return (
    <>
      <header>
        <strong>
          <Activity size={22} />
          SRT <span>Studio</span>
        </strong>
        <div className="grow" />
        {!run && p.endpoints && p.endpoints.length > 1 && (
          <select
            aria-label="Endpoint"
            disabled={record}
            value={p.endpoint}
            onChange={(e) =>
              (location.search =
                "?source=" + encodeURIComponent(e.target.value))
            }
          >
            {p.endpoints.map((id) => (
              <option key={id}>{id}</option>
            ))}
          </select>
        )}
        <b className="badge">{p.mode}</b>
        <span className={state === "Connected" ? "ok" : "warn"}>● {state}</span>
        <small>{p.writable ? "Simulator only" : "Read only"}</small>
      </header>
      <main>
        <div className="top">
          <div>
            <small className="eyebrow">EXPERIMENT　 /　 {p.id}</small>
            <h1>{p.title}</h1>
          </div>
          <div className="actions">
            {!run && (
              <button
                disabled={!last && !record}
                onClick={() => {
                  if (record) finish();
                  else if (r) {
                    journalId.current = crypto.randomUUID();
                    saved.current = 0;
                    bus.rec = new Recorder(p, r.schema);
                    recording(true);
                  }
                }}
              >
                {record ? <Square /> : <Radio />}
                {record ? "Save recording" : "Record"}
              </button>
            )}
            {file("Open run")}
            {run && (
              <button onClick={() => location.reload()}>
                <Undo2 />
                Exit replay
              </button>
            )}
            {demo && !run && (
              <select
                aria-label="Profile"
                value={demo}
                onChange={(e) => (location.search = "?demo=" + e.target.value)}
              >
                <option value="drone">Drone</option>
                <option value="arm">Acrobot</option>
              </select>
            )}
          </div>
        </div>
        <nav>
          {pages.map((name, i) => {
            const Icon = icons[i];
            return (
              <button
                key={name}
                aria-pressed={page === i}
                onClick={() => nav(i)}
              >
                <Icon />
                {name}
              </button>
            );
          })}
        </nav>
        {files.map((id) => (
          <div key={id} className="tools">
            Recovery copy · {id.slice(0, 8)}
            <button
              onClick={() =>
                recover(db.current!, id, (text) => save(text, "srt"))
              }
            >
              Download partial
            </button>
            <button
              onClick={() => {
                if (confirm("Delete this recovery copy?")) {
                  clear(db.current!, id);
                  list(files.filter((x) => x !== id));
                }
              }}
            >
              Delete copy
            </button>
          </div>
        ))}
        {!run && p.mode === "simulator" && p.writable && r && last && (
          <Controls
            key={r.schema.session}
            p={p}
            r={r}
            enabled={state === "Connected" && !!s.playback}
            playback={s.playback || "Unavailable"}
          />
        )}
        {note && <button onClick={() => tell("")}>{note} ×</button>}
        {record && bus.rec && (
          <p>
            Recording · {(bus.rec.bytes / 1e6).toFixed(2)} MB ·{" "}
            {bus.rec.dropped} omitted{" "}
            {bus.rec.full && " · Quota reached, save now"}
          </p>
        )}
        {run && (
          <div className="tools">
            <button
              onClick={() => {
                if (paused === end) pause(r!.at(0).t);
                play(!playing);
              }}
            >
              {playing ? "Pause" : "Play"}
            </button>
            <button
              onClick={() => {
                play(false);
                pause(r!.at(Math.min(r!.lower(stop, true), r!.size - 1)).t);
              }}
            >
              Step
            </button>
            <input
              type="range"
              aria-label="Seek"
              min={r!.at(0).t}
              max={end}
              step=".001"
              value={stop}
              onChange={(e) => pause(+e.target.value)}
            />
            <select
              aria-label="Speed"
              value={speed}
              onChange={(e) => rate(+e.target.value)}
            >
              {[0.25, 0.5, 1, 2, 4].map((v) => (
                <option key={v} value={v}>
                  {v}×
                </option>
              ))}
            </select>
            {file("Compare", true)}
            {compare && (
              <label>
                Orange · offset (s){" "}
                <input
                  type="number"
                  step=".1"
                  value={offset}
                  onChange={(e) => shift(+e.target.value)}
                />
                <button onClick={() => overlay(undefined)}>Remove</button>
              </label>
            )}
            {run.partial ? "Partial file · " : ""}
            {run.dropped} omitted
          </div>
        )}
        <div className="tools">
          <strong>{fmt(stop)} s</strong>
          {!run && (
            <button
              disabled={!last}
              onClick={() => pause(paused === null ? end : null)}
            >
              {paused === null ? <Pause /> : <Play />}
              {paused === null ? "Freeze" : "Resume"}
            </button>
          )}
          <button aria-label="Zoom in" onClick={() => zoom(0.5)}>
            −
          </button>
          {fmt(span, 1)} s window
          <button aria-label="Zoom out" onClick={() => zoom(2)}>
            +
          </button>
          <span className="grow" />
          {markers.length > 0 && (
            <button onClick={() => marks([])}>
              {markers.map((x) => fmt(x)).join(" → ")}{" "}
              {markers.length === 2
                ? " Δ " + fmt(Math.abs(markers[0] - markers[1])) + " s"
                : ""}{" "}
              ×
            </button>
          )}
          <button
            disabled={!row}
            onClick={() =>
              r &&
              save(
                csv(
                  r,
                  rows,
                  page === 1 ? names : r.schema.signals.map((x) => x.name),
                ),
                "csv",
              )
            }
          >
            <Download />
            CSV
          </button>
        </div>
        {page === 1 && r && (
          <div className="tools">
            <input
              placeholder="Find signal"
              value={query}
              onChange={(e) => search(e.target.value)}
            />
            {names.map((n) => (
              <button
                key={n}
                onClick={() =>
                  change([
                    ...layout,
                    {
                      id: crypto.randomUUID(),
                      kind: "series",
                      title: n,
                      signals: [n],
                      options: {},
                    },
                  ])
                }
              >
                <Plus />
                {n}
              </button>
            ))}
            <button onClick={() => change(p.panels)}>Restore defaults</button>
          </div>
        )}
        {page === 2 ? (
          <section>
            <h3>Transport health</h3>
            <dl>
              {Object.entries({
                Endpoint: r?.schema.endpoint,
                Session: r?.schema.session,
                Schema: r?.schema.schema,
                Connection: run ? "File" : s.connected ? "Open" : "Closed",
                "Observed rate (source time)": fmt(hz, 1) + " Hz",
                "Expected frequency": r
                  ? fmt(1000 / r.schema.period_ms / r.schema.stride) + " Hz"
                  : "—",
                "Sample age": fmt(age, 0) + " ms",
                "Gap events": run?.gaps ?? s.gaps,
                "Gateway drops": s.drops,
                "Samples retained": r?.size,
                "Last error": s.problem,
              }).map(([k, v]) => (
                <div key={k}>
                  <dt>{k}</dt>
                  <dd>{v || v === 0 ? v : "—"}</dd>
                </div>
              ))}
            </dl>
          </section>
        ) : !r || !row ? (
          <section>
            {expired
              ? "Frozen history expired. Resume to see current samples."
              : "Waiting for samples · " + (s.problem ?? "")}
          </section>
        ) : (
          <div className="gridbox">
            {panels.map((a, i) => {
              const bad = a.signals.filter(
                (n) =>
                  r.schema.signals[r.index.get(n) ?? -1]?.unit !== p.units[n],
              );
              const props = {
                r,
                a,
                rows,
                hover,
                inspect,
                markers,
                mark: (v: number) =>
                  marks(markers.length === 2 ? [v] : [...markers, v]),
                compare,
                offset,
                zoom,
              };
              if (a.kind === "parameter")
                return p.mode === "fixture" && p.writable && !run ? (
                  <Controls
                    key={r.schema.session}
                    r={r}
                    p={p}
                    enabled={state === "Connected" && paused === null}
                  />
                ) : null;
              return (
                <section
                  key={a.id}
                  className={a.wide ? "wide" : a.kind}
                  style={{ color: colors[i % 5] }}
                >
                  {page === 1 && (
                    <div className="edit">
                      <button
                        disabled={!i}
                        aria-label="Move earlier"
                        onClick={() => move(i, i - 1)}
                      >
                        <ArrowUp />
                      </button>
                      <button
                        disabled={i === layout.length - 1}
                        aria-label="Move later"
                        onClick={() => move(i, i + 1)}
                      >
                        <ArrowDown />
                      </button>
                      <button
                        aria-label="Resize"
                        onClick={() =>
                          change(
                            layout.map((x) =>
                              x === a ? { ...x, wide: !x.wide } : x,
                            ),
                          )
                        }
                      >
                        <Expand />
                      </button>
                      <button
                        aria-label="Remove"
                        onClick={() => change(layout.filter((x) => x !== a))}
                      >
                        <X />
                      </button>
                    </div>
                  )}
                  <h3>{a.title}</h3>
                  {bad.length ? (
                    <p>Missing or incompatible · {bad.join(", ")}</p>
                  ) : a.kind === "metric" ? (
                    <div className="reading">
                      <strong>
                        {fmt(r.metric(row, a))}{" "}
                        <small>{p.units[a.signals[0]]}</small>
                      </strong>
                      <Spark
                        values={rows
                          .filter(
                            (_, j) => j % Math.ceil(rows.length / 90) === 0,
                          )
                          .map((x) => r.metric(x, a))}
                      />
                    </div>
                  ) : a.kind === "scene" ? (
                    <Suspense fallback="Loading scene…">
                      <Scene {...props} />
                    </Suspense>
                  ) : (
                    <Plot {...props} />
                  )}
                </section>
              );
            })}
          </div>
        )}
        <footer>
          Click a time plot twice to measure Δt　·　{run?.gaps ?? s.gaps}{" "}
          gaps　·　{s.drops} gateway drops　·　{r?.size ?? 0} samples
        </footer>
      </main>
    </>
  );
}
function App({ p, source }: { p: Profile; source: Source }) {
  const [run, setRun] = useState<Run>(),
    [epoch, restart] = useState(0);
  function open(x: Run) {
    setRun(x);
    restart((v) => v + 1);
  }
  return (
    <Studio
      key={epoch}
      p={run?.profile ?? p}
      source={run ? undefined : source}
      run={run}
      open={open}
    />
  );
}
const root = createRoot(document.getElementById("root")!);
async function start() {
  const p = validate(
    demo
      ? { ...(demo === "arm" ? arm : drone), mode: "mock" }
      : await (await fetch("/api/v1/config" + sourceQuery)).json(),
  );
  root.render(
    <App p={p} source={demo ? mock(p, params.get("scenario") ?? "") : live} />,
  );
}
start().catch(() =>
  root.render(
    <main>
      Gateway unavailable. <a href="?demo=drone">Open labeled mock workspace</a>
    </main>,
  ),
);
