"use strict";
// Unit tests for Resources/stream-core.js. Zero dependencies: run with
//   node --test Tests/js/stream-core.test.js
const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");

const resourcesDir = path.join(__dirname, "..", "..", "Resources");
const core = require(path.join(resourcesDir, "stream-core.js"));

function videoPacket({ kind = 0x01, key = 1, tsMs = 0, width = 0, height = 0, payload = [] }) {
  const buf = new ArrayBuffer(10 + payload.length);
  const view = new DataView(buf);
  view.setUint8(0, kind);
  view.setUint8(1, key);
  view.setUint32(2, tsMs, false);
  view.setUint16(6, width, false);
  view.setUint16(8, height, false);
  new Uint8Array(buf, 10).set(payload);
  return buf;
}

function audioPacket({ sampleRate = 48000, channels = 2, samples = [], extraBytes = 0 }) {
  const buf = new ArrayBuffer(6 + samples.length * 2 + extraBytes);
  const view = new DataView(buf);
  view.setUint8(0, 0x02);
  view.setUint32(1, sampleRate, false);
  view.setUint8(5, channels);
  new Int16Array(buf, 6, samples.length).set(samples);
  return buf;
}

test("parsePacket reads an H.264 keyframe header", () => {
  const pkt = core.parsePacket(videoPacket({
    kind: 0x01, key: 1, tsMs: 0x01020304, width: 1600, height: 900, payload: [0, 0, 0, 1, 0x67],
  }));
  assert.equal(pkt.kind, "video");
  assert.equal(pkt.codec, "h264");
  assert.equal(pkt.isKey, true);
  assert.equal(pkt.tsMs, 0x01020304);
  assert.equal(pkt.width, 1600);
  assert.equal(pkt.height, 900);
  assert.deepEqual(Array.from(pkt.payload), [0, 0, 0, 1, 0x67]);
});

test("parsePacket reads an HEVC delta frame and big-endian extremes", () => {
  const pkt = core.parsePacket(videoPacket({
    kind: 0x03, key: 0, tsMs: 0xffffffff, width: 3840, height: 2160, payload: [9],
  }));
  assert.equal(pkt.codec, "hevc");
  assert.equal(pkt.isKey, false);
  assert.equal(pkt.tsMs, 4294967295);
  assert.equal(pkt.width, 3840);
  assert.equal(pkt.height, 2160);
  assert.equal(pkt.payload.length, 1);
});

test("parsePacket treats only keyframe flag 1 as a keyframe", () => {
  assert.equal(core.parsePacket(videoPacket({ key: 2 })).isKey, false);
});

test("parsePacket accepts a video packet with an empty payload", () => {
  const pkt = core.parsePacket(videoPacket({ width: 2, height: 2 }));
  assert.equal(pkt.payload.length, 0);
});

test("parsePacket rejects truncated, unknown and non-buffer input", () => {
  assert.equal(core.parsePacket(new ArrayBuffer(0)), null);
  assert.equal(core.parsePacket(videoPacket({}).slice(0, 9)), null);
  assert.equal(core.parsePacket(audioPacket({}).slice(0, 5)), null);
  assert.equal(core.parsePacket(new Uint8Array([0x7f, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10]).buffer), null);
  assert.equal(core.parsePacket("not a buffer"), null);
  assert.equal(core.parsePacket(null), null);
});

test("parsePacket reads a PCM16 audio packet", () => {
  const pkt = core.parsePacket(audioPacket({ sampleRate: 48000, channels: 2, samples: [1, -1, 32767, -32768] }));
  assert.equal(pkt.kind, "audio");
  assert.equal(pkt.sampleRate, 48000);
  assert.equal(pkt.channels, 2);
  assert.deepEqual(Array.from(pkt.samples), [1, -1, 32767, -32768]);
});

test("parsePacket ignores a trailing odd audio byte instead of throwing", () => {
  const pkt = core.parsePacket(audioPacket({ samples: [5, 6], extraBytes: 1 }));
  assert.deepEqual(Array.from(pkt.samples), [5, 6]);
});

