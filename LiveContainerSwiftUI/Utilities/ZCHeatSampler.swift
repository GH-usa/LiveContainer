//
//  ZCHeatSampler.swift
//  LiveContainerSwiftUI
//
//  Idle-heat sampling (2.0.0.64): Jonny reported the
//  phone running hot with zContainer open. Once a
//  minute the sampler counts presented frames for
//  one second and logs the rate beside the thermal
//  state and the process's wake counters (update
//  rounds, desktop snapshot captures), so a device
//  log says whether the desktop at rest is actually
//  presenting frames or waking for work. Thermal
//  state changes log as they happen. The sampler's
//  own display link runs only inside its one-second
//  window; between samples it costs one timer wake
//  a minute.
//

import Foundation
import UIKit

@MainActor
final class ZCHeatSampler {
    static let shared = ZCHeatSampler()

    private var timer: Timer?
    private var link: CADisplayLink?
    private var frames = 0
    private var tickCount = 0
    private var windowStart: CFTimeInterval = 0
    private var started = false

    private init() {}

    func start() {
        guard !started else { return }
        started = true
        NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main
        ) { _ in
            Task { @MainActor in
                LCUtils.zcLog("[ZC] heat thermal state -> \(Self.thermalName(ProcessInfo.processInfo.thermalState))")
            }
        }
        let timer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.sample() }
        }
        timer.tolerance = 10
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        LCUtils.zcLog("[ZC] heat sampler started thermal=\(Self.thermalName(ProcessInfo.processInfo.thermalState))")
    }

    private static func thermalName(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }

    private func sample() {
        // Adaptive cadence (2.0.0.65): while the
        // thermal state is nominal the sampler
        // measures every other minute; any heat
        // brings the one-minute cadence back.
        tickCount += 1
        if ProcessInfo.processInfo.thermalState == .nominal, tickCount % 2 == 0 {
            return
        }
        guard link == nil, UIApplication.shared.applicationState == .active else { return }
        frames = 0
        windowStart = CACurrentMediaTime()
        let link = CADisplayLink(target: self, selector: #selector(tick))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @objc private func tick() {
        frames += 1
        let elapsed = CACurrentMediaTime() - windowStart
        guard elapsed >= 1.0 else { return }
        link?.invalidate()
        link = nil
        let fps = Int((Double(frames) / elapsed).rounded())
        // The counters behind the wakes (2.0.0.73
        // heat pass): renders the snapshot probe
        // turned away as black and captures skipped
        // without rendering, signing-widget reads
        // and stamp-skipped reloads, default-
        // wallpaper retries the failure cache
        // suppressed, and coverage recomputes and
        // probe reports deduped — so a device log
        // says whether each saving is actually
        // saving. All cumulative this process.
        LCUtils.zcLog("[ZC] heat sample fps=\(fps) thermal=\(Self.thermalName(ProcessInfo.processInfo.thermalState)) wakes=updateRounds:\(AutoUpdateCenter.shared.roundCount) snapshots:\(DesktopSnapshot.captureCount) snapBlack:\(DesktopSnapshot.blackCount) snapSkipped:\(DesktopSnapshot.skippedCount) signingReads:\(SigningWidgetState.shared.readCount) signingSkipped:\(SigningWidgetState.shared.skippedCount) wallpaperRetries:\(WallpaperFile.defaultLoadSuppressedRetries) coverage:\(WallpaperCoverageMonitor.shared.refreshCount) coverageSkipped:\(WallpaperCoverageMonitor.shared.skippedRegisterCount)")
    }
}
