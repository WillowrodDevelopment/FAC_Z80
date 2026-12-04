//
//  HardwarePortsActor.swift
//
//
//  Created by Mike Hall on 19/07/2023.
//

import Foundation

/// Port-mapped I/O with numeric keys. A lock-guarded class rather than an
/// actor: string-keyed lookups on every IN/OUT plus actor hops dominated I/O
/// cost. Two key spaces are kept separate to avoid collisions:
/// - 2-byte ports, key = (upper << 8) | lower  (e.g. 0xFEFE keyboard matrix)
/// - single-byte ports, key = lower            (e.g. 0xFE border/tape mirror)
public final class HardwarePorts: @unchecked Sendable {
    private let lock = NSLock()
    private var activeHardwarePorts: [UInt16 : UInt8] = [:]
    private var activeSinglePorts: [UInt8 : UInt8] = [:]
    
    func reset()  {
        lock.lock()
        activeHardwarePorts = [:]
        activeSinglePorts = [:]
        lock.unlock()
    }
     
     func getPort(port: UInt16, defaultValue: UInt8 = 0x00) -> UInt8 {
         lock.lock()
         let value = activeHardwarePorts[port] ?? defaultValue
         lock.unlock()
         return value
     }
    
    public func performIn(lower: UInt8, upper: UInt8 = 0x00)  -> UInt8 {
        let port = (UInt16(upper) << 8) | UInt16(lower)
        lock.lock()
        if lower == 0xfe {
            // The machine looked at the keyboard: from here a held key can be
            // released at the next frame boundary. This is what keeps typing
            // responsive — a key never has to sit through the full hold once
            // it has been seen.
            for id in Array(keyStates.keys) {
                keyStates[id]?.scanned = true
            }
        }
        if let setValue = activeHardwarePorts[port] {
            lock.unlock()
            return setValue
        }
        let value: UInt8
        if lower == 0xfe {
            switch upper {
            case 0xfe, 0xfd, 0xfb, 0xf7, 0xef, 0xdf, 0xbf, 0x7f:
                value = activeHardwarePorts[port] ?? 0xFF
            case 0x00:
                let p1 = activeHardwarePorts[0xFEFE] ?? 0xFF
                let p2 = activeHardwarePorts[0xFDFE] ?? 0xFF
                let p3 = activeHardwarePorts[0xFBFE] ?? 0xFF
                let p4 = activeHardwarePorts[0xF7FE] ?? 0xFF
                let p5 = activeHardwarePorts[0xEFFE] ?? 0xFF
                let p6 = activeHardwarePorts[0xDFFE] ?? 0xFF
                let p7 = activeHardwarePorts[0xBFFE] ?? 0xFF
                let p8 = activeHardwarePorts[0x7FFE] ?? 0xFF
                value = p1 & p2 & p3 & p4 & p5 & p6 & p7 & p8
            default:
                var selected: UInt8 = 0xFF
                if upper & 0x01 == 0x0 { selected = selected & (activeHardwarePorts[0xFEFE] ?? 0xFF) }
                if upper & 0x02 == 0x0 { selected = selected & (activeHardwarePorts[0xFDFE] ?? 0xFF) }
                if upper & 0x04 == 0x0 { selected = selected & (activeHardwarePorts[0xFBFE] ?? 0xFF) }
                if upper & 0x08 == 0x0 { selected = selected & (activeHardwarePorts[0xF7FE] ?? 0xFF) }
                if upper & 0x10 == 0x0 { selected = selected & (activeHardwarePorts[0xEFFE] ?? 0xFF) }
                if upper & 0x20 == 0x0 { selected = selected & (activeHardwarePorts[0xDFFE] ?? 0xFF) }
                if upper & 0x40 == 0x0 { selected = selected & (activeHardwarePorts[0xBFFE] ?? 0xFF) }
                if upper & 0x80 == 0x0 { selected = selected & (activeHardwarePorts[0x7FFE] ?? 0xFF) }
                value = selected
            }
        } else if lower == 0x1F {
            value = activeHardwarePorts[0x001F] ?? 0x00
        } else {
            value = activeHardwarePorts[port] ?? 0x00
        }
        lock.unlock()
        return value
    }
    
    func performSinglePortIn(port: UInt8)  -> UInt8 {
        lock.lock()
        let value = activeSinglePorts[port] ?? 0x00
        lock.unlock()
        return value
    }

    public func performOut(lower: UInt8, upper: UInt8? = nil, value: UInt8)  {
        if let upper {
            let port = (UInt16(upper) << 8) | UInt16(lower)
            lock.lock()
            activeHardwarePorts[port] = value
            lock.unlock()
        } else {
            // A single-byte port write (e.g. OUT (0xFE),A for the border).
            // Mirrors the original string-keyed behaviour where a nil upper
            // addressed the single-byte port space.
            lock.lock()
            activeSinglePorts[lower] = value
            lock.unlock()
        }
    }
    
    // MARK: - Deferred key releases

    // A host key press and its release can be delivered to us in the same
    // runloop turn (more likely the faster the emulator runs), leaving the
    // emulated machine no frame in which the key is down — so the ROM's key
    // scan never sees the tap. A release is therefore held until the key has
    // been down for a minimum number of frames.
    //
    // A press that arrives while that hold is still running must not cancel
    // the release: that turns two taps of the same key into one long press,
    // which is how typing "look" produced "lok". It waits behind the hold
    // instead, so the machine sees an up edge between the two taps.

