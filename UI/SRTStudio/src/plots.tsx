import { useState } from "react";
import { Ring, type Row, type Panel } from "./data";
import type { Run } from "./archive";
export const colors = ["#55adff", "#b69afa", "#41e1b0", "#ffbf69", "#f78c99"];
export const fmt = (v: number, d = 2) =>
  Number.isFinite(v) ? (Math.abs(v) < 0.5 * 10 ** -d ? 0 : v).toFixed(d) : "—";
export function trace(points: number[][]) {
  let pen = false,
    path = "";
  for (const [x, y] of points) {
    if (!Number.isFinite(x + y)) {
      pen = false;
      continue;
    }
    path += (pen ? "L" : "M") + x.toFixed(1) + " " + y.toFixed(1);
    pen = true;
  }
  return path;
}
export function Spark({ values }: { values: number[] }) {
  const data = values.filter(Number.isFinite);
  const low = Math.min(...data),
    high = Math.max(...data);
  const span = Math.max(high - low, 0.02),
    min = (high + low - span) / 2;
  return (
    <svg viewBox="0 0 120 32" className="spark" preserveAspectRatio="none">
      <path
        d={trace(
          values.map((v, i) => [
            (120 * i) / values.length,
            28 - (24 * (v - min)) / span,
          ]),
        )}
        stroke="currentColor"
        strokeWidth="1.6"
        fill="none"
      />
    </svg>
  );
}
export type PlotProps = {
  r: Ring;
  rows: Row[];
  a: Panel;
  hover: number | null;
  inspect: (t: number | null) => void;
  mark: (t: number) => void;
  markers: number[];
  compare?: Run;
  offset: number;
  zoom: (factor: number) => void;
};
export function Plot({
  r,
  rows,
  a,
  hover,
  inspect,
  mark,
  markers,
  compare,
  offset,
  zoom,
}: PlotProps) {
  const [hidden, hide] = useState<string[]>([]);
  const xy = a.kind === "xy",
    names = xy ? a.signals.slice(1) : a.signals;
  const start = rows[0].t,
    end = rows.at(-1)!.t;
  const sets = names.map((n, i) => ({
    name: n,
    i,
    dash: n.endsWith("_ref"),
    ring: r,
    data: rows,
    shift: 0,
  }));
  if (compare && !xy)
    names.forEach((n, i) => {
      if (
        compare.r.schema.signals.some(
          (s) =>
            s.name === n && s.unit === r.schema.signals[r.index.get(n)!].unit,
        )
      )
        sets.push({
          name: n,
          i,
          dash: true,
          ring: compare.r,
          data: compare.r.slice(start - offset, end - offset),
          shift: offset,
        });
    });
  const lines = sets
    .filter((x) => !hidden.includes(x.name))
    .map(({ ring, data, name, i, dash, shift }) => {
      let pts: number[][] = [];
      // Retain both extrema of each time bucket in chronological order.
      const stride = xy ? 1 : Math.max(1, Math.ceil(data.length / 440));
      for (let j = 0; j < data.length; j += stride) {
        let lo = Infinity,
          hi = -Infinity,
          l = j,
          h = j,
          broken = false;
        for (let k = j; k < Math.min(j + stride, data.length); k++) {
          const v = ring.value(data[k], name);
          if (v < lo) {
            lo = v;
            l = k;
          }
          if (v > hi) {
            hi = v;
            h = k;
          }
          if (!Number.isFinite(v) || data[k].gap) broken = true;
        }
        if (broken) {
          // Never connect extrema across a missing row within a bucket.
          for (let k = j; k < Math.min(data.length, j + stride); k++) {
            if (data[k].gap) pts.push([NaN, NaN]);
            pts.push([
              xy ? ring.value(data[k], a.signals[0]) : data[k].t + shift,
              ring.value(data[k], name),
            ]);
          }
          continue;
        }
        for (const k of l === h ? [l] : [Math.min(l, h), Math.max(l, h)])
          pts.push([
            xy ? ring.value(data[k], a.signals[0]) : data[k].t + shift,
            ring.value(data[k], name),
          ]);
      }
      return { pts, i, dash, other: ring !== r };
    });
  let xmin = xy ? Infinity : start,
    xmax = xy ? -Infinity : end,
    ymin = Infinity,
    ymax = -Infinity;
  for (const line of lines)
    for (const [x, y] of line.pts)
      if (Number.isFinite(x + y)) {
        xmin = Math.min(xmin, x);
        xmax = Math.max(xmax, x);
        ymin = Math.min(ymin, y);
        ymax = Math.max(ymax, y);
      }
  if (!Number.isFinite(ymin))
    return (
      <p>
        No valid samples <button onClick={() => hide([])}>Show all</button>
      </p>
    );
  // Keep a useful scale when a controlled state settles at its target.
  if (xy && xmax - xmin < 0.04) {
    const mid = (xmin + xmax) / 2;
    xmin = mid - 0.02;
    xmax = mid + 0.02;
  }
  const pad = Math.max((ymax - ymin) * 0.1, (0.04 - (ymax - ymin)) / 2);
  ymin -= pad;
  ymax += pad;
  const dx = xmax - xmin || 1,
    X = (x: number) => 56 + ((x - xmin) * 460) / dx,
    Y = (y: number) => 15 + (144 * (ymax - y)) / (ymax - ymin);
  const time = (e: React.MouseEvent<SVGSVGElement>) => {
    const b = e.currentTarget.getBoundingClientRect();
    return (
      xmin +
      dx *
        Math.min(
          1,
          Math.max(0, (((e.clientX - b.left) / b.width) * 530 - 56) / 460),
        )
    );
  };
  const sample =
    hover === null
      ? rows.at(-1)!
      : (rows.find((x) => x.t >= hover) ?? rows.at(-1)!);
  return (
    <>
      <div className="legend">
        {names.map((n, i) => (
          <button
            key={n}
            style={{
              color: colors[i % 5],
              opacity: hidden.includes(n) ? 0.5 : 1,
            }}
            onClick={() =>
              hide(
                hidden.includes(n)
                  ? hidden.filter((v) => v !== n)
                  : [...hidden, n],
              )
            }
          >
            {n}　{fmt(r.value(sample, n))}
          </button>
        ))}
        <small>
          {xy ? a.signals[0] + " → " + names[0] : "s"} ·{" "}
          {r.schema.signals[r.index.get(names[0])!].unit}
        </small>
      </div>
      <svg
        className="plot"
        viewBox="0 0 530 188"
        preserveAspectRatio="none"
        onMouseMove={(e) => !xy && inspect(time(e))}
        onMouseLeave={() => inspect(null)}
        onClick={(e) => !xy && mark(time(e))}
        onWheel={(e) => !xy && zoom(e.deltaY > 0 ? 1.3 : 0.75)}
      >
        {[0, 1, 2, 3, 4].map((i) => (
          <g key={i}>
            <path
              d={"M56 " + (15 + i * 36) + "h460 M" + (56 + i * 115) + " 15v144"}
              stroke="#253141"
            />
            <text x="48" y={19 + i * 36} textAnchor="end">
              {fmt(ymax - (i * (ymax - ymin)) / 4)}
            </text>
            <text x={56 + i * 115} y="181" textAnchor="middle">
              {fmt(xmin + (i * dx) / 4, dx < 0.4 ? 2 : 1)}
            </text>
          </g>
        ))}
        {lines.map(({ pts, i, dash, other }, j) => (
          <path
            key={j}
            stroke={other ? "#ffbf69" : colors[i % 5]}
            d={trace(pts.map(([x, y]) => [X(x), Y(y)]))}
            fill="none"
            strokeDasharray={dash ? "6 4" : ""}
            strokeWidth="2"
            vectorEffect="non-scaling-stroke"
          />
        ))}
        {!xy &&
          [hover, ...markers].map(
            (v, i) =>
              v !== null &&
              v >= xmin &&
              v <= xmax && (
                <path
                  key={i}
                  stroke={i ? "orange" : "#abbdd3"}
                  d={"M" + X(v) + " 15v144"}
                />
              ),
          )}
      </svg>
    </>
  );
}
