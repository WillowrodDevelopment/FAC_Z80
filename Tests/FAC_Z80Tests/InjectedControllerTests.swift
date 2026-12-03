import XCTest
@testable import FAC_Z80

/// FAK-38 / LIB-01: the CPU takes its controller, so two CPUs can run with
/// independent state instead of sharing `Z80Controller.shared`.
final class InjectedControllerTests: XCTestCase {

    private final class Mem: MemoryDelegate, @unchecked Sendable {
        var ram = [UInt8](repeating: 0, count: 0x10000)
        func read(from: UInt16) -> UInt8 { ram[Int(from)] }
        func write(to: UInt16, value: UInt8) { ram[Int(to)] = value }
        func readWord(from: UInt16) -> UInt16 {
            UInt16(read(from: from)) | (UInt16(read(from: from &+ 1)) << 8)
        }
        func writeWord(to: UInt16, value: UInt16) {
            write(to: to, value: UInt8(value & 0xFF))
            write(to: to &+ 1, value: UInt8(value >> 8))
        }
        func fetchBatch(from: Int, size: Int) -> [UInt8] { [] }
    }

    func testTwoCPUsKeepIndependentRunState() {
        let first = Z80Controller()
        let second = Z80Controller()
        let a = Z80(memory: Mem(), controller: first)
        let b = Z80(memory: Mem(), controller: second)

        first.processorSpeed = .paused
        a.refreshHotState()
        b.refreshHotState()

        XCTAssertEqual(a.hotSpeed, .paused)
        XCTAssertEqual(b.hotSpeed, .standard, "the second machine must not inherit the pause")
    }

    func testBreakpointsAreIndependent() {
        let first = Z80Controller()
        let second = Z80Controller()
        first.setBreakpoints([0x1234])
        first.breakpointsEnabled = true
        second.breakpointsEnabled = true

        XCTAssertTrue(first.containsBreakpoint(0x1234))
        XCTAssertFalse(second.containsBreakpoint(0x1234))
        XCTAssertFalse(second.containsBreakpoint(0x5678))
    }

    func testDefaultIsTheSharedController() {
        let cpu = Z80(memory: Mem())
        XCTAssertTrue(cpu.controller === Z80Controller.shared)
    }
}
