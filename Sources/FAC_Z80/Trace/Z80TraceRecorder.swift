//
//  Z80TraceRecorder.swift
//  FAC_Z80
//
//  A lightweight, always-cheap-when-disabled flight recorder for the Z80.
//
//  Purpose: when a game crashes (or behaves oddly) capture enough context to
//  see *why* — which branch was taken, where control jumped, and whether the
//  program walked into data or smashed its stack. It records a rolling window
//  of the last N executed instructions (with registers + flags) plus a set of
//  "code smell" checks, and can emit live log lines for control-flow changes.
//
//  Cost model: the core loop only does `if let trace = controller.trace` per
//  instruction, so there is no overhead while tracing is off. While tracing is
//  on the recorder appends one small struct per instruction under a lock.
//

import Foundation

// MARK: - Records

/// A frozen snapshot of the registers at the moment an instruction completed.
public struct TraceRegisters: Sendable {
    public let af: UInt16
    public let bc: UInt16
    public let de: UInt16
    public let hl: UInt16
    public let ix: UInt16
    public let iy: UInt16
    public let sp: UInt16

    public init(af: UInt16, bc: UInt16, de: UInt16, hl: UInt16, ix: UInt16, iy: UInt16, sp: UInt16) {
        self.af = af
        self.bc = bc
        self.de = de
        self.hl = hl
        self.ix = ix
        self.iy = iy
        self.sp = sp
    }

    public var a: UInt8 { UInt8(af >> 8) }
    public var f: UInt8 { UInt8(af & 0xFF) }
    public var b: UInt8 { UInt8(bc >> 8) }
    public var c: UInt8 { UInt8(bc & 0xFF) }
    public var d: UInt8 { UInt8(de >> 8) }
    public var e: UInt8 { UInt8(de & 0xFF) }
    public var h: UInt8 { UInt8(hl >> 8) }
    public var l: UInt8 { UInt8(hl & 0xFF) }

    /// Human-readable flag string, e.g. "SZH-VNC".
    public var flagString: String {
        let bits: [(UInt8, Character)] = [
            (0x80, "S"), (0x40, "Z"), (0x20, "5"), (0x10, "H"),
            (0x08, "3"), (0x04, "P"), (0x02, "N"), (0x01, "C"),
        ]
        return String(bits.map { (f & $0.0) != 0 ? $0.1 : "-" })
    }
}

/// How an instruction affected control flow.
public enum TraceEventKind: String, Sendable {
    case normal
    case jump                // JP / JR / JP (HL)
    case jumpConditional
    case call
    case callConditional
    case ret                 // RET / RETI / RETN
    case retConditional
    case rst
    case block               // LDIR / LDDR / CPIR … (repeat in place)
    case halt

    public var isControlFlow: Bool {
        switch self {
        case .normal, .halt, .block: return false
        default: return true
        }
    }
}

/// A detected anomaly in the instruction stream.
public enum TraceSmell: String, Sendable {
    /// SP outside the profile's stack bounds.
    case stackOutOfRange
    /// SP inside a data region (typically the screen/attributes) — a stack smash.
    case stackInData
    /// The instruction itself is executing inside a data region.
    case executionInData
    /// A taken jump/call whose target is inside a data region.
    case controlIntoData
    /// A RET/RST whose target is inside a data region.
    case returnIntoData
    /// The CPU is cycling over a tiny set of addresses without progressing.
    case tightLoop
    /// The stack has grown more than the profile's depth limit below its high
    /// water mark (approaching an overflow).
    case excessiveStackDepth
    /// SP moved by more than a single push/pop (e.g. `LD SP,nn`) — the stack was
    /// relocated.
    case stackRelocated
}

/// One executed instruction.
public struct TraceEntry: Sendable {
    public let index: UInt64
    public let pc: UInt16
    public let opcode: UInt8
    public let nextPC: UInt16
    public let kind: TraceEventKind
    public let taken: Bool
    public let registers: TraceRegisters
    /// Stack pointer before the instruction ran (to derive the SP delta).
    public let spBefore: UInt16
    public let tStates: Int
    public let frame: Int
    public let smells: [TraceSmell]

    /// The address control transferred to, for control-flow events.
    public var target: UInt16? { kind.isControlFlow && taken ? nextPC : nil }

    /// Change in SP caused by this instruction (positive = stack shrunk/released,
    /// negative = stack grew/deeper).
    public var spDelta: Int { Int(registers.sp) - Int(spBefore) }

