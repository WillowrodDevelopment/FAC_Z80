//
//  Z80+OpCodes.swift
//  Fake-A-Chip
//
//  Created by Mike Hall on 20/05/2023.
//

import Foundation
import FAC_Common

extension Z80 {

    /// Executes a single instruction, dispatched through the migrated opcode
    /// tables. Each table entry performs the instruction body and returns its
    /// actual (M-cycle, t-state) cost, which is then accumulated and passed to
    /// the post-instruction hook — exactly matching the original switch-based
    /// decoder (proven byte-for-byte equivalent by the oracle/equivalence
    /// tests).
    public func fetchAndExecute() {
        if isInHaltState {
            instructionBaseTStates = tStates
            instructionDelay = 0
            instructionLastOffset = 0
            instructionAccessIndex = 0
            currentInstructionPattern = nil
            accumulate(m: 1, t: 4)
            postInstruction(t: 4)
            return
        }
        lastFetchPC = PC
        // Hot-loop mirrors of controller state (see refreshHotState()): these
        // were four @Observable reads per instruction.
        if hotBreakpointsEnabled, !hotStepping, controller.containsBreakpoint(PC) {
            controller.breakpointHit = PC
            controller.processorSpeed = .paused
            pauseRequested = true
            return
        }
        // M1 pre-fetch hook: lets a machine observe/react to opcode fetches
        // before the byte is read (divMMC auto-paging, esxDOS RST 8 trap).
        // Returning true means the hook handled the fetch (it must have set
        // PC/state itself) and no instruction is executed.
        if preFetch(pc: PC) {
            return
        }

        instructionBaseTStates = tStates
        instructionDelay = 0
        instructionLastOffset = 0
        instructionAccessIndex = 0
        currentInstructionPattern = nil
        let spBefore = SP
        let opCode = next()
        // Post-fetch hook: fires after the opcode byte was read (the M1
        // cycle), before the instruction executes — used e.g. by the divMMC
        // pager's delayed page-out at the $1FF8-$1FFF off-area.
        postFetch(pc: lastFetchPC)
        let info = opcodeTables.main[Int(opCode)]
        // Copying the access pattern retains its array, per instruction. Only
        // do it when contention or access recording will read it.
        if hotNeedsAccessPattern {
            currentInstructionPattern = info.accessPattern
            instructionAccessIndex = info.accessPattern.steps.isEmpty ? 0 : 1
        }
        let (m, t) = info.execute(self)
        if m != 0 || t != 0 {
            accumulate(m: m, t: t - instructionLastOffset)
        } else {
            // Prefix (CB/ED/DD/FD) already self-accumulated via per-M-cycle dispatch
            // Do not double-count; outer's lastOffset is from inner's pattern
        }
        postInstruction(t: t)
        if let trace = hotTrace {
            trace.record(
                pc: lastFetchPC,
                opcode: opCode,
                nextPC: PC,
                registers: TraceRegisters(af: AF, bc: BC, de: DE, hl: HL, ix: IX, iy: IY, sp: SP),
                previousSP: spBefore,
                tStates: tStates,
                frame: controller.frameCount
            )
        }
    }
}
