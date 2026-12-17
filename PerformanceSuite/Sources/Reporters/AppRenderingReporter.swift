//
//  AppRenderingReporter.swift
//  PerformanceSuite
//
//  Created by Gleb Tarasov on 21/12/2021.
//

import Foundation
import UIKit

/// You should implement this protocol to receive app-level rendering metrics in your code.
///
/// Pass instance of this protocol to the config item `ConfigItem.appLevelRendering`
public protocol AppRenderingMetricsReceiver: AnyObject {
    /// Method is called when app-level performance metrics are calculated.
    ///
    /// `Config.appLevelRendering` should be enabled.
    ///
    /// Method is called on a separate background queue `PerformanceMonitoring.consumerQueue`.
    ///
    /// It is called as soon as some frames were skipped during the rendering, but with some throttling,
    /// to avoid too often calls.
    ///
    /// - Parameters:
    ///   - metrics: calculated rendering metrics
    func appRenderingMetricsReceived(metrics: RenderingMetrics)
}

/// Opt-in live-measurement variant of ``AppRenderingMetricsReceiver``. The reporter drives the whole
/// per-foreground-session lifecycle on `PerformanceMonitoring.consumerQueue` — start, chunks, end —
/// so start/end stay FIFO-ordered (a fast background→foreground can't open a new session before the
/// previous one closes). A receiver can use the live metrics to close its session during willResignActive.
public protocol LiveAppRenderingMetricsReceiver: AppRenderingMetricsReceiver {
    /// Starts a session with access to its metrics as they accumulate.
    func appRenderingSessionStarted(at startedAt: Date, liveMetrics: LiveRenderingMetrics)
    func appRenderingSessionEnded()
}


final class AppRenderingReporter: FramesMeterReceiver, AppMetricsReporter {

    init(metricsReceiver: AppRenderingMetricsReceiver, framesMeter: FramesMeter, sendingThrottleInterval: TimeInterval = 5) {
        self.metricsReceiver = metricsReceiver
        self.framesMeter = framesMeter
        self.sendingThrottleInterval = sendingThrottleInterval

        // delay observing to skip dropped frames on launch
        PerformanceMonitoring.queue.asyncAfter(deadline: .now() + sendingThrottleInterval) {
            framesMeter.subscribe(receiver: self)
        }

        // Deliver lifecycle callbacks in order on consumerQueue.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appDidBecomeActive),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appWillResignActive),
            name: UIApplication.willResignActiveNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appDidEnterBackground),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appWillTerminate),
            name: UIApplication.willTerminateNotification,
            object: nil
        )
    }

    deinit {
        // iOS 9+ auto-removes NotificationCenter observers on dealloc; this explicit
        // removeObserver is defensive and keeps the cleanup intent obvious.
        NotificationCenter.default.removeObserver(self)
    }

    private let metricsReceiver: AppRenderingMetricsReceiver
    private let framesMeter: FramesMeter
    private var metrics = RenderingMetrics.zero
    private var scheduledSending: DispatchWorkItem?
    /// The session's metrics so far, shared with the live receiver.
    /// Set/read only on PerformanceMonitoring.queue.
    private var liveMetrics: LiveRenderingMetrics?
    private let sendingThrottleInterval: TimeInterval

    func frameTicked(frameDuration: CFTimeInterval, refreshRateDuration: CFTimeInterval) {
        dispatchPrecondition(condition: .onQueue(PerformanceMonitoring.queue))
        let currentMetrics = RenderingMetrics.metrics(frameDuration: frameDuration, refreshRateDuration: refreshRateDuration)
        self.metrics = self.metrics + currentMetrics
        if let liveMetrics {
            liveMetrics.update(liveMetrics.current + currentMetrics)
        }
        guard currentMetrics.droppedFrames > 0 else {
            return
        }
        scheduledSending?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            self?.reportMetrics()
        }
        scheduledSending = workItem
        PerformanceMonitoring.queue.asyncAfter(deadline: .now() + .init(sendingThrottleInterval), execute: workItem)
    }

    func reportMetrics() {
        dispatchPrecondition(condition: .onQueue(PerformanceMonitoring.queue))
        let metrics = self.metrics
        self.metrics = .zero
        PerformanceMonitoring.consumerQueue.async {
            self.metricsReceiver.appRenderingMetricsReceived(metrics: metrics)
        }
    }

    /// Delivers pending metrics and then the end callback on consumerQueue. Starting after the current
    /// main turn gives receivers a chance to end their session in `AppStateListener.willChange`.
    private func drainAndEndSession(completion: (() -> Void)? = nil) {
        DispatchQueue.main.async {
            PerformanceMonitoring.queue.async {
                self.liveMetrics = nil
                self.scheduledSending?.cancel()
                self.scheduledSending = nil
                let metrics = self.metrics
                self.metrics = .zero
                PerformanceMonitoring.consumerQueue.async {
                    if metrics != .zero {
                        self.metricsReceiver.appRenderingMetricsReceived(metrics: metrics)
                    }
                    (self.metricsReceiver as? LiveAppRenderingMetricsReceiver)?.appRenderingSessionEnded()
                    completion?()
                }
            }
        }
    }

    @objc private func appDidBecomeActive() {
        // Capture start on main; deliver on consumerQueue so it's FIFO-ordered after a prior session's close.
        let startedAt = Date()
        // Session ends are queued through main and `queue` too, so this stays behind the previous session's end.
        DispatchQueue.main.async {
            PerformanceMonitoring.queue.async {
                let liveMetrics = LiveRenderingMetrics(.zero)
                self.liveMetrics = liveMetrics
                PerformanceMonitoring.consumerQueue.async {
                    (self.metricsReceiver as? LiveAppRenderingMetricsReceiver)?.appRenderingSessionStarted(
                        at: startedAt, liveMetrics: liveMetrics)
                }
            }
        }
    }

    @objc private func appWillResignActive() {
        drainAndEndSession()
    }

    @objc private func appDidEnterBackground() {
        // Hold a background-task assertion across the async finalize so `span.end()`
        // actually runs before the process is suspended. Without it the
        // `consumerQueue.async` finalize loses the race with suspension on essentially
        // every backgrounding: the span stays open and is closed only by the backend's
        // auto-termination on the NEXT launch (bogus duration, `emb.error_code=user_abandon`,
        // and none of the `finalizeAppRenderingLiveSpan` attributes). Kept async (not `sync`)
        // on purpose — a synchronous `consumerQueue.sync` from main can deadlock if a
        // span-processor `onEnd` ever hops back to main; the background task gives the
        // existing async path the runtime it needs instead.
        let application = UIApplication.shared
        var backgroundTask: UIBackgroundTaskIdentifier = .invalid
        backgroundTask = application.beginBackgroundTask(withName: "perfsuite.app-rendering.finalize") {
            if backgroundTask != .invalid {
                application.endBackgroundTask(backgroundTask)
                backgroundTask = .invalid
            }
        }
        drainAndEndSession {
            if backgroundTask != .invalid {
                application.endBackgroundTask(backgroundTask)
                backgroundTask = .invalid
            }
        }
    }

    @objc private func appWillTerminate() {
        drainAndEndSession()
    }
}
