//
//  FramePacing.swift
//  VrrDemo
//
//  Shared, thread-safe state between the HUD (main thread) and the render thread.
//

import Foundation
import CoreGraphics
import os

/// How the render thread chooses the frame interval for each frame.
nonisolated enum PacingMode: String, CaseIterable, Identifiable, Sendable {
    /// Constant target frame rate.
    case fixed = "Fixed"
    /// Smoothly sweeps the frame rate between the min and max (cosine), the classic VRR demo.
    case sweep = "Sweep"
    /// Hard-switches between min and max every half period.
    case alternate = "Alternate"
    /// Picks a random frame rate between min and max for every frame (stress test).
    case random = "Random"
    /// No CPU-side pacing; render as fast as the drawable queue allows.
    case unlimited = "Unlimited"

    var id: String { rawValue }
}

/// Values the HUD edits and the render thread consumes.
nonisolated struct PacingSettings: Sendable, Equatable {
    var mode: PacingMode = .fixed
    var targetFPS: Double = 60
    var minFPS: Double = 40
    var maxFPS: Double = 120
    /// Period in seconds of the sweep / alternate modes.
    var period: Double = 6
    /// Use `present(afterMinimumDuration:)`, Apple's recommended way to pace on adaptive-sync displays.
    var presentAfterMinimumDuration: Bool = true
    /// Maps to `CAMetalLayer.displaySyncEnabled` (turning it off allows tearing).
    var displaySyncEnabled: Bool = true
    /// Camera orbit speed in radians per second.
    var cameraSpeed: Double = 0.4
    /// Extra artificial CPU work per frame in milliseconds (simulates a heavy frame).
    var extraWorkMS: Double = 0

    // Diagnostics, used to bisect display-pipeline hangs.
    /// Which Metal API submits and presents frames.
    var submissionAPI: SubmissionAPI = .metal4
    /// Set `CAMetalLayer.drawableSize` on the main thread during layout instead of on the render thread.
    var resizeOnMainThread: Bool = false
    /// Register `addPresentedHandler` on each drawable to measure on-glass timing.
    var presentedHandler: Bool = true
}

/// Frame submission / presentation path.
nonisolated enum SubmissionAPI: String, CaseIterable, Identifiable, Sendable {
    /// MTL4CommandQueue with waitForDrawable / signalDrawable, then drawable.present().
    case metal4 = "Metal 4"
    /// MTLCommandQueue with MTLCommandBuffer.present(_:).
    case metal3 = "Metal 3"

    var id: String { rawValue }
}

/// Frame timing statistics, written by the render thread and read by the HUD.
nonisolated struct FrameStats: Sendable {
    static let historyLength = 240

    /// Interval between consecutive on-screen presentations, in milliseconds (from presented handlers).
    var presentedIntervalsMS: [Double] = []
    /// Interval between consecutive CPU frame starts, in milliseconds.
    var cpuIntervalsMS: [Double] = []
    /// The frame rate the pacer was aiming for on the most recent frame (0 = unlimited).
    var currentTargetFPS: Double = 0
    var framesRendered: UInt64 = 0
    var framesDropped: UInt64 = 0
    var drawableSize: CGSize = .zero
    /// `presentedTime` of the most recent on-screen frame (CACurrentMediaTime timebase).
    var lastPresentedTime: CFTimeInterval = 0

    mutating func appendPresented(_ value: Double) {
        presentedIntervalsMS.append(value)
        if presentedIntervalsMS.count > Self.historyLength {
            presentedIntervalsMS.removeFirst(presentedIntervalsMS.count - Self.historyLength)
        }
    }

    mutating func appendCPU(_ value: Double) {
        cpuIntervalsMS.append(value)
        if cpuIntervalsMS.count > Self.historyLength {
            cpuIntervalsMS.removeFirst(cpuIntervalsMS.count - Self.historyLength)
        }
    }
}

/// Lock-protected container so the HUD and render thread can exchange values without data races.
nonisolated final class FramePacingState: Sendable {
    private let settingsLock = OSAllocatedUnfairLock(initialState: PacingSettings())
    private let statsLock = OSAllocatedUnfairLock(initialState: FrameStats())

    var settings: PacingSettings {
        get { settingsLock.withLock { $0 } }
        set { settingsLock.withLock { $0 = newValue } }
    }

    func updateSettings(_ body: @Sendable (inout PacingSettings) -> Void) {
        settingsLock.withLock { body(&$0) }
    }

    var stats: FrameStats {
        statsLock.withLock { $0 }
    }

    func updateStats(_ body: @Sendable (inout FrameStats) -> Void) {
        statsLock.withLock { body(&$0) }
    }

    /// Resolves the frame rate the pacer should target at time `t` (seconds). Returns 0 for unlimited.
    static func targetFPS(for settings: PacingSettings, at t: Double) -> Double {
        let lo = min(settings.minFPS, settings.maxFPS)
        let hi = max(settings.minFPS, settings.maxFPS)
        let period = max(settings.period, 0.1)
        switch settings.mode {
        case .fixed:
            return settings.targetFPS
        case .sweep:
            let phase = (t.truncatingRemainder(dividingBy: period)) / period
            let s = 0.5 - 0.5 * cos(phase * 2 * .pi)
            return lo + (hi - lo) * s
        case .alternate:
            let phase = (t.truncatingRemainder(dividingBy: period)) / period
            return phase < 0.5 ? lo : hi
        case .random:
            return Double.random(in: lo...hi)
        case .unlimited:
            return 0
        }
    }
}
