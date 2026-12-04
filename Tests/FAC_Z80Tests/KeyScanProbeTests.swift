import XCTest
@testable import FAC_Z80

/// Reproduction for "keys are rarely detected": boots the 48K ROM, presses a
/// key through the same path the app uses, and checks that the ROM's key scan
/// sets FLAGS bit 5 (the "new key" flag a game polls).
final class KeyScanProbeTests: XCTestCase {

    private static let romURL = URL(
        fileURLWithPath: "../Fake-A-Chip/Fake-A-Chip/Computers/Sinclair/Spectrum/ROMs/ZX48k.rom"
    )

    private func makeCPU() throws -> (Z80, LoggingMemory) {
        guard let data = try? Data(contentsOf: Self.romURL) else {
            throw XCTSkip("ZX48k.rom not found")
        }
        let mem = LoggingMemory()
        mem.loadProgram([UInt8](data), at: 0x0000)
        let cpu = Z80(memory: mem)
        cpu.PC = 0x0000
        cpu.SP = 0xFFFF
        cpu.refreshHotState()
        return (cpu, mem)
    }

    /// Mirrors the process loop for one frame, including the render() fallback
    /// that guarantees the maskable interrupt fires once per frame.
    @discardableResult
    private func runFrame(_ cpu: Z80) -> Bool {
        // Mirror the process loop: capture the frame number, execute, apply
        // deferred key releases from earlier frames, then advance the counter
        // (render() does that in the real loop).
        let frameNumber = cpu.controller.frameCount
        var guardCount = 0
        while !cpu.frameBoundaryHit && guardCount < 2_000_000 {
            cpu.fetchAndExecute()
            cpu.serviceInterrupts()
            guardCount += 1
        }
        cpu.frameBoundaryHit = false
        if !cpu.intServicedThisFrame && cpu.iff1 == 1 {
            cpu.serviceMaskableInterrupt()
        }
        cpu.hardwarePorts.applyDeferredReleases(before: frameNumber)
        cpu.controller.frameCount += 1
        cpu.refreshHotState()
        return guardCount < 2_000_000
    }

    func testKeyPressSetsNewKeyFlag() throws {
        let (cpu, mem) = try makeCPU()

        // Let the ROM finish its boot and reach the HALT/main loop.
        for _ in 0..<120 { runFrame(cpu) }
        XCTAssertEqual(mem.ram[0x5C08] & 0x20, 0, "should start with no pending key")

        // Press 'A' exactly as ZXSpectrum+IO does: bank 6 -> port 0xFD, bit 0.
        cpu.updatePort(port: 0xfd, bit: 0, set: true)

        var sawFlag = false
        var framesHeld = 0
        for _ in 0..<20 {
            framesHeld += 1
            runFrame(cpu)
            if mem.ram[0x5C08] & 0x20 != 0 {
                sawFlag = true
                break
            }
        }
        cpu.updatePort(port: 0xfd, bit: 0, set: false)

        XCTAssertTrue(sawFlag, "FLAGS bit 5 never set after pressing a key (held \(framesHeld) frames)")
    }

    /// The game clears FLAGS itself, so a second press must also be seen.
    func testTwoTapsAreBothSeen() throws {
        let (cpu, mem) = try makeCPU()
        for _ in 0..<120 { runFrame(cpu) }

        var seen = 0
        for tap in 0..<2 {
            cpu.updatePort(port: 0xfd, bit: 0, set: true)
            var hit = false
            for _ in 0..<20 {
                runFrame(cpu)
                if mem.ram[0x5C08] & 0x20 != 0 {
                    hit = true
                    break
                }
            }
            if hit { seen += 1 }
            cpu.updatePort(port: 0xfd, bit: 0, set: false)
            // Let the ROM's debounce settle, like a human pausing between taps.
            for _ in 0..<10 { runFrame(cpu) }
            _ = mem.write(to: 0x5C08, value: 0)
            _ = tap
        }
        XCTAssertEqual(seen, 2, "only \(seen) of 2 taps were detected")
    }
}

/// The failure mode being fixed: a host press and release delivered in the
/// same runloop turn. The machine must still see the key down for a frame.
final class KeyReleaseDeferralTests: XCTestCase {

    func testTapDeliveredInOneTurnIsStillVisible() throws {
        let romURL = URL(fileURLWithPath: "../Fake-A-Chip/Fake-A-Chip/Computers/Sinclair/Spectrum/ROMs/ZX48k.rom")
        guard let data = try? Data(contentsOf: romURL) else { throw XCTSkip("ZX48k.rom not found") }
        let mem = LoggingMemory()
        mem.loadProgram([UInt8](data), at: 0x0000)
        let cpu = Z80(memory: mem)
        cpu.PC = 0x0000
        cpu.SP = 0xFFFF
        cpu.refreshHotState()

        // Press then release immediately, as when the host delivers both
        // events in one turn.
        cpu.updatePort(port: 0xfd, bit: 0, set: true)
        cpu.updatePort(port: 0xfd, bit: 0, set: false)

        // The release must not have been applied yet.
        XCTAssertEqual(cpu.performIn(port: 0xfe, map: 0xfd) & 0x01, 0,
                       "release was applied before the machine could see the key down")

        // A later frame boundary does release it.
        cpu.hardwarePorts.applyDeferredReleases(before: cpu.controller.frameCount + Z80.minimumKeyFrames + 1)
        XCTAssertEqual(cpu.performIn(port: 0xfe, map: 0xfd) & 0x01, 1,
                       "key was never released")
    }
}

