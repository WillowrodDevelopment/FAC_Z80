//
//  Z80.swift
//  Fake-A-Chip
//
//  Created by Mike Hall on 20/05/2023.
//

import Foundation
import FAC_Common

public let tStatesPerFrame = 69888

open class Z80 {
    // **** Delegates ****
    
    public var logDelegate: Z80LoggingDelegate?
    public var controlDelegate: Z80ControlDelegate?
    
    public var romSelected = 0
    public var ramSelected = 0
    public var screenShadow = false
    public var is128k = false

    /// Execution coverage recorder (DIS-04). Nil unless a disassembly session
    /// has coverage switched on, so the per-instruction cost is one nil check.
    public var coverage: CoverageMap?
    
    /// The address space this CPU's memory map lives in: flat 64K for the 48K,
    /// 16K pages for the 128K (FAK-40 / LIB-08).
    public var addressSpace: AddressSpace {
        is128k ? .spectrum128K : .spectrum48K
    }

    /// Canonical address for a 16-bit address, given the current paging state.
    /// ROMs use negative bank numbers: -1 is ROM 0 and -2 is ROM 1.
    /// For the 48k (is128k == false) the address is flat and has no bank.
    public func canonicalBankAddress(for addr: UInt16) -> Address {
        guard is128k else { return Address(space: addressSpace.id, offset: addr) }
        let a = Int(addr)
        switch a {
        case ...0x3FFF:
            // Negative bank numbers identify ROMs and cannot collide with RAM bank 0.
            return Address(space: addressSpace.id, bank: -(romSelected + 1), offset: addr)
        case ...0x7FFF:
            let bank = screenShadow ? 7 : 5
            return Address(space: addressSpace.id, bank: bank, offset: addr)
        case ...0xBFFF:
            return Address(space: addressSpace.id, bank: 2, offset: addr)
        default:
            // Keep the address in the window where it was observed.
            return Address(space: addressSpace.id, bank: ramSelected, offset: addr)
        }
    }
    
    let memory: MemoryDelegate
    
    /// Optional recorder that observes every memory/I/O access with its frame
    /// t-state. Set by a machine to feed ULA contention. `memory` is always a
    /// recording wrapper that forwards to the real delegate and reports to
    /// this recorder when one is attached.
    public weak var accessRecorder: MemoryAccessRecorder? {
        didSet { updateRecordingState() }
    }

    /// True when the per-access recording wrapper must do work: a recorder or
    /// access pattern is active, or a machine has wired ULA contention. When
    /// false (the common emulation case) the wrapper forwards straight through.
    var needsAccessRecording: Bool {
        recordingActive
    }

    /// Optional bus-contention model (ULA). When set, wait states are inserted
    /// into the CPU clock at each contended memory access. Strong: the model is
    /// a value type (a machine's ULA), so there is nothing to cycle.
    public var contention: BusContention? {
        didSet { updateRecordingState() }
    }

    /// Refreshes the flags the access wrapper and the opcode path read. Called
    /// from the `didSet` observers (so a machine wiring contention at init, or
    /// a test attaching a recorder, takes effect immediately) and from
    /// `refreshHotState()` once per frame.
    func updateRecordingState() {
        recordingActive = accessRecorder != nil || contention != nil
        hotNeedsAccessPattern = recordingActive
        hotContention = contention
        hotRecorder = accessRecorder
        // Bare CPUs in tests may not have timing configured yet; never cache 0
        // (the modulo below would trap).
        hotVideoFrameTStates = videoFrameTStates > 0 ? videoFrameTStates : 69_888
        if !recordingActive {
            currentInstructionPattern = nil
        }
    }

    // Mirrors of the weak recording hooks. Reading a `weak` property resolves
    // it through the runtime's side table; `recordAccess` runs on every memory
    // access, so it uses these plain references instead (refreshed by
    // `updateRecordingState`, which the `didSet` observers call).
    var hotContention: BusContention?
    var hotRecorder: MemoryAccessRecorder?
    /// `videoFrameTStates` is an `open` computed property; sampling it per
    /// access cost a virtual call plus a modulo.
    var hotVideoFrameTStates = 69_888

