import ApplicationServices
import CoreGraphics
import CryptoKit
import Foundation
import Network

/// Per-viewer video backpressure state. Pure logic with no I/O so it can be unit-tested.
///
/// The encoder runs without frame reordering, so every delta frame references the frame
/// before it. Once one delta is withheld from a viewer, every later delta is undecodable
/// for that viewer until the next keyframe, so the gate withholds them all and reports
/// that a keyframe is wanted as soon as the viewer has room to receive it.
///
/// Backlog is counted in bytes handed to the socket but not yet accepted by it. The capture
/// side asks `checkSaturated()` before encoding, so in the common case (every viewer
/// saturated) the frame is never encoded and no reference is lost at all.
struct VideoSendGate {
    /// What to do once a saturated viewer has drained below half of its high-water mark.
    struct Drain {
        /// A keyframe that was held back while the viewer was saturated and is still the
        /// newest frame for it; send it now.
        let parkedKeyframe: Data?
        /// The viewer still lacks a decodable reference; ask the encoder for a keyframe.
        let needsKeyframe: Bool
    }

    private(set) var pendingBytes = 0
    private(set) var awaitingKeyframe = false
    private(set) var highWaterBytes: Int
    private var parkedKeyframe: Data?
    private var deltaDroppedSincePark = false
    private var notifyOnDrain = false

    /// `startsAwaitingKeyframe` is for a viewer that just joined: deltas encoded before its
    /// first keyframe reference frames it never received, so they are withheld (and a
    /// keyframe is asked for) until one goes out.
    init(highWaterBytes: Int = 96_000, startsAwaitingKeyframe: Bool = false) {
        self.highWaterBytes = max(1, highWaterBytes)
        self.awaitingKeyframe = startsAwaitingKeyframe
    }

    var isSaturated: Bool { pendingBytes >= highWaterBytes }
    var hasParkedKeyframe: Bool { parkedKeyframe != nil }

    mutating func setHighWater(_ bytes: Int) {
        highWaterBytes = max(1, bytes)
    }

    /// Capture-side query made before a frame is encoded. A saturated answer arms the
    /// drain notification so the skipped frame can be encoded once there is room.
    mutating func checkSaturated() -> Bool {
        guard isSaturated else { return false }
        notifyOnDrain = true
        return true
    }

    /// Decides what to do with the next encoded frame. `send` tells the caller to queue it
    /// (and later call `completed(bytes:)` with its size); `needsKeyframe` asks for a fresh
    /// keyframe because this viewer is resynchronising and has room for one.
    mutating func offer(_ payload: Data, isKeyframe: Bool) -> (send: Bool, needsKeyframe: Bool) {
        if isKeyframe {
            if isSaturated {
                // Keyframes are the largest frames: queueing one behind a backlog only adds
                // delay. Hold the newest one (replacing any stale one) until the backlog drains.
                parkedKeyframe = payload
                deltaDroppedSincePark = false
                awaitingKeyframe = true
                notifyOnDrain = true
                return (false, false)
            }
            parkedKeyframe = nil
            deltaDroppedSincePark = false
            awaitingKeyframe = false
            pendingBytes += payload.count
            return (true, false)
        }
        if awaitingKeyframe {
            if parkedKeyframe != nil {
                deltaDroppedSincePark = true
                return (false, false)
            }
            if isSaturated {
                notifyOnDrain = true
                return (false, false)
            }
            return (false, true)
        }
        if isSaturated {
            awaitingKeyframe = true
            notifyOnDrain = true
            return (false, false)
        }
        pendingBytes += payload.count
        return (true, false)
    }

    /// Records that `bytes` of queued video were accepted by the socket. Returns a `Drain`
    /// once after the viewer was saturated and has fallen to half the high-water mark.
    mutating func completed(bytes: Int) -> Drain? {
        pendingBytes = max(0, pendingBytes - bytes)
        guard notifyOnDrain, pendingBytes <= highWaterBytes / 2 else { return nil }
        notifyOnDrain = false
        if let key = parkedKeyframe {
            parkedKeyframe = nil
            if !deltaDroppedSincePark {
                // Nothing newer was withheld, so the parked keyframe is current: send it.
                awaitingKeyframe = false
                pendingBytes += key.count
                return Drain(parkedKeyframe: key, needsKeyframe: false)
            }
            deltaDroppedSincePark = false
        }
        return Drain(parkedKeyframe: nil, needsKeyframe: awaitingKeyframe)
    }
}

final class ClientSession: @unchecked Sendable {
    let id = UUID().uuidString
    let conn: NWConnection
    var isWebSocket = false
    var isSSE = false
    /// Bearer token an SSE stream was opened with. The stream is closed at the next keepalive once
    /// that is no longer the agent token (for example after `--rotate-token agent`).
    var sseCredential = ""
    var authenticated = false
    /// `remote_view_only` as it was when this WebSocket connected: control commands are refused.
    var viewOnly = false
    var viewOnlyNoticeSent = false
    /// Peer address and login time, for the audit log and the menu-bar session list.
    var remoteHost = ""
    var connectedAt = Date()
    /// Pointer and keyboard commands received (server queue only); logged as a count at disconnect.
    var inputEventCount = 0
    /// Key names this viewer was already told are unsupported (server queue only), so a held
    /// or repeated unmapped key shows one toast instead of one per event.
    var unmappedKeyNotices = Set<String>()
    /// Mouse buttons and key codes this viewer pressed and has not released yet (server queue
    /// only). Released on its behalf when it disconnects, so a dropped connection mid-drag or
    /// with a modifier held never leaves the Mac with a stuck button or key.
    var pressedMouseButtons = Set<String>()
    var pressedKeyCodes = Set<CGKeyCode>()
    /// Set once a final (non-upgrade) HTTP response is queued, or a WebSocket close is under way:
    /// every later byte from the peer is discarded unread, so input that arrives before the
    /// asynchronous cancel lands is never parsed as a new request.
    var inputClosed = false
    /// HTTP read progress (touched only on the server queue), so a slowly arriving request is not
    /// re-scanned and re-parsed from the start on every read.
    var httpHeadScanFrom = 0
    var httpBytesNeeded = 0
    var httpBodyAdmitted = false
    /// Teardown of a connection that got its final HTTP response (server queue only). The
    /// connection is closed once the response is written and the peer has finished sending, or
    /// `httpCloseLingerSeconds` after the response at the latest, so a client that half-closes
    /// after its request still gets the answer, and one still uploading a refused body reads
    /// the response instead of a reset.
    var httpResponseQueued = false
    var httpResponseSent = false
    var peerFinishedSending = false
    static let httpCloseLingerSeconds: Double = 2
    /// Uptime (ns) of the last bytes received from the peer (server queue only), for
    /// `WebSocketLivenessPolicy`.
    var lastReceivedNanos = DispatchTime.now().uptimeNanoseconds
    /// Fragmented WebSocket message being reassembled (server queue only).
    var messageAssembler = WebSocketMessageAssembler()
    private var recvBuffer = Data()
    private let sendQueue = DispatchQueue(label: "\(BookCastConfigStore.defaultBundleID).ws.send", qos: .userInteractive)
    /// A new viewer gets no delta frames until its first keyframe.
    private var videoGate = VideoSendGate(startsAwaitingKeyframe: true)
    /// Audio bytes handed to the socket and not yet accepted by it (under `lock`).
    private var pendingAudioBytes = 0
    /// Largest unsent audio backlog per viewer: about half a second of 48 kHz stereo PCM16.
    /// Past it, audio frames are dropped (a short gap) instead of queueing without bound behind
    /// a stalled connection.
    static let maxPendingAudioBytes = 96_000
    private let lock = NSLock()
    /// Called (on the connection's queue) once a saturated video backlog has drained.
    /// The argument is true when this viewer needs a keyframe to resynchronise.
    var onVideoBacklogDrained: ((Bool) -> Void)?

    init(conn: NWConnection) {
        self.conn = conn
    }

    func appendRecv(_ data: Data) {
        lock.lock()
        recvBuffer.append(data)
        lock.unlock()
    }

    func takeRecvBuffer() -> Data {
        lock.lock()
        let d = recvBuffer
        // Hand the storage over instead of keeping its capacity: `d` shares it, so keeping capacity
        // would allocate a second buffer as large as the biggest request this connection sent.
        recvBuffer = Data()
        lock.unlock()
        return d
    }

    func putBackRecv(_ data: Data) {
        lock.lock()
        recvBuffer = data
        lock.unlock()
    }

    /// True when this viewer's unsent video backlog is at or above `highWaterBytes`.
    /// Asked before a frame is encoded; a saturated answer arms `onVideoBacklogDrained`.
    func isVideoSaturated(highWaterBytes: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        videoGate.setHighWater(highWaterBytes)
        return videoGate.checkSaturated()
    }

    /// Queues one encoded video frame unless this viewer is back-pressured. A dropped delta
    /// frame puts the session into "awaiting keyframe": later deltas are withheld too (they
    /// would reference a frame the viewer never got) until a keyframe goes out.
    /// Returns true when the caller should ask the encoder for a keyframe for this viewer.
    @discardableResult
    func sendVideoFrame(_ payload: Data, isKeyframe: Bool, highWaterBytes: Int) -> Bool {
        lock.lock()
        videoGate.setHighWater(highWaterBytes)
        let verdict = videoGate.offer(payload, isKeyframe: isKeyframe)
        lock.unlock()
        if verdict.send { enqueueVideo(payload) }
        return verdict.needsKeyframe
    }

    private func enqueueVideo(_ payload: Data) {
        let size = payload.count
        let frame = WebSocketFraming.encodeFrame(opcode: 0x02, payload: payload)
        sendQueue.async { [weak self] in
            guard let self else { return }
            self.conn.send(content: frame, completion: .contentProcessed { [weak self] _ in
                self?.videoSendCompleted(bytes: size)
            })
        }
    }

    private func videoSendCompleted(bytes: Int) {
        lock.lock()
        let drain = videoGate.completed(bytes: bytes)
        lock.unlock()
        guard let drain else { return }
        if let parked = drain.parkedKeyframe { enqueueVideo(parked) }
        onVideoBacklogDrained?(drain.needsKeyframe)
    }

    /// Audio goes to every logged-in viewer while capture produces it (`audioEnabled` in the
    /// shared capture config), however audio was turned on: by this viewer, another one, an
    /// agent or the REST API. A viewer whose button is off discards the frames.
    func sendAudioFrame(_ payload: Data) {
        let frame = WebSocketFraming.encodeFrame(opcode: 0x02, payload: payload)
        let size = frame.count
        lock.lock()
        let admit = pendingAudioBytes < Self.maxPendingAudioBytes
        if admit { pendingAudioBytes += size }
        lock.unlock()
        guard admit else { return }
        sendQueue.async { [weak self] in
            guard let self else { return }
            self.conn.send(content: frame, completion: .contentProcessed { [weak self] _ in
                self?.audioSendCompleted(bytes: size)
            })
        }
    }

    private func audioSendCompleted(bytes: Int) {
        lock.lock()
        pendingAudioBytes = max(0, pendingAudioBytes - bytes)
        lock.unlock()
    }

    /// Sends a WebSocket Ping (liveness probe); the browser answers with a Pong on its own.
    func sendPing() {
        let frame = WebSocketFraming.encodeFrame(opcode: 0x09, payload: Data())
        sendQueue.async { [weak self] in
            self?.conn.send(content: frame, completion: .idempotent)
        }
    }

    func sendText(_ text: String) {
        let frame = WebSocketFraming.encodeFrame(opcode: 0x01, payload: Data(text.utf8))
        sendQueue.async { [weak self] in
            self?.conn.send(content: frame, completion: .idempotent)
        }
    }

    func sendPong(_ payload: Data) {
        let frame = WebSocketFraming.encodeFrame(opcode: 0x0A, payload: payload)
        sendQueue.async { [weak self] in
            self?.conn.send(content: frame, completion: .idempotent)
        }
    }

    /// Sends a WebSocket Close frame with `code` (RFC 6455 section 7.4) and then closes the connection.
    func sendCloseAndCancel(code: UInt16) {
        sendCloseAndCancel(payload: Data([UInt8(code >> 8), UInt8(code & 0xFF)]))
    }

    /// Answers the peer's Close frame with a Close of its own (echoing its status code), then
    /// closes the connection (RFC 6455 section 5.5.1).
    func echoCloseAndCancel(peerPayload: Data) {
        sendCloseAndCancel(payload: WebSocketFraming.closeEchoPayload(for: peerPayload))
    }