/// A tap must last long enough for any game polling once per frame to see it,
/// however unluckily the tap lands relative to the poll.
final class MinimumKeyHoldTests: XCTestCase {    func testShortTapIsHeldForMinimumFrames() {
        let mem = LoggingMemory()
        let cpu = Z80(memory: mem)
        cpu.refreshHotState()
        let start = cpu.controller.frameCount

        cpu.updatePort(port: 0xfd, bit: 0, set: true)
        cpu.updatePort(port: 0xfd, bit: 0, set: false)   // tap in the same frame

        // Observe the port without reading it: a keyboard read would tell the
        // deferral that the machine had scanned the key (see ScannedKeyReleaseTests).
        func row() -> UInt8 { cpu.hardwarePorts.getPort(port: 0xFDFE, defaultValue: 0xFF) & 0x01 }
        XCTAssertEqual(row(), 0, "key must be down immediately after the tap")

        // Walk frames forward; the key must stay down for the whole minimum.
        for f in start..<(start + Z80.minimumKeyFrames) {
            cpu.hardwarePorts.applyDeferredReleases(before: f)
            XCTAssertEqual(row(), 0, "released early at frame \(f)")
        }
        cpu.hardwarePorts.applyDeferredReleases(before: start + Z80.minimumKeyFrames + 1)
        XCTAssertEqual(row(), 1, "key never released")
    }

    func testLongHoldIsReleasedWhenTheUserReleases() {
        let mem = LoggingMemory()
        let cpu = Z80(memory: mem)
        cpu.refreshHotState()
        let start = cpu.controller.frameCount

        cpu.updatePort(port: 0xfd, bit: 0, set: true)
        // Hold well past the minimum.
        cpu.controller.frameCount += Z80.minimumKeyFrames + 10
        cpu.updatePort(port: 0xfd, bit: 0, set: false)

        cpu.hardwarePorts.applyDeferredReleases(before: cpu.controller.frameCount + 2)
        XCTAssertEqual(cpu.performIn(port: 0xfe, map: 0xfd) & 0x01, 1,
                       "a long hold should release on the next frame, not be extended")
    }
}

/// Two taps of the same key close together must stay two taps. The first
/// release is held so the machine can see it; a press arriving during that
/// hold must wait behind it rather than cancel it, or typing "look" gives
/// "lok" and a fire button answers once instead of twice.
final class RepeatedKeyTapTests: XCTestCase {

    private func row(_ cpu: Z80) -> UInt8 {
        cpu.performIn(port: 0xfe, map: 0xfd) & 0x01
    }

    func testSecondTapDuringTheHoldIsStillASecondPress() {
        let cpu = Z80(memory: LoggingMemory())
        cpu.refreshHotState()

        // First tap: press and release in the same runloop turn.
        cpu.updatePort(port: 0xfd, bit: 0, set: true)
        cpu.updatePort(port: 0xfd, bit: 0, set: false)

        // Second tap two frames later, while the first is still being held.
        cpu.controller.frameCount += 2
        cpu.updatePort(port: 0xfd, bit: 0, set: true)
        cpu.updatePort(port: 0xfd, bit: 0, set: false)

        var samples: [UInt8] = []
        for _ in 0..<12 {
            let frame = cpu.controller.frameCount
            samples.append(row(cpu))
            cpu.hardwarePorts.applyDeferredReleases(before: frame)
            cpu.controller.frameCount += 1
        }

        var downs = 0
        var wasUp: UInt8 = 1
        for sample in samples {
            if sample == 0 && wasUp == 1 { downs += 1 }
            wasUp = sample
        }
        XCTAssertEqual(downs, 2, "two taps were merged into one press: \(samples)")
        XCTAssertTrue(samples.contains(1), "the key never came up: \(samples)")
    }
}

/// Holding every key for the full minimum made fast typing sluggish: the
/// previous letter was still down when the next arrived. A key only needs the
/// hold until the machine has actually looked at it.
final class ScannedKeyReleaseTests: XCTestCase {

    func testKeyIsReleasedAsSoonAsItHasBeenScanned() {
        let cpu = Z80(memory: LoggingMemory())
        cpu.refreshHotState()
        let start = cpu.controller.frameCount

        cpu.updatePort(port: 0xfd, bit: 0, set: true)
        cpu.updatePort(port: 0xfd, bit: 0, set: false)

        // The machine reads the keyboard during the press frame.
        _ = cpu.performIn(port: 0xfe, map: 0xfd)

        // One frame later the key is gone; it does not sit out the full hold.
        cpu.hardwarePorts.applyDeferredReleases(before: start + 1)
        XCTAssertEqual(cpu.performIn(port: 0xfe, map: 0xfd) & 0x01, 1,
                       "scanned key was still held after its first frame")
    }

    func testKeyIsHeldWhenTheMachineNeverReadsTheKeyboard() {
        let cpu = Z80(memory: LoggingMemory())
        cpu.refreshHotState()
        let start = cpu.controller.frameCount

        cpu.updatePort(port: 0xfd, bit: 0, set: true)
        cpu.updatePort(port: 0xfd, bit: 0, set: false)

        cpu.hardwarePorts.applyDeferredReleases(before: start + 1)
        XCTAssertEqual(cpu.performIn(port: 0xfe, map: 0xfd) & 0x01, 0,
                       "an unread key must survive until the hold expires")
    }
}
