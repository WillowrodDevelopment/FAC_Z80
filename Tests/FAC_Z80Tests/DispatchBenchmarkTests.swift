//
//  DispatchBenchmarkTests.swift
//  FAC_Z80Tests
//
//  FAK-81 / EMU-07: a micro-benchmark for the instruction dispatcher. It does
//  not assert timing (that would be flaky); it measures and prints so the
//  before/after profile in Docs/EMU-07-Dispatch-Profile.md can be reproduced.
//

import XCTest
@testable import FAC_Z80

/// Plain RAM with no logging, so the benchmark measures dispatch only.
private final class FastMemory: MemoryDelegate, @unchecked Sendable {
    var ram = [UInt8](repeating: 0, count: 0x10000)
    func write(to address: UInt16, value: UInt8) { ram[Int(address)] = value }
    func read(from address: UInt16) -> UInt8 { ram[Int(address)] }
    func writeWord(to address: UInt16, value: UInt16) {
        ram[Int(address)] = value.lowByte()
        ram[Int(address &+ 1)] = value.highByte()
    }
    func readWord(from address: UInt16) -> UInt16 {
        (UInt16(ram[Int(address &+ 1)]) << 8) | UInt16(ram[Int(address)])
    }
    func fetchBatch(from address: Int, size: Int) -> [UInt8] {
        Array(ram[address..<(address + size)])
    }
}

final class DispatchBenchmarkTests: XCTestCase {

    /// A loop over plain, CB, ED and DD instructions so every dispatch path is
    /// exercised: LD A,(HL); INC A; ADD A,B; SLA A; NEG; INC IX; JR back.
    private func machine() -> Z80 {
        let memory = FastMemory()
        let program: [UInt8] = [0x7E, 0x3C, 0x80, 0xCB, 0x27,
                                0xED, 0x44, 0xDD, 0x23, 0x18, 0xF5]
        for (index, byte) in program.enumerated() {
            memory.write(to: 0x8000 &+ UInt16(index), value: byte)
        }
        let cpu = Z80(memory: memory, controller: Z80Controller())
        cpu.PC = 0x8000
        cpu.HL = 0x9000
        cpu.B = 0x01
        return cpu
    }

    func testDispatchThroughput() {
        let iterations = 1_000_000
        var best: Double = .greatestFiniteMagnitude

        for _ in 0..<3 {
            let cpu = machine()
            let clock = ContinuousClock()
            let elapsed = clock.measure {
                for _ in 0..<iterations {
                    cpu.fetchAndExecute()
                }
            }
            let seconds = Double(elapsed.components.seconds)
                + Double(elapsed.components.attoseconds) / 1e18
            best = min(best, seconds)
        }

        let nsPerInstruction = best / Double(iterations) * 1e9
        print(String(format: "DISPATCH_BENCH ns/instruction=%.2f total=%.3fs iterations=%d",
                     nsPerInstruction, best, iterations))
    }
}