    /// True when the instruction moved the stack pointer.
    public var changesStack: Bool { spDelta != 0 }

    public var isSmelly: Bool { !smells.isEmpty }
}

// MARK: - Profile

/// Describes, for a machine, which address ranges hold code, which hold data,
/// and where the stack is expected to live. Drives the smell checks.
public struct Z80TraceProfile: Sendable {
    public var name: String
    /// Ranges expected to contain executable code.
    public var codeRegions: [ClosedRange<UInt16>]
    /// Ranges expected to contain data (never executed). Control flow or
    /// execution landing here is flagged.
    public var dataRegions: [ClosedRange<UInt16>]
    /// Sanity bounds for SP.
    public var stackRange: ClosedRange<UInt16>
    /// The screen RAM area. When SP enters this range the stack has overflowed
    /// all the way through its data area into the display — the recorder can
    /// request an automatic halt. Nil disables the check (unknown layout).
    public var screenRange: ClosedRange<UInt16>?
    public var flagStackOutOfRange: Bool
    public var flagStackInData: Bool
    public var flagExecutionInData: Bool
    public var flagControlIntoData: Bool
    public var flagTightLoop: Bool
    /// Report a tight loop once the window is full and holds this many (or
    /// fewer) distinct addresses.
    public var tightLoopWindow: Int
    public var tightLoopMaxDistinct: Int
    /// Flag when the stack grows more than this many bytes below its high-water
    /// mark (approaching an overflow).
    public var flagExcessiveStackDepth: Bool
    public var stackDepthLimit: Int

    public init(
        name: String,
        codeRegions: [ClosedRange<UInt16>],
        dataRegions: [ClosedRange<UInt16>],
        stackRange: ClosedRange<UInt16>,
        screenRange: ClosedRange<UInt16>? = nil,
        flagStackOutOfRange: Bool = true,
        flagStackInData: Bool = true,
        flagExecutionInData: Bool = true,
        flagControlIntoData: Bool = true,
        flagTightLoop: Bool = true,
        tightLoopWindow: Int = 256,
        tightLoopMaxDistinct: Int = 4,
        flagExcessiveStackDepth: Bool = true,
        stackDepthLimit: Int = 512
    ) {
        self.name = name
        self.codeRegions = codeRegions
        self.dataRegions = dataRegions
        self.stackRange = stackRange
        self.screenRange = screenRange
        self.flagStackOutOfRange = flagStackOutOfRange
        self.flagStackInData = flagStackInData
        self.flagExecutionInData = flagExecutionInData
        self.flagControlIntoData = flagControlIntoData
        self.flagTightLoop = flagTightLoop
        self.tightLoopWindow = tightLoopWindow
        self.tightLoopMaxDistinct = tightLoopMaxDistinct
        self.flagExcessiveStackDepth = flagExcessiveStackDepth
        self.stackDepthLimit = stackDepthLimit
    }

    /// The classic 48K layout: ROM at 0x0000-0x3FFF, screen+attrs 0x4000-0x5AFF,
    /// sysvars 0x5B00-0x5CB5, program/data above 0x5CB6 (usually 0x8000+).
    /// The screen is treated as data; the stack must not sit in it.
    public static let spectrum48K = Z80TraceProfile(
        name: "ZX Spectrum 48K",
        codeRegions: [0x0000...0x3FFF, 0x4000...0xFFFF],
        dataRegions: [0x4000...0x5AFF],
        stackRange: 0x4000...0xFFFF,
        screenRange: 0x4000...0x5BFF
    )

    /// Same as 48K but with the 128K paging-window layouts left permissive
    /// (code may live anywhere in RAM); still flags the screen region.
    public static let spectrum128K = Z80TraceProfile(
        name: "ZX Spectrum 128K",
        codeRegions: [0x0000...0x3FFF, 0x4000...0xFFFF],
        dataRegions: [0x4000...0x5AFF],
        stackRange: 0x4000...0xFFFF,
        screenRange: 0x4000...0x5BFF
    )

    /// Only checks the stack smells and tight loops — safe for programs whose
    /// memory layout we do not know (avoid false positives).
    public static let conservative = Z80TraceProfile(
        name: "Conservative (stack + hangs only)",
        codeRegions: [0x0000...0xFFFF],
        dataRegions: [],
        stackRange: 0x4000...0xFFFF,
        flagExecutionInData: false,
        flagControlIntoData: false
    )
}