test("parsePacket rejects audio with zero channels or zero sample rate", () => {
  assert.equal(core.parsePacket(audioPacket({ channels: 0, samples: [1, 2] })), null);
  assert.equal(core.parsePacket(audioPacket({ sampleRate: 0, samples: [1, 2] })), null);
});

test("clampPan snaps back to centre at 1x", () => {
  assert.deepEqual(core.clampPan({ zoom: 1, panX: 120, panY: -80 }, 400, 800), { zoom: 1, panX: 0, panY: 0 });
  assert.deepEqual(core.clampPan({ zoom: 1.01, panX: 5, panY: 5 }, 400, 800), { zoom: 1, panX: 0, panY: 0 });
});

test("clampPan limits the pan to 65% of the extra size", () => {
  // zoom 2 on a 400x800 viewport: limits are 400*1*0.65 = 260 and 800*1*0.65 = 520
  assert.deepEqual(core.clampPan({ zoom: 2, panX: 1000, panY: -1000 }, 400, 800), { zoom: 2, panX: 260, panY: -520 });
  assert.deepEqual(core.clampPan({ zoom: 2, panX: -1000, panY: 1000 }, 400, 800), { zoom: 2, panX: -260, panY: 520 });
});

test("clampPan leaves an in-range pan untouched", () => {
  assert.deepEqual(core.clampPan({ zoom: 3, panX: 10, panY: -20 }, 400, 800), { zoom: 3, panX: 10, panY: -20 });
});

test("normCoords maps into 0..1 and clamps outside points", () => {
  const rect = { left: 100, top: 50, width: 200, height: 100 };
  assert.deepEqual(core.normCoords(100, 50, rect), { nx: 0, ny: 0 });
  assert.deepEqual(core.normCoords(300, 150, rect), { nx: 1, ny: 1 });
  assert.deepEqual(core.normCoords(200, 100, rect), { nx: 0.5, ny: 0.5 });
  assert.deepEqual(core.normCoords(0, 0, rect), { nx: 0, ny: 0 });
  assert.deepEqual(core.normCoords(9999, 9999, rect), { nx: 1, ny: 1 });
});

test("normCoords survives a zero-sized rectangle", () => {
  const out = core.normCoords(10, 10, { left: 0, top: 0, width: 0, height: 0 });
  assert.ok(Number.isFinite(out.nx) && Number.isFinite(out.ny));
  assert.deepEqual(out, { nx: 1, ny: 1 });
});

test("pointerAcceleration equals the sensitivity for no movement", () => {
  assert.equal(core.pointerAcceleration(0, 0, 1.3), 1.3);
});

test("pointerAcceleration grows with speed and is capped at 3.2x", () => {
  const slow = core.pointerAcceleration(1, 0, 1);
  const medium = core.pointerAcceleration(10, 0, 1);
  const fast = core.pointerAcceleration(60, 80, 1);
  assert.ok(slow > 1 && slow < medium && medium < fast, `${slow} < ${medium} < ${fast}`);
  assert.ok(Math.abs(slow - 1.18) < 1e-12);
  assert.ok(Math.abs(core.pointerAcceleration(100000, 0, 1) - 3.2) < 1e-12);
  assert.ok(Math.abs(core.pointerAcceleration(100000, 0, 2) - 6.4) < 1e-12);
});

test("pointerAcceleration depends on distance, not direction", () => {
  assert.equal(core.pointerAcceleration(3, 4, 1), core.pointerAcceleration(-5, 0, 1));
});

test("a plain <script> load publishes the same API on the global object", () => {
  const source = fs.readFileSync(path.join(resourcesDir, "stream-core.js"), "utf8");
  const sandbox = {};
  vm.createContext(sandbox);
  vm.runInContext(source, sandbox, { filename: "stream-core.js" });
  assert.deepEqual(Object.keys(sandbox.BookCastCore).sort(), Object.keys(core).sort());
  assert.equal(sandbox.BookCastCore.pointerAcceleration(0, 0, 2), 2);
});

