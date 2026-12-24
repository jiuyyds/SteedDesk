import assert from "node:assert/strict";
import test from "node:test";
import { createHostPointer, videoRect } from "../src/hostPointer.ts";

function session(t) {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const queries = [], positions = [];
  const cursor = createHostPointer(q => queries.push(q), p => positions.push(p));
  const sample = (x, extra) => cursor.receive({
    id: queries.at(-1)?.id, follow: true, x, y: 50, width: 200, height: 100, ...extra,
  });
  return { cursor, queries, positions, sample };
}

test("only a negotiated stream shows movement after its initial position", t => {
  const { cursor, queries, positions, sample } = session(t);
  cursor.enable(false);
  cursor.local("move", false);
  t.mock.timers.tick(200);
  assert.deepEqual(queries, []);
  cursor.enable(true);
  cursor.enable(true);
  assert.deepEqual(queries, [{ type: "query_pointer_position", id: 1, follow: true }]);
  sample(20);
  sample(20);
  sample(40, { id: 2 });
  sample(200);
  sample(40, { height: 0 });
  sample("50");
  assert.deepEqual(positions, []);
  sample(60);
  sample(90);
  assert.deepEqual(positions, [[0.3, 0.5], [0.45, 0.5]]);
});

test("one-shot replies and unsupported hosts leave the native cursor alone", t => {
  const { cursor, positions, sample } = session(t);
  cursor.enable(true);
  sample(40, { follow: undefined });
  sample(60, { follow: undefined });
  assert.deepEqual(cursor.local("button", true), null);
  assert.deepEqual(positions, []);
});

test("clicks hit the visible host pointer, then physical movement takes over", t => {
  const { cursor, queries, positions, sample } = session(t);
  cursor.enable(true);
  sample(20);
  sample(150);
  assert.deepEqual(cursor.local("button", true), [0.75, 0.5]);
  sample(100);
  t.mock.timers.tick(500);
  assert.equal(queries.length, 1);
  assert.deepEqual(cursor.local("button", false), [0.75, 0.5]);
  assert.deepEqual(positions.at(-1), [0.75, 0.5], "Keep the arrow still until the local mouse moves");
  assert.deepEqual(cursor.local("button", true), [0.75, 0.5], "A second click must hit the same target");
  assert.deepEqual(cursor.local("button", false), [0.75, 0.5]);
  t.mock.timers.tick(80);
  cursor.local("move", false);
  t.mock.timers.tick(80);
  assert.equal(queries.length, 1);
  t.mock.timers.tick(20);
  assert.equal(queries.length, 2);
  sample(50);
  sample(100, { id: 1 });
  assert.equal(positions.at(-1), null);
  sample(70);
  assert.deepEqual(positions.at(-1), [0.35, 0.5]);
  cursor.local("button", true);
  cursor.local("move", true);
  assert.equal(cursor.local("button", false), null, "drag ends at the local pointer");
});

test("pointer lock, in-video cursor and disconnect invalidate outstanding work", t => {
  const { cursor, queries, positions, sample } = session(t);
  cursor.enable(true);
  sample(20);
  sample(50);
  cursor.lock(true);
  sample(80);
  assert.equal(positions.at(-1), null);
  cursor.lock(false);
  assert.equal(queries.length, 2);
  cursor.local("move", false);
  cursor.enable(false);
  t.mock.timers.tick(200);
  sample(90);
  assert.equal(positions.at(-1), null);
  assert.equal(queries.length, 2);
});

test("letterboxing is shared by host pointer placement and local mouse input", () => {
  const stream = { width: 1920, height: 1080 };
  assert.deepEqual(videoRect({ width: 1280, height: 900 }, stream),
    { x: 0, y: 90, width: 1280, height: 720 });
  assert.deepEqual(videoRect({ width: 1600, height: 720 }, stream),
    { x: 160, y: 0, width: 1280, height: 720 });
});
