//
//  ZEXTests.swift
//  FAC_Z80Tests
//
//  FAK-83 / XCM-02: ZEXDOC (and ZEXALL with the full flag) run against the CPU
//  through a minimal CP/M BDOS shim.
//

import XCTest
@testable import FAC_Z80

private final class CPMMemory: MemoryDelegate, @unchecked Sendable {
    var ram: [UInt8]

    init(ram: [UInt8]) { self.ram = ram }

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

final class ZEXTests: XCTestCase {

    private struct Outcome {
        let output: String
        let instructions: Int
        let finished: Bool
    }

    private func run(_ name: String, limit: Int) throws -> Outcome {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "com",
                                                  subdirectory: "Fixtures"))
        let program = [UInt8](try Data(contentsOf: url))
        var image = [UInt8](repeating: 0, count: 0x10000)
        image.replaceSubrange(0x100..<(0x100 + program.count), with: program)

        let memory = CPMMemory(ram: image)
        let cpu = Z80(memory: memory)
        cpu.PC = 0x0100          // CP/M loads .com files at 0x0100
        cpu.SP = 0xF000

        var output = ""
        var instructions = 0
        var finished = false
        let debug = ProcessInfo.processInfo.environment["XCM02_DEBUG"] == "1"

        while instructions < limit, !finished {
            if cpu.PC == 0x0005 { // BDOS
                switch cpu.C {
                case 0:
                    finished = true
                case 2:
                    output.append(Character(UnicodeScalar(cpu.E)))
                case 9:
                    var address = Int(cpu.DE)
                    while address < 0x10000, memory.ram[address] != 0x24 {
                        output.append(Character(UnicodeScalar(memory.ram[address])))
                        address += 1
                    }
                default:
                    finished = true
                }
                let sp = Int(cpu.SP)
                cpu.PC = UInt16(memory.ram[sp]) | UInt16(memory.ram[sp + 1]) << 8
                cpu.SP = cpu.SP &+ 2
                continue
            }
            cpu.fetchAndExecute()
            instructions += 1
        }
        if debug {
            print("DEBUG pc=\(String(format: "%04X", cpu.PC)) out=\(output.count)")
            print("DEBUG out: \(String(output.prefix(300)))")
        }
        return Outcome(output: output, instructions: instructions, finished: finished)
    }

    private var isFull: Bool {
        ProcessInfo.processInfo.environment["XCM02_FULL"] == "1"
    }

    func testZEXDOC() throws {
        let limit = isFull ? 4_000_000_000 : 20_000_000
        let outcome = try run("zexdoc", limit: limit)
        print("ZEXDOC instructions=\(outcome.instructions) finished=\(outcome.finished)")
        print("ZEXDOC output tail: \(String(outcome.output.suffix(400)))")
        XCTAssertFalse(outcome.output.contains("ERROR"), outcome.output)
        if isFull {
            XCTAssertTrue(outcome.finished, "ZEXDOC did not finish within the budget")
            XCTAssertTrue(outcome.output.contains("Tests complete"), outcome.output)
        }
    }

    func testZEXALL() throws {
        guard isFull else { return }
        let outcome = try run("zexall", limit: 4_000_000_000)
        print("ZEXALL instructions=\(outcome.instructions) finished=\(outcome.finished)")
        XCTAssertFalse(outcome.output.contains("ERROR"), outcome.output)
        XCTAssertTrue(outcome.finished, "ZEXALL did not finish within the budget")
        XCTAssertTrue(outcome.output.contains("Tests complete"), outcome.output)
    }
}
