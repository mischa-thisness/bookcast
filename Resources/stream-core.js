// Pure protocol and geometry helpers for the BookCast PWA: no DOM, no network, no timers.
// The browser loads this file with a plain <script> tag before app.js and reads the helpers
// from `globalThis.BookCastCore`; Node loads the same file with require() so the unit tests
// in Tests/js/ run with the built-in `node --test` runner and no dependencies.
(function (root, factory) {
  const api = factory();
  if (typeof module === "object" && module.exports) {
    module.exports = api;
  } else {
    root.BookCastCore = api;
  }
})(typeof globalThis !== "undefined" ? globalThis : this, function () {
  "use strict";

  // Binary WebSocket packet kinds (first byte), as written by CaptureEngine.swift.
  const PACKET_H264 = 0x01;
  const PACKET_PCM16 = 0x02;
  const PACKET_HEVC = 0x03;
  const VIDEO_HEADER_BYTES = 10;
  const AUDIO_HEADER_BYTES = 6;

  // Splits one binary packet into its header fields and payload view (no copy).
  //   video: [kind u8][keyframe u8][timestamp ms u32 BE][width u16 BE][height u16 BE][Annex-B data]
  //   audio: [kind u8][sample rate u32 BE][channels u8][interleaved PCM16 samples]
  // Returns null for anything that is not a complete, known packet.
  function parsePacket(buf) {
    if (!(buf instanceof ArrayBuffer) || buf.byteLength < 1) return null;
    const view = new DataView(buf);
    const kind = view.getUint8(0);
    if (kind === PACKET_H264 || kind === PACKET_HEVC) {
      if (buf.byteLength < VIDEO_HEADER_BYTES) return null;
      return {
        kind: "video",
        codec: kind === PACKET_HEVC ? "hevc" : "h264",
        isKey: view.getUint8(1) === 1,
        tsMs: view.getUint32(2, false),
        width: view.getUint16(6, false),
        height: view.getUint16(8, false),
        payload: new Uint8Array(buf, VIDEO_HEADER_BYTES),
      };
    }
    if (kind === PACKET_PCM16) {
      if (buf.byteLength < AUDIO_HEADER_BYTES) return null;
      const sampleRate = view.getUint32(1, false);
      const channels = view.getUint8(5);
      if (sampleRate === 0 || channels === 0) return null;
      // A trailing odd byte cannot be a sample; ignore it instead of throwing.
      const sampleCount = Math.floor((buf.byteLength - AUDIO_HEADER_BYTES) / 2);
      return {
        kind: "audio",
        sampleRate,
        channels,
        samples: new Int16Array(buf, AUDIO_HEADER_BYTES, sampleCount),
      };
    }
    return null;
  }

  // Keeps the zoomed canvas within reach: at (almost) 1x the view snaps back to centre,
  // otherwise the pan is limited to 65% of the extra size on each axis.
  function clampPan(state, viewportWidth, viewportHeight) {
    if (state.zoom <= 1.01) {
      return { zoom: 1, panX: 0, panY: 0 };
    }
    const maxPanX = viewportWidth * (state.zoom - 1) * 0.65;
    const maxPanY = viewportHeight * (state.zoom - 1) * 0.65;
    return {
      zoom: state.zoom,
      panX: Math.max(-maxPanX, Math.min(maxPanX, state.panX)),
      panY: Math.max(-maxPanY, Math.min(maxPanY, state.panY)),
    };
  }

  // Maps a client-space point to 0..1 coordinates inside `rect` (the canvas's bounding
  // rectangle), clamped to the edges. A zero-sized rect never divides by zero.
  function normCoords(clientX, clientY, rect) {
    return {
      nx: Math.max(0, Math.min(1, (clientX - rect.left) / Math.max(1, rect.width))),
      ny: Math.max(0, Math.min(1, (clientY - rect.top) / Math.max(1, rect.height))),
    };
  }

  // Trackpad pointer acceleration: the factor a finger movement of (dx, dy) CSS pixels is
  // multiplied by. Slow movements stay close to `sensitivity`; fast ones are boosted on a
  // sub-linear curve that is capped at 3.2x the sensitivity.
  function pointerAcceleration(dx, dy, sensitivity) {
    const mag = Math.hypot(dx, dy);
    return sensitivity * (1.0 + Math.min(2.2, Math.pow(mag, 0.55) * 0.18));
  }

  // Builds the "key" message for a hardware-keyboard event. `code` is the physical key
  // (KeyA, Digit1, BracketLeft...), which the Mac maps to a virtual key code so Shift+Digit1
  // types "!" through the Mac's own layout. `key` is the fallback for clients that report no
  // usable code; the browser's forward "Delete" is renamed so the Mac does not read it as its
  // own Delete (Backspace) key. Held modifier-bar buttons (`stickyMods`) come first.
  function keyMessage(ev, down, stickyMods) {
    const mods = Array.from(stickyMods || []);
    const add = (m) => { if (!mods.includes(m)) mods.push(m); };
    if (ev.metaKey) add("cmd");
    if (ev.altKey) add("opt");
    if (ev.ctrlKey) add("ctrl");
    if (ev.shiftKey) add("shift");
    const msg = { type: "key", key: ev.key === "Delete" ? "forwarddelete" : String(ev.key || ""), down, mods };
    if (typeof ev.code === "string" && ev.code && ev.code !== "Unidentified") msg.code = ev.code;
    return msg;
  }

  // Soft-keyboard IMEs (Gboard, Samsung, CJK input) keep a composing word in the text field
  // and keep rewriting it: "th" becomes "the", then autocorrect turns "teh" into "the".
  // Given what was already typed on the Mac for this composition and what the field holds
  // now, returns how many characters to erase and what to type so the Mac matches.
  // Counts code points, so an emoji is never split into surrogate halves.
  function compositionEdit(sent, current) {
    const a = Array.from(sent || "");
    const b = Array.from(current || "");
    let common = 0;
    while (common < a.length && common < b.length && a[common] === b[common]) common++;
    return { backspaces: a.length - common, text: b.slice(common).join("") };
  }

  // Click count for a tap or press that starts `sinceLastMs` after the previous one ended:
  // within `windowMs` it continues the sequence (double, then triple click), otherwise it
  // starts a new one. macOS does not count clicks for synthetic events, so the PWA must.
  function nextClickCount(prevCount, sinceLastMs, windowMs) {
    if (prevCount >= 1 && sinceLastMs >= 0 && sinceLastMs < windowMs) {
      return Math.min(3, prevCount + 1);
    }
    return 1;
  }

  // PointerEvent.button index to the Mac button name and its PointerEvent.buttons bit.
  // Back/forward (3, 4) and anything else have no Mac counterpart here and return null.
  const MOUSE_BUTTONS = [
    { name: "left", bit: 1 },
    { name: "middle", bit: 4 },
    { name: "right", bit: 2 },
  ];
  function mouseButton(index) {
    return MOUSE_BUTTONS[index] || null;
  }

  // Converts wheel deltas to pixels. Firefox and some mice report lines (deltaMode 1) or
  // pages (deltaMode 2) instead of pixels (0); a line is taken as 16 px, a page as the
  // viewport height.
  function wheelPixels(deltaX, deltaY, deltaMode, pageHeight) {
    const unit = deltaMode === 1 ? 16 : deltaMode === 2 ? Math.max(1, pageHeight || 0) : 1;
    return { dx: deltaX * unit, dy: deltaY * unit };
  }

  // Minimum gap between two keyframe requests from one viewer. Every undecodable delta frame
  // would otherwise send a request, and each one makes the Mac encode another large keyframe.
  const KEYFRAME_REQUEST_INTERVAL_MS = 500;

  // Whether a keyframe request may be sent at `nowMs`, given when the last one went out
  // (`lastSentMs`, -Infinity or null if none since connecting).
  function keyframeRequestDue(lastSentMs, nowMs, intervalMs) {
    if (!Number.isFinite(lastSentMs)) return true;
    const gap = intervalMs === undefined ? KEYFRAME_REQUEST_INTERVAL_MS : intervalMs;
    // A clock that went backwards (new page clock origin) never blocks requests for good.
    return nowMs - lastSentMs >= gap || nowMs < lastSentMs;
  }

  // Codec string used when a keyframe carries no readable SPS: High profile, level 5.0.
  const H264_FALLBACK_CODEC = "avc1.640032";

  // RFC 6381 codec string ("avc1.PPCCLL") read from the SPS of an Annex-B H.264 keyframe, so
  // the decoder is configured with the profile and level the Mac's encoder chose (it picks
  // the level automatically from size and frame rate). Returns null when no SPS comes before
  // the first picture slice.
  function h264CodecString(payload) {
    if (!(payload instanceof Uint8Array)) return null;
    const n = payload.length;
    for (let i = 0; i + 3 < n; i++) {
      // 00 00 01 start code (the 4-byte form 00 00 00 01 ends with the same three bytes)
      if (payload[i] !== 0 || payload[i + 1] !== 0 || payload[i + 2] !== 1) continue;
      const nalType = payload[i + 3] & 0x1f;
      if (nalType >= 1 && nalType <= 5) return null; // reached picture data without an SPS
      if (nalType !== 7) continue;
      // profile_idc, constraint flags, level_idc, skipping emulation-prevention bytes (00 00 03)
      const fields = [];
      let zeros = 0;
      for (let j = i + 4; j < n && fields.length < 3; j++) {
        const b = payload[j];
        if (zeros >= 2 && b === 3) { zeros = 0; continue; }
        fields.push(b);
        zeros = b === 0 ? zeros + 1 : 0;
      }
      if (fields.length < 3 || fields[0] === 0 || fields[2] === 0) return null;
      return "avc1." + fields.map((b) => b.toString(16).toUpperCase().padStart(2, "0")).join("");
    }
    return null;
  }

  // The "config" message fields for one settings-drawer control. Only the changed setting
  // is sent, so the Mac keeps every other value (from config.json, an agent or another
  // viewer). Returns null for an empty or malformed value, which must not be sent.
  function configFieldsForControl(controlId, value) {
    if (typeof value !== "string" || value === "") return null;
    const num = Number(value);
    switch (controlId) {
      case "selDisplay":
        // Option values are CGDirectDisplayIDs, which survive displays being reordered.
        return Number.isInteger(num) && num > 0 ? { displayId: num } : null;
      case "selRes": {
        const m = /^(\d+)x(\d+)$/.exec(value);
        return m ? { width: Number(m[1]), height: Number(m[2]) } : null;
      }
      case "selCodec":
        return value === "h264" || value === "hevc" ? { codec: value } : null;
      case "selFps":
        return Number.isInteger(num) && num > 0 ? { fps: num } : null;
      case "selBitrate":
        return Number.isFinite(num) && num > 0 ? { bitrateMbps: num } : null;
      default:
        return null;
    }
  }

  return Object.freeze({
    PACKET_H264,
    PACKET_PCM16,
    PACKET_HEVC,
    VIDEO_HEADER_BYTES,
    AUDIO_HEADER_BYTES,
    parsePacket,
    clampPan,
    normCoords,
    pointerAcceleration,
    keyMessage,
    compositionEdit,
    nextClickCount,
    mouseButton,
    wheelPixels,
    KEYFRAME_REQUEST_INTERVAL_MS,
    keyframeRequestDue,
    H264_FALLBACK_CODEC,
    h264CodecString,
    configFieldsForControl,
  });
});
