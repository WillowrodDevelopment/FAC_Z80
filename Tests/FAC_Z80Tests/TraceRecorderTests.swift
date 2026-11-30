import XCTest
@testable import FAC_Z80

final class TraceRecorderTests: XCTestCase {

    private func makeCPU(_ program: [UInt8], at addr: UInt16 = 0x0000) -> (Z80, LoggingMemory) {
        let mem = LoggingMemory()
        mem.loadProgram(program, at: addr)
        let cpu = Z80(memory: mem)
        cpu.PC = addr
        // Tests drive fetchAndExecute() directly rather than through
        // process(), so the per-frame hot-state mirrors must be refreshed here.
        cpu.refreshHotState()
        cpuRegistry.append(cpu)
        return (cpu, mem)
    }

    /// Runs `body` with a fresh recorder installed on the shared controller.
    @discardableResult
    private func withRecorder(
        profile: Z80TraceProfile = .conservative,
        configuration: Z80TraceRecorder.Configuration = .init(),
        _ body: (Z80TraceRecorder) -> Void
    ) -> Z80TraceRecorder {
        let recorder = Z80TraceRecorder(profile: profile, configuration: configuration)
        Z80Controller.shared.trace = recorder
        defer { Z80Controller.shared.trace = nil }
        // Publish the recorder into the CPU's hot-state mirrors (see makeCPU).
        for cpu in cpuRegistry { cpu.refreshHotState() }
        body(recorder)
        return recorder
    }

    private func run(_ cpu: Z80, _ count: Int) {
        for _ in 0..<count { cpu.fetchAndExecute() }
    }

    /// CPUs created by makeCPU in the current test, so withRecorder can refresh
    /// their hot-state mirrors after installing a recorder.
    private var cpuRegistry: [Z80] = []

    // MARK: Classification

    func testJPIsClassifiedAsJump() {
        let (cpu, _) = makeCPU([0xC3, 0x34, 0x12])
        let rec = withRecorder { _ in run(cpu, 1) }
        let e = rec.recent(1)[0]
        XCTAssertEqual(e.kind, .jump)
        XCTAssertTrue(e.taken)
        XCTAssertEqual(e.nextPC, 0x1234)
        XCTAssertEqual(e.target, 0x1234)
    }

    func testJRIsClassifiedAsJump() {
        let (cpu, _) = makeCPU([0x18, 0x02])
        let rec = withRecorder { _ in run(cpu, 1) }
        let e = rec.recent(1)[0]
        XCTAssertEqual(e.kind, .jump)
        XCTAssertEqual(e.nextPC, 0x0004)
    }

    func testCallIsClassifiedAndPushesReturn() {
        let (cpu, _) = makeCPU([0xCD, 0x00, 0x80])
        cpu.SP = 0x8000
        let rec = withRecorder { _ in run(cpu, 1) }
        let e = rec.recent(1)[0]
        XCTAssertEqual(e.kind, .call)
        XCTAssertEqual(e.nextPC, 0x8000)
        XCTAssertEqual(cpu.SP, 0x7FFE)
    }

    func testConditionalJumpNotTakenWhenFlagClear() {
        let (cpu, _) = makeCPU([0xCA, 0x34, 0x12]) // JP Z,nn
        cpu.F = 0 // Z clear
        let rec = withRecorder { _ in run(cpu, 1) }
        let e = rec.recent(1)[0]
        XCTAssertEqual(e.kind, .jumpConditional)
        XCTAssertFalse(e.taken)
        XCTAssertEqual(e.nextPC, 0x0003)
        XCTAssertNil(e.target)
    }

    func testConditionalJumpTakenWhenFlagSet() {
        let (cpu, _) = makeCPU([0xCA, 0x34, 0x12]) // JP Z,nn
        cpu.F = 0x40 // Z set
        let rec = withRecorder { _ in run(cpu, 1) }
        let e = rec.recent(1)[0]
        XCTAssertTrue(e.taken)
        XCTAssertEqual(e.nextPC, 0x1234)
    }