    /// True when the memory wrapper must report accesses. Plain stored Bool so
    /// the wrapper pays one load per access instead of three weak-reference
    /// loads and a computed-property call; it is kept in sync by the `didSet`
    /// observers above and by `refreshHotState()`.
    var recordingActive = false

    // **** Per-M-cycle clock (M0) ****
    var instructionBaseTStates = 0
    var instructionDelay = 0
    var instructionLastOffset = 0
    var instructionAccessIndex = 0
    var currentInstructionPattern: AccessPattern?

    /// Reports an access to the recorder at its per-M-cycle frame position, and
    /// applies any bus-contention wait state by advancing the CPU clock.
    func recordAccess(_ kind: MemAccessKind, address: UInt16) {
        // Fast path: with nothing recording this hook is pure overhead — the
        // common case in accelerated Next emulation. `recordingActive` is a
        // plain stored bool; the weak hooks are read through `hotContention` /
        // `hotRecorder` so no weak load happens per access.
        if !recordingActive {
            return
        }
        if let pattern = currentInstructionPattern,
           instructionAccessIndex < pattern.steps.count {
            let step = pattern.steps[instructionAccessIndex]
            let target = instructionBaseTStates + step.tStateOffset + instructionDelay
            if target > tStates {
                tStates = target
            }
            instructionLastOffset = step.tStateOffset
            instructionAccessIndex += 1
        }
        if let contention = hotContention {
            // Contention samples the ULA cadence, which is fixed to the video
            // frame even when the CPU runs accelerated (wraps 8×/frame at 28MHz).
            // The subtraction avoids a division in the common case where the
            // CPU frame is no longer than the video frame (all Spectrum modes
            // except the Next's accelerated clocks).
            var videoT = currentFrameTState
            if hotVideoFrameTStates > 0, videoT >= hotVideoFrameTStates {
                videoT %= hotVideoFrameTStates
            }
            let delay = contention.delay(beginningAt: videoT, address: address)
            if delay > 0 {
                tStates += delay
                instructionDelay += delay
            }
        }
        // Recompute after contention so the recorder sees the post-delay position.
        if let recorder = hotRecorder {
            var frameT = currentFrameTState
            if hotFrameTStates > 0, frameT >= hotFrameTStates { frameT %= hotFrameTStates }
            recorder.record(RecordedMemoryAccess(
                kind: kind,
                address: address,
                tStateInFrame: frameT
            ))
        }
    }

    /// The CPU's absolute position in the current frame, in t-states.
    private var currentFrameTState: Int {
        frameBaseTState + tStates
    }

    var frameBaseTState = 0
    
    var stack: [UInt16] = []
    
    // **** Registers ****
    // Flags
    var _F: UInt8 = 0x00
    
    public var fpsValue = 0
    
    var displayTimer: Timer?

    var sz53pvTable: [UInt8] = []
    var sz53Table:   [UInt8] = []
    var parityBit:   [UInt8] = []
    let halfCarryAdd:  [UInt8] = [0, 1 << 4, 1 << 4, 1 << 4, 0, 0, 0, 1 << 4]
    let halfCarrySub:  [UInt8] = [0, 0, 1 << 4, 0, 1 << 4, 0, 1 << 4, 1 << 4]
    let overFlowAdd:   [UInt8] = [0, 0, 0, 1 << 2, 1 << 2, 0, 0, 0]
    let overFlowSub:   [UInt8] = [0, 1 << 2, 0, 0, 0, 0, 1 << 2, 0]

    let initialMasks: (halfCarryMask: UInt8, overflowMask: UInt8, value: UInt8) = (halfCarryMask: 0x00, overflowMask: 0x00, value: 0x00)

    // Accumilator
    public var A: UInt8 = 0x00
    // Register Pairs
    public var BC: UInt16 = 0x00
    public var DE: UInt16 = 0x00
    public var HL: UInt16 = 0x00
    // Shadow Register Pair
    public var AF2: UInt16 = 0x0
    public var BC2: UInt16 = 0x0
    public var DE2: UInt16 = 0x0
    public var HL2: UInt16 = 0x0
    // Control Registers
    public var PC: UInt16 = 0x00
    public var SP: UInt16 = 0x00
    // Index Registers
    public var IX: UInt16 = 0x00
    public var IY: UInt16 = 0x00
    // Special Registers
    public var I: UInt8 = 0x00
    public var R: UInt8 = 0x00
    // Spare Registers
    public var SPARE16: UInt16 = 0x00
    public var SPARE8: UInt8 = 0x00
    