    private func sendCloseAndCancel(payload: Data) {
        let frame = WebSocketFraming.encodeFrame(opcode: 0x08, payload: payload)
        sendQueue.async { [weak self] in
            guard let self else { return }
            self.conn.send(content: frame, completion: .contentProcessed { [weak self] _ in
                self?.conn.cancel()
            })
        }
    }

    func sendSSEChunk(_ text: String) {
        let data = Data(text.utf8)
        sendQueue.async { [weak self] in
            self?.conn.send(content: data, completion: .contentProcessed { [weak self] err in
                if err != nil {
                    self?.conn.cancel()
                }
            })
        }
    }

    /// Server queue only. With `closeAfter`, this is the final response: it is followed by the
    /// end of the write side (FIN), and the connection is closed as described at
    /// `httpResponseQueued`.
    func sendRawHTTP(_ data: Data, closeAfter: Bool = true) {
        guard closeAfter else {
            sendQueue.async { [weak self] in
                self?.conn.send(content: data, completion: .idempotent)
            }
            return
        }
        httpResponseQueued = true
        sendQueue.async { [weak self] in
            guard let self else { return }
            self.conn.send(content: data, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                // Delivered on the connection's queue, which is the server queue
                self.httpResponseSent = true
                if self.peerFinishedSending {
                    self.conn.cancel()
                } else {
                    let linger = self.conn.queue ?? DispatchQueue.global()
                    linger.asyncAfter(deadline: .now() + Self.httpCloseLingerSeconds) { [weak self] in
                        self?.conn.cancel()
                    }
                }
            })
        }
    }
}

enum WebSocketFraming {
    static func acceptKey(for clientKey: String) -> String {
        let magic = clientKey.trimmingCharacters(in: .whitespacesAndNewlines) + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
        let digest = Insecure.SHA1.hash(data: Data(magic.utf8))
        return Data(digest).base64EncodedString()
    }

    static func encodeFrame(opcode: UInt8, payload: Data) -> Data {
        var out = Data()
        out.reserveCapacity(payload.count + 10)
        out.append(0x80 | (opcode & 0x0F))
        let count = payload.count
        if count < 126 {
            out.append(UInt8(count))
        } else if count <= 65535 {
            out.append(126)
            var len16 = UInt16(count).bigEndian
            withUnsafeBytes(of: &len16) { out.append(contentsOf: $0) }
        } else {
            out.append(127)
            var len64 = UInt64(count).bigEndian
            withUnsafeBytes(of: &len64) { out.append(contentsOf: $0) }
        }
        out.append(payload)
        return out
    }

    struct ParsedFrame {
        let opcode: UInt8
        let payload: Data
        let bytesConsumed: Int
        /// FIN bit: false for every fragment of a message except the last (RFC 6455 section 5.4).
        var isFinal: Bool = true
    }

    /// Largest payload accepted in one frame from a browser client. Client messages are small JSON
    /// commands; the largest legitimate one is a clipboard upload of up to
    /// `BookCastAgentServer.maxClipboardWriteBytes` plus JSON escaping.
    static let maxClientPayloadBytes = 1024 * 1024
    /// RFC 6455 close status codes used when a client breaks the protocol.
    static let closeProtocolError: UInt16 = 1002
    static let closeMessageTooBig: UInt16 = 1009

    enum ClientFrameOutcome {
        /// Not enough bytes for a whole frame yet.
        case incomplete
        case frame(ParsedFrame)
        /// The client broke the protocol (unmasked frame, reserved bits or opcode, bad control
        /// frame) or exceeded the size limit: close the connection with this status code.
        case violation(code: UInt16)
    }

    /// Lenient decoder (no masking or opcode rules) for tests and server-to-client frames.
    /// Returns nil for an incomplete frame or one declaring more than 16 MiB.
    static func parseNextFrame(from data: Data) -> ParsedFrame? {
        if case .frame(let frame) = decodeFrame(from: data, maxPayload: 16 * 1024 * 1024, strict: false) {
            return frame
        }
        return nil
    }

    /// Strict decoder for frames received from a browser client. A violation is reported as soon
    /// as the frame header shows it, so an oversized frame is refused before its payload is buffered.
    static func readClientFrame(from data: Data, maxPayload: Int = WebSocketFraming.maxClientPayloadBytes) -> ClientFrameOutcome {
        decodeFrame(from: data, maxPayload: maxPayload, strict: true)
    }

    private static func decodeFrame(from data: Data, maxPayload: Int, strict: Bool) -> ClientFrameOutcome {
        guard data.count >= 2 else { return .incomplete }
        let b0 = data[data.startIndex]
        let b1 = data[data.startIndex + 1]
        let opcode = b0 & 0x0F
        let masked = (b1 & 0x80) != 0
        var payloadLen = Int(b1 & 0x7F)
        var offset = 2

        if strict {
            let isFinal = (b0 & 0x80) != 0
            let isControl = (opcode & 0x08) != 0
            // No extension is negotiated, so the reserved bits must be clear
            if (b0 & 0x70) != 0 { return .violation(code: closeProtocolError) }
            // Continuation, text, binary, close, ping, pong; everything else is reserved
            if ![0x0, 0x1, 0x2, 0x8, 0x9, 0xA].contains(opcode) { return .violation(code: closeProtocolError) }
            // RFC 6455 section 5.1: every client-to-server frame is masked
            if !masked { return .violation(code: closeProtocolError) }
            // Control frames are never fragmented and carry at most 125 bytes
            if isControl && (!isFinal || payloadLen > 125) { return .violation(code: closeProtocolError) }
        }

        if payloadLen == 126 {
            guard data.count >= offset + 2 else { return .incomplete }
            payloadLen = (Int(data[data.startIndex + offset]) << 8) | Int(data[data.startIndex + offset + 1])
            offset += 2
        } else if payloadLen == 127 {
            guard data.count >= offset + 8 else { return .incomplete }
            var v: UInt64 = 0
            for i in 0..<8 {
                v = (v << 8) | UInt64(data[data.startIndex + offset + i])
            }
            guard v <= UInt64(maxPayload) else {
                return strict ? .violation(code: closeMessageTooBig) : .incomplete
            }
            payloadLen = Int(v)
            offset += 8
        }
        if payloadLen > maxPayload {
            return strict ? .violation(code: closeMessageTooBig) : .incomplete
        }

        var maskKey: [UInt8] = []
        if masked {
            guard data.count >= offset + 4 else { return .incomplete }
            maskKey = [
                data[data.startIndex + offset],
                data[data.startIndex + offset + 1],
                data[data.startIndex + offset + 2],
                data[data.startIndex + offset + 3],
            ]
            offset += 4
        }

        guard data.count >= offset + payloadLen else { return .incomplete }
        var payload = Data(data[(data.startIndex + offset)..<(data.startIndex + offset + payloadLen)])
        if masked {
            for i in 0..<payload.count {
                payload[i] ^= maskKey[i & 3]
            }
        }
        return .frame(ParsedFrame(opcode: opcode, payload: payload, bytesConsumed: offset + payloadLen, isFinal: (b0 & 0x80) != 0))
    }

    /// Payload of a Close frame answering the peer's Close (RFC 6455 section 5.5.1): its status
    /// code echoed back, or nothing when the peer sent none.
    static func closeEchoPayload(for peerPayload: Data) -> Data {
        peerPayload.count >= 2 ? Data(peerPayload.prefix(2)) : Data()
    }
}

/// Reassembles fragmented client messages (RFC 6455 section 5.4). Pure logic with no I/O so it
/// can be unit-tested. Control frames may arrive between the fragments of a data message and are
/// passed through at once; the reassembled message is capped like a single frame.
struct WebSocketMessageAssembler {
    enum Event {
        /// A complete text (0x1) or binary (0x2) message.
        case message(opcode: UInt8, payload: Data)
        /// A Close, Ping or Pong frame.
        case control(opcode: UInt8, payload: Data)
        /// A fragment was buffered; the message is not complete yet.
        case pending
        /// Continuation without a started message, a new message inside an unfinished one, or a
        /// message over the size limit: close the connection with this status code.
        case violation(code: UInt16)
    }

    let maxMessageBytes: Int
    private var fragmentOpcode: UInt8?
    private var fragments = Data()

    init(maxMessageBytes: Int = WebSocketFraming.maxClientPayloadBytes) {
        self.maxMessageBytes = maxMessageBytes
    }

    /// True while a fragmented message has started and its final fragment has not arrived.
    var isAssembling: Bool { fragmentOpcode != nil }

    mutating func accept(_ frame: WebSocketFraming.ParsedFrame) -> Event {
        let opcode = frame.opcode
        if (opcode & 0x08) != 0 {
            return .control(opcode: opcode, payload: frame.payload)
        }
        if opcode == 0x0 {
            guard let first = fragmentOpcode else { return .violation(code: WebSocketFraming.closeProtocolError) }
            guard fragments.count + frame.payload.count <= maxMessageBytes else {
                reset()
                return .violation(code: WebSocketFraming.closeMessageTooBig)
            }
            fragments.append(frame.payload)
            guard frame.isFinal else { return .pending }
            let message = fragments
            reset()
            return .message(opcode: first, payload: message)
        }
        // A text or binary frame starts a new message, which is not allowed inside another one
        if fragmentOpcode != nil {
            reset()
            return .violation(code: WebSocketFraming.closeProtocolError)
        }
        if frame.isFinal {
            return .message(opcode: opcode, payload: frame.payload)
        }
        guard frame.payload.count <= maxMessageBytes else { return .violation(code: WebSocketFraming.closeMessageTooBig) }
        fragmentOpcode = opcode
        fragments = frame.payload
        return .pending
    }

    private mutating func reset() {
        fragmentOpcode = nil
        fragments = Data()
    }
}

/// Liveness of authenticated WebSocket viewers. The server pings every viewer every
/// `pingIntervalSeconds` (browsers answer pings on their own, even from a background tab, and the
/// PWA also sends its own `ping` message four times a second); a viewer that has sent nothing at
/// all for `idleTimeoutSeconds` is treated as gone, so a phone that vanished without closing its
/// TCP connection stops holding capture, encoding and queued frames.
enum WebSocketLivenessPolicy {
    static let pingIntervalSeconds: Double = 5
    static let idleTimeoutSeconds: Double = 15

    static func isSilent(lastReceivedNanos: UInt64, nowNanos: UInt64) -> Bool {
        guard nowNanos > lastReceivedNanos else { return false }
        return Double(nowNanos - lastReceivedNanos) / 1_000_000_000 > idleTimeoutSeconds
    }
}

/// One complete HTTP/1.1 request as read off the socket.
struct ParsedHTTPRequest {
    /// Upper-cased request method.
    let method: String
    /// Request target exactly as sent (path plus optional query string).
    let target: String
    /// Percent-decoded path component of `target`.
    let path: String
    let query: [String: String]
    /// Header fields keyed by lower-cased name. A repeated field keeps its last value, except
    /// those in `HTTPRequestParser.singletonHeaders`, whose repetition is rejected.
    let headers: [String: String]
    let body: Data
    /// Bytes of the input this request occupied (head, blank line and body).
    let bytesConsumed: Int
}

/// HTTP/1.1 request parser. Pure logic with no I/O so it can be unit-tested.
///
/// It is deliberately strict, because BookCast can sit behind an HTTP reverse proxy
/// (`tailscale serve`) and must never disagree with the proxy about where a request ends:
/// `Transfer-Encoding`, repeated framing or credential headers, header lines without a
/// colon, folded lines and bare CR/LF are refused instead of being interpreted.
enum HTTPRequestParser {
    /// Largest request body accepted, in bytes.
    static let maxBodyBytes = 4 * 1024 * 1024
    /// Largest request head (request line plus header fields, without the blank line), in bytes.
    static let maxHeadBytes = 16 * 1024
    /// Header fields that must appear at most once. A repeat makes the request ambiguous
    /// (which value does a proxy in front of BookCast act on?), so it is rejected.
    static let singletonHeaders: Set<String> = [
        "content-length", "transfer-encoding", "host", "authorization", "origin", "sec-websocket-key",
    ]

    enum Outcome {
        /// The head has not fully arrived yet; read more and try again.
        case incomplete
        /// The head is complete and valid but the declared body has not fully arrived.
        /// `head` carries everything except the body; `totalBytes` is the full request size.
        case awaitingBody(head: ParsedHTTPRequest, totalBytes: Int)
        /// The head is longer than `maxHeadBytes`.
        case headTooLarge
        /// The head is not valid UTF-8, has no usable request line, or has a malformed header line.
        case malformed
        /// A header in `singletonHeaders` appears more than once.
        case duplicateHeader(String)
        /// The request uses `Transfer-Encoding`, which BookCast does not implement.
        case unsupportedTransferEncoding
        /// `Content-Length` is not a plain decimal number.
        case invalidContentLength
        /// `Content-Length` is larger than `maxBodyBytes`.
        case bodyTooLarge
        case request(ParsedHTTPRequest)
    }

