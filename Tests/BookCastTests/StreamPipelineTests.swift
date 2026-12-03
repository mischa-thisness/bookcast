import XCTest
@testable import BookCast

/// Backpressure, live-reconfiguration and bitrate-control logic that has no I/O.
final class VideoSendGateTests: XCTestCase {
    private let delta = Data(count: 60)
    private let keyframe = Data(count: 80)

    /// A gate with a 100-byte high-water mark holding two unsent 60-byte deltas (saturated).
    private func saturatedGate() -> VideoSendGate {
        var gate = VideoSendGate(highWaterBytes: 100)
        XCTAssertTrue(gate.offer(delta, isKeyframe: false).send)
        XCTAssertTrue(gate.offer(delta, isKeyframe: false).send)
        XCTAssertEqual(gate.pendingBytes, 120)
        XCTAssertTrue(gate.isSaturated)
        return gate
    }

    func testFramesFlowWhileBelowHighWater() {
        var gate = VideoSendGate(highWaterBytes: 1000)
        let key = gate.offer(keyframe, isKeyframe: true)
        XCTAssertTrue(key.send)
        XCTAssertFalse(key.needsKeyframe)
        let next = gate.offer(delta, isKeyframe: false)
        XCTAssertTrue(next.send)
        XCTAssertFalse(next.needsKeyframe)
        XCTAssertEqual(gate.pendingBytes, 140)
        XCTAssertFalse(gate.awaitingKeyframe)
        XCTAssertNil(gate.completed(bytes: 140), "no drain report unless the viewer was saturated")
        XCTAssertEqual(gate.pendingBytes, 0)
    }

    func testDroppedDeltaWithholdsLaterDeltasUntilAKeyframe() {
        var gate = saturatedGate()

        // Saturated: this delta is dropped, which breaks the reference chain for this viewer
        let dropped = gate.offer(delta, isKeyframe: false)
        XCTAssertFalse(dropped.send)
        XCTAssertFalse(dropped.needsKeyframe, "no keyframe is requested while there is no room for it")
        XCTAssertTrue(gate.awaitingKeyframe)

        // Draining to half the high-water mark reports that a keyframe is needed
        XCTAssertNil(gate.completed(bytes: 60), "60 pending is still above half of 100")
        let drain = gate.completed(bytes: 60)
        XCTAssertNotNil(drain)
        XCTAssertNil(drain?.parkedKeyframe)
        XCTAssertEqual(drain?.needsKeyframe, true)

        // Room again, but deltas stay withheld and keep asking for a keyframe
        let withheld = gate.offer(delta, isKeyframe: false)
        XCTAssertFalse(withheld.send)
        XCTAssertTrue(withheld.needsKeyframe)
        XCTAssertEqual(gate.pendingBytes, 0)

        // The keyframe resynchronises the viewer; deltas flow again
        let key = gate.offer(keyframe, isKeyframe: true)
        XCTAssertTrue(key.send)
        XCTAssertFalse(gate.awaitingKeyframe)
        XCTAssertTrue(gate.offer(delta, isKeyframe: false).send)
        XCTAssertEqual(gate.pendingBytes, 140)
    }

    func testKeyframeArrivingWhileSaturatedIsParkedAndSentOnDrain() {
        var gate = saturatedGate()
        let parked = gate.offer(keyframe, isKeyframe: true)
        XCTAssertFalse(parked.send)
        XCTAssertFalse(parked.needsKeyframe)
        XCTAssertTrue(gate.hasParkedKeyframe)
        XCTAssertTrue(gate.awaitingKeyframe)

        let drain = gate.completed(bytes: 120)
        XCTAssertEqual(drain?.parkedKeyframe, keyframe)
        XCTAssertEqual(drain?.needsKeyframe, false)
        XCTAssertFalse(gate.hasParkedKeyframe)
        XCTAssertFalse(gate.awaitingKeyframe)
        XCTAssertEqual(gate.pendingBytes, keyframe.count, "the parked keyframe is now counted as queued")
    }

    func testParkedKeyframeIsDiscardedOnceANewerDeltaWasWithheld() {
        var gate = saturatedGate()
        _ = gate.offer(keyframe, isKeyframe: true)
        let later = gate.offer(delta, isKeyframe: false)
        XCTAssertFalse(later.send)
        XCTAssertFalse(later.needsKeyframe)

        let drain = gate.completed(bytes: 120)
        XCTAssertNotNil(drain)
        XCTAssertNil(drain?.parkedKeyframe, "a stale keyframe must not be sent")
        XCTAssertEqual(drain?.needsKeyframe, true)
        XCTAssertFalse(gate.hasParkedKeyframe)
        XCTAssertEqual(gate.pendingBytes, 0)
    }