    // **** Control ****
    
    public var tStates = 0
    public var interuptMode: UInt8 = 1
    public var iff1: UInt8 = 0x00
    public var iff2: UInt8 = 0x00
    public var interuptsEnabled: Bool = false
    var runInterup: Bool = false

    // **** M0: scanline tracking (additive, no game-timing impact) ****
    /// The machine this CPU runs in (LIB-02). Weak: the machine owns the CPU.
    public weak var machine: (any Z80Machine)?

    /// T-states per scanline (default: 48K's 224). Machines with a different
    /// line length implement `Machine`.
    public var tStatesPerScanline: Int { machine?.tStatesPerScanline ?? 224 }
    /// Scanlines per rendered frame, derived from the frame budget.
    public var scanlinesPerFrame: Int { frameTStates / tStatesPerScanline }
    /// Current scanline within the frame (0…scanlinesPerFrame-1).
    public var currentScanline: Int {
        min(tStates / tStatesPerScanline, max(scanlinesPerFrame - 1, 0))
    }
    /// Hook fired for each scanline boundary crossed by an instruction. Machines
    /// override this for per-line behaviour (ULA fetch, border, Copper).
    public func scanlineCrossed(line: Int) {
        machine?.scanlineCrossed(line: line)
    }
    var lastScanline = 0

    // **** M0: NMI (additive, unused by Spectrum software) ****
    /// Set by `requestNMI()`; serviced at the next instruction boundary by
    /// `checkNMI()`, independent of the maskable-INT path.
    public var nmiRequested = false
    /// Requests a non-maskable interrupt. On service: IFF1 is saved to IFF2,
    /// IFF1 is cleared, and the CPU vectors to 0x0066 (RETN restores IFF1).
    public func requestNMI() {
        nmiRequested = true
    }

    /// Services a pending NMI (called after each instruction). Leaves the
    /// maskable-INT path untouched so frame-interrupt-driven games are unaffected.
    func checkNMI() {
        guard nmiRequested else { return }
        nmiRequested = false
        iff2 = iff1          // save IFF1 for RETN
        iff1 = 0             // disable maskable interrupts during NMI handler
        isInHaltState = false
        push(PC)
        PC = 0x0066
    }

    // **** M0: maskable-INT timing (per-instruction, once per frame) ****
    /// EI defers interrupt acceptance by one instruction: EI sets IFF1/IFF2 but
    /// the instruction *following* EI always completes before an INT is taken.
    public var eiDeferred = false
    /// True once a maskable INT has been serviced this frame (reset at the
    /// frame boundary) so the interrupt fires at most once per frame.
    var intServicedThisFrame = false
    /// First frame t-state at which the maskable INT line is asserted
    /// (machine-configurable; default: 48K's pulse at frame start).
    public var interruptStartTState: Int { machine?.interruptStartTState ?? 0 }
    /// Frame t-state just past the end of the maskable INT pulse (default 32).
    public var interruptEndTState: Int { machine?.interruptEndTState ?? 32 }
    /// Whether the maskable INT line is asserted at the current frame position.
    public var intAsserted: Bool {
        externalInterruptAsserted || (tStates >= interruptStartTState && tStates < interruptEndTState)
    }

    /// An interrupt asserted from outside the machine's t-state window (the
    /// `CPU` protocol). Cleared when the interrupt is taken.
    public var externalInterruptAsserted = false

    /// Services a pending NMI, then the maskable INT. Called after every
    /// instruction. The maskable INT is serviced at most once per frame: it is
    /// taken only inside the assert window when IFF1 is set and not in the EI
    /// deferral; accepting it clears IFF1/IFF2 (real-Z80 behaviour), so it can
    /// never re-fire until the program re-enables interrupts.
    func serviceInterrupts() {
        checkNMI()
        // `pauseRequested` is a plain stored property set by the CPU itself
        // (breakpoint, single step). Reading `controller.processorSpeed` here
        // cost an Observation registrar lookup on every instruction.
        if pauseRequested { return }
        guard !intServicedThisFrame else { return }
        if eiDeferred {
            // The instruction after EI completes without interruption.
            eiDeferred = false
            return
        }
        if intAsserted && iff1 == 1 {
            intServicedThisFrame = true
            externalInterruptAsserted = false
            serviceMaskableInterrupt()
        }
    }

