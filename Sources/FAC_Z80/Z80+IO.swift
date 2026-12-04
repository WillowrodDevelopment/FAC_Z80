//
//  Z80+IO.swift
//  Fake-A-Chip
//
//  Created by Mike Hall on 31/05/2023.
//

import Foundation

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
    /// A key tapped for less than this many emulated frames is held for this
    /// many. Games sample the keyboard once per frame (and sometimes once per
    /// redraw); a host tap can be as short as one frame, and then whether the
    /// game sees it depends on where the tap lands relative to its poll.
    /// Measured on Spellbound: the game polls every 21 ms and a host tap can
    /// overlap as few as one poll. Three frames guarantees the tap spans
    /// whole polls, including the ROM's new-key debounce, while staying short
    /// enough that quick repeated taps still read as separate presses.
    static let minimumKeyFrames = 3

    func updatePort(port: UInt8, bit: Int, set: Bool, minimumFrames: Int = Z80.minimumKeyFrames) {
        if set {
            hardwarePorts.cancelDeferredRelease(lower: port, bit: bit)
            hardwarePorts.updatePort(lower: port, bit: bit, set: true)
            hardwarePorts.noteKeyDown(lower: port, bit: bit, frame: controller.frameCount)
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