    func testNewerParkedKeyframeReplacesAnOlderOne() {
        var gate = saturatedGate()
        let older = Data(repeating: 1, count: 80)
        let newer = Data(repeating: 2, count: 80)
        _ = gate.offer(older, isKeyframe: true)
        _ = gate.offer(delta, isKeyframe: false)
        _ = gate.offer(newer, isKeyframe: true)
        let drain = gate.completed(bytes: 120)
        XCTAssertEqual(drain?.parkedKeyframe, newer)
        XCTAssertEqual(drain?.needsKeyframe, false)
    }

    func testPreEncodeSaturationCheckArmsADrainReportWithoutLosingAReference() {
        var gate = VideoSendGate(highWaterBytes: 100)
        XCTAssertFalse(gate.checkSaturated())
        XCTAssertTrue(gate.offer(delta, isKeyframe: false).send)
        XCTAssertTrue(gate.offer(delta, isKeyframe: false).send)
        XCTAssertTrue(gate.checkSaturated(), "the capture side skips encoding this frame")

        let drain = gate.completed(bytes: 120)
        XCTAssertNotNil(drain, "the skipped frame can be encoded now")
        XCTAssertEqual(drain?.needsKeyframe, false, "nothing was dropped after encoding, so no keyframe is needed")
        XCTAssertNil(gate.completed(bytes: 0), "the drain is reported once")
    }

    func testHighWaterMarkIsAdjustableAndNeverBelowOne() {
        var gate = VideoSendGate(highWaterBytes: 0)
        XCTAssertEqual(gate.highWaterBytes, 1)
        gate.setHighWater(500)
        XCTAssertEqual(gate.highWaterBytes, 500)
        gate.setHighWater(-5)
        XCTAssertEqual(gate.highWaterBytes, 1)
    }

    func testNewViewerGetsNoDeltaBeforeItsFirstKeyframe() {
        var gate = VideoSendGate(highWaterBytes: 1000, startsAwaitingKeyframe: true)
        XCTAssertTrue(gate.awaitingKeyframe)
        let early = gate.offer(delta, isKeyframe: false)
        XCTAssertFalse(early.send, "a delta from before the viewer joined cannot be decoded")
        XCTAssertTrue(early.needsKeyframe)
        XCTAssertEqual(gate.pendingBytes, 0)

        XCTAssertTrue(gate.offer(keyframe, isKeyframe: true).send)
        XCTAssertFalse(gate.awaitingKeyframe)
        XCTAssertTrue(gate.offer(delta, isKeyframe: false).send)
    }

    func testCompletedNeverDrivesPendingBytesNegative() {
        var gate = VideoSendGate(highWaterBytes: 100)
        _ = gate.offer(delta, isKeyframe: false)
        _ = gate.completed(bytes: 10_000)
        XCTAssertEqual(gate.pendingBytes, 0)
    }
}

final class StreamConfigChangeTests: XCTestCase {
    func testIdenticalConfigsAreAnEmptyChange() {
        let change = StreamConfigChange(from: StreamConfig(), to: StreamConfig())
        XCTAssertTrue(change.isEmpty)
        XCTAssertFalse(change.needsFullRestart)
        XCTAssertFalse(change.needsNewEncoder)
        XCTAssertFalse(change.needsStreamUpdate)
    }

    func testBitrateChangeIsAppliedLive() {
        var new = StreamConfig()
        new.bitrateMbps = 4.0
        let change = StreamConfigChange(from: StreamConfig(), to: new)
        XCTAssertTrue(change.bitrate)
        XCTAssertFalse(change.isEmpty)
        XCTAssertFalse(change.needsFullRestart)
        XCTAssertFalse(change.needsNewEncoder)
        XCTAssertFalse(change.needsStreamUpdate)
    }

    func testFrameRateAndAudioOnlyUpdateTheStream() {
        var new = StreamConfig()
        new.fps = 30
        new.audioEnabled = true
        let change = StreamConfigChange(from: StreamConfig(), to: new)
        XCTAssertTrue(change.fps)
        XCTAssertTrue(change.audio)
        XCTAssertTrue(change.needsStreamUpdate)
        XCTAssertFalse(change.needsNewEncoder)
        XCTAssertFalse(change.needsFullRestart)
    }

