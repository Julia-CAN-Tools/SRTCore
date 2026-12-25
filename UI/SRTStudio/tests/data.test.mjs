import test from "node:test";
import assert from "node:assert/strict";
import { Ring, validate } from "../src/data.ts";
import { Recorder, parseRun, csv } from "../src/archive.ts";
import { segments, thrust } from "../src/pose.ts";
import { readFileSync } from "node:fs";
const { schema, batch } = JSON.parse(readFileSync("contracts/v1/example.json"));
const p = validate(
  JSON.parse(
    readFileSync(
      "../../../DroneExample/DroneExperiment.jl/examples/studio.json",
    ),
  ),
);
test("ring handles nulls, signed error, wraps, rejects stale packets", () => {
  const r = new Ring(schema);
  r.push(batch);
  assert.equal(r.metric(r.at(0), p.panels[2]), 2);
  assert(Number.isNaN(r.last().v[0]));
  for (const b of [
    batch,
    { ...batch, session: "other" },
    { ...batch, columns: [] },
  ])
    assert.throws(() => r.push(b));
  r.push({ ...batch, first: "9", times: [1, 1.02] });
  assert.equal(r.size, 3);
  assert.equal(r.at(1).gap, true);
  assert.equal(r.last().step, 11n);
});
test("archive preserves source data and cannot grant write access", () => {
  const rec = new Recorder({ ...p, token: "secret", writable: true }, schema);
  rec.put(batch);
  const s = rec.finish();
  assert(!s.includes("secret"));
  const { profile, r } = parseRun(s);
  assert(!profile.writable);
  assert(csv(r, r.slice(), ["z"]).includes("3,0.02,0,"));
  assert(parseRun(s.slice(0, -8)).partial);
  rec.cap = 1;
  rec.put(batch);
  rec.flush();
  assert(rec.full);
  assert.equal(rec.dropped, 2);
});
test("absolute angles and thrust convention", () => {
  const a = segments([Math.PI / 2, 0], [1, 1]);
  assert.equal(a[1].x, 1);
  assert(Math.abs(a[1].y + 0.5) < 1e-10);
  assert.equal(thrust(Math.PI / 2)[0], -1);
});
test("1 kHz, 120 s synthetic, twelve channels", () => {
  const r = new Ring({
    ...schema,
    limit: 12500,
    period_ms: 1,
    stride: 1,
    signals: Array.from({ length: 12 }, (_, i) => ({
      name: "s" + i,
      unit: "m",
    })),
  });
  const start = performance.now();
  for (let k = 0; k < 120000; k += 50)
    r.push({
      ...batch,
      first: String(k),
      stride: 1,
      times: Array.from({ length: 50 }, (_, j) => (k + j) / 1000),
      columns: Array.from({ length: 12 }, () => Array(50).fill(1)),
    });
  console.log(
    "ingestion ms",
    performance.now() - start,
    "heap MB",
    process.memoryUsage().heapUsed / 1e6,
  );
  assert.equal(r.size, 12500);
  assert.equal(r.last().step, 119999n);
});
