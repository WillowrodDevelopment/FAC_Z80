//
//  Z80MemoryMap.swift
//  FAC_Z80
//
//  Created by mike on 30/09/2025.
//

import Foundation
import FAC_Common

public final class Z80MemoryMap: @unchecked Sendable {
    private let lock = NSLock()
    public var jumpMap: [Address: MemoryLocation] = [:]
    public var dataMap8Bit: [Address: [UInt8]] = [:]
    public var dataMap16Bit: [Address: [UInt16]] = [:]
    public var ixyMap: Set<UInt16> = []
    public var stackMap: Set<UInt16> = []
    public var graphicsSourceMap: Set<Address> = []
    public var showingSettings = false
    private let maxDataHistory = 100
    private var onNewJumpEntry: ((UInt16) -> Void)? = nil

    public func setOnNewJumpEntry(_ handler: ((UInt16) -> Void)?) {
        onNewJumpEntry = handler
    }
    
    
    public var pcTrace: [UInt16] = []
    
    public func recordPC(_ jump: UInt16) {
        //if jump > 0x5800 {
            pcTrace.append(jump)
            // Drop in chunks rather than removeFirst() per entry: once the
            // buffer filled, removeFirst() was an O(10,000) memmove on every
            // single instruction (disassembly mode only, but it made running
            // with a jump map open unusably slow).
            if pcTrace.count > 20_000 {
                pcTrace.removeFirst(10_000)
            }
        //}
    }
    
    public func recordJump(_ jump: Address, type: MemoryLocationType = .Jump, from: Address) {
        if (jump.bank ?? 0) < 0 || jump.offset > 0x5800 {
            if jumpMap[jump] == nil {
                jumpMap[jump] = MemoryLocation(banked: jump, from: from.offset)
                onNewJumpEntry?(jump.offset)
                return
            }
            jumpMap[jump] = jumpMap[jump]?.update(from: from)
        }
    }
    
    public func recordIxy(_ data: UInt16) {
        if data > 0x5800 {
            if ixyMap.contains(data) {
                return
            }
                ixyMap.insert(data)
        }
    }
    
    public func recordData(_ data: Address, value8Bit: UInt8? = nil, value16Bit: UInt16? = nil) {
        if data.offset > 0x5800 {
            if let value8Bit {
                var history = dataMap8Bit[data] ?? []
                if history.last != value8Bit {
                    history.append(value8Bit)
                    if history.count > maxDataHistory {
                        history.removeFirst(history.count - maxDataHistory)
                    }
                    dataMap8Bit[data] = history
                }
            }
            if let value16Bit {
                var history = dataMap16Bit[data] ?? []
                if history.last != value16Bit {
                    history.append(value16Bit)
                    if history.count > maxDataHistory {
                        history.removeFirst(history.count - maxDataHistory)
                    }
                    dataMap16Bit[data] = history
                }
            }
        }
    }
    
    public func recordStack(_ data: UInt16) {
        if data > 0x5800 {
            if stackMap.contains(data) {
                return
            }
                stackMap.insert(data)
        }
    }
    
    public func fetch8BitData() -> [(Address, UInt8)] {
        return dataMap8Bit.compactMap { key, value in value.last.map { (key, $0) } }.sorted(by: { $0.0.offset < $1.0.offset })
    }
    
    public func fetch16BitData() -> [(Address, UInt16)] {
        return dataMap16Bit.compactMap { key, value in value.last.map { (key, $0) } }.sorted(by: { $0.0.offset < $1.0.offset })
    }
    
    public func fetch8BitDataHistory() -> [(Address, [UInt8])] {
        return dataMap8Bit.map { ($0.key, $0.value) }.sorted(by: { $0.0.offset < $1.0.offset })
    }
    
    public func fetch16BitDataHistory() -> [(Address, [UInt16])] {
        return dataMap16Bit.map { ($0.key, $0.value) }.sorted(by: { $0.0.offset < $1.0.offset })
    }
    
    public func fetchPCTrace() -> [UInt16] {
        return pcTrace
    }
    
    public func recordGraphicsSource(_ addr: Address) {
        graphicsSourceMap.insert(addr)
    }
    
    public func fetchGraphicsSources() -> [Address] {
        graphicsSourceMap.sorted(by: { $0.offset < $1.offset })
    }
    
    public func clearGraphicsSources() {
        graphicsSourceMap.removeAll()
    }
    
    public func fetchJumpMap() -> [MemoryLocation] {
        return jumpMap.map{$0.value}
    }
    
    public func clear8BitData() {
        dataMap8Bit.removeAll()
    }
    
    public func clear16BitData() {
        dataMap16Bit.removeAll()
    }
    
    public func clearJumpMap() {
        jumpMap.removeAll()
    }

    public func clearPCTrace() {
        pcTrace.removeAll()
    }
}

public struct MemoryLocation: Hashable {
    public let space: String
    public let bank: Int
    public let location: UInt16
    public let byte: UInt8?
    public let word: UInt16?
    public let type: MemoryLocationType
    public let accessed: Int
    public let lastUsed: TimeInterval
    public let calledFrom: Set<UInt16>
    
    private init(banked: Address, byte: UInt8?, word: UInt16?, type: MemoryLocationType, accessed: Int, lastUsed: TimeInterval = 0, from: Set<UInt16>) {
        self.space = banked.space
        self.bank = banked.bank ?? 0
        self.location = banked.offset
        self.byte = byte
        self.word = word
        self.type = type
        self.accessed = accessed
        self.lastUsed = Date.now.timeIntervalSince1970
        self.calledFrom = from
    }
    
    public init(banked: Address, type: MemoryLocationType, lastUsed: TimeInterval = 0, from: UInt16) {
        self.init(banked: banked, byte: nil, word: nil, type: type, accessed: 1, lastUsed: lastUsed, from: [from])
    }
    
    public init(banked: Address, byte: UInt8, type: MemoryLocationType, lastUsed: TimeInterval = 0, from: UInt16){
        self.init(banked: banked, byte: byte, word: nil, type: type, accessed: 1, lastUsed: lastUsed, from: [from])
    }
    
    public init(banked: Address, word: UInt16, type: MemoryLocationType, lastUsed: TimeInterval = 0, from: UInt16){
        self.init(banked: banked, byte: nil, word: word, type: type, accessed: 1, lastUsed: lastUsed, from: [from])
    }
    
    public init(banked: Address, from: UInt16){
        self.init(banked: banked, byte: nil, word: nil, type: .Jump, accessed: 1, lastUsed: 0, from: [from])
    }
    
    func update(lastUsed: TimeInterval = 0, from: Address) -> MemoryLocation {
        let internalAccessed = accessed + 1
        var internalCalledFrom: Set<UInt16> = calledFrom
        internalCalledFrom.insert(from.offset)
        return .init(banked: Address(space: space, bank: bank, offset: location), byte: nil, word: nil, type: type, accessed: internalAccessed, lastUsed: Date.now.timeIntervalSince1970, from: internalCalledFrom)
    }
    
    
}



public enum MemoryLocationType: Hashable {
    case Data, Jump, IM2, Stack, DataStructure, Unknown
}