    private struct KeyState {
        /// Frame the current press started; nil while the key is up.
        var downFrame: Int?
        /// Frame the current press ends.
        var releaseAt: Int?
        /// Frame a queued repeat starts.
        var pressAt: Int?
        /// Frame that queued repeat ends (its release has already arrived).
        var queuedReleaseAt: Int?
        /// Whether the machine has read the keyboard since this press began.
        var scanned: Bool = false
    }

    private var keyStates: [UInt16: KeyState] = [:]

    private func keyID(_ lower: UInt8, _ bit: Int) -> UInt16 {
        (UInt16(lower) << 8) | UInt16(bit)
    }

    private func setKeyBit(_ lower: UInt8, _ bit: Int, down: Bool) {
        let port: UInt16 = (UInt16(lower) << 8) | 0xFE
        var value = activeHardwarePorts[port] ?? 0xFF
        value = down ? value.clear(bit: bit) : value.set(bit: bit)
        activeHardwarePorts[port] = value
    }

    /// Applies a host press. A press arriving while the previous tap is still
    /// being held is queued behind it rather than cancelling its release.
    func pressKey(lower: UInt8, bit: Int, frame: Int) {
        lock.lock()
        let id = keyID(lower, bit)
        var state = keyStates[id] ?? KeyState()
        if state.downFrame != nil, let releaseAt = state.releaseAt {
            // A repeat is already on its way: end the previous hold as soon as
            // it has been seen for one scan instead of waiting out the full
            // hold, so retyping a letter stays responsive.
            let seenOnce = max(frame, (state.downFrame ?? frame) + 1)
            let clamped = min(releaseAt, seenOnce)
            state.releaseAt = clamped
            state.pressAt = clamped + 1
            state.queuedReleaseAt = nil
            keyStates[id] = state
            lock.unlock()
            return
        }
        if state.downFrame == nil, state.pressAt != nil {
            // A repeat is already waiting; this is a duplicate press.
            lock.unlock()
            return
        }
        state.downFrame = frame
        state.releaseAt = nil
        state.pressAt = nil
        state.queuedReleaseAt = nil
        state.scanned = false
        keyStates[id] = state
        setKeyBit(lower, bit, down: true)
        lock.unlock()
    }

    func deferRelease(lower: UInt8, bit: Int, frame: Int, minimumFrames: Int) {
        lock.lock()
        let id = keyID(lower, bit)
        var state = keyStates[id] ?? KeyState()
        if let pressAt = state.pressAt {
            // The release belongs to the repeat that has not started yet.
            state.queuedReleaseAt = pressAt + minimumFrames
        } else if let downFrame = state.downFrame {
            state.releaseAt = max(frame, downFrame + minimumFrames)
        }
        keyStates[id] = state
        lock.unlock()
    }

    /// Applies every release and queued repeat that is due by `frame`. Called
    /// once per frame, after the frame has executed, so a key was down for at
    /// least one complete key scan.
    func applyDeferredReleases(before frame: Int) {
        lock.lock()
        for id in Array(keyStates.keys) {
            guard var state = keyStates[id] else { continue }
            let lower = UInt8(id >> 8)
            let bit = Int(id & 0xFF)
            var releasedThisTick = false
            if let releaseAt = state.releaseAt, let downFrame = state.downFrame,
               state.scanned ? frame >= downFrame + 1 : frame >= releaseAt {
                setKeyBit(lower, bit, down: false)
                state.downFrame = nil
                state.releaseAt = nil
                state.scanned = false
                releasedThisTick = true
            }
            // The repeat waits for the next frame, so the machine sees an up
            // edge even if several frames elapsed since the release was due.
            if let pressAt = state.pressAt, state.downFrame == nil,
               pressAt <= frame, !releasedThisTick {
                setKeyBit(lower, bit, down: true)
                state.downFrame = pressAt
                state.pressAt = nil
                state.releaseAt = state.queuedReleaseAt
                state.queuedReleaseAt = nil
                state.scanned = false
            }
            keyStates[id] = state
        }
        keyStates = keyStates.filter { $0.value.downFrame != nil || $0.value.pressAt != nil }
        lock.unlock()
    }

    public func updatePort(lower: UInt8, bit: Int, set: Bool)  {
        let port: UInt16 = (UInt16(lower) << 8) | 0xFE
        lock.lock()
        var value = activeHardwarePorts[port] ?? 0xFF
        value = set ? value.clear(bit: bit) : value.set(bit: bit)
        activeHardwarePorts[port] = value
        lock.unlock()
    }
    
    public func flipBitOnPort(lower: UInt8, bit: Int)  {
        let port: UInt16 = (UInt16(lower) << 8) | 0xFE
        lock.lock()
        var value = activeHardwarePorts[port] ?? 0xFF
        value = value.isSet(bit: bit) ? value.clear(bit: bit) : value.set(bit: bit)
        activeHardwarePorts[port] = value
        lock.unlock()
    }
    
    public func updateSinglePort(lower: UInt8, bit: Int, set: Bool)  {
        lock.lock()
        var value = activeSinglePorts[lower] ?? 0xFF
        value = set ? value.clear(bit: bit) : value.set(bit: bit)
        activeSinglePorts[lower] = value
        lock.unlock()
    }
    
    public func writeSinglePort(lower: UInt8, value: UInt8)  {
        lock.lock()
        activeSinglePorts[lower] = value
        lock.unlock()
    }
    
    public func writeSinglePort(port: UInt16, value: UInt8)  {
        lock.lock()
        activeHardwarePorts[port] = value
        lock.unlock()
    }
    
     public func writeSinglePort(port: String, value: UInt8)  {
        lock.lock()
        if let p = UInt16(port, radix: 16) {
            activeHardwarePorts[p] = value
        }
        lock.unlock()
     }
     
    
}