// MARK: - Recorder

/// Records executed instructions into a ring buffer and flags code smells.
///
/// Not thread-safe by default across threads — it takes an internal lock, but
/// reads (dump/recent) make a copy under that lock, so the emulation thread and
/// a UI thread can both touch it safely.
public final class Z80TraceRecorder: @unchecked Sendable {

    public struct Configuration: Sendable {
        /// How many instructions to retain.
        public var capacity: Int
        /// Emit a log line for every control-flow event (jump/call/ret/rst).
        public var logControlFlow: Bool
        /// Emit a log line every time a control-flow target lands in a data
        /// region even if the smell profile would otherwise allow it.
        public var logSmells: Bool
        /// Minimum number of instructions between live log lines for the same
        /// smell type (prevents floods when a game sits in a bad state). Smells
        /// are still tagged on every recorded entry.
        public var smellLogCooldown: UInt64
        /// Emit a line for every instruction that moves the stack pointer.
        public var logStackChanges: Bool
        /// Minimum instructions between live stack-change logs (0 = every
        /// change). Avoids flooding inside tight push/pop loops.
        public var stackLogCooldown: UInt64
        /// When SP enters the profile's screen range (0x4000-0x5BFF on the
        /// Spectrum) the stack has overflowed into screen RAM — request an
        /// automatic halt via `onStackHalt`.
        public var haltOnStackInScreenRange: Bool
        public init(capacity: Int = 8192, logControlFlow: Bool = false, logSmells: Bool = true, smellLogCooldown: UInt64 = 5000, logStackChanges: Bool = false, stackLogCooldown: UInt64 = 0, haltOnStackInScreenRange: Bool = true) {
            self.capacity = capacity
            self.logControlFlow = logControlFlow
            self.logSmells = logSmells
            self.smellLogCooldown = smellLogCooldown
            self.logStackChanges = logStackChanges
            self.stackLogCooldown = stackLogCooldown
            self.haltOnStackInScreenRange = haltOnStackInScreenRange
        }
    }

    public var profile: Z80TraceProfile
    public var configuration: Configuration

    /// Called (on the emulation thread) for every smell and, when
    /// `logControlFlow` is on, every control-flow event. The string is already
    /// formatted; the receiver must hop to the main thread for UI work.
    public var onLog: ((String) -> Void)?

    /// Called (on the emulation thread) when a smell is detected, with the smell
    /// and the entries leading up to it (oldest → newest, ending at the smell).
    public var onSmell: ((TraceSmell, [TraceEntry]) -> Void)?

    /// Called (on the emulation thread) for every instruction that moves SP,
    /// when `configuration.logStackChanges` is on.
    public var onStackChange: ((TraceEntry) -> Void)?

    /// Called (on the emulation thread) the moment SP first enters the profile's
    /// screen range — the stack has overflowed into screen RAM. The receiver
    /// should halt the processor (and typically log the event).
    public var onStackHalt: ((TraceEntry) -> Void)?

    private let lock = NSLock()
    private var buffer: [TraceEntry] = []
    private var head = 0
    private var stored = 0
    private var nextIndex: UInt64 = 0

    public private(set) var totalInstructions: UInt64 = 0
    public private(set) var totalSmells: UInt64 = 0
    public private(set) var smellCounts: [TraceSmell: Int] = [:]
    /// Addresses seen executing at least once (capped).
    public private(set) var executedAddresses: Set<UInt16> = []

    // Tight-loop detection state.
    private var loopWindow: [UInt16] = []
    private var loopWindowCounts: [UInt16: Int] = [:]
    private var lastLoopFlagIndex: UInt64 = 0
    private var lastStackTrace: [TraceEntry] = []
    private var lastSmellFire: [TraceSmell: UInt64] = [:]
    private var lastStackFire: UInt64 = 0

    // Stack statistics (only the emulation thread writes these).
    private var stackHighWater: UInt16?
    private var stackLowest: UInt16?
    private var stackPushCount = 0
    private var stackPopCount = 0
    private var deepestStackDepth = 0
    private var deepestStackTrace: [TraceEntry] = []
    private var spInScreenRange = false