    /// Parses the request at the start of `buf`. `headSearchFrom` (an offset into `buf`) lets a
    /// caller that already scanned a prefix for the blank line skip it on the next read.
    static func parse(_ buf: Data, headSearchFrom: Int = 0) -> Outcome {
        let sep = Data("\r\n\r\n".utf8)
        let searchStart = buf.startIndex + min(max(0, headSearchFrom), buf.count)
        guard let range = buf.range(of: sep, in: searchStart..<buf.endIndex) else {
            // Without the blank line the buffer may legitimately hold the head plus 3 bytes of it
            return buf.count > maxHeadBytes + sep.count - 1 ? .headTooLarge : .incomplete
        }
        guard range.lowerBound - buf.startIndex <= maxHeadBytes else { return .headTooLarge }
        let headerData = buf[buf.startIndex..<range.lowerBound]
        guard let headerStr = String(data: headerData, encoding: .utf8) else { return .malformed }

        let lines = headerStr.components(separatedBy: "\r\n")
        guard let reqLine = lines.first else { return .malformed }
        // A bare CR or LF anywhere in the head is read differently by different parsers
        let hasBareLineBreak = lines.contains { line in
            line.unicodeScalars.contains { $0 == "\r" || $0 == "\n" }
        }
        guard !hasBareLineBreak else { return .malformed }
        let parts = reqLine.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3, !parts[0].isEmpty, !parts[1].isEmpty,
              parts[2] == "HTTP/1.1" || parts[2] == "HTTP/1.0" else { return .malformed }
        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            // Every field line is "name: value"; a line without a colon, an empty name, or a name
            // with white space (including an obs-fold continuation line) is refused.
            guard let colon = line.firstIndex(of: ":") else { return .malformed }
            let rawName = line[..<colon]
            guard !rawName.isEmpty, !rawName.contains(where: { $0 == " " || $0 == "\t" }) else { return .malformed }
            let k = rawName.lowercased()
            let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if headers[k] != nil, singletonHeaders.contains(k) { return .duplicateHeader(k) }
            headers[k] = v
        }

        if headers["transfer-encoding"] != nil { return .unsupportedTransferEncoding }

        var contentLen = 0
        if let raw = headers["content-length"] {
            guard !raw.isEmpty, raw.count <= 10,
                  raw.unicodeScalars.allSatisfy({ $0.value >= 0x30 && $0.value <= 0x39 }),
                  let n = Int(raw) else { return .invalidContentLength }
            contentLen = n
        }
        if contentLen > maxBodyBytes { return .bodyTooLarge }
        let bodyStart = range.upperBound
        let totalBytes = (bodyStart - buf.startIndex) + contentLen

        let urlComps = URLComponents(string: "http://localhost" + rawTarget)
        let path = urlComps?.path ?? "/"
        var query: [String: String] = [:]
        for item in urlComps?.queryItems ?? [] {
            query[item.name] = item.value ?? ""
        }

        guard buf.endIndex - bodyStart >= contentLen else {
            return .awaitingBody(head: ParsedHTTPRequest(
                method: method,
                target: rawTarget,
                path: path,
                query: query,
                headers: headers,
                body: Data(),
                bytesConsumed: totalBytes
            ), totalBytes: totalBytes)
        }
        let body = Data(buf[bodyStart..<(bodyStart + contentLen)])

        return .request(ParsedHTTPRequest(
            method: method,
            target: rawTarget,
            path: path,
            query: query,
            headers: headers,
            body: body,
            bytesConsumed: totalBytes
        ))
    }
}

/// Cross-site WebSocket hijacking and CSRF defence for the PWA routes (`/ws`, `/api/auth` and the
/// legacy `/api/*` routes). Pure logic with no I/O so it can be unit-tested.
///
/// A request a browser sends on behalf of a page always carries `Origin` (WebSocket handshakes and
/// POSTs) and usually `Sec-Fetch-Site`. Such a request is only accepted when it comes from the
/// page BookCast itself served: `Origin` must name the same host and port as `Host`. Requests
/// without these headers (scripts, curl) are not browser requests and are left to the token check.
/// SameSite=Strict cookies alone are not enough: other ports on the Mac and other machines in the
/// same tailnet domain are "same-site" to the browser.
enum BrowserOriginPolicy {
    /// `name:port` with the default port filled in, lower-cased, IPv6 without brackets.
    static func normalizedAuthority(_ authority: String, defaultPort: Int) -> String? {
        let a = authority.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let name = BookCastAgentServer.hostName(fromHostHeader: a) else { return nil }
        var port = defaultPort
        if a.hasPrefix("[") {
            if let close = a.firstIndex(of: "]") {
                let rest = a[a.index(after: close)...]
                if rest.hasPrefix(":") {
                    guard let p = Int(rest.dropFirst()) else { return nil }
                    port = p
                }
            }
        } else if let colon = a.firstIndex(of: ":") {
            guard let p = Int(a[a.index(after: colon)...]) else { return nil }
            port = p
        }
        guard port > 0, port <= 65535 else { return nil }
        return "\(name):\(port)"
    }

    /// True when `origin` (an `Origin` header value) names the same host and port as `host`
    /// (the `Host` header value). `null` and anything that is not an http(s) origin never match.
    static func isSameOrigin(origin: String, host: String?) -> Bool {
        let o = origin.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let defaultPort: Int
        let authority: Substring
        if o.hasPrefix("https://") {
            defaultPort = 443
            authority = o.dropFirst("https://".count)
        } else if o.hasPrefix("http://") {
            defaultPort = 80
            authority = o.dropFirst("http://".count)
        } else {
            return false
        }
        guard !authority.isEmpty, !authority.contains("/"), !authority.contains("@"),
              let host, !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let originAuthority = normalizedAuthority(String(authority), defaultPort: defaultPort),
              let hostAuthority = normalizedAuthority(host, defaultPort: defaultPort) else {
            return false
        }
        return originAuthority == hostAuthority
    }

    /// Returns nil when the request may proceed, otherwise the error code for a 403.
    /// `headers` must use lower-cased names (as produced by `HTTPRequestParser`).
    static func refusal(headers: [String: String]) -> String? {
        if let site = headers["sec-fetch-site"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           site == "cross-site" || site == "same-site" {
            return "cross_origin_forbidden"
        }
        if let origin = headers["origin"], !origin.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           !isSameOrigin(origin: origin, host: headers["host"]) {
            return "cross_origin_forbidden"
        }
        return nil
    }
}

/// In-band WebSocket login. The PWA opens `/ws` with no credential in the URL (URLs end up in
/// browser history, proxy logs and referrers) and sends `{"type":"auth","token":"..."}` as its
/// first message. The server answers `{"type":"auth_ok"}` and starts the stream, or sends
/// `{"type":"auth_failed","error":...}` and closes the socket with one of the codes below.
enum WebSocketAuth {
    /// The first message was not an auth message: the client reconnects and tries again.
    static let closeAuthRequired: UInt16 = 4400
    /// Wrong token: the PWA forgets the stored token and asks for it again.
    static let closeInvalidToken: UInt16 = 4401
    /// Too many failed logins (`AuthFailureThrottle.pwa`): the PWA retries later.
    static let closeThrottled: UInt16 = 4429
    /// The owner disconnected viewers or refused new ones from the menu bar: the PWA stops
    /// reconnecting until the user reloads it.
    static let closeDisconnectedOnMac: UInt16 = 4403

    /// The token carried by an auth message, or nil when `text` is not one.
    static func token(fromAuthMessage text: String) -> String? {
        guard let data = text.data(using: .utf8),
              let msg = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              (msg["type"] as? String) == "auth",
              let raw = msg["token"] as? String else {
            return nil
        }
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? nil : token
    }
}

final class BookCastServer: @unchecked Sendable {
    private let port: UInt16
    private let token: String
    private let tokenSource: String
    private let resourceDir: URL
    private let capture: CaptureEngine
    private let input: InputAndSystem
    private let queue = DispatchQueue(label: "\(BookCastConfigStore.defaultBundleID).server", qos: .userInteractive)
    private var listener: NWListener?
    private var wsClients: [String: ClientSession] = [:]
    private var sseClients: [String: ClientSession] = [:]
    /// Connections that have not become a WebSocket or SSE stream yet (no credential checked).
    private var pendingClients: [String: ClientSession] = [:]
    /// Most connections allowed to be waiting for a complete HTTP request at once; past this,
    /// new connections are closed straight away so unauthenticated peers cannot pile them up.
    static let maxPendingConnections = 64
    /// Time a connection has to deliver one complete HTTP request before it is closed.
    static let requestDeadlineSeconds: Double = 30
    /// Largest body accepted on POST /api/auth, the only route that reads a body before a credential.
    static let maxAuthBodyBytes = 8 * 1024
    private let clientsLock = NSLock()
    /// Bumped (under clientsLock) when a viewer connects or a curtain hold starts; a pending
    /// session lock only fires if the value is unchanged when its grace period ends.
    private var curtainHoldGeneration: UInt64 = 0
    /// Set from the menu bar (under clientsLock): new PWA logins are refused until it is cleared.
    private var remoteViewersPaused = false
    /// Observer for macOS session-lock notifications (the local Privacy Curtain escape).
    private var sessionLockObserver: NSObjectProtocol?
    /// Called on the server queue whenever a viewer or agent event stream connects or disconnects.
    var onClientsChanged: (() -> Void)?
    private let startedAt = Date()
    private var sseTimer: DispatchSourceTimer?
    private var idleCaptureTimer: DispatchSourceTimer?
    private var livenessTimer: DispatchSourceTimer?
    /// Monotonic seconds since capture has run with no WebSocket viewer (server queue only).
    private var captureIdleSince: Double?
    /// Uptime (ns) of the last keyframe requested to resynchronise a back-pressured viewer.
    private var lastRecoveryKeyframeNanos: UInt64 = 0
    private static let recoveryKeyframeIntervalNanos: UInt64 = 500_000_000
    private var agentServer: BookCastAgentServer!

    init(
        port: UInt16,
        token: String,
        tokenSource: String = "~/.config/bookcast/token",
        resourceDir: URL,
        capture: CaptureEngine,
        input: InputAndSystem
    ) {
        self.port = port
        self.token = token
        self.tokenSource = tokenSource
        self.resourceDir = resourceDir
        self.capture = capture
        self.input = input

        self.agentServer = BookCastAgentServer(
            port: port,
            tokenSource: tokenSource,
            resourceDir: resourceDir,
            capture: capture,
            input: input,
            startedAt: startedAt,
            activeClientCountsProvider: { [weak self] in
                guard let self else { return (0, 0) }
                self.clientsLock.lock()
                let counts = (self.wsClients.count, self.sseClients.count)
                self.clientsLock.unlock()
                return counts
            },
            virtualDisplayHandler: { [weak self] action in
                guard let self else { return (false, "server unavailable") }
                return self.handleVirtualDisplayAction(action)
            },
            stateBroadcastHandler: { [weak self] in
                self?.broadcastStatus()
            }
        )

        self.capture.onVideoPacket = { [weak self] packet in
            self?.broadcastVideo(packet)
        }
        self.capture.shouldEncodeVideoFrame = { [weak self] in
            self?.shouldEncodeVideoFrame() ?? true
        }
        self.capture.onAudioPacket = { [weak self] packet in
            self?.broadcastAudio(packet)
        }
        self.capture.onStateChanged = { [weak self] in
            self?.broadcastStatus()
        }
        // Tell viewers why the picture froze instead of leaving them on a stale frame.
        self.capture.onCaptureInterrupted = { [weak self] message in
            guard let self else { return }
            self.queue.async {
                guard let data = try? JSONSerialization.data(withJSONObject: ["type": "toast", "message": message]),
                      let text = String(data: data, encoding: .utf8) else { return }
                self.clientsLock.lock()
                let wsList = Array(self.wsClients.values)
                self.clientsLock.unlock()
                for c in wsList { c.sendText(text) }
            }
        }
        self.input.onStateChanged = { [weak self] in
            self?.broadcastStatus()
        }
    }

    func start() throws {
        try startListener()

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 15, repeating: 15)
        timer.setEventHandler { [weak self] in
            self?.sendSSEKeepalives()
        }
        timer.resume()
        self.sseTimer = timer