    func serviceMaskableInterrupt() {
        isInHaltState = false
        push(PC)
        switch interuptMode {
        case 0:
            PC = 0x0066 // Unused on the ZX Spectrum
        case 1:
            PC = 0x0038
        default:
            let oldPC = PC
            let intAddress = (UInt16(I) * 256) + 0xff // Assume the databus will send 0xFF as no external hardware available
            PC = memory.readWord(from: intAddress)
            recordJumpBanked(PC, type: .IM2, from: oldPC)
        }
        // Real Z80: accepting a maskable interrupt clears IFF1 and IFF2.
        iff1 = 0
        iff2 = 0
    }
    var pagingByte: UInt8 = 0

    public var shouldProcess = false

    var frameCompleted = false
    /// Deadline-based pacing; see FramePacer for why this is not a plain sleep.
    var pacer = FramePacer(period: 0.02, now: Date().timeIntervalSince1970)
    var lastDisplayTime: TimeInterval = 0
    
    public var isInHaltState = false
    
    // **** Flag Masks ****
    
    let carry: UInt8 = 0x01
    let negative: UInt8 = 0x02
    let parityOverflow: UInt8 = 0x04
    let three: UInt8 = 0x08
    let halfCarry: UInt8 = 0x10
    let five: UInt8 = 0x20
    let zero: UInt8 = 0x40
    let sign: UInt8 = 0x80

    public var modified53 = true

    public var q: UInt8 = 0x00

    public var memptr: UInt16 = 0x00
    public var lastFetchPC: UInt16 = 0x00

    // **** Hardware ****
    public var hardwarePorts = HardwarePorts()
    
    /// Rolling fps average, shared with the 6502 core (FAK-36 / LIB-04).
    public var frameRateCounter = FrameRateCounter()


    // **** Debug ****

    public var preProcessorDebug = false
    public var postProcessorDebug = false
    public var memDebug = false
    public var miscDebug = false
    public var opcodeDebug = false

    /// Enables the Next's extended instruction set (Z80N). Off by default so
    /// classic Z80s treat those ED opcodes as NOPs; a Next machine sets this.
    public var z80nEnabled = false

    public var isDebugging = false
    
    public var stackSize = 0

    
    public var iff1Temp: UInt8 = 0x00
    public var iff2Temp: UInt8 = 0x00
    
    let loggingService = LoggingService.shared
    
    /// Fast accessors for the hot path. `memory` is a protocol existential, so
    /// `memory.read(from:)` is an indirect call the optimiser cannot inline;
    /// two to four of those per instruction is significant. These closures are
    /// built once and called directly (a closure call measured ~5 ns faster
    /// per access than the existential call).
    let readByte: (UInt16) -> UInt8
    let writeByte: (UInt16, UInt8) -> Void
    /// 16-bit fetch used by `nextWord`: one call instead of two `next()`s (the
    /// profile showed `nextWord` at 22% of instruction time, mostly the two
    /// closure + witness round trips).
    let readWordFast: (UInt16) -> UInt16

    public init(memory: MemoryDelegate, controller: Z80Control = Z80Controller.shared) {
        self.controller = controller
        let wrapper = RecordingMemoryDelegate(wrapping: memory)
        self.memory = wrapper
        self.readByte = { wrapper.read(from: $0) }
        self.writeByte = { wrapper.write(to: $0, value: $1) }
        self.readWordFast = { wrapper.readWord(from: $0) }
        calculateTables()
        controller.cpuLog = Z80Log(cpu: self)
        wrapper.attach(cpu: self)
    }
     
    /// Injected so two CPUs can coexist with independent run state and
    /// breakpoints. Defaults to the app's shared controller.
    public let controller: Z80Control

    /// The opcode dispatch tables for this CPU. Defaults to the reference
    /// (switch-equivalent) tables; used by the table-driven execution path
    /// during the switch→table refactor and, once migrated, as the primary
    /// dispatcher.
    public var opcodeTables: OpcodeTableSet = OpcodeTableSet.defaultTables()
    