test("every script index.html loads exists and has a static route in the server", () => {
  const html = fs.readFileSync(path.join(resourcesDir, "index.html"), "utf8");
  const server = fs.readFileSync(path.join(resourcesDir, "..", "Sources", "WebSocketServer.swift"), "utf8");
  const scripts = Array.from(html.matchAll(/<script\s+src="([^"]+)"/g), (m) => m[1]);
  assert.ok(scripts.includes("/stream-core.js") && scripts.includes("/app.js"));
  assert.ok(scripts.indexOf("/stream-core.js") < scripts.indexOf("/app.js"), "stream-core.js must load before app.js");
  for (const src of scripts) {
    assert.ok(fs.existsSync(path.join(resourcesDir, src.slice(1))), `${src} is missing from Resources/`);
    assert.ok(server.includes(`path == "${src}"`), `${src} has no route in WebSocketServer.swift`);
  }
});

test("keyMessage sends the physical key code with the produced key and modifiers", () => {
  const msg = core.keyMessage({ key: "!", code: "Digit1", shiftKey: true }, true, new Set());
  assert.deepEqual(msg, { type: "key", key: "!", code: "Digit1", down: true, mods: ["shift"] });
});

test("keyMessage renames the browser's forward Delete and keeps Backspace", () => {
  assert.equal(core.keyMessage({ key: "Delete", code: "Delete" }, true).key, "forwarddelete");
  assert.equal(core.keyMessage({ key: "Backspace", code: "Backspace" }, true).key, "Backspace");
});

test("keyMessage omits an unusable code and merges sticky modifiers without duplicates", () => {
  const msg = core.keyMessage({ key: "a", code: "Unidentified", metaKey: true }, false, new Set(["cmd", "shift"]));
  assert.equal("code" in msg, false);
  assert.deepEqual(msg.mods, ["cmd", "shift"]);
  assert.equal(msg.down, false);
  assert.equal("code" in core.keyMessage({ key: "a", code: "" }, true), false);
});

test("compositionEdit types only the new tail of a growing composing word", () => {
  assert.deepEqual(core.compositionEdit("", "t"), { backspaces: 0, text: "t" });
  assert.deepEqual(core.compositionEdit("t", "th"), { backspaces: 0, text: "h" });
  assert.deepEqual(core.compositionEdit("th", "th"), { backspaces: 0, text: "" });
});

test("compositionEdit erases and retypes what autocorrect rewrote", () => {
  assert.deepEqual(core.compositionEdit("teh", "the"), { backspaces: 2, text: "he" });
  assert.deepEqual(core.compositionEdit("hello", "hell"), { backspaces: 1, text: "" });
  assert.deepEqual(core.compositionEdit("abc", ""), { backspaces: 3, text: "" });
});

test("compositionEdit counts an emoji as one character", () => {
  assert.deepEqual(core.compositionEdit("a\u{1F600}", "a\u{1F601}"), { backspaces: 1, text: "\u{1F601}" });
});

test("nextClickCount continues a tap sequence inside the window and caps at a triple click", () => {
  assert.equal(core.nextClickCount(0, 10, 260), 1);
  assert.equal(core.nextClickCount(1, 100, 260), 2);
  assert.equal(core.nextClickCount(2, 100, 260), 3);
  assert.equal(core.nextClickCount(3, 100, 260), 3);
  assert.equal(core.nextClickCount(2, 260, 260), 1);
  assert.equal(core.nextClickCount(1, -5, 260), 1);
});

test("mouseButton maps PointerEvent button indexes to Mac buttons and buttons bits", () => {
  assert.deepEqual(core.mouseButton(0), { name: "left", bit: 1 });
  assert.deepEqual(core.mouseButton(1), { name: "middle", bit: 4 });
  assert.deepEqual(core.mouseButton(2), { name: "right", bit: 2 });
  assert.equal(core.mouseButton(3), null);
  assert.equal(core.mouseButton(-1), null);
});

test("wheelPixels scales line and page deltas to pixels", () => {
  assert.deepEqual(core.wheelPixels(2, -3, 0, 800), { dx: 2, dy: -3 });
  assert.deepEqual(core.wheelPixels(0, 3, 1, 800), { dx: 0, dy: 48 });
  assert.deepEqual(core.wheelPixels(0, 1, 2, 800), { dx: 0, dy: 800 });
});