        // Capture started by an agent or the REST API with nobody watching is stopped after
        // CaptureIdlePolicy.idleStopSeconds, so the Mac does not record indefinitely.
        let idleTimer = DispatchSource.makeTimerSource(queue: queue)
        idleTimer.schedule(deadline: .now() + CaptureIdlePolicy.checkIntervalSeconds, repeating: CaptureIdlePolicy.checkIntervalSeconds)
        idleTimer.setEventHandler { [weak self] in
            self?.stopIdleCapture()
        }
        idleTimer.resume()
        self.idleCaptureTimer = idleTimer

        // Pings viewers and drops those that went silent (see WebSocketLivenessPolicy).
        let pingTimer = DispatchSource.makeTimerSource(queue: queue)
        pingTimer.schedule(deadline: .now() + WebSocketLivenessPolicy.pingIntervalSeconds, repeating: WebSocketLivenessPolicy.pingIntervalSeconds)
        pingTimer.setEventHandler { [weak self] in
            self?.checkViewerLiveness()
        }
        pingTimer.resume()
        self.livenessTimer = pingTimer

        // Local escape from a curtain nobody remote is using: locking the Mac lowers it
        // (see PrivacyCurtainLocalEscapePolicy).
        sessionLockObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.sessionDidLock()
        }
    }

    /// Server queue only. Closes viewers that have sent nothing for
    /// `WebSocketLivenessPolicy.idleTimeoutSeconds` and pings the rest.
    private func checkViewerLiveness() {
        clientsLock.lock()
        let viewers = Array(wsClients.values)
        clientsLock.unlock()
        let now = DispatchTime.now().uptimeNanoseconds
        for session in viewers {
            if WebSocketLivenessPolicy.isSilent(lastReceivedNanos: session.lastReceivedNanos, nowNanos: now) {
                fputs("[BookCast] Closing a WebSocket viewer silent for more than \(Int(WebSocketLivenessPolicy.idleTimeoutSeconds))s\n", stderr)
                BookCastAudit.session.notice("viewer timed out session=\(BookCastAudit.sessionTag(session.id), privacy: .public) idle_s=\(Int(WebSocketLivenessPolicy.idleTimeoutSeconds), privacy: .public)")
                // The peer is presumably gone, so a Close frame could sit behind a full send
                // buffer: cancel the connection directly.
                session.inputClosed = true
                removeClient(session)
                session.conn.cancel()
            } else {
                session.sendPing()
            }
        }
    }

    /// Server queue only. Stops capture that has had no WebSocket viewer for too long.
    private func stopIdleCapture() {
        clientsLock.lock()
        let viewers = wsClients.count
        clientsLock.unlock()
        let now = Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
        let decision = CaptureIdlePolicy.evaluate(
            captureWanted: capture.isCaptureWanted(),
            viewers: viewers,
            idleSince: captureIdleSince,
            now: now
        )
        captureIdleSince = decision.idleSince
        guard decision.stop else { return }
        fputs("[BookCast] Stopping capture: no viewer for \(Int(CaptureIdlePolicy.idleStopSeconds))s\n", stderr)
        BookCastAudit.session.notice("capture stopped: no viewer connected idle_s=\(Int(CaptureIdlePolicy.idleStopSeconds), privacy: .public)")
        capture.stop()
        broadcastStatus()
    }

    /// Binding attempts left before BookCast gives up on a port it cannot get.
    private static let listenRetryLimit = 20
    private static let listenRetryDelaySeconds: Double = 2
    private var listenRetriesLeft = BookCastServer.listenRetryLimit

    /// Binds 127.0.0.1:<port> exclusively. Address reuse is off, so no other process can listen on
    /// the same port alongside BookCast and take some of its connections (and the tokens they carry).
    /// If the port is taken (by a stale socket after a restart, or by another program) the error is
    /// logged and binding is retried for about 40 seconds; after that BookCast exits with an error
    /// rather than run without a server, so launchd restarts it and the failure shows in the log.
    private func startListener() throws {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = false
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port)!)
        let l = try NWListener(using: params)
        let listenPort = port
        l.stateUpdateHandler = { [weak self, weak l] state in
            switch state {
            case .failed(let error):
                fputs("[BookCast] ERROR: cannot listen on 127.0.0.1:\(listenPort): \(error). Another process may be holding the port. Retrying.\n", stderr)
                l?.cancel()
                self?.retryListener()
            case .ready:
                fputs("[BookCast] Listener state: \(state)\n", stderr)
                self?.listenRetriesLeft = BookCastServer.listenRetryLimit
            default:
                fputs("[BookCast] Listener state: \(state)\n", stderr)
            }
        }
        l.newConnectionHandler = { [weak self] conn in
            self?.accept(conn)
        }
        l.start(queue: queue)
        self.listener = l
    }

    private func retryListener() {
        guard listenRetriesLeft > 0 else {
            fputs("[BookCast] FATAL: 127.0.0.1:\(port) is still unavailable; exiting. Find the program holding it with: lsof -nP -iTCP:\(port) -sTCP:LISTEN\n", stderr)
            exit(EXIT_FAILURE)
        }
        listenRetriesLeft -= 1
        queue.asyncAfter(deadline: .now() + Self.listenRetryDelaySeconds) { [weak self] in
            guard let self else { return }
            do {
                try self.startListener()
            } catch {
                fputs("[BookCast] ERROR: cannot create the listener: \(error)\n", stderr)
                self.retryListener()
            }
        }
    }

    // MARK: - Server identity (impostor-listener defence)

    /// Clients can check that whatever answers on the port holds the BookCast token before they
    /// send it: `GET /api/identity?nonce=<32-128 hex chars>` returns HMAC-SHA256 proofs keyed by
    /// the token, without the token ever crossing the connection. Only `agentProof` is served: it
    /// uses the agent token (label "agent"), or a random per-process key while none is available,
    /// so the response shape never changes. The PWA token is never used as a proof key.
    static func identityProof(token: String, label: String, nonce: String) -> String {
        let key = SymmetricKey(data: Data(token.utf8))
        let message = Data("bookcast-identity-v1:\(label):\(nonce)".utf8)
        let mac = HMAC<SHA256>.authenticationCode(for: message, using: key)
        return Data(mac).map { String(format: "%02x", $0) }.joined()
    }

    /// Key for `agentProof` while no agent token exists: proves nothing, matches no client.
    private static let unusedIdentityKey = AuthTokenFile.generate()

    static func isValidIdentityNonce(_ nonce: String) -> Bool {
        (32...128).contains(nonce.count) && nonce.unicodeScalars.allSatisfy { "0123456789abcdef".unicodeScalars.contains($0) }
    }

    private func accept(_ conn: NWConnection) {
        let session = ClientSession(conn: conn)
        clientsLock.lock()
        let admitted = pendingClients.count < Self.maxPendingConnections
        if admitted { pendingClients[session.id] = session }
        clientsLock.unlock()
        guard admitted else {
            conn.start(queue: queue)
            conn.cancel()
            return
        }
        // A connection that has not delivered a complete request in time is closed, and so is a
        // WebSocket that has not logged in by then. Authenticated WebSocket and SSE streams, and
        // connections that already got their response, are left alone.
        queue.asyncAfter(deadline: .now() + Self.requestDeadlineSeconds) { [weak session] in
            guard let session, !(session.isWebSocket && session.authenticated), !session.isSSE, !session.inputClosed else { return }
            session.inputClosed = true
            session.conn.cancel()
        }
        // The session owns the connection, so the handler holds it weakly (the client tables keep
        // it alive while it is registered) and is dropped once the connection is finished.
        conn.stateUpdateHandler = { [weak self, weak session, weak conn] state in
            switch state {
            case .failed, .cancelled:
                if let session { self?.removeClient(session) }
                if case .cancelled = state { conn?.stateUpdateHandler = nil }
            default:
                break
            }
        }
        conn.start(queue: queue)
        receiveLoop(session)
    }

    private func removeClient(_ session: ClientSession) {
        clientsLock.lock()
        pendingClients.removeValue(forKey: session.id)
        let wsExisted = wsClients.removeValue(forKey: session.id) != nil
        let sseExisted = sseClients.removeValue(forKey: session.id) != nil
        let remainingWS = wsClients.count
        clientsLock.unlock()

        if wsExisted {
            fputs("[BookCast] WS client disconnected (active=\(remainingWS))\n", stderr)
            releaseHeldInput(of: session)
            let seconds = Int(Date().timeIntervalSince(session.connectedAt))
            BookCastAudit.session.notice("viewer disconnected session=\(BookCastAudit.sessionTag(session.id), privacy: .public) duration_s=\(seconds, privacy: .public) input_events=\(session.inputEventCount, privacy: .public) active=\(remainingWS, privacy: .public)")
            if remainingWS == 0 {
                capture.stop()
                // Never drop the curtain just because the phone lost signal: keep it up, and lock
                // the session if no viewer is back within the grace period.
                if PrivacyCurtainDisconnectPolicy.shouldHoldCurtain(curtainActive: input.privacyCurtainRequested, remainingViewers: 0) {
                    holdCurtainThenLock()
                }
            } else {
                // The viewer that left may have been the one holding frames back.
                capture.videoBacklogDrained()
            }
            broadcastStatus()
        } else if sseExisted {
            fputs("[BookCast] SSE client disconnected\n", stderr)
            BookCastAudit.session.notice("agent event stream closed session=\(BookCastAudit.sessionTag(session.id), privacy: .public)")
        }
        if wsExisted || sseExisted {
            onClientsChanged?()
        }
    }

    /// Posts the releases for mouse buttons and keys a departing viewer left pressed.
    private func releaseHeldInput(of session: ClientSession) {
        let buttons = session.pressedMouseButtons
        let keys = session.pressedKeyCodes
        session.pressedMouseButtons.removeAll()
        session.pressedKeyCodes.removeAll()
        guard !buttons.isEmpty || !keys.isEmpty else { return }
        fputs("[BookCast] Releasing \(buttons.count) mouse button(s) and \(keys.count) key(s) left pressed by a disconnected viewer\n", stderr)
        if !buttons.isEmpty {
            let bounds = capture.getActiveBounds()
            for button in buttons.sorted() {
                input.mouseButton(button: button, down: false, nx: nil, ny: nil, bounds: bounds)
            }
        }
        if !keys.isEmpty {
            input.releaseKeys(keys.sorted())
        }
    }

    // MARK: - Owner controls (menu bar)

    struct ConnectedViewer {
        let remoteHost: String
        let connectedAt: Date
        let viewOnly: Bool
    }

    /// Viewers and agent event streams connected right now, for the menu-bar session list.
    func connectedClientsSnapshot() -> (viewers: [ConnectedViewer], agentStreams: Int, paused: Bool) {
        clientsLock.lock()
        let viewers = wsClients.values
            .map { ConnectedViewer(remoteHost: $0.remoteHost, connectedAt: $0.connectedAt, viewOnly: $0.viewOnly) }
            .sorted { $0.connectedAt < $1.connectedAt }
        let streams = sseClients.count
        let paused = remoteViewersPaused
        clientsLock.unlock()
        return (viewers, streams, paused)
    }

    /// Closes every viewer and agent event stream. Viewers are told the Mac ended the session
    /// (close code 4403) so the PWA does not reconnect by itself.
    func disconnectAllClients() {
        queue.async { [weak self] in
            guard let self else { return }
            self.clientsLock.lock()
            let viewers = Array(self.wsClients.values)
            let streams = Array(self.sseClients.values)
            self.clientsLock.unlock()
            BookCastAudit.session.notice("owner disconnected all clients viewers=\(viewers.count, privacy: .public) agent_streams=\(streams.count, privacy: .public)")
            for s in viewers {
                s.inputClosed = true
                s.sendCloseAndCancel(code: WebSocketAuth.closeDisconnectedOnMac)
            }
            for s in streams {
                s.inputClosed = true
                s.conn.cancel()
            }
        }
    }

    /// While paused, PWA logins and legacy `/api/*` calls are refused, and pausing disconnects
    /// current viewers. The agent API is unaffected (it has its own kill switch, `agent_mcp_enabled`).
    func setRemoteViewersPaused(_ paused: Bool) {
        clientsLock.lock()
        remoteViewersPaused = paused
        clientsLock.unlock()
        let verb = paused ? "paused" : "resumed"
        BookCastAudit.session.notice("owner \(verb, privacy: .public) remote viewers")
        if paused {
            disconnectAllClients()
        }
        queue.async { [weak self] in
            self?.onClientsChanged?()
        }
    }

    private var viewersPaused: Bool {
        clientsLock.lock()
        defer { clientsLock.unlock() }
        return remoteViewersPaused
    }

    /// Whether a Privacy Curtain is up (or wanted), for the menu bar.
    var privacyCurtainRequested: Bool {
        input.privacyCurtainRequested
    }

    /// Menu-bar "Lock Screen": locks the session; the lock then lowers a curtain no viewer is
    /// using (see `sessionDidLock`).
    func lockScreenForOwner() {
        let requested = input.requestSessionLock()
        BookCastAudit.session.notice("owner locked the screen from the menu bar available=\(requested, privacy: .public)")
    }

    /// Main thread. macOS reported a session lock (Control-Command-Q, the lock key, the menu bar
    /// or BookCast's own lock). Lowers a curtain no viewer is using once the lock is confirmed.
    private func sessionDidLock() {
        guard input.privacyCurtainRequested else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + PrivacyCurtainDisconnectPolicy.lockConfirmSeconds) { [weak self] in
            guard let self else { return }
            let locked = self.input.isSessionLocked()
            self.clientsLock.lock()
            let viewers = self.wsClients.count
            self.clientsLock.unlock()
            guard PrivacyCurtainLocalEscapePolicy.shouldLowerCurtainOnSessionLock(
                sessionLocked: locked,
                curtainRequested: self.input.privacyCurtainRequested,
                remainingViewers: viewers
            ) else { return }
            fputs("[BookCast] Session locked with no viewer connected; lowering the Privacy Curtain\n", stderr)
            BookCastAudit.session.notice("session locked locally, privacy curtain lowered")
            self.input.setPrivacyCurtain(false)
        }
    }

    /// Starts the Privacy Curtain disconnect grace period (see PrivacyCurtainDisconnectPolicy).
    private func holdCurtainThenLock() {
        clientsLock.lock()
        curtainHoldGeneration &+= 1
        let armed = curtainHoldGeneration
        clientsLock.unlock()
        fputs("[BookCast] Last viewer left with the Privacy Curtain up; locking the session in \(Int(PrivacyCurtainDisconnectPolicy.graceSeconds))s unless a viewer reconnects\n", stderr)
        BookCastAudit.session.notice("privacy curtain held after last viewer left grace_s=\(Int(PrivacyCurtainDisconnectPolicy.graceSeconds), privacy: .public)")

        queue.asyncAfter(deadline: .now() + PrivacyCurtainDisconnectPolicy.graceSeconds) { [weak self] in
            guard let self else { return }
            self.clientsLock.lock()
            let viewers = self.wsClients.count
            let current = self.curtainHoldGeneration
            self.clientsLock.unlock()
            // Requested, not covered: a screen the curtain failed to cover must not skip the lock.
            guard PrivacyCurtainDisconnectPolicy.shouldLockWhenGraceEnds(
                curtainActive: self.input.privacyCurtainRequested,
                remainingViewers: viewers,
                armedGeneration: armed,
                currentGeneration: current
            ) else { return }

            DispatchQueue.main.async {
                self.lockSessionThenLowerCurtain(attempt: 1)
            }
        }
    }

    /// Main thread. Requests a session lock and lowers the curtain once macOS confirms it and no
    /// viewer is back; an unconfirmed lock is requested again (see PrivacyCurtainDisconnectPolicy).
    private func lockSessionThenLowerCurtain(attempt: Int) {
        let requested = input.requestSessionLock()
        BookCastAudit.session.notice("privacy curtain hold ended, session lock requested attempt=\(attempt, privacy: .public) available=\(requested, privacy: .public)")
        DispatchQueue.main.asyncAfter(deadline: .now() + PrivacyCurtainDisconnectPolicy.lockConfirmSeconds) { [weak self] in
            guard let self else { return }
            let locked = self.input.isSessionLocked()
            self.clientsLock.lock()
            let viewers = self.wsClients.count
            self.clientsLock.unlock()
            if PrivacyCurtainDisconnectPolicy.shouldLowerCurtainAfterLock(sessionLocked: locked, remainingViewers: viewers) {
                fputs("[BookCast] Session locked; lowering the Privacy Curtain\n", stderr)
                BookCastAudit.session.notice("session locked, privacy curtain lowered")
                self.input.setPrivacyCurtain(false)
            } else if PrivacyCurtainDisconnectPolicy.shouldRetryLock(sessionLocked: locked, attempt: attempt, curtainRequested: self.input.privacyCurtainRequested) {
                self.lockSessionThenLowerCurtain(attempt: attempt + 1)
            } else if !locked {
                fputs("[BookCast] Could not confirm a session lock (requested=\(requested)); keeping the Privacy Curtain up\n", stderr)
                BookCastAudit.session.error("session lock not confirmed, privacy curtain kept up")
            }
        }
    }

    private func receiveLoop(_ session: ClientSession) {
        session.conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                session.lastReceivedNanos = DispatchTime.now().uptimeNanoseconds
                if session.inputClosed || session.isSSE {
                    // Answered, closing, or an SSE stream (which takes no input): drop it unread
                } else if session.isWebSocket {
                    session.appendRecv(data)
                    self.drainWebSocketFrames(session)
                } else {
                    session.appendRecv(data)
                    self.tryHandleHTTP(session)
                }
            }
            if isComplete, error == nil, session.httpResponseQueued {
                // The peer finished sending (for example a client that half-closes after its
                // request). Close only once the queued response is written, never before.
                session.peerFinishedSending = true
                if session.httpResponseSent {
                    self.removeClient(session)
                    session.conn.cancel()
                }
                return
            }
            if isComplete || error != nil {
                self.removeClient(session)
                session.conn.cancel()
                return
            }
            self.receiveLoop(session)
        }
    }

    private func remoteHostString(for conn: NWConnection) -> String {
        switch conn.endpoint {
        case .hostPort(let host, _):
            switch host {
            case .ipv4(let v4):
                let s = "\(v4)"
                return s.components(separatedBy: "%").first ?? s
            case .ipv6(let v6):
                let s = "\(v6)"
                return s.components(separatedBy: "%").first ?? s
            case .name(let name, _):
                return name
            @unknown default:
                return ""
            }
        default:
            return ""
        }
    }

    private func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        BookCastAgentServer.constantTimeEquals(a, b)
    }

    /// Credential from `Authorization: Bearer` only. Never from the URL (query strings end up in
    /// browser history, proxy logs and referrers) and never from a cookie: cookies are scoped by
    /// host, not port, so every other service on the same host name would receive it, and the
    /// browser attaches it to requests any same-site page makes.
    private func extractToken(headers: [String: String]) -> String {
        if let auth = headers["authorization"], auth.lowercased().hasPrefix("bearer ") {
            return String(auth.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return ""
    }

    /// Sent by POST /api/auth: deletes the `bookcast_token` cookie that earlier builds set to the
    /// raw token (which the browser sent to every service on the host name). No cookie is issued
    /// any more; the PWA sends the token itself, in the WebSocket login message.
    static let legacyTokenCookieDeletion = "bookcast_token=; Path=/; Max-Age=0; HttpOnly; SameSite=Strict; Secure"

    private enum TokenCheck {
        case valid
        case invalid
        case throttled
    }

    /// Compares a PWA credential with the server token. Wrong (non-empty) tokens count towards
    /// `AuthFailureThrottle.pwa`; past its limit every check is refused without comparing.
    private func checkServerToken(_ supplied: String) -> TokenCheck {
        let throttle = AuthFailureThrottle.pwa
        if throttle.isLocked() { return .throttled }
        if constantTimeEquals(supplied, token) { return .valid }
        if !supplied.isEmpty { throttle.recordFailure() }
        return .invalid
    }

    static func isAgentRoute(_ routeKey: String) -> Bool {
        routeKey == "mcp" || routeKey == "openapi.json" || routeKey == ".well-known/agent.json" || routeKey.hasPrefix("api/v1/")
    }

    /// Route key for a request path: no leading slash, and for agent routes no trailing slash
    /// either, so `/mcp/` and `/api/v1/status/` reach the same handler as `/mcp` and
    /// `/api/v1/status` instead of falling through to the PWA token check.
    /// Mirrors normalize_route_path in bookcast_mcp.py.
    static func routeKey(forPath path: String) -> String {
        let key = path.hasPrefix("/") ? String(path.dropFirst()) : path
        if key.count > 1, key.hasSuffix("/") {
            let trimmed = String(key.dropLast())
            if isAgentRoute(trimmed) { return trimmed }
        }
        return key
    }

    private static func httpStatusString(_ code: Int) -> String {
        switch code {
        case 200: return "200 OK"
        case 202: return "202 Accepted"
        case 204: return "204 No Content"
        case 400: return "400 Bad Request"
        case 401: return "401 Unauthorized"
        case 403: return "403 Forbidden"
        case 404: return "404 Not Found"
        case 405: return "405 Method Not Allowed"
        case 411: return "411 Length Required"
        case 413: return "413 Content Too Large"
        case 429: return "429 Too Many Requests"
        case 431: return "431 Request Header Fields Too Large"
        case 500: return "500 Internal Server Error"
        case 501: return "501 Not Implemented"
        case 503: return "503 Service Unavailable"
        default: return "\(code) Status"
        }
    }

    private func sendHTTPError(_ session: ClientSession, code: Int, error: String) {
        let payload: [String: Any] = ["ok": false, "error": error]
        let body = BookCastAgentServer.encodeJSON(payload, pretty: false)
        sendHTTP(session, status: Self.httpStatusString(code), contentType: "application/json", body: body, extraHeaders: ["Cache-Control": "no-store"])
    }

    /// A declared request body is only buffered for a caller that already presented the route's
    /// credential in the head (the agent token on agent routes, the PWA token elsewhere), so an
    /// unauthenticated peer cannot make BookCast hold megabytes per connection. POST /api/auth,
    /// which carries its credential in the body, is limited to `maxAuthBodyBytes`. Wrong tokens
    /// count towards the matching throttle. Returns (status, error) to refuse.
    private func bodyAdmissionError(_ head: ParsedHTTPRequest) -> (Int, String)? {
        let declared = Int(head.headers["content-length"] ?? "0") ?? 0
        if head.path == "/api/auth" {
            return declared > Self.maxAuthBodyBytes ? (413, "payload_too_large") : nil
        }
        let supplied = extractToken(headers: head.headers)
        let routeKey = Self.routeKey(forPath: head.path)
        if Self.isAgentRoute(routeKey) {
            let throttle = AuthFailureThrottle.agent
            if throttle.isLocked() { return (429, "too_many_failed_attempts") }
            if let agentToken = BookCastConfigStore.shared.agentCredential()?.value, constantTimeEquals(supplied, agentToken) {
                return nil
            }
            if !supplied.isEmpty { throttle.recordFailure() }
            return (401, "unauthorized")
        }
        switch checkServerToken(supplied) {
        case .valid: return nil
        case .invalid: return (401, "unauthorized")
        case .throttled: return (429, "too_many_failed_attempts")
        }
    }

    private func tryHandleHTTP(_ session: ClientSession) {
        let buf = session.takeRecvBuffer()
        if buf.count < session.httpBytesNeeded {
            // The body is still arriving; nothing to parse until all of it is here
            session.putBackRecv(buf)
            return
        }
        let request: ParsedHTTPRequest
        switch HTTPRequestParser.parse(buf, headSearchFrom: session.httpHeadScanFrom) {
        case .incomplete:
            // The blank line can only end in the last 3 bytes already seen or in new data
            session.httpHeadScanFrom = max(0, buf.count - 3)
            session.putBackRecv(buf)
            return
        case .awaitingBody(let head, let totalBytes):
            if !session.httpBodyAdmitted {
                if let refusal = bodyAdmissionError(head) {
                    sendHTTPError(session, code: refusal.0, error: refusal.1)
                    return
                }
                session.httpBodyAdmitted = true
            }
            session.httpBytesNeeded = totalBytes
            session.putBackRecv(buf)
            return
        case .headTooLarge:
            sendHTTPError(session, code: 431, error: "request_head_too_large")
            return
        case .malformed:
            sendHTTPError(session, code: 400, error: "malformed_request")
            return
        case .duplicateHeader(let name):
            sendHTTPError(session, code: 400, error: "duplicate_header_\(name)")
            return
        case .unsupportedTransferEncoding:
            // Chunked bodies are refused, never decoded (see HTTPRequestParser); 411 tells the
            // client to send the body with Content-Length instead.
            sendHTTPError(session, code: 411, error: "length_required")
            return
        case .invalidContentLength:
            sendHTTPError(session, code: 400, error: "invalid_content_length")
            return
        case .bodyTooLarge:
            sendHTTPError(session, code: 413, error: "payload_too_large")
            return
        case .request(let parsed):
            request = parsed
        }
        let method = request.method
        let headers = request.headers
        let bodyData = request.body
        let path = request.path
        let query = request.query

        let remoteHost = remoteHostString(for: session.conn)
        let routeKey = Self.routeKey(forPath: path)

        // Live Server-Sent Events (SSE) endpoint for AI agents & monitors
        if routeKey == "api/v1/events" {
            let auth = agentServer.authorizeAgentRequest(remoteHost: remoteHost, headers: headers)
            if !auth.allowed {
                let errBody = BookCastAgentServer.encodeJSON(["ok": false, "error": auth.error, "hint": auth.hint], pretty: false)
                var errHeaders = ["Cache-Control": "no-store"]
                if auth.status == 401 { errHeaders["WWW-Authenticate"] = "Bearer realm=\"bookcast\"" }
                sendHTTP(session, status: Self.httpStatusString(auth.status), contentType: "application/json", body: errBody, extraHeaders: errHeaders)
                return
            }
            guard BookCastConfigStore.shared.isAgentMcpEnabled() else {
                sendHTTP(session, status: "503 Service Unavailable", contentType: "application/json", body: Data("{\"ok\":false,\"error\":\"agent_mcp_disabled\"}".utf8), extraHeaders: ["Cache-Control": "no-store"])
                return
            }
            guard method == "GET" else {
                sendHTTP(session, status: "405 Method Not Allowed", contentType: "application/json", body: Data("{\"ok\":false,\"error\":\"method_not_allowed\"}".utf8), extraHeaders: ["Cache-Control": "no-store"])
                return
            }
            session.isSSE = true
            session.sseCredential = extractToken(headers: headers)
            let sseHdr = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream; charset=utf-8\r\nCache-Control: no-store\r\nConnection: keep-alive\r\nX-Accel-Buffering: no\r\n\r\n"
            session.sendRawHTTP(Data(sseHdr.utf8), closeAfter: false)

            clientsLock.lock()
            pendingClients.removeValue(forKey: session.id)
            sseClients[session.id] = session
            clientsLock.unlock()
            session.remoteHost = remoteHost
            BookCastAudit.session.notice("agent event stream opened session=\(BookCastAudit.sessionTag(session.id), privacy: .public) source=\(remoteHost, privacy: .public)")
            onClientsChanged?()

            let initial = "event: status\ndata: \(agentServer.buildSseStatusJSON())\n\n"
            session.sendSSEChunk(initial)
            return
        }

        // Embedded AI Agent MCP, OpenAPI 3.1, Agent Manifest, and REST API v1 routes
        if Self.isAgentRoute(routeKey) {
            let res = agentServer.handleHTTP(
                method: method,
                routeKey: routeKey,
                body: bodyData,
                remoteHost: remoteHost,
                headers: headers
            )
            var hdrs = res.extraHeaders
            hdrs["Cache-Control"] = "no-store"
            let respBody = (method == "HEAD") ? Data() : res.body
            let ct = res.contentType.isEmpty ? "application/json" : res.contentType
            sendHTTP(session, status: Self.httpStatusString(res.status), contentType: ct, body: respBody, extraHeaders: hdrs)
            return
        }

        // WebSocket upgrade
        if path == "/ws" && (headers["upgrade"]?.lowercased() == "websocket") {
            if let refusal = BrowserOriginPolicy.refusal(headers: headers) {
                sendHTTPError(session, code: 403, error: refusal)
                return
            }
            guard let wsKey = headers["sec-websocket-key"] else {
                sendHTTP(session, status: "400 Bad Request", contentType: "text/plain", body: Data("Missing Sec-WebSocket-Key".utf8))
                return
            }
            // Scripts may log in with a Bearer header; the PWA logs in with its first message
            // (WebSocketAuth). Never from the URL (query strings end up in history and logs) and
            // never from a cookie (a same-site page could otherwise open a privileged socket).
            var preAuthenticated = false
            let bearer = extractToken(headers: headers)
            if !bearer.isEmpty {
                switch checkServerToken(bearer) {
                case .valid:
                    preAuthenticated = true
                case .invalid:
                    sendHTTP(session, status: "401 Unauthorized", contentType: "application/json", body: Data("{\"ok\":false,\"error\":\"unauthorized\"}".utf8), extraHeaders: ["Cache-Control": "no-store"])
                    return
                case .throttled:
                    sendHTTPError(session, code: 429, error: "too_many_failed_attempts")
                    return
                }
            }
            let accept = WebSocketFraming.acceptKey(for: wsKey)
            let upgrade = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n"
            // Until it logs in, the socket stays a pending connection: it gets no video, audio or
            // status, its commands are not run, and it is closed at the request deadline.
            session.isWebSocket = true
            session.sendRawHTTP(Data(upgrade.utf8), closeAfter: false)
            if preAuthenticated {
                admitWebSocket(session)
            }
            if buf.count > request.bytesConsumed {
                session.appendRecv(Data(buf.dropFirst(request.bytesConsumed)))
                drainWebSocketFrames(session)
            }
            return
        }

        // Public healthz & static PWA assets. /health is a bare liveness probe: no host name, service
        // version or other fingerprint before a credential (version is in the authenticated status).
        if method == "GET" && path == "/health" {
            sendHTTP(session, status: "200 OK", contentType: "application/json", body: Data("{\"ok\":true}".utf8), extraHeaders: ["Cache-Control": "no-store"])
            return
        }

        if method == "GET" && (path == "/" || path == "/index.html") {
            serveResource(session, filename: "index.html", contentType: "text/html; charset=utf-8", host: headers["host"])
            return
        }
        if method == "GET" && path == "/app.js" {
            serveResource(session, filename: "app.js", contentType: "application/javascript; charset=utf-8", host: headers["host"])
            return
        }
        if method == "GET" && path == "/app.css" {
            serveResource(session, filename: "app.css", contentType: "text/css; charset=utf-8", host: headers["host"])
            return
        }
        if method == "GET" && path == "/stream-core.js" {
            serveResource(session, filename: "stream-core.js", contentType: "application/javascript; charset=utf-8", host: headers["host"])
            return
        }
        if method == "GET" && path == "/manifest.webmanifest" {
            serveResource(session, filename: "manifest.webmanifest", contentType: "application/manifest+json; charset=utf-8", host: headers["host"])
            return
        }
        if method == "GET" && path == "/icon.svg" {
            serveResource(session, filename: "icon.svg", contentType: "image/svg+xml", host: headers["host"])
            return
        }

        // PWA login and the legacy routes only answer the page BookCast served (or non-browser clients)
        if path.hasPrefix("/api/") {
            if let refusal = BrowserOriginPolicy.refusal(headers: headers) {
                sendHTTPError(session, code: 403, error: refusal)
                return
            }
        }

        // Unauthenticated by design: it proves possession of the token without revealing it
        if method == "GET" && path == "/api/identity" {
            let nonce = (query["nonce"] ?? "").lowercased()
            guard Self.isValidIdentityNonce(nonce) else {
                sendHTTPError(session, code: 400, error: "invalid_nonce")
                return
            }
            // No proof keyed by the PWA token: no client checks one, and this route is reachable
            // through the proxy without a credential, so it would hand out an offline guessing
            // oracle for a user-chosen BOOKCAST_TOKEN that the failed-login throttle never sees.
            let agentToken = BookCastConfigStore.shared.agentCredential()?.value ?? ""
            let payload: [String: Any] = [
                "ok": true,
                "service": "BookCast",
                "alg": "HMAC-SHA256",
                "agentProof":Self.identityProof(token: agentToken.isEmpty ? Self.unusedIdentityKey : agentToken, label: "agent", nonce: nonce),
            ]
            sendHTTP(session, status: "200 OK", contentType: "application/json", body: BookCastAgentServer.encodeJSON(payload, pretty: false), extraHeaders: ["Cache-Control": "no-store"])
            return
        }

        if method == "POST" && path == "/api/auth" {
            let supplied: String
            if let obj = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any], let t = obj["token"] as? String {
                supplied = t.trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                supplied = extractToken(headers: headers)
            }
            switch checkServerToken(supplied) {
            case .valid:
                break
            case .invalid:
                sendHTTP(session, status: "401 Unauthorized", contentType: "application/json", body: Data("{\"ok\":false,\"error\":\"invalid token\"}".utf8), extraHeaders: ["Cache-Control": "no-store"])
                return
            case .throttled:
                sendHTTPError(session, code: 429, error: "too_many_failed_attempts")
                return
            }
            // Validates the token only; no cookie (see legacyTokenCookieDeletion)
            sendHTTP(session, status: "200 OK", contentType: "application/json", body: Data("{\"ok\":true}".utf8), extraHeaders: ["Set-Cookie": Self.legacyTokenCookieDeletion, "Cache-Control": "no-store"])
            return
        }

        // Legacy authenticated REST endpoints (preserved for PWA & direct script compatibility)
        switch checkServerToken(extractToken(headers: headers)) {
        case .valid:
            if viewersPaused {
                sendHTTPError(session, code: 403, error: "paused_on_mac")
                return
            }
            if method == "POST" {
                BookCastAudit.session.notice("legacy api call route=\(BookCastAudit.token(path), privacy: .public) source=\(remoteHost, privacy: .public)")
            }
        case .invalid:
            sendHTTP(session, status: "401 Unauthorized", contentType: "application/json", body: Data("{\"ok\":false,\"error\":\"unauthorized\"}".utf8), extraHeaders: ["Cache-Control": "no-store"])
            return
        case .throttled:
            sendHTTPError(session, code: 429, error: "too_many_failed_attempts")
            return
        }

        if method == "GET" && path == "/api/status" {
            let payload = buildStatusDict()
            let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted])) ?? Data("{}".utf8)
            sendHTTP(session, status: "200 OK", contentType: "application/json", body: data, extraHeaders: ["Cache-Control": "no-store"])
            return
        }

        if method == "POST" && (path == "/api/display-preset" || path == "/api/virtual-display"),
           BookCastConfigStore.shared.isRemoteViewOnly() {
            sendHTTPError(session, code: 403, error: "view_only")
            return
        }

        if method == "POST" && path == "/api/display-preset" {
            let obj = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]
            let preset = (obj["preset"] as? String) ?? "desk"
            let (ok, msg) = input.applyDisplayPreset(preset)
            // Refresh capture for the new layout only if it was already running: this route
            // must not start recording the screen with nobody watching.
            if ok && capture.isCaptureWanted() { capture.restart() }
            let data = (try? JSONSerialization.data(withJSONObject: ["ok": ok, "preset": input.activePreset, "detail": msg])) ?? Data("{}".utf8)
            sendHTTP(session, status: ok ? "200 OK" : "500 Internal Server Error", contentType: "application/json", body: data, extraHeaders: ["Cache-Control": "no-store"])
            return
        }

        if method == "POST" && path == "/api/wake" {
            input.wakeDisplay()
            sendHTTP(session, status: "200 OK", contentType: "application/json", body: Data("{\"ok\":true,\"action\":\"wake\"}".utf8), extraHeaders: ["Cache-Control": "no-store"])
            return
        }

        if method == "POST" && path == "/api/virtual-display" {
            let obj = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]
            let action = ((obj["action"] as? String) ?? "toggle").lowercased()
            let (ok, msg) = handleVirtualDisplayAction(action)
            let data = (try? JSONSerialization.data(withJSONObject: [
                "ok": ok,
                "virtualDisplayActive": input.virtualDisplay.isActive,
                "virtualDisplayProfile": input.virtualDisplay.activeProfile,
                "virtualDisplayID": input.virtualDisplay.displayID,
                "detail": msg,
            ])) ?? Data("{}".utf8)
            sendHTTP(session, status: ok ? "200 OK" : "500 Internal Server Error", contentType: "application/json", body: data, extraHeaders: ["Cache-Control": "no-store"])
            return
        }

        sendHTTP(session, status: "404 Not Found", contentType: "application/json", body: Data("{\"ok\":false,\"error\":\"not found\"}".utf8), extraHeaders: ["Cache-Control": "no-store"])
    }

    /// Browser hardening headers for the PWA's static files. `host` is the request's Host header,
    /// used to name the page's own WebSocket origin in `connect-src` explicitly (older browsers do
    /// not let `'self'` cover ws:/wss:); an unparsable Host leaves just `'self'`.
    static func staticSecurityHeaders(host: String?) -> [String: String] {
        var connect = "'self'"
        if let host, let name = BookCastAgentServer.hostName(fromHostHeader: host),
           name.unicodeScalars.allSatisfy({ "abcdefghijklmnopqrstuvwxyz0123456789.-:".unicodeScalars.contains($0) }) {
            let raw = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            var port = ""
            if let close = raw.lastIndex(of: "]") {
                let rest = raw[raw.index(after: close)...]
                if rest.hasPrefix(":") { port = String(rest) }
            } else if !raw.hasPrefix("["), let colon = raw.firstIndex(of: ":") {
                port = String(raw[colon...])
            }
            // The name is limited to host-name / address characters above, and hostName() has
            // already refused a port that is not numeric, so nothing can break out of the directive
            let authority = (name.contains(":") ? "[\(name)]" : name) + port
            connect += " ws://\(authority) wss://\(authority)"
        }
        let csp = [
            "default-src 'self'",
            "script-src 'self'",
            "style-src 'self'",
            "img-src 'self' data:",
            "connect-src \(connect)",
            "worker-src 'self'",
            "manifest-src 'self'",
            "object-src 'none'",
            "base-uri 'none'",
            "form-action 'none'",
            "frame-ancestors 'none'",
        ].joined(separator: "; ")
        return [
            "Content-Security-Policy": csp,
            "X-Frame-Options": "DENY",
            "Cross-Origin-Opener-Policy": "same-origin",
            "Cross-Origin-Resource-Policy": "same-origin",
        ]
    }

    private func serveResource(_ session: ClientSession, filename: String, contentType: String, host: String?) {
        let url = resourceDir.appendingPathComponent(filename)
        guard let data = try? Data(contentsOf: url) else {
            sendHTTP(session, status: "404 Not Found", contentType: "text/plain", body: Data("Missing asset: \(filename)".utf8))
            return
        }
        var headers = Self.staticSecurityHeaders(host: host)
        headers["Cache-Control"] = "no-cache"
        sendHTTP(session, status: "200 OK", contentType: contentType, body: data, extraHeaders: headers)
    }

    private func sendHTTP(_ session: ClientSession, status: String, contentType: String, body: Data, extraHeaders: [String: String] = [:]) {
        var hdr = "HTTP/1.1 \(status)\r\n"
        if !body.isEmpty || status.hasPrefix("200") || status.hasPrefix("4") || status.hasPrefix("5") {
            hdr += "Content-Type: \(contentType)\r\n"
        }
        hdr += "Content-Length: \(body.count)\r\nConnection: close\r\n"
        // Every response: never sniff a different type, never leak the URL (which may hold a token)
        if extraHeaders["X-Content-Type-Options"] == nil { hdr += "X-Content-Type-Options: nosniff\r\n" }
        if extraHeaders["Referrer-Policy"] == nil { hdr += "Referrer-Policy: no-referrer\r\n" }
        for (k, v) in extraHeaders {
            hdr += "\(k): \(v)\r\n"
        }
        hdr += "\r\n"
        var out = Data(hdr.utf8)
        out.append(body)
        // One request per connection: nothing the peer sends after this is ever parsed
        session.inputClosed = true
        session.sendRawHTTP(out, closeAfter: true)
    }

    private func drainWebSocketFrames(_ session: ClientSession) {
        var buf = session.takeRecvBuffer()
        frames: while true {
            let frame: WebSocketFraming.ParsedFrame
            switch WebSocketFraming.readClientFrame(from: buf) {
            case .incomplete:
                break frames
            case .violation(let code):
                fputs("[BookCast] Closing WebSocket after a protocol violation (close code \(code))\n", stderr)
                session.inputClosed = true
                removeClient(session)
                session.sendCloseAndCancel(code: code)
                return
            case .frame(let parsed):
                frame = parsed
            }
            buf.removeFirst(frame.bytesConsumed)
            switch session.messageAssembler.accept(frame) {
            case .pending:
                continue frames
            case .violation(let code):
                fputs("[BookCast] Closing WebSocket after a fragmentation error (close code \(code))\n", stderr)
                session.inputClosed = true
                removeClient(session)
                session.sendCloseAndCancel(code: code)
                return
            case .message(let opcode, let payload):
                // Text JSON command (the first one must log in, see WebSocketAuth); binary is unused
                if opcode == 0x01, let text = String(data: payload, encoding: .utf8) {
                    if !session.authenticated {
                        guard authenticateWebSocket(session, message: text) else { return }
                    } else {
                        handleWSCommand(text, from: session)
                    }
                }
            case .control(let opcode, let payload):
                switch opcode {
                case 0x08: // Close: answer it, then close the connection
                    session.inputClosed = true
                    removeClient(session)
                    session.echoCloseAndCancel(peerPayload: payload)
                    return
                case 0x09: // Ping
                    session.sendPong(payload)
                default: // Pong: any received byte already counts towards liveness
                    break
                }
            }
        }
        if !buf.isEmpty {
            session.putBackRecv(buf)
        }
    }

    /// Handles the first text message of a socket that has not logged in. Returns true when the
    /// session is now authenticated; otherwise an `auth_failed` message and a close frame
    /// (4400 not an auth message, 4401 wrong token, 4429 throttled) are on their way and the
    /// socket is closing.
    private func authenticateWebSocket(_ session: ClientSession, message: String) -> Bool {
        guard let supplied = WebSocketAuth.token(fromAuthMessage: message) else {
            rejectWebSocket(session, code: WebSocketAuth.closeAuthRequired, error: "auth_required")
            return false
        }
        switch checkServerToken(supplied) {
        case .valid:
            return admitWebSocket(session)
        case .invalid:
            rejectWebSocket(session, code: WebSocketAuth.closeInvalidToken, error: "invalid_token")
        case .throttled:
            rejectWebSocket(session, code: WebSocketAuth.closeThrottled, error: "too_many_failed_attempts")
        }
        return false
    }

    private func rejectWebSocket(_ session: ClientSession, code: UInt16, error: String) {
        let source = remoteHostString(for: session.conn)
        BookCastAudit.session.notice("viewer login refused source=\(source, privacy: .public) reason=\(BookCastAudit.token(error), privacy: .public)")
        if let d = try? JSONSerialization.data(withJSONObject: ["type": "auth_failed", "error": error]),
           let s = String(data: d, encoding: .utf8) {
            session.sendText(s)
        }
        session.inputClosed = true
        removeClient(session)
        session.sendCloseAndCancel(code: code)
    }

    /// Turns a logged-in socket into a viewer: it joins the broadcast list and gets the stream.
    /// Returns false (and closes the socket) while the owner has paused remote viewers.
    @discardableResult
    private func admitWebSocket(_ session: ClientSession) -> Bool {
        if viewersPaused {
            rejectWebSocket(session, code: WebSocketAuth.closeDisconnectedOnMac, error: "paused_on_mac")
            return false
        }
        session.authenticated = true
        session.remoteHost = remoteHostString(for: session.conn)
        session.connectedAt = Date()
        session.viewOnly = BookCastConfigStore.shared.isRemoteViewOnly()
        session.onVideoBacklogDrained = { [weak self] needsKeyframe in
            guard let self else { return }
            if needsKeyframe { self.requestRecoveryKeyframe() }
            self.capture.videoBacklogDrained()
        }

        clientsLock.lock()
        pendingClients.removeValue(forKey: session.id)
        let wasEmpty = wsClients.isEmpty
        wsClients[session.id] = session
        curtainHoldGeneration &+= 1
        let count = wsClients.count
        clientsLock.unlock()

        fputs("[BookCast] WS client connected (active=\(count))\n", stderr)
        BookCastAudit.session.notice("viewer connected session=\(BookCastAudit.sessionTag(session.id), privacy: .public) source=\(session.remoteHost, privacy: .public) view_only=\(session.viewOnly, privacy: .public) active=\(count, privacy: .public)")
        onClientsChanged?()
        session.sendText("{\"type\":\"auth_ok\"}")
        if wasEmpty {
            input.wakeDisplay()
            capture.start()
        } else if !capture.isCaptureWanted() {
            // Others are watching but capture is off (for example after "Stop Sharing" on
            // the Mac): a viewer joining asks for video, so start it again.
            capture.start()
        } else {
            capture.requestKeyframe()
        }
        sendStatusMessage(to: session)
        broadcastStatus()
        return true
    }

    private func handleWSCommand(_ text: String, from session: ClientSession) {
        guard let data = text.data(using: .utf8),
              let msg = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = msg["type"] as? String else { return }

        let refused = session.viewOnly && Self.viewOnlyRefusedCommands.contains(type)
        if BookCastAudit.inputCommands.contains(type) {
            session.inputEventCount += 1
        } else if BookCastAudit.auditedCommands.contains(type) {
            let line = BookCastAudit.viewerCommandLine(sessionID: session.id, type: type, refused: refused)
            BookCastAudit.session.notice("\(line, privacy: .public)")
        }

        if refused {
            if !session.viewOnlyNoticeSent {
                session.viewOnlyNoticeSent = true
                sendToast(to: session, "View-only mode: input, clipboard and display controls are disabled on this Mac")
            }
            return
        }

        let bounds = capture.getActiveBounds()

        switch type {
        case "ping":
            let ts = msg["t"] ?? 0
            if let d = try? JSONSerialization.data(withJSONObject: ["type": "pong", "t": ts]),
               let s = String(data: d, encoding: .utf8) {
                session.sendText(s)
            }
            // Congestion feedback rides on the ping: how late frames reached this viewer and
            // how deep its decoder queue is. It drives the encoder's adaptive bitrate.
            var lagMs: Double?
            if let lag = msg["lagMs"] as? Double, lag.isFinite {
                lagMs = max(0, min(60_000, lag))
            }
            var decodeQueue: Int?
            if let depth = msg["decodeQueue"] as? Int {
                decodeQueue = max(0, min(10_000, depth))
            }
            if lagMs != nil || decodeQueue != nil {
                capture.reportViewerFeedback(lagMs: lagMs, decodeQueue: decodeQueue)
            }
        case "mouse_move":
            if let nx = msg["nx"] as? Double, let ny = msg["ny"] as? Double {
                // A held button (desktop mouse, or a Direct Touch long-press) makes it a drag.
                input.moveAbsolute(nx: nx, ny: ny, bounds: bounds, draggingButton: msg["drag"] as? String)
            } else if let dx = msg["dx"] as? Double, let dy = msg["dy"] as? Double {
                input.moveRelative(dx: dx, dy: dy, bounds: bounds, draggingButton: msg["drag"] as? String)
            }
        case "mouse_down":
            let btn = (msg["button"] as? String) ?? "left"
            let clicks = (msg["clicks"] as? Int) ?? 1
            session.pressedMouseButtons.insert(InputAndSystem.normalizedMouseButton(btn))
            input.mouseButton(button: btn, down: true, clickCount: clicks, nx: msg["nx"] as? Double, ny: msg["ny"] as? Double, bounds: bounds)
        case "mouse_up":
            let btn = (msg["button"] as? String) ?? "left"
            let clicks = (msg["clicks"] as? Int) ?? 1
            session.pressedMouseButtons.remove(InputAndSystem.normalizedMouseButton(btn))
            input.mouseButton(button: btn, down: false, clickCount: clicks, nx: msg["nx"] as? Double, ny: msg["ny"] as? Double, bounds: bounds)
        case "mouse_click":
            let btn = (msg["button"] as? String) ?? "left"
            let clicks = (msg["clicks"] as? Int) ?? 1
            let nx = msg["nx"] as? Double
            let ny = msg["ny"] as? Double
            input.mouseButton(button: btn, down: true, clickCount: clicks, nx: nx, ny: ny, bounds: bounds)
            input.mouseButton(button: btn, down: false, clickCount: clicks, nx: nx, ny: ny, bounds: bounds)
        case "scroll":
            let dx = (msg["dx"] as? Double) ?? 0
            let dy = (msg["dy"] as? Double) ?? 0
            input.scroll(dx: dx, dy: dy)
        case "key":
            let key = (msg["key"] as? String) ?? ""
            let code = msg["code"] as? String
            let down = (msg["down"] as? Bool) ?? true
            let mods = (msg["mods"] as? [String]) ?? []
            if let vk = InputAndSystem.resolveKeyCode(key: key, code: code) {
                if down {
                    if session.pressedKeyCodes.count < 64 { session.pressedKeyCodes.insert(vk) }
                } else {
                    session.pressedKeyCodes.remove(vk)
                }
                input.postKey(vk, down: down, modifiers: mods)
            } else if let text = InputAndSystem.unicodeFallbackText(key: key, modifiers: mods) {
                // A character with no key code (for example a symbol from a client that sent
                // no physical key code): type it through the Unicode path once, on key-down.
                if down { input.sendText(text) }
            } else if down, !key.isEmpty, key.count <= 32, !InputAndSystem.silentKeyNames.contains(key),
                      session.unmappedKeyNotices.count < 32, session.unmappedKeyNotices.insert(key).inserted {
                sendToast(to: session, "Key \"\(key)\" is not supported on the Mac")
            }
        case "combo":
            let key = (msg["key"] as? String) ?? ""
            let mods = (msg["mods"] as? [String]) ?? []
            _ = input.sendCombo(key: key, modifiers: mods)
        case "text":
            if let s = msg["text"] as? String {
                // Same limit as the agent API's bookcast_input text action
                guard s.count <= BookCastAgentServer.maxInputTextChars else {
                    sendToast(to: session, "Text not sent: longer than \(BookCastAgentServer.maxInputTextChars) characters")
                    break
                }
                input.sendText(s)
            }
        case "clipboard_get":
            guard let clip = input.getClipboard() else {
                sendToast(to: session, "Mac clipboard not read: BookCast is busy, try again")
                break
            }
            if let d = try? JSONSerialization.data(withJSONObject: ["type": "clipboard", "text": clip]),
               let s = String(data: d, encoding: .utf8) {
                session.sendText(s)
            }
        case "clipboard_set":
            if let clip = msg["text"] as? String {
                // Same limit as the agent API's bookcast_clipboard set action
                guard clip.utf8.count <= BookCastAgentServer.maxClipboardWriteBytes else {
                    sendToast(to: session, "Clipboard not synced: larger than \(BookCastAgentServer.maxClipboardWriteBytes / 1024) KB")
                    break
                }
                guard input.setClipboard(clip) else {
                    sendToast(to: session, "Clipboard not synced: BookCast is busy, try again")
                    break
                }
                if let d = try? JSONSerialization.data(withJSONObject: ["type": "toast", "message": "Synced to Mac clipboard (\(clip.count) chars)"]),
                   let s = String(data: d, encoding: .utf8) {
                    session.sendText(s)
                }
            }
        case "config":
            var cfg = capture.getConfig()
            var display = DisplaySelection.unchanged
            if let raw = msg["displayId"] as? NSNumber {
                // Displays are chosen by CGDirectDisplayID, which survives reordering.
                let did = raw.uint32Value
                if capture.listDisplays().contains(where: { $0.id == did }) {
                    display = .id(did)
                } else {
                    sendToast(to: session, "That display is no longer connected")
                }
            } else if let d = msg["displayIndex"] as? Int {
                // Older PWAs send the index (into the status display list) with every change.
                cfg.displayIndex = d
            }
            // The PWA sends only the fields a viewer changed; everything else keeps its value.
            // Same limits as bookcast_stream set_encoder (0 = native 2x).
            if let w = msg["width"] as? Int { cfg.width = max(0, min(3840, w)) }
            if let h = msg["height"] as? Int { cfg.height = max(0, min(2160, h)) }
            if let f = msg["fps"] as? Int { cfg.fps = f }
            if let b = msg["bitrateMbps"] as? Double { cfg.bitrateMbps = b }
            if let c = msg["codec"] as? String { cfg.codec = c.lowercased() }
            if let st = msg["sharpText"] as? Bool { cfg.sharpText = st }
            // Audio capture is shared: every viewer receives it while it is on (see sendAudioFrame)
            if let a = msg["audioEnabled"] as? Bool { cfg.audioEnabled = a }
            // Applies only what changed: bitrate, fps and audio update the live stream.
            capture.applyConfig(cfg, display: display)
            broadcastStatus()
        case "virtual_display":
            let action = ((msg["action"] as? String) ?? "toggle").lowercased()
            let (ok, detail) = handleVirtualDisplayAction(action)
            if let d = try? JSONSerialization.data(withJSONObject: ["type": "toast", "message": ok ? detail : "Virtual display error: \(detail)"]),
               let s = String(data: d, encoding: .utf8) {
                session.sendText(s)
            }
            broadcastStatus()
        case "display_preset":
            let preset = (msg["preset"] as? String) ?? "desk"
            let (ok, detail) = input.applyDisplayPreset(preset)
            if ok { capture.start() }
            if let d = try? JSONSerialization.data(withJSONObject: ["type": "toast", "message": ok ? detail : "Display preset error: \(detail)"]),
               let s = String(data: d, encoding: .utf8) {
                session.sendText(s)
            }
            broadcastStatus()
        case "privacy_curtain":
            let on = (msg["enabled"] as? Bool) ?? !input.privacyCurtainActive
            input.setPrivacyCurtain(on)
            broadcastStatus()
        case "keep_awake":
            let on = (msg["enabled"] as? Bool) ?? !input.keepAwakeActive
            input.setKeepAwake(on)
            broadcastStatus()
        case "wake":
            input.wakeDisplay()
            capture.requestKeyframe()
        case "request_keyframe":
            capture.requestKeyframe()
        default:
            break
        }
    }

    /// WebSocket commands refused when `remote_view_only` is on: anything that injects input, reads
    /// or writes the clipboard, or changes displays, the Privacy Curtain or keep-awake. Viewing
    /// (ping, stream settings, keyframe requests, waking the display) keeps working.
    static let viewOnlyRefusedCommands: Set<String> = [
        "mouse_move", "mouse_down", "mouse_up", "mouse_click", "scroll", "key", "combo", "text",
        "clipboard_get", "clipboard_set", "virtual_display", "display_preset", "privacy_curtain", "keep_awake",
    ]

    private func sendToast(to session: ClientSession, _ message: String) {
        if let d = try? JSONSerialization.data(withJSONObject: ["type": "toast", "message": message]),
           let s = String(data: d, encoding: .utf8) {
            session.sendText(s)
        }
    }

    private func handleVirtualDisplayAction(_ action: String) -> (Bool, String) {
        let low = action.lowercased()
        let shouldDisable = (low == "off" || low == "disable") || (low == "toggle" && input.virtualDisplay.isActive)
        if shouldDisable {
            let (ok, msg) = input.virtualDisplay.disable()
            capture.selectDisplay(byID: nil)
            queue.asyncAfter(deadline: .now() + 0.45) { [weak self] in
                self?.broadcastStatus()
            }
            return (ok, msg)
        } else {
            let profile = VirtualDisplayManager.normalizeProfile(low)
            let (ok, did, msg) = input.virtualDisplay.enable(profile: profile)
            if ok && did != 0 {
                // Allow WindowServer + ScreenCaptureKit ~450ms to register the new virtual display before switching stream
                queue.asyncAfter(deadline: .now() + 0.45) { [weak self] in
                    self?.capture.selectDisplay(byID: did)
                    self?.broadcastStatus()
                }
            }
            return (ok, msg)
        }
    }

    private func buildStatusDict() -> [String: Any] {
        let displays = capture.listDisplays().map { d -> [String: Any] in
            ["index": d.index, "id": d.id, "name": d.name, "width": d.width, "height": d.height, "isMain": d.isMain]
        }
        let cfg = capture.getConfig()
        let capSnap = capture.snapshot()
        clientsLock.lock()
        let activeClients = wsClients.count
        clientsLock.unlock()
        return [
            "type": "status",
            "ok": true,
            "service": "BookCast",
            "version": BookCastConfigStore.version,
            "hostname": BookCastConfigStore.shared.resolvedHostName(),
            "uptimeSeconds": Int(Date().timeIntervalSince(startedAt)),
            "screenRecordingGranted": CGPreflightScreenCaptureAccess(),
            "accessibilityGranted": AXIsProcessTrusted(),
            "activeClients": activeClients,
            "captureActive": capture.isCaptureRunning(),
            "privacyCurtain": input.privacyCurtainActive,
            "keepAwake": input.keepAwakeActive,
            "activePreset": input.activePreset,
            "virtualDisplayActive": input.virtualDisplay.isActive,
            "virtualDisplayProfile": input.virtualDisplay.activeProfile,
            "virtualDisplayID": input.virtualDisplay.displayID,
            "displays": displays,
            "config": [
                "displayIndex": cfg.displayIndex,
                // The display being captured (0 while capture has never run).
                "activeDisplayID": capSnap.isRunning ? capSnap.activeDisplayID : 0,
                "width": cfg.width,
                "height": cfg.height,
                "fps": cfg.fps,
                "bitrateMbps": cfg.bitrateMbps,
                "liveBitrateMbps": Double(capture.getLiveBitrateBps()) / 1_000_000,
                "audioEnabled": cfg.audioEnabled,
                "codec": capture.getActiveCodec(),
                "sharpText": cfg.sharpText,
            ],
        ]
    }

    private func sendStatusMessage(to session: ClientSession) {
        if let d = try? JSONSerialization.data(withJSONObject: buildStatusDict()),
           let s = String(data: d, encoding: .utf8) {
            session.sendText(s)
        }
    }

    private func broadcastStatus() {
        let wsText: String? = (try? JSONSerialization.data(withJSONObject: buildStatusDict())).flatMap { String(data: $0, encoding: .utf8) }
        clientsLock.lock()
        let wsList = Array(wsClients.values)
        let sseList = Array(sseClients.values)
        clientsLock.unlock()

        if let s = wsText {
            for c in wsList { c.sendText(s) }
        }
        if !sseList.isEmpty {
            let sseFrame = "event: status\ndata: \(agentServer.buildSseStatusJSON())\n\n"
            for c in sseList { c.sendSSEChunk(sseFrame) }
        }
    }

    private func sendSSEKeepalives() {
        clientsLock.lock()
        let sseList = Array(sseClients.values)
        clientsLock.unlock()
        guard !sseList.isEmpty else { return }
        // A stream outlives the request that opened it: close those whose token was rotated out
        let current = BookCastConfigStore.shared.agentCredential()?.value ?? ""
        for c in sseList {
            guard constantTimeEquals(c.sseCredential, current) else {
                fputs("[BookCast] Closing an SSE stream: its agent token is no longer valid\n", stderr)
                removeClient(c)
                c.conn.cancel()
                continue
            }
            c.sendSSEChunk(": keepalive\n\n")
        }
    }

    private func broadcastVideo(_ packet: Data) {
        let isKey = packet.count > 1 && packet[1] == 1
        clientsLock.lock()
        let clients = Array(wsClients.values)
        clientsLock.unlock()
        let highWater = videoHighWaterBytes()
        var needsKeyframe = false
        for c in clients {
            if c.sendVideoFrame(packet, isKeyframe: isKey, highWaterBytes: highWater) { needsKeyframe = true }
        }
        if needsKeyframe { requestRecoveryKeyframe() }
    }

    /// Per-viewer backlog limit: about 100 ms of video at the encoder's current bitrate.
    private func videoHighWaterBytes() -> Int {
        max(48_000, capture.getLiveBitrateBps() / 80)
    }

    /// Asked by the capture engine before each frame is encoded. When every viewer is
    /// saturated the frame is skipped before encoding, which keeps the encoder's reference
    /// chain intact (nothing is dropped mid-GOP) and wastes no bits on a full pipe.
    private func shouldEncodeVideoFrame() -> Bool {
        clientsLock.lock()
        let clients = Array(wsClients.values)
        clientsLock.unlock()
        guard !clients.isEmpty else { return true }
        let highWater = videoHighWaterBytes()
        var anyReady = false
        for c in clients {
            // Ask every viewer (no early exit): a saturated answer arms its drain callback.
            if !c.isVideoSaturated(highWaterBytes: highWater) { anyReady = true }
        }
        return anyReady
    }

    /// Asks the encoder for a keyframe so a viewer that lost delta frames can resynchronise.
    /// Rate-limited so a persistently slow viewer cannot turn the stream into all keyframes.
    private func requestRecoveryKeyframe() {
        let now = DispatchTime.now().uptimeNanoseconds
        clientsLock.lock()
        let due = lastRecoveryKeyframeNanos == 0
            || now &- lastRecoveryKeyframeNanos >= Self.recoveryKeyframeIntervalNanos
        if due { lastRecoveryKeyframeNanos = now }
        clientsLock.unlock()
        if due { capture.requestKeyframe() }
    }

    private func broadcastAudio(_ packet: Data) {
        clientsLock.lock()
        let clients = Array(wsClients.values)
        clientsLock.unlock()
        for c in clients { c.sendAudioFrame(packet) }
    }
}