    public init(profile: Z80TraceProfile = .spectrum48K, configuration: Configuration = .init()) {
        self.profile = profile
        self.configuration = configuration
        self.buffer = Array(repeating: TraceEntry(
            index: 0, pc: 0, opcode: 0, nextPC: 0, kind: .normal, taken: false,
            registers: TraceRegisters(af: 0, bc: 0, de: 0, hl: 0, ix: 0, iy: 0, sp: 0),
            spBefore: 0, tStates: 0, frame: 0, smells: []), count: configuration.capacity)
    }

    // MARK: Recording

    struct Outcome {
        let kind: TraceEventKind
        let taken: Bool
    }

    /// Classifies an instruction purely from its first opcode byte and the PC
    /// after execution. Prefix-aware without touching memory.
    static func classify(opcode: UInt8, pc: UInt16, nextPC: UInt16) -> Outcome {
        func seq(_ n: UInt16) -> Bool { nextPC == pc &+ n }
        switch opcode {
        case 0xC3, 0x18, 0xE9: return Outcome(kind: .jump, taken: true)
        case 0xC2, 0xCA, 0xD2, 0xDA, 0xE2, 0xEA, 0xF2, 0xFA:
            return Outcome(kind: .jumpConditional, taken: !seq(3))
        case 0x20, 0x28, 0x30, 0x38:
            return Outcome(kind: .jumpConditional, taken: !seq(2))
        case 0xCD: return Outcome(kind: .call, taken: true)
        case 0xC4, 0xCC, 0xD4, 0xDC, 0xE4, 0xEC, 0xF4, 0xFC:
            return Outcome(kind: .callConditional, taken: !seq(3))
        case 0xC9: return Outcome(kind: .ret, taken: true)
        case 0xC0, 0xC8, 0xD0, 0xD8, 0xE0, 0xE8, 0xF0, 0xF8:
            return Outcome(kind: .retConditional, taken: !seq(1))
        case 0xC7, 0xCF, 0xD7, 0xDF, 0xE7, 0xEF, 0xF7, 0xFF:
            return Outcome(kind: .rst, taken: true)
        case 0x10: return Outcome(kind: .block, taken: !seq(2))   // DJNZ
        case 0xED:
            // LDIR/CPIR etc. repeat by re-running in place: nextPC == pc.
            if nextPC == pc { return Outcome(kind: .block, taken: true) }
            if !seq(2) { return Outcome(kind: .ret, taken: true) }  // RETI / RETN
            return Outcome(kind: .normal, taken: false)
        case 0xDD, 0xFD:
            if !seq(2) && !seq(3) && !seq(4) { return Outcome(kind: .jump, taken: true) } // JP (IX/IY)
            return Outcome(kind: .normal, taken: false)
        default:
            return Outcome(kind: .normal, taken: false)
        }
    }

    /// Records one completed instruction. Called from the emulation thread.
    public func record(
        pc: UInt16,
        opcode: UInt8,
        nextPC: UInt16,
        registers: TraceRegisters,
        previousSP: UInt16,
        tStates: Int,
        frame: Int
    ) {
        let outcome = Self.classify(opcode: opcode, pc: pc, nextPC: nextPC)
        let spDelta = Int(registers.sp) - Int(previousSP)

        // Stack bookkeeping.
        let highWater = max(stackHighWater ?? previousSP, previousSP, registers.sp)
        stackHighWater = highWater
        stackLowest = min(stackLowest ?? registers.sp, registers.sp)
        if spDelta < 0 { stackPushCount += 1 } else if spDelta > 0 { stackPopCount += 1 }

        var smells: [TraceSmell] = []
        if configuration.logSmells || onSmell != nil {
            smells = detectSmells(outcome: outcome, pc: pc, nextPC: nextPC, sp: registers.sp, spDelta: spDelta, taken: outcome.taken)
        }
        if profile.flagExcessiveStackDepth,
           Int(highWater) - Int(registers.sp) > profile.stackDepthLimit,
           !smells.contains(.excessiveStackDepth) {
            smells.append(.excessiveStackDepth)
        }

        let entry = TraceEntry(
            index: nextIndex,
            pc: pc,
            opcode: opcode,
            nextPC: nextPC,
            kind: outcome.kind,
            taken: outcome.taken,
            registers: registers,
            spBefore: previousSP,
            tStates: tStates,
            frame: frame,
            smells: smells
        )

        lock.lock()
        buffer[head] = entry
        head = (head + 1) % buffer.count
        if stored < buffer.count { stored += 1 }
        nextIndex &+= 1
        totalInstructions &+= 1
        if executedAddresses.count < 65_536 { executedAddresses.insert(pc) }
        for s in smells { totalSmells &+= 1; smellCounts[s, default: 0] += 1 }
        let depth = Int(highWater) - Int(registers.sp)
        if depth > deepestStackDepth {
            deepestStackDepth = depth
            deepestStackTrace = recentLocked(48)   // includes the current entry
        }
        let fireStack = spDelta != 0 && shouldFireStack(at: entry.index)

        // Auto-halt when the stack overflows into screen RAM. Fire on the
        // transition into the range (so a deliberate resume doesn't re-trigger
        // while SP is still inside it).
        let nowInScreen = configuration.haltOnStackInScreenRange && (profile.screenRange?.contains(registers.sp) ?? false)
        let fireHalt = nowInScreen && !spInScreenRange
        spInScreenRange = nowInScreen

        // Keep a rolling snapshot of the recent window for smell context.
        if !smells.isEmpty {
            lastStackTrace = recentLocked(24)
        }
        let smellCopy = smells
        let stackCopy = lastStackTrace
        lock.unlock()

        if configuration.logControlFlow, outcome.kind.isControlFlow {
            onLog?(format(entry))
        }
        if fireStack {
            onStackChange?(entry)
        }
        if fireHalt {
            onLog?("⛔ Stack overflowed into screen RAM (SP=\(String(format: "%04X", entry.registers.sp))) at \(format(entry)) — halting")
            onStackHalt?(entry)
        }
        for smell in smellCopy {
            guard shouldFireSmell(smell, at: entry.index) else { continue }
            onLog?("⚠️ \(smell.rawValue) — \(format(entry))")
            onSmell?(smell, stackCopy)
        }
    }