    func testRSTIsClassified() {
        let (cpu, _) = makeCPU([0xFF]) // RST 38
        cpu.SP = 0x8000
        let rec = withRecorder { _ in run(cpu, 1) }
        let e = rec.recent(1)[0]
        XCTAssertEqual(e.kind, .rst)
        XCTAssertEqual(e.nextPC, 0x0038)
    }

    func testEDRETNIsClassifiedAsReturn() {
        let (cpu, mem) = makeCPU([0xED, 0x45]) // RETN
        cpu.SP = 0x8000
        mem.setByte(0x34, at: 0x8000)
        mem.setByte(0x12, at: 0x8001)
        let rec = withRecorder { _ in run(cpu, 1) }
        let e = rec.recent(1)[0]
        XCTAssertEqual(e.kind, .ret)
        XCTAssertEqual(e.nextPC, 0x1234)
    }

    func testDJNZIsClassifiedAsBlock() {
        let (cpu, _) = makeCPU([0x10, 0xFE]) // DJNZ $-2
        cpu.B = 2
        let rec = withRecorder { _ in run(cpu, 1) }
        let e = rec.recent(1)[0]
        XCTAssertEqual(e.kind, .block)
        XCTAssertTrue(e.taken)
        XCTAssertEqual(e.nextPC, 0x0000)
    }

    func testNopIsNormal() {
        let (cpu, _) = makeCPU([0x00])
        let rec = withRecorder { _ in run(cpu, 1) }
        XCTAssertEqual(rec.recent(1)[0].kind, .normal)
    }

    // MARK: Smells

    func testStackOutOfRangeSmell() {
        let (cpu, _) = makeCPU([0x00])
        cpu.SP = 0x2000 // inside ROM — outside 48K stack range
        let rec = withRecorder(profile: .spectrum48K) { _ in run(cpu, 1) }
        XCTAssertTrue(rec.recent(1)[0].smells.contains(.stackOutOfRange))
    }

    func testStackInDataSmell() {
        let (cpu, _) = makeCPU([0x00])
        cpu.SP = 0x5000 // inside the screen/attributes
        let rec = withRecorder(profile: .spectrum48K) { _ in run(cpu, 1) }
        XCTAssertTrue(rec.recent(1)[0].smells.contains(.stackInData))
    }

    func testExecutionInDataSmell() {
        let (cpu, _) = makeCPU([0x00], at: 0x4100) // screen region
        let rec = withRecorder(profile: .spectrum48K) { _ in run(cpu, 1) }
        XCTAssertTrue(rec.recent(1)[0].smells.contains(.executionInData))
    }

    func testControlIntoDataSmell() {
        let (cpu, _) = makeCPU([0xC3, 0x00, 0x50]) // JP 0x5000
        let rec = withRecorder(profile: .spectrum48K) { _ in run(cpu, 1) }
        XCTAssertTrue(rec.recent(1)[0].smells.contains(.controlIntoData))
    }

    func testTightLoopSmell() {
        var profile = Z80TraceProfile.spectrum48K
        profile.tightLoopWindow = 16
        profile.tightLoopMaxDistinct = 2
        let (cpu, _) = makeCPU([0x18, 0xFE]) // JR $-2 (spins on itself)
        let rec = withRecorder(profile: profile) { _ in run(cpu, 200) }
        XCTAssertGreaterThan(rec.totalSmells, 0)
        XCTAssertNotNil(rec.smellCounts[.tightLoop])
        XCTAssertTrue(rec.recent(200).contains { $0.smells.contains(.tightLoop) })
    }

    func testConservativeProfileIgnoresDataRegions() {
        let (cpu, _) = makeCPU([0xC3, 0x00, 0x50]) // JP into screen
        let rec = withRecorder(profile: .conservative) { _ in run(cpu, 1) }
        XCTAssertFalse(rec.recent(1)[0].smells.contains(.controlIntoData))
    }