    func testSizeOrCodecChangeNeedsANewEncoderButNoRestart() {
        var resized = StreamConfig()
        resized.width = 1280
        let sizeChange = StreamConfigChange(from: StreamConfig(), to: resized)
        XCTAssertTrue(sizeChange.dimensions)
        XCTAssertTrue(sizeChange.needsNewEncoder)
        XCTAssertTrue(sizeChange.needsStreamUpdate)
        XCTAssertFalse(sizeChange.needsFullRestart)

        var recoded = StreamConfig()
        recoded.codec = "hevc"
        let codecChange = StreamConfigChange(from: StreamConfig(), to: recoded)
        XCTAssertTrue(codecChange.codec)
        XCTAssertTrue(codecChange.needsNewEncoder)
        XCTAssertFalse(codecChange.needsStreamUpdate)
        XCTAssertFalse(codecChange.needsFullRestart)
    }

    func testDisplayOrSharpTextChangeRestartsTheStream() {
        var otherDisplay = StreamConfig()
        otherDisplay.displayIndex = 1
        XCTAssertTrue(StreamConfigChange(from: StreamConfig(), to: otherDisplay).needsFullRestart)

        var sharp = StreamConfig()
        sharp.sharpText = true
        XCTAssertTrue(StreamConfigChange(from: StreamConfig(), to: sharp).needsFullRestart)
    }

    func testNormalizedClampsAndCanonicalises() {
        var cfg = StreamConfig()
        cfg.fps = 500
        cfg.bitrateMbps = 0.2
        cfg.codec = "HEVC"
        let high = cfg.normalized()
        XCTAssertEqual(high.fps, 120)
        XCTAssertEqual(high.bitrateMbps, 1.5)
        XCTAssertEqual(high.codec, "hevc")

        cfg.fps = 1
        cfg.bitrateMbps = 900
        cfg.codec = "vp9"
        let low = cfg.normalized()
        XCTAssertEqual(low.fps, 15)
        XCTAssertEqual(low.bitrateMbps, 50.0)
        XCTAssertEqual(low.codec, "h264")
    }

    func testSharpTextNeverRunsBelowTwentyMbps() {
        var cfg = StreamConfig()
        cfg.bitrateMbps = 8
        XCTAssertEqual(cfg.effectiveBitrateMbps, 8)
        cfg.sharpText = true
        XCTAssertEqual(cfg.effectiveBitrateMbps, 20)
        cfg.bitrateMbps = 35
        XCTAssertEqual(cfg.effectiveBitrateMbps, 35)
    }
}

final class AdaptiveBitrateControllerTests: XCTestCase {
    private typealias Controller = AdaptiveBitrateController

    func testStartsAtTheCeiling() {
        let controller = Controller(ceilingBps: 10_000_000)
        XCTAssertEqual(controller.targetBps, 10_000_000)
        XCTAssertEqual(controller.ceilingBps, 10_000_000)
        XCTAssertEqual(controller.floorBps, Controller.minimumBps)
    }

    func testCongestionCutsTheTargetAtMostOncePerHoldPeriod() {
        var controller = Controller(ceilingBps: 10_000_000)
        let firstCut = Int(Double(10_000_000) * Controller.decreaseFactor)

        XCTAssertTrue(controller.noteCongestion(now: 0))
        XCTAssertEqual(controller.targetBps, firstCut)
        XCTAssertLessThan(controller.targetBps, 10_000_000)

        XCTAssertFalse(controller.noteCongestion(now: Controller.decreaseHoldSeconds / 2))
        XCTAssertEqual(controller.targetBps, firstCut, "a second report inside the hold period changes nothing")

        XCTAssertTrue(controller.noteCongestion(now: Controller.decreaseHoldSeconds + 0.5))
        XCTAssertEqual(controller.targetBps, Int(Double(firstCut) * Controller.decreaseFactor))
    }

    func testTargetNeverFallsBelowTheFloor() {
        var controller = Controller(ceilingBps: 1_000_000)
        XCTAssertTrue(controller.noteCongestion(now: 0))
        XCTAssertEqual(controller.targetBps, Controller.minimumBps)
        XCTAssertFalse(controller.noteCongestion(now: 10), "already at the floor")
        XCTAssertEqual(controller.targetBps, Controller.minimumBps)

        // A ceiling below the global minimum is its own floor: there is nothing to cut
        var tiny = Controller(ceilingBps: 500_000)
        XCTAssertEqual(tiny.floorBps, 500_000)
        XCTAssertFalse(tiny.noteCongestion(now: 0))
        XCTAssertEqual(tiny.targetBps, 500_000)
    }

