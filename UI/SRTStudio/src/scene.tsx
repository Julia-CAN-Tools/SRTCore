import { Canvas } from "@react-three/fiber";
import { useState } from "react";
import { segments } from "./pose";
import type { PlotProps } from "./plots";
import { trace } from "./plots";
const gl = !!document.createElement("canvas").getContext("webgl2");
export default function Scene({ a, r, rows, hover }: PlotProps) {
  const [flat, toggle] = useState(!gl),
    [scale, zoom] = useState(1);
  const target = hover ?? rows.at(-1)!.t;
  const idx = Math.min(r.size - 1, r.lower(target));
  const row = r.at(idx),
    prev = r.at(Math.max(0, idx - 1));
  if (row.gap && target < row.t) return <p>Telemetry gap</p>;
  const alpha =
    row.t === prev.t || row.gap
      ? 1
      : Math.max(0, Math.min(1, (target - prev.t) / (row.t - prev.t)));
  const v = a.signals.map((n) =>
      alpha === 1
        ? r.value(row, n)
        : r.value(prev, n) * (1 - alpha) + r.value(row, n) * alpha,
    ),
    links = a.options.model === "links";
  if (!v.slice(0, links ? 2 : 3).every(Number.isFinite))
    return <p>Pose unavailable</p>;
  const bars = links
    ? segments(v, a.options.lengths!)
    : [{ x: v[0], y: v[1] - 3, angle: v[2], length: 1.6 }];
  const unit = links ? 40 : 26;
  const forces = v
    .slice(3, 5)
    .map((x) => (Number.isFinite(x) ? Math.max(0, x) * 0.12 : 0));
  const trail = links
    ? ""
    : trace(
        rows
          .filter((x) => x.t <= row.t)
          .flatMap((x) => [
            ...(x.gap ? [[NaN, NaN]] : []),
            [
              unit * r.value(x, a.signals[0]),
              unit * (3 - r.value(x, a.signals[1])),
            ],
          ]),
      );
  return (
    <>
      <div className="legend">
        <button disabled={!gl} onClick={() => toggle(!flat)}>
          {flat ? "2D" : "3D"} view
        </button>
        <button onClick={() => zoom(scale === 1 ? 1.4 : 1)}>
          {" "}
          {scale === 1 ? "Zoom in" : "Reset camera"}
        </button>
        <small>{links ? "Absolute angles" : "Y–Z · 1 m grid"}</small>
      </div>
      <div
        className="scene"
        style={{ backgroundSize: unit * scale + "px " + unit * scale + "px" }}
      >
        <svg width="100%" height="100%">
          <g
            transform={"translate(0 0) scale(" + scale + ")"}
            style={{ transformOrigin: "50% 50%" }}
          >
            <svg x="50%" y="50%" overflow="visible">
              {!links && (
                <>
                  <path
                    d={trail}
                    fill="none"
                    stroke="#54b6ff"
                    strokeWidth="2"
                  />
                  {Number.isFinite(v[5]) && (
                    <circle
                      cx={unit * a.options.target!}
                      cy={unit * (3 - v[5])}
                      r="10"
                      stroke="#cbb4ff"
                      fill="none"
                      strokeDasharray="3 3"
                    />
                  )}
                </>
              )}
              {bars.map((b, i) => (
                <g
                  key={i}
                  transform={
                    "translate(" +
                    b.x * unit +
                    " " +
                    -b.y * unit +
                    ") rotate(" +
                    (-b.angle * 180) / Math.PI +
                    ")"
                  }
                >
                  {flat && (
                    <>
                      <rect
                        x={(-b.length * unit) / 2}
                        y="-4"
                        width={b.length * unit}
                        height="8"
                        rx="4"
                        transform={links ? "rotate(90)" : ""}
                        fill={i ? "#38dfb2" : "#70baff"}
                      />
                      <circle r="6" fill="white" />
                    </>
                  )}
                  {!links &&
                    forces.map(
                      (h, k) =>
                        h > 0 && (
                          <path
                            key={k}
                            d={
                              "M" +
                              (k - 0.5) * unit * 1.4 +
                              " 0v-" +
                              h * unit +
                              "l-3 4m3 -4l3 4"
                            }
                            stroke="#41e1b0"
                            fill="none"
                          />
                        ),
                    )}
                </g>
              ))}
            </svg>
          </g>
        </svg>
        {!flat && (
          <Canvas
            orthographic
            frameloop="demand"
            camera={{ position: [0, 0, 8], zoom: unit * scale }}
            dpr={[1, 2]}
          >
            <ambientLight intensity={1.5} />
            <directionalLight position={[2, 4, 5]} intensity={3} />
            {bars.map((b, i) => (
              <group
                key={i}
                position={[b.x, b.y, 0]}
                rotation={[0, 0, b.angle]}
              >
                <mesh>
                  <boxGeometry
                    args={
                      links ? [0.14, b.length, 0.15] : [b.length, 0.13, 0.25]
                    }
                  />
                  <meshStandardMaterial color={i ? "#30efb4" : "#56acff"} />
                </mesh>
                <mesh position={[0, links ? b.length / 2 : 0, 0]}>
                  <sphereGeometry args={[0.18]} />
                  <meshStandardMaterial color="white" />
                </mesh>
                {!links &&
                  [-0.7, 0.7].map((x) => (
                    <mesh
                      key={x}
                      position={[x, 0.12, 0]}
                      rotation={[0.38, 0, 0]}
                    >
                      <cylinderGeometry args={[0.37, 0.37, 0.06]} />
                      <meshStandardMaterial color="#94cbff" />
                    </mesh>
                  ))}
              </group>
            ))}
          </Canvas>
        )}
      </div>
    </>
  );
}
