(() => {
  // Packet parsing and pointer/zoom maths live in stream-core.js (unit-tested with node --test).
  const Core = window.BookCastCore;
  const canvas = document.getElementById("screen");
  const ctx = canvas.getContext("2d", { alpha: false, desynchronized: true });
  ctx.imageSmoothingEnabled = true;
  ctx.imageSmoothingQuality = "high";

  const dot = document.getElementById("dot");
  const statsEl = document.getElementById("stats");
  const zoomBadge = document.getElementById("zoomBadge");
  const tccBanner = document.getElementById("tccBanner");
  const drawer = document.getElementById("drawer");
  const keybar = document.getElementById("keybar");
  const toastEl = document.getElementById("toast");
  const authModal = document.getElementById("authModal");
  const hiddenInput = document.getElementById("hiddenInput");
  const hevcCapEl = document.getElementById("hevcCap");

  let ws = null;
  let decoder = null;
  let configured = false;
  let activeDecoderCodec = "h264";
  // Codec string the decoder was configured with. For H.264 it comes from the keyframe's SPS
  // (profile and level), so a 3K / 120 fps stream is not announced as level 5.0.
  let activeCodecString = "";
  // Set once this browser's decoder refused a codec string read from an SPS (it reports that
  // through the error callback, not by throwing): later H.264 decoders use the fixed string.
  let spsCodecRejected = false;
  let hevcSupported = false;
  let videoW = 1600, videoH = 900;
  let inputMode = "trackpad"; // "trackpad" | "touch"
  let stickyMods = new Set();
  let audioCtx = null;
  let audioNextTime = 0;
  let audioOn = false;
  let sharpTextOn = false;
  let curtainOn = false;
  let keepAwakeOn = false;
  let vdispProfile = "off"; // "off" | "phone" | "16:9"
  let hostName = "Mac";
  let trackpadSens = parseFloat(localStorage.getItem("bookcast_sens") || "1.3");
  let zoom = 1, panX = 0, panY = 0;
  let framesThisSec = 0, bytesThisSec = 0, rttMs = 0;
  let hevcErrorTimes = [];

  // One HEVC decode error is usually a lost reference, which a keyframe repairs. Only give
  // up on HEVC (and make the Mac switch encoder) after three errors within ten seconds.
  function hevcKeepsFailing() {
    const now = performance.now();
    hevcErrorTimes = hevcErrorTimes.filter((t) => now - t < 10000);
    hevcErrorTimes.push(now);
    return hevcErrorTimes.length >= 3;
  }

  // Initialize sensitivity slider
  const rngSens = document.getElementById("rngSens");
  const sensVal = document.getElementById("sensVal");
  rngSens.value = String(trackpadSens);
  sensVal.textContent = `${trackpadSens.toFixed(1)}×`;
  rngSens.oninput = () => {
    trackpadSens = parseFloat(rngSens.value);
    sensVal.textContent = `${trackpadSens.toFixed(1)}×`;
    localStorage.setItem("bookcast_sens", String(trackpadSens));
  };

  function showToast(msg) {
    toastEl.textContent = msg;
    toastEl.classList.add("show");
    clearTimeout(showToast._t);
    showToast._t = setTimeout(() => toastEl.classList.remove("show"), 2600);
  }

  // Optional host label from the public /health endpoint. Current servers no longer expose the
  // host name before sign-in (it arrives with the authenticated status message instead).
  async function loadHostLabel() {
    try {
      const r = await fetch("/health", { cache: "no-store" });
      if (!r.ok) return;
      const data = await r.json();
      if (data && typeof data.hostname === "string" && data.hostname.trim()) {
        hostName = data.hostname.trim();
        document.title = `BookCast — ${hostName}`;
        const tokBtn = document.getElementById("tokSave");
        if (tokBtn) tokBtn.textContent = `Connect to ${hostName}`;
      }
    } catch {}
  }
  loadHostLabel();

  // Probe hardware HEVC WebCodecs support on this browser
  async function probeCodecs() {
    if (!("VideoDecoder" in window) || !VideoDecoder.isConfigSupported) return;
    for (const c of ["hvc1.1.6.L123.B0", "hev1.1.6.L123.B0", "hvc1.1.6.L120.90"]) {
      try {
        const res = await VideoDecoder.isConfigSupported({
          codec: c,
          codedWidth: 1920,
          codedHeight: 1080,
          hardwareAcceleration: "prefer-hardware",
          optimizeForLatency: true,
        });
        if (res.supported) {
          hevcSupported = c;
          hevcCapEl.textContent = "· HW Ready";
          return;
        }
      } catch {}
    }
    hevcCapEl.textContent = "· H.264 only";
    hevcCapEl.style.color = "#94a3b8";
  }
  probeCodecs();

  // Take a pairing token from the URL fragment (#token=...) only: the fragment never reaches the
  // server or a proxy log. Persist it in localStorage and scrub the URL bar. A ?token= query is
  // no longer accepted (it is sent to the server and kept in history); it is just scrubbed.
  const qs = new URLSearchParams(location.search);
  const hs = new URLSearchParams(location.hash.replace(/^#/, ""));
  const urlToken = hs.get("token");
  if (urlToken) localStorage.setItem("bookcast_token", urlToken.trim());
  if (urlToken || qs.has("token")) history.replaceState({}, "", location.pathname);
  let token = localStorage.getItem("bookcast_token") || "";

  // Arrival lag: how much later than its best case a frame reached this device. Every video
  // frame carries the Mac's capture clock (tsMs); "now - tsMs" is a constant offset plus
  // whatever time the frame spent queued on the way, so subtracting the smallest offset
  // seen recently leaves the queueing delay. The Mac lowers its bitrate when this grows.
  let lagBaseCur = Infinity, lagBasePrev = Infinity, lagBaseRotatedAt = 0;
  let lastFrameTsMs = -1, lagWindowMin = Infinity;

  function resetLagBaseline() {
    lagBaseCur = Infinity;
    lagBasePrev = Infinity;
    lagWindowMin = Infinity;
    lastFrameTsMs = -1;
  }

  function noteFrameArrival(tsMs) {
    const now = performance.now();
    if (tsMs < lastFrameTsMs) resetLagBaseline(); // capture restarted: new clock origin
    lastFrameTsMs = tsMs;
    if (now - lagBaseRotatedAt > 60000) {
      // Two rolling one-minute buckets keep the baseline fresh despite clock drift.
      lagBasePrev = lagBaseCur;
      lagBaseCur = Infinity;
      lagBaseRotatedAt = now;
    }
    const offset = now - tsMs;
    if (offset < lagBaseCur) lagBaseCur = offset;
    const lag = offset - Math.min(lagBaseCur, lagBasePrev);
    // Report the best frame of each interval so one late keyframe is not read as congestion.
    if (lag < lagWindowMin) lagWindowMin = lag;
  }

  function sendJSON(obj) {
    if (ws && ws.readyState === WebSocket.OPEN) {
      ws.send(JSON.stringify(obj));
    }
  }

  // Asks the Mac for a keyframe, at most once per KEYFRAME_REQUEST_INTERVAL_MS: every delta
  // that arrives while the decoder waits for a keyframe would otherwise ask again, and each
  // request makes the Mac encode another large keyframe.
  let lastKeyframeRequestAt = -Infinity;
  function requestKeyframe() {
    if (!ws || ws.readyState !== WebSocket.OPEN) return;
    const now = performance.now();
    if (!Core.keyframeRequestDue(lastKeyframeRequestAt, now)) return;
    lastKeyframeRequestAt = now;
    sendJSON({ type: "request_keyframe" });
  }

  // A new connection starts a new stream: the old decoder's reference frames do not belong
  // to it, so nothing is decoded until the next keyframe rebuilds the decoder.
  function resetStreamState() {
    configured = false;
    lastKeyframeRequestAt = -Infinity;
  }

  // `h264Codec` is the codec string read from the keyframe's SPS (null if none was found).
  function initDecoder(w, h, codecKind, h264Codec) {
    if (decoder) {
      try { decoder.close(); } catch {}
    }
    configured = false;
    activeDecoderCodec = codecKind;
    if (!("VideoDecoder" in window)) {
      statsEl.textContent = "WebCodecs unsupported (use Chrome)";
      return;
    }
    const requestedCodec = codecKind === "hevc"
      ? (typeof hevcSupported === "string" ? hevcSupported : "hvc1.1.6.L123.B0")
      : (h264Codec || Core.H264_FALLBACK_CODEC);
    // Compared with the next keyframe's SPS, so it stays the requested string even when the
    // fixed one is used instead (otherwise every keyframe would rebuild the decoder).
    activeCodecString = requestedCodec;
    const codecString = codecKind === "h264" && spsCodecRejected ? Core.H264_FALLBACK_CODEC : requestedCodec;
    let configuredCodec = codecString;

    decoder = new VideoDecoder({
      output: (frame) => {
        if (canvas.width !== frame.displayWidth || canvas.height !== frame.displayHeight) {
          canvas.width = frame.displayWidth;
          canvas.height = frame.displayHeight;
        }
        ctx.drawImage(frame, 0, 0);
        frame.close();
        framesThisSec++;
      },
      error: (e) => {
        console.error("VideoDecoder error:", e);
        configured = false;
        if (codecKind === "h264" && configuredCodec !== Core.H264_FALLBACK_CODEC && e && e.name === "NotSupportedError") {
          // An unsupported configuration is reported here, asynchronously: without this the
          // same SPS string would be retried on every keyframe and never decode.
          console.warn(`Decoder does not support ${configuredCodec}, using ${Core.H264_FALLBACK_CODEC}`);
          spsCodecRejected = true;
        }
        if (codecKind === "hevc" && hevcKeepsFailing()) {
          hevcErrorTimes = [];
          showToast("HEVC decode fallback -> H.264");
          document.getElementById("selCodec").value = "h264";
          pushConfig({ codec: "h264" });
        } else {
          requestKeyframe();
        }
      },
    });
    const configure = (codec) => decoder.configure({
      codec,
      codedWidth: w,
      codedHeight: h,
      hardwareAcceleration: "prefer-hardware",
      optimizeForLatency: true,
    });
    try {
      try {
        configure(codecString);
      } catch (e) {
        // A codec string this browser does not parse: retry with the fixed High profile one.
        if (codecKind !== "h264" || codecString === Core.H264_FALLBACK_CODEC) throw e;
        console.warn(`Decoder rejected ${codecString}, using ${Core.H264_FALLBACK_CODEC}:`, e);
        configuredCodec = Core.H264_FALLBACK_CODEC;
        configure(Core.H264_FALLBACK_CODEC);
      }
      configured = true;
    } catch (e) {
      console.error("Decoder configure failed:", e);
      if (codecKind === "hevc") {
        showToast("HEVC unsupported -> switching to H.264");
        document.getElementById("selCodec").value = "h264";
        pushConfig({ codec: "h264" });
      }
    }
  }

  function playPCM16(pkt) {
    if (!audioOn) return;
    const { sampleRate, channels, samples: pcmBytes } = pkt;
    const frames = Math.floor(pcmBytes.length / channels);
    if (frames <= 0) return;
    if (!audioCtx) {
      audioCtx = new (window.AudioContext || window.webkitAudioContext)({ sampleRate });
      audioNextTime = audioCtx.currentTime;
    }
    if (audioCtx.state === "suspended") audioCtx.resume();
    const ab = audioCtx.createBuffer(channels, frames, sampleRate);
    for (let ch = 0; ch < channels; ch++) {
      const dst = ab.getChannelData(ch);
      for (let i = 0; i < frames; i++) {
        dst[i] = pcmBytes[i * channels + ch] / 32768.0;
      }
    }
    const src = audioCtx.createBufferSource();
    src.buffer = ab;
    src.connect(audioCtx.destination);
    const now = audioCtx.currentTime;
    if (audioNextTime < now || audioNextTime > now + 0.18) {
      audioNextTime = now + 0.025;
    }
    src.start(audioNextTime);
    audioNextTime += ab.duration;
  }

  function handleBinary(buf) {
    bytesThisSec += buf.byteLength;
    const pkt = Core.parsePacket(buf);
    if (!pkt) return;
    if (pkt.kind === "video") {
      const { codec: codecKind, isKey, tsMs, width: w, height: h, payload } = pkt;
      noteFrameArrival(tsMs);
      // A keyframe whose SPS announces another profile or level (the Mac changed fps or size)
      // rebuilds the decoder too.
      const h264Codec = isKey && codecKind === "h264" ? Core.h264CodecString(payload) : null;
      const codecChanged = h264Codec !== null && configured && h264Codec !== activeCodecString;
      if (!decoder || !configured || codecChanged || w !== videoW || h !== videoH || codecKind !== activeDecoderCodec) {
        if (!isKey) {
          requestKeyframe();
          return;
        }
        videoW = w; videoH = h;
        initDecoder(w, h, codecKind, h264Codec);
      }
      if (!configured) return;
      try {
        decoder.decode(new EncodedVideoChunk({
          type: isKey ? "key" : "delta",
          timestamp: tsMs * 1000,
          data: payload,
        }));
      } catch (e) {
        configured = false;
        requestKeyframe();
      }
    } else {
      playPCM16(pkt);
    }
  }

  // Selects `value` in a drawer <select>. A value with no preset gets a single "custom"
  // option, so the control never reads back as "" (which would send 0 to the Mac).
  function syncSelect(id, value, label) {
    const sel = document.getElementById(id);
    let custom = sel.querySelector("option[data-custom]");
    const preset = Array.from(sel.options).find((o) => o.value === value && !o.dataset.custom);
    if (preset) {
      if (custom) custom.remove();
      sel.value = value;
      return;
    }
    if (!custom) {
      custom = document.createElement("option");
      custom.dataset.custom = "1";
      sel.appendChild(custom);
    }
    custom.value = value;
    custom.textContent = `${label} (custom)`;
    sel.value = value;
  }

  function applyStatus(st) {
    const selD = document.getElementById("selDisplay");
    if (Array.isArray(st.displays)) {
      selD.innerHTML = "";
      // Displays are identified by their CGDirectDisplayID; mark the one being captured
      // (or, before capture runs, the configured index into this same list).
      const activeId = st.config && st.config.activeDisplayID;
      const shownId = st.displays.some((d) => d.id === activeId) ? activeId : null;
      st.displays.forEach((d) => {
        const opt = document.createElement("option");
        opt.value = String(d.id);
        opt.textContent = `${d.index + 1}: ${d.name} (${d.width}×${d.height})`;
        if (shownId !== null ? d.id === shownId : (st.config && st.config.displayIndex === d.index)) opt.selected = true;
        selD.appendChild(opt);
      });
    }
    if (st.config) {
      // Audio capture is shared by every viewer and agent: show what the Mac is doing
      if (typeof st.config.audioEnabled === "boolean") setAudioButton(st.config.audioEnabled);
      sharpTextOn = !!st.config.sharpText;
      document.getElementById("btnSharp").classList.toggle("on", sharpTextOn);
      canvas.classList.toggle("sharp", sharpTextOn);
      // Show what the Mac is actually using, including values set in config.json or by an
      // agent that the drawer has no preset for.
      if (st.config.codec) syncSelect("selCodec", st.config.codec, String(st.config.codec).toUpperCase());
      if (Number.isFinite(st.config.fps) && st.config.fps > 0) {
        syncSelect("selFps", String(st.config.fps), `${st.config.fps} fps`);
      }
      if (Number.isFinite(st.config.bitrateMbps) && st.config.bitrateMbps > 0) {
        const mbps = Number(st.config.bitrateMbps);
        syncSelect("selBitrate", String(mbps), `${mbps}M`);
      }
      if (Number.isFinite(st.config.width) && Number.isFinite(st.config.height)) {
        const res = `${st.config.width}x${st.config.height}`;
        syncSelect("selRes", res, st.config.width > 0 ? `${st.config.width}×${st.config.height}` : "Native 2x (Retina)");
      }
    }
    if (typeof st.hostname === "string" && st.hostname.trim()) {
      hostName = st.hostname.trim();
      document.title = `BookCast — ${hostName}`;
    }
    curtainOn = !!st.privacyCurtain;
    keepAwakeOn = !!st.keepAwake;
    vdispProfile = st.virtualDisplayProfile || "off";
    document.getElementById("btnCurtain").classList.toggle("on", curtainOn);
    document.getElementById("btnKeepAwake").classList.toggle("on", keepAwakeOn);
    document.getElementById("btnPhoneRes").classList.toggle("on", st.activePreset === "phone");
    document.getElementById("btnDeskRes").classList.toggle("on", st.activePreset === "desk");
    document.getElementById("btnVDispPixel").classList.toggle("on", vdispProfile === "phone" || vdispProfile === "pixel");
    document.getElementById("btnVDisp169").classList.toggle("on", vdispProfile === "16:9");

    const missing = [];
    if (st.screenRecordingGranted === false) missing.push("Screen Recording");
    if (st.accessibilityGranted === false) missing.push("Accessibility");
    if (missing.length) {
      tccBanner.textContent = `macOS permission needed on ${hostName}: System Settings → Privacy & Security → ${missing.join(" & ")} → enable BookCast, then restart BookCast on the Mac (menu bar → Restart BookCast) and reconnect.`;
      tccBanner.classList.remove("hidden");
    } else {
      tccBanner.classList.add("hidden");
    }
  }

  async function connect() {
    if (!token) {
      authModal.classList.remove("hidden");
      return;
    }
    authModal.classList.add("hidden");
    dot.className = "dot";
    statsEl.textContent = "Connecting...";

    try {
      const r = await fetch("/api/auth", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ token }),
      });
      if (r.status === 401) {
        forgetToken();
        return;
      }
      if (r.status === 429) {
        retryAfterThrottle();
        return;
      }
    } catch {}

    // The token is sent as the first WebSocket message, never in the URL
    const proto = location.protocol === "https:" ? "wss:" : "ws:";
    ws = new WebSocket(`${proto}//${location.host}/ws`);
    ws.binaryType = "arraybuffer";
    ws.onopen = () => {
      resetStreamState();
      statsEl.textContent = "Signing in...";
      ws.send(JSON.stringify({ type: "auth", token }));
    };
    ws.onmessage = (ev) => {
      if (ev.data instanceof ArrayBuffer) {
        handleBinary(ev.data);
      } else {
        try {
          const msg = JSON.parse(ev.data);
          if (msg.type === "auth_ok") {
            dot.className = "dot live";
            statsEl.textContent = "Live";
            resetLagBaseline();
            requestKeyframe();
            // After a reconnect (or a Mac restart) put audio back on if it was on here
            if (audioOn) sendJSON({ type: "config", audioEnabled: true });
          } else if (msg.type === "status") applyStatus(msg);
          else if (msg.type === "pong") rttMs = Math.max(1, Math.round(performance.now() - msg.t));
          else if (msg.type === "toast") showToast(msg.message);
          else if (msg.type === "clipboard") {
            document.getElementById("clipBox").value = msg.text || "";
            if (navigator.clipboard && msg.text) navigator.clipboard.writeText(msg.text).catch(() => {});
            showToast("Pulled Mac clipboard");
          }
        } catch {}
      }
    };
    ws.onclose = (ev) => {
      dot.className = "dot err";
      resetStreamState();
      // The Mac released whatever this session held; forget it here too (nothing is sent).
      releaseHeldInput();
      if (ev.code === 4401) {
        forgetToken();
        return;
      }
      if (ev.code === 4429) {
        retryAfterThrottle();
        return;
      }
      // The owner disconnected this session (or refuses viewers) from the Mac's menu bar
      if (ev.code === 4403) {
        statsEl.textContent = "Disconnected on the Mac. Reload to reconnect.";
        return;
      }
      statsEl.textContent = "Reconnecting...";
      setTimeout(connect, 2000);
    };
  }

  // Wrong or replaced token (for example after --rotate-token): ask for the new one
  function forgetToken() {
    localStorage.removeItem("bookcast_token");
    token = "";
    authModal.classList.remove("hidden");
  }

  // Too many failed logins on the Mac: wait out the window instead of adding to it
  function retryAfterThrottle() {
    dot.className = "dot err";
    statsEl.textContent = "Too many failed logins, retrying in 60s";
    setTimeout(connect, 60000);
  }

  // Ping four times a second: measures round-trip time and carries congestion feedback
  // (arrival lag and decoder queue depth) for the Mac's adaptive bitrate.
  setInterval(() => {
    if (!ws || ws.readyState !== WebSocket.OPEN) return;
    const msg = { type: "ping", t: performance.now() };
    if (Number.isFinite(lagWindowMin)) {
      msg.lagMs = Math.round(lagWindowMin);
      if (decoder && configured) msg.decodeQueue = decoder.decodeQueueSize;
    }
    lagWindowMin = Infinity;
    sendJSON(msg);
  }, 250);

  setInterval(() => {
    if (ws && ws.readyState === WebSocket.OPEN) {
      const mbps = ((bytesThisSec * 8) / 1e6).toFixed(1);
      const tag = activeDecoderCodec === "hevc" ? "H265" : "H264";
      statsEl.textContent = `${framesThisSec}fps · ${rttMs}ms · ${mbps}M · ${tag}`;
    }
    framesThisSec = 0;
    bytesThisSec = 0;
  }, 1000);

  function clampPan() {
    ({ zoom, panX, panY } = Core.clampPan({ zoom, panX, panY }, window.innerWidth, window.innerHeight));
  }

  function updateTransform() {
    clampPan();
    canvas.style.transform = `translate(${panX}px, ${panY}px) scale(${zoom})`;
    if (zoom > 1.02) {
      zoomBadge.textContent = `${zoom.toFixed(1)}×`;
      zoomBadge.classList.remove("hidden");
    } else {
      zoomBadge.classList.add("hidden");
    }
  }
  zoomBadge.onclick = () => { zoom = 1; panX = 0; panY = 0; updateTransform(); };

  function normCoords(clientX, clientY) {
    return Core.normCoords(clientX, clientY, canvas.getBoundingClientRect());
  }

  // Polished Trackpad + Pinch-Zoom (midpoint-anchored) + Inertial Scroll + 3-Finger Spaces Engine
  let touches = new Map();
  let gestureStart = 0;
  let movedDist = 0;
  let maxTouches = 0;
  let lastTapTime = 0;
  let tapCount = 0; // clicks of the last tap (1 single, 2 double, 3 triple)
  let dragging = false;
  // Trackpad mode: a tap that starts soon after a tap is either the next click of a double or
  // triple click (it ends without moving) or a drag (the finger moves first). Nothing is
  // pressed on the Mac until that is known; this holds the pending click count and the
  // pointer motion buffered meanwhile.
  let pressPending = 0;
  let pendingDX = 0, pendingDY = 0;
  const TAP_SLOP_PX = 14;
  const DOUBLE_TAP_MS = 260;
  // Direct Touch mode: holding one finger still for LONG_PRESS_MS presses the left button
  // there, so the finger can then drag windows or select text.
  const LONG_PRESS_MS = 450;
  let longPressTimer = 0;
  let lastPinchDist = 0;
  let lastMidX = 0, lastMidY = 0;
  let threeStartX = 0, threeStartY = 0, threeTriggered = false;
  let scrollVelX = 0, scrollVelY = 0, momentumRAF = 0;

  function stopMomentum() {
    if (momentumRAF) { cancelAnimationFrame(momentumRAF); momentumRAF = 0; }
    scrollVelX = 0; scrollVelY = 0;
  }

  function runMomentum() {
    scrollVelX *= 0.90;
    scrollVelY *= 0.90;
    if (Math.hypot(scrollVelX, scrollVelY) < 0.6) {
      momentumRAF = 0;
      return;
    }
    sendJSON({ type: "scroll", dx: scrollVelX, dy: scrollVelY });
    momentumRAF = requestAnimationFrame(runMomentum);
  }

  function cancelLongPress() {
    if (longPressTimer) { clearTimeout(longPressTimer); longPressTimer = 0; }
  }

  // A desktop mouse (pointerType "mouse") positions the Mac's pointer absolutely in either
  // mode: hovering moves it, and the left, middle and right buttons press their Mac
  // counterparts (chorded presses arrive as pointermove events with a changed button).
  const mouseHeld = new Set();
  let mouseClicks = 0, mouseLastUp = 0;

  function mouseDragButton() {
    for (const name of ["left", "right", "middle"]) if (mouseHeld.has(name)) return name;
    return null;
  }

  function mouseButtonChange(e, down) {
    const b = Core.mouseButton(e.button);
    if (!b) return;
    const { nx, ny } = normCoords(e.clientX, e.clientY);
    if (down) {
      if (mouseHeld.has(b.name)) return;
      if (mouseHeld.size === 0) {
        mouseClicks = Core.nextClickCount(mouseClicks, performance.now() - mouseLastUp, 500);
      }
      mouseHeld.add(b.name);
      sendJSON({ type: "mouse_down", button: b.name, clicks: mouseClicks, nx, ny });
    } else {
      if (!mouseHeld.delete(b.name)) return;
      sendJSON({ type: "mouse_up", button: b.name, clicks: mouseClicks, nx, ny });
      if (mouseHeld.size === 0) mouseLastUp = performance.now();
    }
  }

  function releaseMouseButtons() {
    for (const name of Array.from(mouseHeld)) sendJSON({ type: "mouse_up", button: name });
    mouseHeld.clear();
  }

  const stage = document.getElementById("stage");
  stage.addEventListener("contextmenu", (e) => e.preventDefault());

  stage.addEventListener("pointerdown", (e) => {
    if (e.target !== stage && e.target !== canvas) return;
    if (e.pointerType === "mouse") {
      stage.setPointerCapture(e.pointerId);
      mouseButtonChange(e, true);
      return;
    }
    stopMomentum();
    stage.setPointerCapture(e.pointerId);
    touches.set(e.pointerId, { x: e.clientX, y: e.clientY, sx: e.clientX, sy: e.clientY });
    maxTouches = Math.max(maxTouches, touches.size);

    if (touches.size === 1) {
      gestureStart = performance.now();
      movedDist = 0;
      threeTriggered = false;
      if (inputMode === "trackpad" && performance.now() - lastTapTime < DOUBLE_TAP_MS) {
        pressPending = Core.nextClickCount(tapCount, performance.now() - lastTapTime, DOUBLE_TAP_MS);
        pendingDX = 0; pendingDY = 0;
      } else if (inputMode === "touch") {
        const startX = e.clientX, startY = e.clientY;
        cancelLongPress();
        longPressTimer = setTimeout(() => {
          longPressTimer = 0;
          if (touches.size !== 1 || maxTouches !== 1 || movedDist >= TAP_SLOP_PX || dragging) return;
          dragging = true;
          const { nx, ny } = normCoords(startX, startY);
          sendJSON({ type: "mouse_down", button: "left", nx, ny });
          if (navigator.vibrate) navigator.vibrate(10);
        }, LONG_PRESS_MS);
      }
    } else if (touches.size === 2) {
      pressPending = 0; // a second finger makes it a scroll, pinch or right-click instead
      cancelLongPress();
      const pts = Array.from(touches.values());
      lastPinchDist = Math.hypot(pts[0].x - pts[1].x, pts[0].y - pts[1].y);
      lastMidX = (pts[0].x + pts[1].x) * 0.5;
      lastMidY = (pts[0].y + pts[1].y) * 0.5;
    } else if (touches.size === 3) {
      const pts = Array.from(touches.values());
      threeStartX = (pts[0].x + pts[1].x + pts[2].x) / 3;
      threeStartY = (pts[0].y + pts[1].y + pts[2].y) / 3;
      threeTriggered = false;
    }
  });

  stage.addEventListener("pointermove", (e) => {
    if (e.pointerType === "mouse") {
      // Hovering over the toolbar or drawer must not move the Mac's pointer.
      if (mouseHeld.size === 0 && e.target !== stage && e.target !== canvas) return;
      // e.button is -1 for plain movement and names the button for a chorded press/release.
      if (e.button >= 0) {
        const b = Core.mouseButton(e.button);
        if (b) mouseButtonChange(e, (e.buttons & b.bit) !== 0);
      }
      const { nx, ny } = normCoords(e.clientX, e.clientY);
      sendJSON({ type: "mouse_move", nx, ny, drag: mouseDragButton() });
      return;
    }
    const prev = touches.get(e.pointerId);
    if (!prev) return;
    const dx = e.clientX - prev.x;
    const dy = e.clientY - prev.y;
    prev.x = e.clientX; prev.y = e.clientY;
    movedDist += Math.hypot(dx, dy);

    if (touches.size === 1 && maxTouches === 1) {
      if (inputMode === "trackpad") {
        // Non-linear macOS-like acceleration curve scaled by user sensitivity
        const accel = Core.pointerAcceleration(dx, dy, trackpadSens);
        if (pressPending) {
          pendingDX += dx * accel;
          pendingDY += dy * accel;
          if (movedDist >= TAP_SLOP_PX) {
            // The second tap moved: it is a drag. Press where it started, then catch up.
            pressPending = 0;
            dragging = true;
            sendJSON({ type: "mouse_down", button: "left" });
            sendJSON({ type: "mouse_move", dx: pendingDX, dy: pendingDY, drag: "left" });
          }
        } else {
          sendJSON({ type: "mouse_move", dx: dx * accel, dy: dy * accel, drag: dragging ? "left" : null });
        }
      } else {
        if (movedDist >= TAP_SLOP_PX) cancelLongPress();
        const { nx, ny } = normCoords(e.clientX, e.clientY);
        sendJSON({ type: "mouse_move", nx, ny, drag: dragging ? "left" : null });
      }
    } else if (touches.size === 2 && maxTouches === 2) {
      const pts = Array.from(touches.values());
      const dist = Math.hypot(pts[0].x - pts[1].x, pts[0].y - pts[1].y);
      const midX = (pts[0].x + pts[1].x) * 0.5;
      const midY = (pts[0].y + pts[1].y) * 0.5;
      const mdx = midX - lastMidX;
      const mdy = midY - lastMidY;
      const pinchRatio = lastPinchDist > 10 ? dist / lastPinchDist : 1;
      const pinchDelta = Math.abs(dist - lastPinchDist);

      if (pinchDelta > 3.5 && Math.abs(pinchRatio - 1) > 0.015) {
        // Anchor zoom directly to the two-finger midpoint
        const prevZoom = zoom;
        zoom = Math.max(1, Math.min(4.5, zoom * pinchRatio));
        const cx = window.innerWidth * 0.5;
        const cy = window.innerHeight * 0.5;
        const ratio = zoom / prevZoom;
        panX = (midX - cx) - ((midX - cx) - panX) * ratio + mdx;
        panY = (midY - cy) - ((midY - cy) - panY) * ratio + mdy;
        updateTransform();
      } else if (zoom > 1.05 && movedDist > 14) {
        // Smooth 2-finger pan across zoomed Retina canvas
        panX += mdx;
        panY += mdy;
        updateTransform();
      } else {
        // Smooth 2-finger macOS trackpad scroll with inertial tail
        const sx = mdx * 2.4;
        const sy = mdy * 2.4;
        scrollVelX = scrollVelX * 0.4 + sx * 0.6;
        scrollVelY = scrollVelY * 0.4 + sy * 0.6;
        sendJSON({ type: "scroll", dx: sx, dy: sy });
      }
      lastPinchDist = dist;
      lastMidX = midX;
      lastMidY = midY;
    } else if (touches.size === 3 && !threeTriggered) {
      const pts = Array.from(touches.values());
      const avgX = (pts[0].x + pts[1].x + pts[2].x) / 3;
      const avgY = (pts[0].y + pts[1].y + pts[2].y) / 3;
      const tx = avgX - threeStartX;
      const ty = avgY - threeStartY;
      if (Math.abs(tx) > 70) {
        threeTriggered = true;
        sendJSON({ type: "combo", key: tx > 0 ? "arrowleft" : "arrowright", mods: ["ctrl"] });
        showToast(tx > 0 ? "Space ←" : "Space →");
      } else if (ty < -70) {
        threeTriggered = true;
        sendJSON({ type: "combo", key: "arrowup", mods: ["ctrl"] });
        showToast("Mission Control");
      }
    }
  });

  stage.addEventListener("pointerup", (e) => {
    if (e.pointerType === "mouse") {
      mouseButtonChange(e, false);
      return;
    }
    const countBefore = touches.size;
    const t = touches.get(e.pointerId);
    touches.delete(e.pointerId);
    const dur = performance.now() - gestureStart;
    if (touches.size === 0) cancelLongPress();

    if (dragging && touches.size === 0) {
      dragging = false;
      if (inputMode === "touch") {
        const { nx, ny } = normCoords(e.clientX, e.clientY);
        sendJSON({ type: "mouse_up", button: "left", nx, ny });
      } else {
        sendJSON({ type: "mouse_up", button: "left" });
      }
      maxTouches = 0;
      lastTapTime = 0; // a drag ends the click sequence
      tapCount = 0;
      return;
    }

    if (pressPending && touches.size === 0) {
      // The second (or third) tap ended without moving: a double (or triple) click.
      const clicks = pressPending;
      pressPending = 0;
      if (maxTouches === 1) {
        sendJSON({ type: "mouse_click", button: "left", clicks });
        lastTapTime = performance.now();
        tapCount = clicks;
      }
      maxTouches = 0;
      return;
    }

    if (touches.size === 0) {
      if (movedDist < TAP_SLOP_PX && dur < 280) {
        if (maxTouches === 2) {
          sendJSON({ type: "mouse_click", button: "right" });
        } else if (maxTouches === 1 && countBefore === 1 && t) {
          const now = performance.now();
          // Trackpad multi-clicks go through pressPending above; a tap here starts a sequence.
          const clicks = inputMode === "touch" ? Core.nextClickCount(tapCount, now - lastTapTime, 280) : 1;
          lastTapTime = now;
          tapCount = clicks;
          if (inputMode === "touch") {
            const { nx, ny } = normCoords(e.clientX, e.clientY);
            sendJSON({ type: "mouse_click", button: "left", clicks, nx, ny });
          } else {
            sendJSON({ type: "mouse_click", button: "left", clicks });
          }
        }
      } else if (maxTouches === 2 && zoom <= 1.05 && Math.hypot(scrollVelX, scrollVelY) > 3.0) {
        momentumRAF = requestAnimationFrame(runMomentum);
      }
      maxTouches = 0;
    }
  });

  stage.addEventListener("pointercancel", (e) => {
    if (e.pointerType === "mouse") {
      releaseMouseButtons();
      return;
    }
    touches.delete(e.pointerId);
    if (touches.size === 0) {
      pressPending = 0;
      cancelLongPress();
      if (dragging) { dragging = false; sendJSON({ type: "mouse_up", button: "left" }); }
      maxTouches = 0;
    }
  });

  stage.addEventListener("wheel", (e) => {
    e.preventDefault();
    const { dx, dy } = Core.wheelPixels(e.deltaX, e.deltaY, e.deltaMode, window.innerHeight);
    sendJSON({ type: "scroll", dx: -dx, dy: -dy });
  }, { passive: false });

  // Physical / Bluetooth keyboard support
  window.addEventListener("keydown", (e) => {
    if (document.activeElement === document.getElementById("clipBox") || document.activeElement === document.getElementById("tokInput")) return;
    if (document.activeElement === hiddenInput) return;
    e.preventDefault();
    // The physical key code travels with the key name, so shifted symbols and non-US keys
    // reach the Mac (see Core.keyMessage).
    const msg = Core.keyMessage(e, true, stickyMods);
    keysHeld.set(msg.code || msg.key, msg);
    sendJSON(msg);
  });
  window.addEventListener("keyup", (e) => {
    if (document.activeElement === document.getElementById("clipBox") || document.activeElement === document.getElementById("tokInput")) return;
    if (document.activeElement === hiddenInput) return;
    e.preventDefault();
    const msg = Core.keyMessage(e, false);
    keysHeld.delete(msg.code || msg.key);
    sendJSON(msg);
  });

  // Keys and buttons pressed on the Mac and not yet released. When this page is hidden or
  // loses focus, the matching release events would never arrive (the browser sends them to
  // whatever has focus next), so they are sent here instead. The Mac also releases them
  // itself if the connection drops.
  const keysHeld = new Map();

  function releaseHeldInput() {
    for (const msg of keysHeld.values()) sendJSON({ ...msg, down: false, mods: [] });
    keysHeld.clear();
    releaseMouseButtons();
    if (dragging) {
      dragging = false;
      sendJSON({ type: "mouse_up", button: "left" });
    }
    pressPending = 0;
    cancelLongPress();
    touches.clear();
    maxTouches = 0;
  }
  window.addEventListener("blur", releaseHeldInput);
  window.addEventListener("pagehide", releaseHeldInput);
  document.addEventListener("visibilitychange", () => {
    if (document.visibilityState === "hidden") releaseHeldInput();
  });

  // Mobile soft keyboard bridge. Outside an IME composition each input event's text is sent
  // and the field cleared. While an IME composes a word (predictive Android keyboards, CJK
  // input) the field is left alone, since clearing it breaks the composition, and the Mac is
  // kept in step with the composing text: only the part that changed is erased and retyped
  // (Core.compositionEdit), so growing words and autocorrect never duplicate a prefix.
  let composing = false;
  let composedSent = ""; // what has been typed on the Mac for the current composition

  function syncComposition(current) {
    const { backspaces, text } = Core.compositionEdit(composedSent, current);
    for (let i = 0; i < backspaces; i++) sendJSON({ type: "combo", key: "backspace", mods: [] });
    if (text) sendJSON({ type: "text", text });
    composedSent = current;
  }

  hiddenInput.addEventListener("compositionstart", () => {
    composing = true;
    composedSent = "";
  });
  hiddenInput.addEventListener("compositionend", () => {
    if (!composing) return;
    composing = false;
    syncComposition(hiddenInput.value);
    composedSent = "";
    hiddenInput.value = "";
  });

  hiddenInput.addEventListener("input", () => {
    const val = hiddenInput.value;
    if (composing) {
      if (stickyMods.size > 0 && Array.from(val).length === 1 && !composedSent) {
        // A held modifier-bar key plus one letter is a shortcut, even mid-composition: send
        // it and abandon the composition (its end event is then ignored).
        composing = false;
        composedSent = "";
        sendJSON({ type: "combo", key: val.toLowerCase(), mods: Array.from(stickyMods) });
        clearStickyMods();
        hiddenInput.value = "";
        return;
      }
      syncComposition(val);
      return;
    }
    if (val) {
      if (stickyMods.size > 0 && val.length === 1) {
        sendJSON({ type: "combo", key: val.toLowerCase(), mods: Array.from(stickyMods) });
        clearStickyMods();
      } else {
        sendJSON({ type: "text", text: val });
      }
      hiddenInput.value = "";
    }
  });
  hiddenInput.addEventListener("keydown", (e) => {
    // Keys pressed inside a composition belong to the IME (Enter picks a candidate, Backspace
    // edits the composing word); the composition sync above forwards their effect.
    if (composing || e.isComposing || e.keyCode === 229) return;
    if (e.key === "Backspace" || e.key === "Enter" || e.key === "Tab" || e.key === "Escape") {
      e.preventDefault();
      sendJSON({ type: "combo", key: e.key.toLowerCase(), mods: Array.from(stickyMods) });
      clearStickyMods();
    }
  });

  function clearStickyMods() {
    stickyMods.clear();
    document.querySelectorAll("[data-mod]").forEach((b) => b.classList.remove("sticky"));
  }

  // UI controls
  document.getElementById("modeBtn").onclick = (e) => {
    inputMode = inputMode === "trackpad" ? "touch" : "trackpad";
    e.target.textContent = inputMode === "trackpad" ? "Trackpad" : "Direct Touch";
    showToast(`Input: ${e.target.textContent}`);
  };
  document.getElementById("menuBtn").onclick = () => drawer.classList.toggle("hidden");
  document.getElementById("kbToggle").onclick = () => keybar.classList.toggle("hidden");
  document.getElementById("btnSoftKb").onclick = () => hiddenInput.focus();
  document.getElementById("btnRightClick").onclick = () => sendJSON({ type: "mouse_click", button: "right" });

  document.querySelectorAll("[data-mod]").forEach((btn) => {
    btn.onclick = () => {
      const m = btn.dataset.mod;
      if (stickyMods.has(m)) { stickyMods.delete(m); btn.classList.remove("sticky"); }
      else { stickyMods.add(m); btn.classList.add("sticky"); }
    };
  });
  document.querySelectorAll("[data-key]").forEach((btn) => {
    btn.onclick = () => {
      sendJSON({ type: "combo", key: btn.dataset.key, mods: Array.from(stickyMods) });
      clearStickyMods();
    };
  });
  document.querySelectorAll("[data-combo]").forEach((btn) => {
    btn.onclick = () => {
      const parts = btn.dataset.combo.split("+");
      const key = parts.pop();
      sendJSON({ type: "combo", key, mods: parts });
    };
  });

  // Sends only the settings this viewer changed: the Mac keeps everything else as it is
  // (values from config.json, an agent or another viewer are never overwritten).
  function pushConfig(fields) {
    sendJSON(Object.assign({ type: "config" }, fields));
  }
  ["selDisplay", "selRes", "selCodec", "selFps", "selBitrate"].forEach((id) => {
    const sel = document.getElementById(id);
    sel.onchange = () => {
      const fields = Core.configFieldsForControl(id, sel.value);
      if (fields) pushConfig(fields);
    };
  });

  document.getElementById("btnSharp").onclick = () => {
    sharpTextOn = !sharpTextOn;
    document.getElementById("btnSharp").classList.toggle("on", sharpTextOn);
    canvas.classList.toggle("sharp", sharpTextOn);
    const fields = { sharpText: sharpTextOn };
    if (sharpTextOn && Number(document.getElementById("selBitrate").value) < 18) {
      document.getElementById("selBitrate").value = "28";
      fields.bitrateMbps = 28;
    }
    pushConfig(fields);
    showToast(sharpTextOn ? "Retina Sharp Text 2x ON" : "Sharp Text OFF");
  };

  function setAudioButton(on) {
    audioOn = on;
    const btn = document.getElementById("btnAudio");
    btn.textContent = audioOn ? "🔊 Audio On" : "🔇 Audio Off";
    btn.classList.toggle("on", audioOn);
  }

  document.getElementById("btnAudio").onclick = () => {
    setAudioButton(!audioOn);
    if (audioOn && !audioCtx) audioCtx = new (window.AudioContext || window.webkitAudioContext)({ sampleRate: 48000 });
    pushConfig({ audioEnabled: audioOn });
  };
  // Audio turned on from the Mac or by an agent starts suspended until the page gets a gesture
  document.addEventListener("pointerdown", () => {
    if (audioOn && audioCtx && audioCtx.state === "suspended") audioCtx.resume();
  }, { passive: true, capture: true });

  document.getElementById("btnVDispPixel").onclick = () => {
    sendJSON({ type: "virtual_display", action: (vdispProfile === "phone" || vdispProfile === "pixel") ? "off" : "phone" });
  };
  document.getElementById("btnVDisp169").onclick = () => {
    sendJSON({ type: "virtual_display", action: vdispProfile === "16:9" ? "off" : "16:9" });
  };
  document.getElementById("btnCurtain").onclick = () => sendJSON({ type: "privacy_curtain", enabled: !curtainOn });
  document.getElementById("btnKeepAwake").onclick = () => sendJSON({ type: "keep_awake", enabled: !keepAwakeOn });
  document.getElementById("btnWake").onclick = () => { sendJSON({ type: "wake" }); showToast(`Sent Wake to ${hostName}`); };
  document.getElementById("btnPhoneRes").onclick = () => sendJSON({ type: "display_preset", preset: "phone" });
  document.getElementById("btnDeskRes").onclick = () => sendJSON({ type: "display_preset", preset: "desk" });
  document.getElementById("btnClipPull").onclick = () => sendJSON({ type: "clipboard_get" });
  document.getElementById("btnClipPush").onclick = async () => {
    let txt = document.getElementById("clipBox").value;
    if (!txt && navigator.clipboard) {
      try { txt = await navigator.clipboard.readText(); } catch {}
    }
    if (txt) sendJSON({ type: "clipboard_set", text: txt });
    else showToast("Paste text in box first");
  };
  document.getElementById("btnFullscreen").onclick = () => {
    if (!document.fullscreenElement) document.documentElement.requestFullscreen?.();
    else document.exitFullscreen?.();
  };

  document.getElementById("tokSave").onclick = () => {
    const v = document.getElementById("tokInput").value.trim();
    if (!v) return;
    token = v;
    localStorage.setItem("bookcast_token", token);
    connect();
  };

  connect();
})();