    /// Throttles live stack-change logging (must be called under the lock).
    private func shouldFireStack(at index: UInt64) -> Bool {
        guard configuration.logStackChanges else { return false }
        if configuration.stackLogCooldown > 0, index &- lastStackFire < configuration.stackLogCooldown {
            return false
        }
        lastStackFire = index
        return true
    }

    /// Throttles the live log/callback per smell type while still tagging every
    /// recorded entry.
    private func shouldFireSmell(_ smell: TraceSmell, at index: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if let last = lastSmellFire[smell], index &- last < configuration.smellLogCooldown {
            return false
        }
        lastSmellFire[smell] = index
        return true
    }

    // MARK: Smell detection

    private func detectSmells(outcome: Outcome, pc: UInt16, nextPC: UInt16, sp: UInt16, spDelta: Int, taken: Bool) -> [TraceSmell] {
        var smells: [TraceSmell] = []
        let inData = { (a: UInt16) in self.profile.dataRegions.contains { $0.contains(a) } }

        if profile.flagStackOutOfRange, !profile.stackRange.contains(sp) {
            smells.append(.stackOutOfRange)
        }
        if spDelta > 2 || spDelta < -2 {
            smells.append(.stackRelocated)
        }
        if profile.flagStackInData, inData(sp) {
            smells.append(.stackInData)
        }
        if profile.flagExecutionInData, inData(pc) {
            smells.append(.executionInData)
        }
        if taken {
            if outcome.kind == .ret || outcome.kind == .retConditional {
                if profile.flagControlIntoData, inData(nextPC) { smells.append(.returnIntoData) }
            } else if outcome.kind.isControlFlow {
                if profile.flagControlIntoData, inData(nextPC) { smells.append(.controlIntoData) }
            }
        }
        if profile.flagTightLoop, let loop = detectTightLoop(pc: pc) {
            smells.append(loop)
        }
        return smells
    }

    /// Sliding-window hang detector: once the window is full and spans few
    /// distinct addresses with no stack movement, the CPU is stuck.
    private func detectTightLoop(pc: UInt16) -> TraceSmell? {
        loopWindow.append(pc)
        loopWindowCounts[pc, default: 0] += 1
        if loopWindow.count > profile.tightLoopWindow {
            let dropped = loopWindow.removeFirst()
            if let c = loopWindowCounts[dropped] {
                if c <= 1 { loopWindowCounts.removeValue(forKey: dropped) } else { loopWindowCounts[dropped] = c - 1 }
            }
        }
        guard loopWindow.count == profile.tightLoopWindow,
              loopWindowCounts.count <= profile.tightLoopMaxDistinct else { return nil }
        // Cooldown so we do not re-report every instruction.
        if nextIndex &- lastLoopFlagIndex < UInt64(profile.tightLoopWindow) * 4 { return nil }
        lastLoopFlagIndex = nextIndex
        return .tightLoop
    }

