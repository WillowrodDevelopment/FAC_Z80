//
//  AddressSpaceTests.swift
//  FAC_Z80Tests
//
//  FAK-40 / LIB-08: canonical addresses are typed and carry the space they
//  belong to.
//

import XCTest
@testable import FAC_Z80
import FAC_Common

final class AddressSpaceTests: XCTestCase {

    func test48KCanonicalAddressIsFlat() {
        let cpu = Z80(memory: LoggingMemory())
        cpu.refreshHotState()

        let address = cpu.canonicalBankAddress(for: 0x8000)

        XCTAssertEqual(address.space, "spectrum48k")
        XCTAssertNil(address.bank)
        XCTAssertEqual(address.offset, 0x8000)
        XCTAssertEqual(cpu.addressSpace, .spectrum48K)
    }

    func test128KCanonicalAddressCarriesTheSpace() {
        let cpu = Z80(memory: LoggingMemory())
        cpu.is128k = true
        cpu.ramSelected = 6
        cpu.refreshHotState()

        XCTAssertEqual(cpu.addressSpace, .spectrum128K)
        XCTAssertEqual(cpu.canonicalBankAddress(for: 0xC000),
                       Address(space: "spectrum128k", bank: 6, offset: 0xC000))
        // A 48K address is never equal to the same offset in a banked space.
        XCTAssertNotEqual(cpu.canonicalBankAddress(for: 0xC000),
                          Address(space: "spectrum48k", offset: 0xC000))
    }
}
