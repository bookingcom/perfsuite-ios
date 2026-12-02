//
//  OTelMeasurementHandle.swift
//  PerformanceSuiteOTel
//

import Foundation
import OpenTelemetryApi

#if canImport(PerformanceSuiteOTel)
import PerformanceSuite
#endif

/// The ``MeasurementHandle`` ``OTelInstrumenter`` returns for a live span. A receiver that wraps the instrumenter can cast
/// a handle to it to add attributes before the span ends, for example why it cancels the measurement.
public protocol OTelMeasurementHandle: MeasurementHandle {
    /// Adds `attributes` to the span. Keys the instrumenter sets itself win, and a call after the span ended does
    /// nothing. Screen TTI spans take attributes, including a pending one, which may also take `screen.name` because it
    /// has no screen yet. Other signals ignore them.
    func setAttributes(_ attributes: [String: AttributeValue])
}