    func testRecoveryWaitsForCleanTimeThenClimbsInSteps() {
        var controller = Controller(ceilingBps: 10_000_000)
        XCTAssertFalse(controller.noteClean(now: 0), "already at the ceiling")

        XCTAssertTrue(controller.noteCongestion(now: 100))
        let reduced = controller.targetBps

        XCTAssertFalse(controller.noteClean(now: 100 + Controller.cleanSecondsBeforeIncrease - 0.5))
        XCTAssertEqual(controller.targetBps, reduced)

        let firstClimb = 100 + Controller.cleanSecondsBeforeIncrease + 0.5
        XCTAssertTrue(controller.noteClean(now: firstClimb))
        XCTAssertEqual(controller.targetBps, reduced + 1_000_000, "one step is 10% of the ceiling")

        XCTAssertFalse(controller.noteClean(now: firstClimb + Controller.increaseIntervalSeconds / 2))
        XCTAssertTrue(controller.noteClean(now: firstClimb + Controller.increaseIntervalSeconds + 0.1))
        XCTAssertEqual(controller.targetBps, reduced + 2_000_000)

        // Keeps climbing but never past the ceiling
        var now = firstClimb + Controller.increaseIntervalSeconds + 0.1
        for _ in 0..<20 {
            now += Controller.increaseIntervalSeconds + 0.1
            _ = controller.noteClean(now: now)
        }
        XCTAssertEqual(controller.targetBps, 10_000_000)
        XCTAssertFalse(controller.noteClean(now: now + 100))
    }

    func testNewCeilingIsFollowedAtOnceWhenNotHeldBack() {
        var controller = Controller(ceilingBps: 10_000_000)
        controller.setCeiling(20_000_000)
        XCTAssertEqual(controller.targetBps, 20_000_000)
        controller.setCeiling(4_000_000)
        XCTAssertEqual(controller.targetBps, 4_000_000)
        XCTAssertEqual(controller.ceilingBps, 4_000_000)
    }

    func testNewCeilingDoesNotUndoACongestionCut() {
        var controller = Controller(ceilingBps: 10_000_000)
        XCTAssertTrue(controller.noteCongestion(now: 0))
        let reduced = controller.targetBps

        controller.setCeiling(20_000_000)
        XCTAssertEqual(controller.targetBps, reduced, "a held-back stream stays reduced and climbs from there")
        XCTAssertEqual(controller.ceilingBps, 20_000_000)

        controller.setCeiling(2_000_000)
        XCTAssertEqual(controller.targetBps, 2_000_000, "but it is capped by a lower ceiling")
    }
}

/// Length-prefixed (AVCC / HVCC) to Annex-B conversion of encoder output.
final class AnnexBTests: XCTestCase {
    private func convert(_ bytes: [UInt8], lengthSize: Int) -> (Data, Int) {
        var packet = Data()
        let units = bytes.withUnsafeBytes { AnnexB.appendNALUnits(from: $0, lengthSize: lengthSize, to: &packet) }
        return (packet, units)
    }

    func testFourByteLengthPrefixesBecomeStartCodes() {
        let (out, units) = convert([0, 0, 0, 2, 0x65, 0xAA, 0, 0, 0, 1, 0x41], lengthSize: 4)
        XCTAssertEqual(units, 2)
        XCTAssertEqual(out, Data([0, 0, 0, 1, 0x65, 0xAA, 0, 0, 0, 1, 0x41]))
    }

    func testOneAndTwoBytePrefixesAreHonoured() {
        XCTAssertEqual(convert([0, 2, 0x65, 0xAA], lengthSize: 2).0, Data([0, 0, 0, 1, 0x65, 0xAA]))
        XCTAssertEqual(convert([1, 0x41, 1, 0x42], lengthSize: 1).0, Data([0, 0, 0, 1, 0x41, 0, 0, 0, 1, 0x42]))
    }

    func testTruncatedUnitStopsWithoutReadingPastTheEnd() {
        let (out, units) = convert([0, 0, 0, 1, 0x41, 0, 0, 0, 9, 0x01], lengthSize: 4)
        XCTAssertEqual(units, 1)
        XCTAssertEqual(out, Data([0, 0, 0, 1, 0x41]))
    }

    func testInvalidLengthSizeAppendsNothing() {
        XCTAssertEqual(convert([0, 0, 1, 0x41], lengthSize: 3).1, 0)
        XCTAssertEqual(convert([], lengthSize: 4).1, 0)
    }
}
