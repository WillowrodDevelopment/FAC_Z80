//
//  Z80+IO.swift
//  Fake-A-Chip
//
//  Created by Mike Hall on 31/05/2023.
//

import Foundation
import FAC_Common

public extension Z80 {
    func performIn(port: UInt8, map: UInt8? = nil) -> UInt8 {
        return readPort(lower: port, upper: map ?? 0x00)
    }
    
    func performSinglePortIn(lower: UInt8) -> UInt8 {
        return hardwarePorts.performSinglePortIn(port: lower)
    }

    func performOut(port: UInt8, map: UInt8? = nil, value: UInt8) {
        writePort(lower: port, upper: map, value: value)
    }
    
    /// Applies a key state from the host. Presses take effect immediately;
    /// releases are deferred to the next frame boundary (see
    /// `HardwarePorts.applyDeferredReleases`) so that a press and release
    /// delivered in the same runloop turn still produce a full frame in which
    /// the emulated machine can see the key down.
    /// Longest a tap can be held, in emulated frames. A release is normally
    /// applied at the first frame boundary after the machine has read the
    /// keyboard with the key down, so a typical key is held for one frame and
    /// fast typing never overlaps. This is the ceiling for a machine that
    /// never reads the keyboard (a demo, a paused frame): the key is held no
    /// longer than this.
    ///
    /// Games sample the keyboard once per frame (and sometimes once per
    /// redraw), and a host tap can be as short as one frame, so the floor is
    /// what stops a tap falling between two polls.
    static let minimumKeyFrames = 2

    func updatePort(port: UInt8, bit: Int, set: Bool, minimumFrames: Int = Z80.minimumKeyFrames) {
        if set {
            hardwarePorts.pressKey(lower: port, bit: bit, frame: controller.frameCount)
        } else {
            hardwarePorts.deferRelease(lower: port, bit: bit, frame: controller.frameCount,
                                       minimumFrames: minimumFrames)
        }
    }
    
    func flipBitOnPort(port: UInt8, bit: Int) {
        hardwarePorts.flipBitOnPort(lower: port, bit: bit)
    }
    
    func updateSinglePort(port: UInt8, bit: Int, set: Bool) {
        hardwarePorts.updateSinglePort(lower: port, bit: bit, set: set)
    }
    
    func writeSinglePort(port: UInt8, value: UInt8) {
        hardwarePorts.writeSinglePort(lower: port, value: value)
    }
}

// MARK: - CPU (XCM-01)

extension Z80: CPU {
    /// The memory the CPU was built with; machines inject it at construction.
    public var bus: CPUBus { memory }

    public var programCounter: UInt16 {
        get { PC }
        set { PC = newValue }
    }

    public func reset() async {
        await resetProcessor()
    }

    /// One instruction, plus the interrupt check that follows it in the frame
    /// loop. Returns the t-states consumed.
    @discardableResult
    public func executeInstruction() async -> Int {
        let before = tStates
        fetchAndExecute()
        serviceInterrupts()
        return max(tStates - before, 0)
    }

    /// The maskable interrupt line the ULA drives.
    public func assertIRQ() {
        externalInterruptAsserted = true
    }

    public func assertNMI() {
        requestNMI()
    }
}