    // Overrideable functions
    
    public var lastPCValues: [UInt16] = []
    /// The active emulation loop task, tracked so reboots can stop the old
    /// loop before resetting state (avoiding two racing process loops).
    public private(set) var processTask: Task<Void, Never>?

    public func startProcess() {
        // Stop any previous loop before starting a new one. A reboot/restart
        // must never leave two process loops alive on the same CPU: the old
        // loop would observe the new loop's `shouldProcess = true` and keep
        // running, racing on CPU/memory state (wild-address crashes).
        processTask?.cancel()
        processTask = Task {
            await process()
        }
    }
    
    /// Updates the FPS figure that the header displays.
    ///
    /// The number is the average over the last `fpsWindowSeconds` (10) completed
    /// seconds, not the previous implementation's single partial second. That
    /// matters in turbo: the old value was "frames since the last whole-second
    /// boundary", so it jittered with wherever a frame landed and could not be
    /// used to compare runs.
    ///
    /// Called once per emulated frame; when paused it clears the window so a
    /// resumed machine does not report a stale average.
    public func fps() async {
        guard controller.processorSpeed != .paused else {
            frameRateCounter.reset()
            controller.lastSecondValue = 0
            return
        }
        if let value = frameRateCounter.tick() {
            controller.lastSecondValue = value
        }
    }
    
    public func display() async {
        await machine?.display()
    }
    
    public func haltInterupts() async {
        
        await pause()
        iff1Temp = iff1
        iff2Temp = iff2
        iff1 = 0
        iff2 = 0
    }
    
    public func resumeInterupts() async {
        iff1 = iff1Temp
        iff2 = iff2Temp
    }
    
    /// Total t-states per rendered frame, gated per machine. Defaults to the
    /// classic 48K figure (69,888). A subclass overrides this for machines with
    /// a different frame budget — e.g. the 128K/+2 and +2A/+3 run 70,908
    /// (228 t-states × 311 lines). FAC_ULA's ULATimingProfile is the source of
    /// truth for these numbers when a machine adopts it.
    public var frameTStates: Int { machine?.frameTStates ?? tStatesPerFrame }

    /// Frame budget the ULA/video timing runs on. The CPU frame can be longer
    /// than the video frame when the machine runs an accelerated CPU clock
    /// (e.g. the Next at 28MHz executes 8× the t-states per 50Hz video frame);
    /// contention and ULA sampling must wrap against the video frame.
    public var videoFrameTStates: Int { machine?.videoFrameTStates ?? frameTStates }

    /// Synchronously accumulates cycle counts and R refresh for an instruction.
    /// Sets `frameBoundaryHit` when a frame's t-state budget is consumed so the
    /// async renderer can be invoked once per frame by the process loop.
    func accumulate(m: Int, t: Int) {
        let oldT = tStates
        tStates += t
        let bit7 = R & 0x80
        R = ((R &+ UInt8(m)) & 0x7F) | bit7
        // Scanline crossings. `lastScanline` normally already holds the line
        // for `oldT`, so the common (non-crossing) case costs one division
        // instead of two. When the line actually changes we recompute
        // `oldLine` from `oldT` exactly as before, because other code
        // (contention delays, snapshot restore, tests) can write `tStates`
        // directly and then `lastScanline` is not a reliable proxy.
        let lineLength = hotTimingValid ? hotScanlineTStates : tStatesPerScanline
        let maxLine = hotTimingValid ? hotMaxScanline : max(scanlinesPerFrame - 1, 0)
        let newLine = min(tStates / lineLength, maxLine)
        if newLine != lastScanline {
            let oldLine = min(oldT / lineLength, maxLine)
            if newLine > oldLine {
                for line in (oldLine + 1)...newLine {
                    scanlineCrossed(line: line)
                }
            }
            lastScanline = newLine
        }
        if tStates >= (hotTimingValid ? hotFrameTStates : frameTStates) {
            tStates = 0
            intServicedThisFrame = false
            lastScanline = 0
            frameBoundaryHit = true
        }
        // Per-instruction PC recording is a disassembly feature, not a CPU
        // feature. `hotMemoryMap` mirrors `controller.memoryMap` once per
        // frame, so this stays a plain nil check in the hot loop.
        if hotMemoryMap != nil {
            hotMemoryMap?.recordPC(PC)
        }
    }

