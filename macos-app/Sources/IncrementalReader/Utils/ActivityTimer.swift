import AppKit
import SwiftUI
import CoreGraphics
import Foundation

@MainActor
final class ActivityTimer: ObservableObject {
    @Published private(set) var elapsedSeconds: Int = 0
    @Published private(set) var pauseReason: String = "" // "" | "blur" | "idle"

    private var accumulatedMs: Double = 0
    private var lastTick: Date = Date()
    private var isPaused: Bool = false
    private var timer: Timer?
    private let idleThresholdSec: Double = 15.0

    init() {
        NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.pause(reason: "blur") }
        }
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.resume() }
        }
        startTicking()
    }

    deinit {
        timer?.invalidate()
    }

    private func startTicking() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    private func tick() {
        if !NSApp.isActive {
            if !isPaused { pause(reason: "blur") }
            return
        }
        let idleSec = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .null)
        if idleSec >= idleThresholdSec {
            if !isPaused { pause(reason: "idle") }
            return
        } else if isPaused && pauseReason == "idle" {
            resume()
        }
        if isPaused { return }

        let now = Date()
        accumulatedMs += now.timeIntervalSince(lastTick) * 1000.0
        lastTick = now
        let sec = Int(accumulatedMs / 1000.0)
        if sec != elapsedSeconds {
            elapsedSeconds = sec
        }
    }

    func pause(reason: String) {
        if !isPaused {
            accumulatedMs += Date().timeIntervalSince(lastTick) * 1000.0
            isPaused = true
        }
        pauseReason = reason
        elapsedSeconds = Int(accumulatedMs / 1000.0)
    }

    func resume() {
        lastTick = Date()
        isPaused = false
        pauseReason = ""
    }

    func reset(baselineMs: Int64 = 0) {
        accumulatedMs = Double(max(0, baselineMs))
        lastTick = Date()
        isPaused = !NSApp.isActive
        pauseReason = isPaused ? "blur" : ""
        elapsedSeconds = Int(accumulatedMs / 1000.0)
    }

    func currentElapsedMs() -> Int64 {
        if isPaused {
            return Int64(accumulatedMs.rounded())
        }
        let total = accumulatedMs + Date().timeIntervalSince(lastTick) * 1000.0
        return Int64(max(0, total.rounded()))
    }

    var formatted: String {
        let m = elapsedSeconds / 60
        let s = elapsedSeconds % 60
        return m > 0 ? String(format: "%dm %02ds", m, s) : "\(s)s"
    }
}

/// Isolated leaf view so 1Hz timer ticks NEVER re-render CenterReaderPane or MainSplitView.
struct CompactTimerBadge: View {
    @ObservedObject var timer: ActivityTimer

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: timer.pauseReason.isEmpty ? "timer" : "pause.circle")
                .font(.system(size: 10.5))
            Text(timer.formatted)
                .font(.caption.monospacedDigit())
        }
        .foregroundStyle(timer.pauseReason.isEmpty ? Color.secondary : Color.orange)
        .help(timer.pauseReason.isEmpty ? "当前活跃计时" : "离开窗口或空闲已暂停计时")
    }
}

/// Isolated leaf view so 1Hz timer ticks NEVER re-render InspectorPane Form.
struct InspectorTimerValue: View {
    @ObservedObject var timer: ActivityTimer

    var body: some View {
        HStack(spacing: 4) {
            if !timer.pauseReason.isEmpty {
                Image(systemName: "pause.circle.fill")
                    .font(.caption2)
                    .foregroundStyle(Color.orange)
            }
            Text(timer.formatted)
                .monospacedDigit()
                .foregroundStyle(timer.pauseReason.isEmpty ? Color.secondary : Color.orange)
        }
    }
}
