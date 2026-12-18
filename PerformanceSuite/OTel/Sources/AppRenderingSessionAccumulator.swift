//
//  AppRenderingSessionAccumulator.swift
//  PerformanceSuiteOTel
//
//  Created by Ahmed Nafei on 09/06/2026.
//

import Foundation
import OpenTelemetryApi

#if canImport(PerformanceSuiteOTel)
import PerformanceSuite
#endif

/// Owns the open `app-rendering` live span for each foreground session. `AppRenderingReporter` drives
/// the lifecycle on `PerformanceMonitoring.consumerQueue` (start → chunks → end). The accumulator also
/// ends the span when the app resigns active, before the queued end callback. For unclean exits, the
/// span carries the caller-injected auto-termination attribute, when provided.
final class AppRenderingSessionAccumulator {

    private let emitter: OTelSpanEmitter
    private let now: () -> Date
    private let makeAppStateListener: () -> AppStateListener

    /// Protects session state while the tracer runs outside the lock.
    private let lock = NSLock()
    private var sessionStartedAt: Date?
    private var activeSpan: (any OpenTelemetryApi.Span)?
    private var appStateListener: AppStateListener?
    private var liveMetrics: LiveRenderingMetrics?
    /// An end requested while the tracer creates the span runs as soon as the span exists.
    private var isStartingSession = false
    private var requestedEndAt: Date?

    init(
        emitter: OTelSpanEmitter,
        now: @escaping () -> Date = Date.init,
        makeAppStateListener: @escaping () -> AppStateListener = { DefaultAppStateListener() }
    ) {
        self.emitter = emitter
        self.now = now
        self.makeAppStateListener = makeAppStateListener
    }

    deinit {
        // End outside the lock so a slow tracer hook can't stall deinit.
        lock.lock()
        let pending = activeSpan
        activeSpan = nil
        lock.unlock()
        if let span = pending, span.isRecording {
            span.status = .error(description: "accumulator_deinit")
            span.end()
        }
    }

    /// Re-applies cumulative counters to the live span so an auto-terminated span ships latest data.
    func updateSpanAttributes() {
        lock.lock()
        let span = activeSpan
        let liveMetrics = self.liveMetrics
        lock.unlock()
        if let span, let liveMetrics {
            emitter.applyRenderingAttributes(span: span, metrics: liveMetrics.current)
        }
    }

    /// Opens the session span, anchored at the reporter-captured `didBecomeActive` instant. Idempotent
    /// (a stray start while open is a no-op); FIFO delivery guarantees the prior close lands first.
    func appRenderingSessionStarted(at startedAt: Date, liveMetrics: LiveRenderingMetrics) {
        // Here rather than in `init`: nothing should observe the app before PerformanceSuite is enabled,
        // and receivers are created before `PerformanceMonitoring.enable`.
        observeResignActiveIfNeeded()
        lock.lock()
        guard activeSpan == nil, !isStartingSession else {
            lock.unlock()
            return
        }
        isStartingSession = true
        self.liveMetrics = liveMetrics
        sessionStartedAt = startedAt
        lock.unlock()

        let span = emitter.startAppRenderingLiveSpan(sessionStartedAt: startedAt)

        lock.lock()
        isStartingSession = false
        guard let endedAt = requestedEndAt else {
            activeSpan = span
            lock.unlock()
            return
        }
        requestedEndAt = nil
        sessionStartedAt = nil
        lock.unlock()
        emitter.finalizeAppRenderingLiveSpan(
            span: span,
            metrics: liveMetrics.current,
            sessionStartedAt: startedAt,
            sessionEndedAt: endedAt
        )
    }

    /// Ends the open span before a backend auto-terminates it when its session ends on didEnterBackground.
    /// Called on `consumerQueue` only, like the other session callbacks.
    private func observeResignActiveIfNeeded() {
        guard appStateListener == nil else { return }
        let listener = makeAppStateListener()
        listener.willChange = { [weak self, weak listener] in
            // Still in the foreground in `willChange`: the app is resigning active.
            if listener?.isInBackground == false {
                self?.appRenderingSessionEnded()
            }
        }
        appStateListener = listener
    }

    /// Takes the open span under `lock` and finalizes it outside, so ending on main never waits for the tracer.
    func appRenderingSessionEnded() {
        let endedAt = now()
        lock.lock()
        guard let span = activeSpan, let started = sessionStartedAt, let liveMetrics else {
            if isStartingSession, requestedEndAt == nil {
                requestedEndAt = endedAt
            }
            lock.unlock()
            return
        }
        activeSpan = nil
        sessionStartedAt = nil
        lock.unlock()
        // No `metrics != .zero` gate — empty sessions are signal.
        emitter.finalizeAppRenderingLiveSpan(
            span: span,
            metrics: liveMetrics.current,
            sessionStartedAt: started,
            sessionEndedAt: endedAt
        )
    }
}