    // MARK: Reading

    public func recent(_ count: Int) -> [TraceEntry] {
        lock.lock(); defer { lock.unlock() }
        return recentLocked(count)
    }

    private func recentLocked(_ count: Int) -> [TraceEntry] {
        let n = min(count, stored)
        guard n > 0 else { return [] }
        var result: [TraceEntry] = []
        result.reserveCapacity(n)
        var idx = (head - n + buffer.count) % buffer.count
        for _ in 0..<n {
            result.append(buffer[idx])
            idx = (idx + 1) % buffer.count
        }
        return result
    }

    public func reset() {
        lock.lock(); defer { lock.unlock() }
        head = 0
        stored = 0
        nextIndex = 0
        totalInstructions = 0
        totalSmells = 0
        smellCounts.removeAll()
        executedAddresses.removeAll()
        loopWindow.removeAll()
        loopWindowCounts.removeAll()
        lastLoopFlagIndex = 0
        lastStackTrace = []
        lastSmellFire.removeAll()
        lastStackFire = 0
        stackHighWater = nil
        stackLowest = nil
        stackPushCount = 0
        stackPopCount = 0
        deepestStackDepth = 0
        deepestStackTrace = []
        spInScreenRange = false
    }

    /// Recent instructions that moved the stack pointer, oldest first.
    public func stackEvents(_ count: Int = 200) -> [TraceEntry] {
        lock.lock(); defer { lock.unlock() }
        let all = recentLocked(min(count * 8, stored))
        return all.filter {
            $0.changesStack || $0.smells.contains(.excessiveStackDepth) || $0.smells.contains(.stackRelocated)
                || $0.smells.contains(.stackOutOfRange) || $0.smells.contains(.stackInData)
        }.suffix(count).map { $0 }
    }

    /// A snapshot of the stack bookkeeping for the live window.
    public struct StackStats: Sendable {
        public let highWater: UInt16?
        public let lowest: UInt16?
        public let current: UInt16?
        public let pushCount: Int
        public let popCount: Int
        public var depth: Int {
            guard let highWater, let lowest else { return 0 }
            return Int(highWater) - Int(lowest)
        }
    }

    public func stackStats() -> StackStats {
        lock.lock(); defer { lock.unlock() }
        return StackStats(highWater: stackHighWater, lowest: stackLowest, current: recentLocked(1).last?.registers.sp, pushCount: stackPushCount, popCount: stackPopCount)
    }

    /// The recent instruction window captured at the moment the stack reached its
    /// greatest depth — i.e. the call chain that drove it there. Oldest first.
    public func deepestStackContext() -> (depth: Int, entries: [TraceEntry]) {
        lock.lock(); defer { lock.unlock() }
        return (deepestStackDepth, deepestStackTrace)
    }

    public func summary() -> String {
        lock.lock(); defer { lock.unlock() }
        var lines = ["Z80 trace: \(totalInstructions) instructions, \(totalSmells) smells [\(profile.name)]"]
        for (smell, count) in smellCounts.sorted(by: { $0.value > $1.value }) {
            lines.append("  \(smell.rawValue): \(count)")
        }
        if let high = stackHighWater, let low = stackLowest {
            lines.append(String(format: "  stack: high=%04X low=%04X depth=%d bytes (peak %d), %d push / %d pop",
                                high, low, Int(high) - Int(low), deepestStackDepth, stackPushCount, stackPopCount))
        }
        return lines.joined(separator: "\n")
    }

    // MARK: Formatting

    /// A compact, self-contained rendering (no disassembler dependency).
    public func format(_ e: TraceEntry) -> String {
        let target = e.target.map { String(format: "→%04X", $0) } ?? ""
        let reg = e.registers
        let stack: String
        if e.changesStack {
            stack = String(format: " SP:%04X%+d", e.registers.sp, e.spDelta)
        } else {
            stack = String(format: " SP:%04X", e.registers.sp)
        }
        return String(
            format: "#%llu %04X:%02X %@%@ AF=%04X BC=%04X DE=%04X HL=%04X IX=%04X IY=%04X%@ [%@]",
            e.index, e.pc, e.opcode, e.kind.rawValue, target,
            reg.af, reg.bc, reg.de, reg.hl, reg.ix, reg.iy, stack, reg.flagString
        )
    }
}
