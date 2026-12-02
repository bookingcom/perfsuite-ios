//
//  OTelSpanContext.swift
//  PerformanceSuiteOTel
//

import Foundation
import OpenTelemetryApi

#if canImport(PerformanceSuiteOTel)
import PerformanceSuite
#endif

/// Bridges OTel `Span` to `MeasurementHandle`: owns the in-progress span so the emitter
/// can read `ctx.span` at finalize and the SDK can `cancel()` without knowing OTel. `cancel()` is
/// idempotent — the `isRecording` guard absorbs a late cancel after a clean `span.end()` at finalize.
final class OTelSpanContext: OTelMeasurementHandle {
    let span: any OpenTelemetryApi.Span
    private let cancellationAttribute: (key: String, value: String)?
    private let lock = NSLock()
    private var _callerReservedKeys: Set<String>?

    init(
        span: any OpenTelemetryApi.Span,
        cancellationAttribute: (key: String, value: String)? = nil,
        callerReservedKeys: Set<String>? = nil
    ) {
        self.span = span
        self.cancellationAttribute = cancellationAttribute
        self._callerReservedKeys = callerReservedKeys
    }

    /// Keys `setAttributes` never overwrites; `nil` for a signal that takes no caller attributes.
    var callerReservedKeys: Set<String>? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _callerReservedKeys
        }
        set {
            lock.lock()
            _callerReservedKeys = newValue
            lock.unlock()
        }
    }

    func cancel() {
        guard span.isRecording else { return }
        if let cancellationAttribute {
            span.setAttribute(key: cancellationAttribute.key, value: .string(cancellationAttribute.value))
        }
        span.status = .error(description: "measurement_cancelled")
        span.end()
    }

    func setAttributes(_ attributes: [String: AttributeValue]) {
        guard let callerReservedKeys, span.isRecording else { return }
        for (key, value) in attributes where !callerReservedKeys.contains(key) {
            span.setAttribute(key: key, value: value)
        }
    }
}