    var frameBoundaryHit = false

    // MARK: - Hot-loop state cache

    // Reading an `@Observable` property goes through the Observation registrar
    // (a lock and an access-set lookup). The emulation loop used to do that ten
    // times per instruction — by far the largest cost in turbo mode. Everything
    // below is copied from `Z80Controller` once per frame by `process()`, and
    // the CPU reads only these plain stored properties while it is running.
    // Consequence: a change made in the UI (pause, breakpoint, jump-map toggle)
    // takes effect at the next frame boundary, i.e. within one frame.
    var hotSpeed: Z80ProcessorSpeed = .standard
    var hotBreakpointsEnabled = false
    var hotStepping = false
    var hotMemoryMap: Z80MemoryMap?
    var hotTrace: Z80TraceRecorder?

    /// Frame timing for the hot loop. `frameTStates`/`tStatesPerScanline` are
    /// open (virtual) computed properties, and `scanlinesPerFrame` divides —
    /// calling them per instruction cost two virtual calls and a division on
    /// top of the one the scanline check already needs. Snapshotted per frame;
    /// `hotTimingValid` is false outside the process loop (tests, stepping),
    /// where `accumulate` falls back to the computed properties.
    var hotFrameTStates = 0
    var hotScanlineTStates = 0
    var hotMaxScanline = 0
    var hotTimingValid = false

    /// True when whatever is drawing or recording needs the per-instruction
    /// access pattern. When false, `fetchAndExecute` skips copying it out of
    /// the opcode table, which is an array copy (retain/release) per
    /// instruction.
    var hotNeedsAccessPattern = false

    /// True while the process loop is idle (paused or app in background). Used
    /// by callers that must not touch machine state until the CPU has actually
    /// stopped, e.g. a binary injection.
    public internal(set) var isStopped = false

    /// Set when the CPU pauses itself mid-frame (breakpoint hit, single step).
    /// The process loop checks this instead of the observable speed, so the
    /// inner loop can run a whole frame without touching the registrar.
    var pauseRequested = false

    /// Copies controller state into the hot-loop mirrors. Call once per frame,
    /// never per instruction.
    public func refreshHotState() {
        hotSpeed = controller.processorSpeed
        hotBreakpointsEnabled = controller.breakpointsEnabled
        hotStepping = controller.isStepping
        hotMemoryMap = controller.memoryMap
        hotTrace = controller.trace
        // ULA timing is fixed for a whole frame, so the virtual properties are
        // sampled here rather than on every instruction.
        hotFrameTStates = frameTStates > 0 ? frameTStates : 69_888
        hotScanlineTStates = tStatesPerScanline
        hotMaxScanline = max(scanlinesPerFrame - 1, 0)
        hotTimingValid = true
        // Access patterns are only needed for contention or access recording.
        updateRecordingState()
        if !hotNeedsAccessPattern {
            currentInstructionPattern = nil
        }
    }

    /// Called once per frame by the process loop, before any instruction of the
    /// frame executes. Machines override this to snapshot per-frame flags that
    /// would otherwise be read (from `@Observable` state) on every instruction.
    public func frameWillStart() {
        machine?.frameWillStart()
    }

    /// Called once after each instruction's cycles are accumulated. Overridable so a
    /// computer can perform per-instruction work (border tracking, tape feeding)
    /// synchronously on the emulation thread. `t` is the instruction's t-state count.
    public func postInstruction(t: Int) {
        machine?.postInstruction(t: t)
    }

    open func mCyclesAndTStates(m: Int, t: Int) async {
        accumulate(m: m, t: t)
        if frameBoundaryHit {
            frameBoundaryHit = false
            await fps()
            await render()
        }
    }
    
    /// Called once per frame by the process loop, before the frame's
    /// instructions execute. Formerly called once per instruction (as were
    /// `postProcess` and the two hooks in the 6502 core); anything that needs
    /// per-instruction granularity belongs in `postInstruction(t:)`, which is
    /// synchronous and already called from the opcode path.
    public func preProcess() async {
        await machine?.preProcess()
    }

    /// Called once per frame by the process loop, after the frame's
    /// instructions have executed and been rendered.
    public func postProcess() async {
        await machine?.postProcess()
    }
    
