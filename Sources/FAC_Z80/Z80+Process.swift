//
//  Z80+Process.swift
//  Fake-A-Chip
//
//  Created by Mike Hall on 08/06/2023.
//

import Foundation
import FAC_Common

extension Z80 {
    public func process() async {
        shouldProcess = true
        await resetProcessor()
        await standard()
        while shouldProcess && !Task.isCancelled {

            // ---- Once per frame: the only place this loop reads @Observable
            // controller state. Each of those reads is a registrar lookup, and
            // the loop used to do roughly ten of them per *instruction*; that
            // was the dominant cost in turbo mode.
            refreshHotState()

            if hotSpeed == .paused || controller.isAppInBackground {
                isStopped = true
                // Paused / backgrounded: show the static frame and idle. No
                // display() call — the last rendered frame stays on screen.
                // The sleep is deliberately short: a one-second sleep made
                // resuming take up to a second, during which input was dropped.
                try? await Task.sleep(nanoseconds: 20_000_000)
                continue
            }
            isStopped = false

            // Frame number used to age deferred key releases: a release
            // requested during frame N is applied after frame N completes, so
            // the key is held for at least one full scan.
            let frameNumber = controller.frameCount

            pauseRequested = false
            frameWillStart()          // sync: refresh per-machine cached flags
            await preProcess()        // frame-level hook

            // ---- Inner loop: one whole frame of instructions with no awaits
            // and no observable reads. `fetchAndExecute` and `serviceInterrupts`
            // read only plain stored properties. The loop yields early when the
            // CPU pauses itself (breakpoint / single step).
            var watchdog = 0
            while !frameBoundaryHit && !pauseRequested {
                fetchAndExecute()
                serviceInterrupts()
                watchdog &+= 1
                if watchdog == 1024 {
                    watchdog = 0
                    if !shouldProcess || Task.isCancelled { break }
                }
            }

            hardwarePorts.applyDeferredReleases(before: frameNumber)

            if frameBoundaryHit {
                frameBoundaryHit = false
                await fps()
                await render()
            }
            await postProcess()       // frame-level hook
        }
#if DEBUG
        print("Process complete")
#endif
    }
    
    func render() async {
        controller.frameCount += 1
        if controller.processorSpeed != .paused {
            let now = Date().timeIntervalSince1970
            if controller.processorSpeed == .unrestricted {
                pacer.reset(now: now)       // run flat out; no pacing
            } else {
                pacer.setPeriod(1.0 / Double(controller.processorSpeed.rawValue), now: now)
                let sleep = pacer.nextSleep(now: now)
                if sleep > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(sleep * 1_000_000_000))
                }
            }
            frameCompleted = false
        }
        // In unrestricted mode the CPU runs flat out: display is throttled to
        // ~50fps (every 20ms) so screen rendering can't become the bottleneck.
        if controller.processorSpeed == .unrestricted {
            let now = Date().timeIntervalSince1970
            if now - lastDisplayTime >= 0.02 {
                lastDisplayTime = now
                await display()
            }
        } else {
            await display()
        }
        // Fallback: guarantee the maskable INT fires once per frame even if no
        // instruction boundary landed inside the INT window. The primary path
        // is per-instruction in serviceInterrupts().
        if !intServicedThisFrame && iff1 == 1 && controller.processorSpeed != .paused {
            intServicedThisFrame = true
            serviceMaskableInterrupt()
        }
//        if loggingService.isLoggingProcessor {
//                   loggingService.logProcessor(message: lastPCValues.map{"\($0)"}.joined(separator: "-"))
//                   lastPCValues.removeAll()
//        }
   
    }
    

    
    public func standard() async {
        await resume()
    }
    
    public func resume() async {
#if DEBUG
        print("standard")
#endif
        await invalidateTimer()
        controller.breakpointHit = nil
        controller.processorSpeed = .standard
    }
    /// Waits until the process loop has actually stopped executing instructions.
    /// `pause()` only sets a flag; the loop notices at the next frame boundary
    /// (up to one frame) and then reflects it here. Returns false on timeout,
    /// which means the machine is still running and the caller must not write
    /// memory.
    @discardableResult
    public func waitUntilStopped(timeout: TimeInterval = 1.0) async -> Bool {
        let deadline = Date().timeIntervalSince1970 + timeout
        while !isStopped {
            if Date().timeIntervalSince1970 > deadline { return false }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        return true
    }

    public func pause() async {
#if DEBUG
        print("paused")
#endif
        await invalidateTimer()
        controller.processorSpeed = .paused
    }
    
    public func step() async {
        guard !controller.isStepping else { return }
        controller.isStepping = true
        // The hot-loop mirrors are normally refreshed by process(); stepping
        // happens outside that loop, so refresh them here or the breakpoint
        // check would use stale values.
        refreshHotState()
        fetchAndExecute()
        serviceInterrupts()
        if frameBoundaryHit {
            frameBoundaryHit = false
            await fps()
            await render()
        }
        controller.isStepping = false
        controller.processorSpeed = .paused
    }
    public func unrestricted() async {
#if DEBUG
        print("unrestricted")
#endif
        await invalidateTimer()
        displayTimer = Timer.scheduledTimer(timeInterval: 0.1, target: self, selector: #selector(fireTimer), userInfo: nil, repeats: true)
        displayTimer?.fire()
        controller.processorSpeed = .unrestricted
    }
    
    func invalidateTimer() async {
        displayTimer?.invalidate()
        displayTimer = nil
    }
    
    @objc func fireTimer() {
     //   display()
    }
}

public struct HeadlessRun: Sendable {
    public let frames: Int
    public let stopped: Bool
}

extension Z80 {
    /// DIS-06: runs a fixed number of frames without display, render or fps
    /// work, so a playthrough can fill coverage without touching the visible
    /// machine. `stop` is polled once per frame; cancellation ends the run.
    @discardableResult
    public func processHeadless(frames: Int, stop: (() -> Bool)? = nil) async -> HeadlessRun {
        var completed = 0
        for _ in 0..<max(0, frames) {
            if Task.isCancelled || (stop?() ?? false) {
                return HeadlessRun(frames: completed, stopped: true)
            }
            refreshHotState()
            pauseRequested = false
            frameWillStart()
            await preProcess()
            var watchdog = 0
            while !frameBoundaryHit && !pauseRequested {
                fetchAndExecute()
                serviceInterrupts()
                watchdog &+= 1
                if watchdog == 1024 {
                    watchdog = 0
                    if Task.isCancelled {
                        return HeadlessRun(frames: completed, stopped: true)
                    }
                }
            }
            frameBoundaryHit = false
            await postProcess()
            completed += 1
        }
        return HeadlessRun(frames: completed, stopped: false)
    }
}
