//
//  File.swift
//  FAC_Z80
//
//  Created by Mike Hall on 08/09/2025.
//

import Foundation
import FAC_Common

/// Every conformer is a reference type, so the protocol is class-bound: the
/// CPU holds its memory as an existential and calls it two to four times per
/// instruction, and a non-class-bound existential costs a retain/release of
/// its storage on every call.
public protocol MemoryDelegate: AnyObject, CPUBus {
    func write(to: UInt16, value: UInt8)
    func read(from: UInt16) -> UInt8
    func writeWord(to: UInt16, value: UInt16)
    func readWord(from: UInt16) -> UInt16
    func fetchBatch(from: Int, size: Int) -> [UInt8]
    /// Peek without side effects: does not trigger access recording or logging. Default is `read`.
    func peek(from: UInt16) -> UInt8
}

public extension MemoryDelegate {
    func peek(from address: UInt16) -> UInt8 { read(from: address) }

    // CPUBus (XCM-01): the same bus, named the way a machine talks to it.
    func read(at address: UInt16) -> UInt8 { read(from: address) }
    func write(_ value: UInt8, at address: UInt16) { write(to: address, value: value) }
}