    public func preInPerform() {
        machine?.preInPerform()
    }
    
    // Port I/O. The machine gets first refusal (paging, sound chips); a
    // machine that does not consume the access calls the Direct form.
    public func writePort(lower: UInt8, upper: UInt8?, value: UInt8) {
        if let machine {
            machine.writePort(lower: lower, upper: upper, value: value)
        } else {
            writePortDirect(lower: lower, upper: upper, value: value)
        }
    }

    public func writePortDirect(lower: UInt8, upper: UInt8?, value: UInt8) {
        recordAccess(.io, address: UInt16(lower))
        hardwarePorts.performOut(lower: lower, upper: upper, value: value)
    }

    public func readPort(lower: UInt8, upper: UInt8) -> UInt8 {
        machine?.readPort(lower: lower, upper: upper) ?? readPortDirect(lower: lower, upper: upper)
    }

    public func readPortDirect(lower: UInt8, upper: UInt8) -> UInt8 {
        recordAccess(.io, address: UInt16(lower))
        return hardwarePorts.performIn(lower: lower, upper: upper)
    }

    /// Writes `value` to a Next register (Z80N NEXTREG, ED 91/92). The base
    /// Z80 has no Next registers; a Next machine overrides this to route into
    /// its NextREG file. Declared here (not an extension) so subclasses can
    /// override it.
    public func nextRegWrite(_ reg: UInt8, value: UInt8) {
        machine?.nextRegWrite(reg, value: value)
    }

    /// Called before each M1 opcode fetch (in `fetchAndExecute`). A machine
    /// overrides this to observe or trap opcode fetches — e.g. the divMMC
    /// auto-pager and the esxDOS RST 8 dispatcher. Return `true` when the
    /// hook has handled the fetch (it must have set PC/state itself), in
    /// which case no instruction is executed this cycle.
    public func preFetch(pc: UInt16) -> Bool {
        machine?.preFetch(pc: pc) ?? false
    }

    /// Called immediately after each M1 opcode fetch (the opcode byte has
    /// been read at `pc`), before the instruction executes. A machine
    /// overrides this for post-fetch state changes — e.g. the divMMC
    /// auto-pager's delayed page-out at the $1FF8-$1FFF off-area.
    public func postFetch(pc: UInt16) {
        if let coverage {
            coverage.mark(canonicalBankAddress(for: pc))
        }
        machine?.postFetch(pc: pc)
    }
    
//    open func memory.write(to: UInt16, value: UInt8) async {
//        //internalmemory.write(to: to, value: value)
//        memory.write(to: to, value: value)
//    }
//    
//
//    open func memory.read(from: UInt16) async -> UInt8 {
//        internalmemory.read(from: from)
//    }
    
    /// Restarts the emulation process. Subclasses can override to reset
    /// machine-specific state (e.g. 128k paging) before the CPU restarts.
    public func reboot() async {
        await pause()
        shouldProcess = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { // Change `2.0` to the desired number of seconds.
            self.startProcess()
        }
    }
    
    
}

/// Everything the CPU needs from its controller: run state, breakpoints,
/// observability hooks and the two counters the UI reads. The Z80 used to reach
/// for `Z80Controller.shared` directly, which made a second CPU in a process
/// impossible and forced tests to mutate global state (FAK-38 / LIB-01).
public protocol Z80Control: AnyObject {
    var processorSpeed: Z80ProcessorSpeed { get set }
    var isAppInBackground: Bool { get set }
    var memoryMap: Z80MemoryMap? { get set }
    var cpuLog: Z80Log? { get set }
    var trace: Z80TraceRecorder? { get set }
    var breakpointHit: UInt16? { get set }
    var isStepping: Bool { get set }
    var breakpointsEnabled: Bool { get set }
    var frameCount: Int { get set }
    var lastSecondValue: Int { get set }
    func containsBreakpoint(_ address: UInt16) -> Bool
}

@Observable
public class Z80Controller: Z80Control {
    public static let shared = Z80Controller()

    /// A controller of its own, for a second CPU (e.g. a headless playthrough
    /// machine) that must not alter the live one.
    public init() {}