    // MARK: Stack tracking

    func testCallAndRetReportStackDeltas() {
        let (cpu, mem) = makeCPU([0xCD, 0x00, 0x80]) // CALL 0x8000
        cpu.SP = 0x8000
        mem.loadProgram([0xC9], at: 0x8000)          // RET
        let rec = withRecorder { _ in run(cpu, 1); run(cpu, 1) }
        let entries = rec.recent(2)
        XCTAssertEqual(entries[0].kind, .call)
        XCTAssertTrue(entries[0].changesStack)
        XCTAssertEqual(entries[0].spDelta, -2)       // pushed a return
        XCTAssertEqual(entries[1].kind, .ret)
        XCTAssertEqual(entries[1].spDelta, 2)        // popped it
    }

    func testStackStatsTrackHighWaterAndDepth() {
        let (cpu, _) = makeCPU([0xF5, 0xF5, 0xF5])   // three PUSH AF
        cpu.SP = 0x8000
        let rec = withRecorder { _ in run(cpu, 3) }
        let stats = rec.stackStats()
        XCTAssertEqual(stats.highWater, 0x8000)
        XCTAssertEqual(stats.lowest, 0x7FFA)
        XCTAssertEqual(stats.depth, 6)
        XCTAssertEqual(stats.pushCount, 3)
    }

    func testExcessiveStackDepthSmell() {
        var profile = Z80TraceProfile.spectrum48K
        profile.stackDepthLimit = 4
        let (cpu, _) = makeCPU([0xF5, 0xF5, 0xF5, 0xF5]) // four PUSH AF = 8 bytes
        cpu.SP = 0x8000
        let rec = withRecorder(profile: profile) { _ in run(cpu, 4) }
        XCTAssertNotNil(rec.smellCounts[.excessiveStackDepth])
        XCTAssertTrue(rec.recent(4).contains { $0.smells.contains(.excessiveStackDepth) })
    }

    func testStackChangeCallbackFiresForPushAndRet() {
        let (cpu, mem) = makeCPU([0xCD, 0x00, 0x80])
        cpu.SP = 0x8000
        mem.loadProgram([0xC9], at: 0x8000)
        var deltas: [Int] = []
        withRecorder(configuration: .init(logStackChanges: true)) { r in
            r.onStackChange = { deltas.append($0.spDelta) }
            run(cpu, 1)   // CALL (push)
            run(cpu, 1)   // RET (pop)
            run(cpu, 1)   // NOP, no stack change
        }
        XCTAssertEqual(deltas, [-2, 2])
    }