test("keyframeRequestDue allows one request per interval", () => {
  assert.equal(core.KEYFRAME_REQUEST_INTERVAL_MS, 500);
  assert.equal(core.keyframeRequestDue(-Infinity, 0), true, "first request after connecting");
  assert.equal(core.keyframeRequestDue(null, 10), true);
  assert.equal(core.keyframeRequestDue(1000, 1100), false, "a burst of deltas sends one request");
  assert.equal(core.keyframeRequestDue(1000, 1499), false);
  assert.equal(core.keyframeRequestDue(1000, 1500), true);
  assert.equal(core.keyframeRequestDue(1000, 1050, 40), true, "custom interval");
  assert.equal(core.keyframeRequestDue(5000, 10), true, "a clock that went backwards never blocks");
});

test("h264CodecString reads profile, constraints and level from the SPS", () => {
  // SPS (High, level 5.2), PPS, IDR slice, as the Mac sends a keyframe
  const key = new Uint8Array([0, 0, 0, 1, 0x67, 0x64, 0x00, 0x34, 0xAC, 0, 0, 0, 1, 0x68, 0xEE, 0, 0, 0, 1, 0x65, 0x88]);
  assert.equal(core.h264CodecString(key), "avc1.640034");
  // 3-byte start code, Main profile level 4.1 with constraint flags
  assert.equal(core.h264CodecString(new Uint8Array([0, 0, 1, 0x27, 0x4D, 0x40, 0x29])), "avc1.4D4029");
  assert.equal(core.H264_FALLBACK_CODEC, "avc1.640032");
});

test("h264CodecString rejects a zero level and keeps a 0x03 that is data", () => {
  // profile 0x42, constraints 0x00, level 0x00: not a real level
  assert.equal(core.h264CodecString(new Uint8Array([0, 0, 0, 1, 0x67, 0x42, 0x00, 0x00, 0x03, 0x1F])), null);
  // a 0x03 after a single zero byte is not an emulation-prevention byte
  assert.equal(core.h264CodecString(new Uint8Array([0, 0, 0, 1, 0x67, 0x64, 0x00, 0x03, 0x28])), "avc1.640003");
});

test("h264CodecString returns null without an SPS before the picture data", () => {
  assert.equal(core.h264CodecString(new Uint8Array([0, 0, 0, 1, 0x41, 0x9A, 0, 0, 0, 1, 0x67, 0x64, 0, 0x34])), null);
  assert.equal(core.h264CodecString(new Uint8Array([0, 0, 0, 1, 0x67, 0x64])), null, "truncated SPS");
  assert.equal(core.h264CodecString(new Uint8Array([])), null);
  assert.equal(core.h264CodecString(null), null);
});

test("configFieldsForControl sends only the changed setting", () => {
  assert.deepEqual(core.configFieldsForControl("selRes", "1920x1080"), { width: 1920, height: 1080 });
  assert.deepEqual(core.configFieldsForControl("selRes", "0x0"), { width: 0, height: 0 });
  assert.deepEqual(core.configFieldsForControl("selFps", "75"), { fps: 75 });
  assert.deepEqual(core.configFieldsForControl("selBitrate", "12.5"), { bitrateMbps: 12.5 });
  assert.deepEqual(core.configFieldsForControl("selCodec", "hevc"), { codec: "hevc" });
  assert.deepEqual(core.configFieldsForControl("selDisplay", "69734662"), { displayId: 69734662 });
});

test("configFieldsForControl never turns an empty select into 0", () => {
  for (const id of ["selDisplay", "selRes", "selCodec", "selFps", "selBitrate"]) {
    assert.equal(core.configFieldsForControl(id, ""), null, id);
  }
  assert.equal(core.configFieldsForControl("selFps", "abc"), null);
  assert.equal(core.configFieldsForControl("selRes", "1920"), null);
  assert.equal(core.configFieldsForControl("selCodec", "vp9"), null);
  assert.equal(core.configFieldsForControl("selUnknown", "1"), null);
});