    /// The raw counters are written by the emulation thread every frame. They
    /// are deliberately not observable: publishing them at frame rate made
    /// SwiftUI re-evaluate the header hundreds of times a second (CA-09).
    @ObservationIgnored public var lastSecondValue: Int = 0
    @ObservationIgnored public var frameCount: Int = 0

    /// Copies of the counters, written on the main actor at `publishHz` (CA-09).
    public private(set) var publishedFrameCount: Int = 0
    public private(set) var publishedFPS: Int = 0

    /// How often the UI sees the counters change. At most ten times a second.
    public static let publishHz = 4

    private var publisher: Task<Void, Never>?

    /// Starts the main-actor publisher. Idempotent.
    public func startPublishing() {
        guard publisher == nil else { return }
        let interval = UInt64(1_000_000_000 / Self.publishHz)
        publisher = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: interval)
                self?.publishCounters()
            }
        }
    }

    public func stopPublishing() {
        publisher?.cancel()
        publisher = nil
    }

    /// Copies the raw counters into their observable counterparts. Runs on the
    /// main actor so no observable is written from the emulation thread.
    @MainActor
    public func publishCounters() {
        publishedFrameCount = frameCount
        publishedFPS = lastSecondValue
    }
    
    // **** Speed Control ****
    public var processorSpeed: Z80ProcessorSpeed = .standard
    
    /// Set by the app when the app enters background (scenePhase != .active).
    /// The emulation loop idles at ~1 FPS and stops rendering while true.
    public var isAppInBackground = false
    
    public var memoryMap: Z80MemoryMap? = nil
    public var storedMemoryMap: Z80MemoryMap? = nil
    public var cpuLog: Z80Log? = nil

    /// Rolling instruction trace / code-smell recorder. Nil while tracing is off,
    /// so the per-instruction cost is a single nil check.
    public var trace: Z80TraceRecorder? = nil

    public var traceEnabled: Bool { trace != nil }

    /// Enables or disables the instruction trace recorder.
    @discardableResult
    public func setTraceEnabled(_ enabled: Bool, profile: Z80TraceProfile = .spectrum48K, configuration: Z80TraceRecorder.Configuration = .init()) -> Z80TraceRecorder? {
        if enabled {
            let recorder = Z80TraceRecorder(profile: profile, configuration: configuration)
            trace = recorder
            return recorder
        } else {
            trace = nil
            return nil
        }
    }
    
    public var showingSettings = false
    
    // **** Breakpoints ****
    public private(set) var breakpoints: Set<UInt16> = []
    public var breakpointHit: UInt16? = nil
    public var isStepping = false
    public var breakpointsEnabled = false
    private let breakpointsLock = NSLock()
    
    public func setBreakpoints(_ newValue: Set<UInt16>) {
        breakpointsLock.lock()
        breakpoints = newValue
        breakpointsLock.unlock()
    }
    
    public func containsBreakpoint(_ address: UInt16) -> Bool {
        breakpointsLock.lock()
        defer { breakpointsLock.unlock() }
        return breakpoints.contains(address)
    }
    

    
    func setJumpMapActive() {
        // Resume a stopped map so pressing the button again continues the same
        // capture instead of silently starting an empty one.
        if let stored = storedMemoryMap {
            memoryMap = stored
            storedMemoryMap = nil
        } else {
            memoryMap = Z80MemoryMap()
        }
    }
    
    func setJumpMapInactive() {
        storedMemoryMap = memoryMap
        memoryMap = nil
    }
    
    public func toggleJumpMap() {
        if memoryMap != nil {
            setJumpMapInactive()
        } else {
            setJumpMapActive()
        }
    }

    /// True while a jump map is being recorded or has been stopped and stored.
    public var hasJumpMap: Bool { memoryMap != nil || storedMemoryMap != nil }

    /// Clears the jump map being recorded and any stopped copy: jump entries,
    /// 8/16-bit data maps, graphics sources and the PC trace.
    public func clearJumpMap() {
        for map in [memoryMap, storedMemoryMap].compactMap({ $0 }) {
            map.clearJumpMap()
            map.clear8BitData()
            map.clear16BitData()
            map.clearGraphicsSources()
            map.clearPCTrace()
        }
        // A stopped map is dropped entirely; an active one keeps recording into
        // the now-empty map.
        if memoryMap == nil {
            storedMemoryMap = nil
        }
    }
}