    func testStackEventsFiltersToStackAffectingInstructions() {
        // NOP, PUSH AF, NOP, NOP
        let (cpu, _) = makeCPU([0x00, 0xF5, 0x00, 0x00])
        cpu.SP = 0x8000
        let rec = withRecorder { _ in run(cpu, 4) }
        let events = rec.stackEvents(50)
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events[0].pc, 0x0001)
        XCTAssertEqual(events[0].spDelta, -2)
    }

    func testStackRelocationSmell() {
        let (cpu, _) = makeCPU([0x31, 0x00, 0x90]) // LD SP,0x9000
        cpu.SP = 0x8000
        let rec = withRecorder(profile: .spectrum48K) { _ in run(cpu, 1) }
        let e = rec.recent(1)[0]
        XCTAssertTrue(e.smells.contains(.stackRelocated))
        XCTAssertEqual(e.registers.sp, 0x9000)
    }

    func testNormalPushIsNotStackRelocation() {
        let (cpu, _) = makeCPU([0xF5]) // PUSH AF
        cpu.SP = 0x8000
        let rec = withRecorder(profile: .spectrum48K) { _ in run(cpu, 1) }
        XCTAssertFalse(rec.recent(1)[0].smells.contains(.stackRelocated))
    }

    func testStackOverflowIntoScreenFiresHaltOnce() {
        // SP starts just above the Spectrum screen (0x4000-0x5BFF); each PUSH
        // moves it 2 bytes deeper into screen RAM.
        let (cpu, _) = makeCPU([0xF5, 0xF5, 0xF5]) // three PUSH AF
        cpu.SP = 0x5C00
        var halts: [UInt16] = []
        withRecorder(profile: .spectrum48K) { r in
            r.onStackHalt = { halts.append($0.registers.sp) }
            run(cpu, 1)   // SP 0x5BFE → first byte entered screen RAM: halt
            run(cpu, 1)   // SP 0x5BFC → still inside: no repeat
            run(cpu, 1)   // SP 0x5BFA → still inside: no repeat
        }
        XCTAssertEqual(halts, [0x5BFE])
    }

    func testNoStackHaltWhenSPStaysOutsideScreen() {
        let (cpu, _) = makeCPU([0xF5])
        cpu.SP = 0x8000
        var halts = 0
        withRecorder(profile: .spectrum48K) { r in
            r.onStackHalt = { _ in halts += 1 }
            run(cpu, 1)
        }
        XCTAssertEqual(halts, 0)
    }

    func testStackHaltDisabledByConfiguration() {
        let (cpu, _) = makeCPU([0xF5])
        cpu.SP = 0x5C00
        var halts = 0
        withRecorder(profile: .spectrum48K, configuration: .init(haltOnStackInScreenRange: false)) { r in
            r.onStackHalt = { _ in halts += 1 }
            run(cpu, 1)
        }
        XCTAssertEqual(halts, 0)
    }

    func testDeepestStackContextSnapshotsCallChain() {
        let (cpu, _) = makeCPU([0xF5, 0xF5, 0xF5, 0xF5]) // four PUSH AF = 8 bytes deep
        cpu.SP = 0x8000
        let rec = withRecorder { _ in run(cpu, 4) }
        let deepest = rec.deepestStackContext()
        XCTAssertEqual(deepest.depth, 8)
        XCTAssertEqual(deepest.entries.last?.registers.sp, 0x7FF8)
        XCTAssertTrue(deepest.entries.contains { $0.changesStack })
    }

    // MARK: Ring buffer / bookkeeping

    func testRecentReturnsInChronologicalOrder() {
        let (cpu, _) = makeCPU([0x00, 0x00, 0x00]) // three NOPs
        let rec = withRecorder { _ in run(cpu, 3) }
        let pcs = rec.recent(3).map { $0.pc }
        XCTAssertEqual(pcs, [0x0000, 0x0001, 0x0002])
    }

    func testRingBufferKeepsMostRecent() {
        let (cpu, _) = makeCPU([0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
        let rec = withRecorder(configuration: .init(capacity: 4)) { _ in run(cpu, 6) }
        let entries = rec.recent(10)
        XCTAssertEqual(entries.count, 4)
        XCTAssertEqual(entries.map { $0.pc }, [0x0002, 0x0003, 0x0004, 0x0005])
    }

    func testExecutedAddressesTracked() {
        let (cpu, _) = makeCPU([0x00, 0x00, 0x00])
        let rec = withRecorder { _ in run(cpu, 3) }
        XCTAssertEqual(rec.executedAddresses, [0x0000, 0x0001, 0x0002])
        XCTAssertEqual(rec.totalInstructions, 3)
    }

    func testSmellCallbackReceivesContext() {
        let (cpu, _) = makeCPU([0xC3, 0x00, 0x50]) // JP into the screen
        var received: (TraceSmell, [TraceEntry])?
        let rec = withRecorder(profile: .spectrum48K) { r in
            r.onSmell = { smell, context in received = (smell, context) }
            run(cpu, 1)
        }
        XCTAssertEqual(received?.0, .controlIntoData)
        XCTAssertFalse(received?.1.isEmpty ?? true)
        XCTAssertTrue(received?.1.last?.smells.contains(.controlIntoData) ?? false)
        _ = rec
    }
}
