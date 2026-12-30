//
//  CrashlyticsHangsReceiverWrapperTests.swift
//  Pods
//
//  Created by Gleb Tarasov on 23/09/2024.
//

import XCTest
@testable import PerformanceSuite

class CrashlyticsHangsReceiverWrapperTests: XCTestCase {

    override func tearDown() {
        PerformanceMonitoring.experiments = Experiments()
        super.tearDown()
    }

    func testHangStarted_reportsInPlace_withoutOwnQueueExperiment() {
        let mockIssueReporter = MockCrashlyticsIssueReporter()
        let wrapper = makeWrapper(issueReporter: mockIssueReporter)

        wrapper.hangStarted(info: HangInfo.with(callStack: "stack", duringStartup: false, duration: .seconds(1)))

        XCTAssertTrue(mockIssueReporter.reportHangStartedCalled)
        XCTAssertNotEqual(mockIssueReporter.reportHangStartedQueueLabel, wrapper.recordingQueue.label)
    }

    func testHangReports_areRecordedInOrderOnOwnQueue_withOwnQueueExperiment() {
        PerformanceMonitoring.experiments = Experiments(recordCrashlyticsHangsOnOwnQueue: true)
        let mockHangsReceiver = MockHangsReceiver()
        let mockIssueReporter = MockCrashlyticsIssueReporter()
        mockIssueReporter.reportHangStartedReturnValue = "/path/to/report"
        let wrapper = makeWrapper(hangsReceiver: mockHangsReceiver, issueReporter: mockIssueReporter)

        let recordingBlocked = DispatchSemaphore(value: 0)
        wrapper.recordingQueue.async {
            recordingBlocked.wait()
        }

        wrapper.hangStarted(info: HangInfo.with(callStack: "stack", duringStartup: false, duration: .seconds(1)))
        wrapper.nonFatalHangReceived(info: HangInfo.with(callStack: "stack2", duringStartup: false, duration: .seconds(3)))

        // The receiver gets both events while the recordings still wait behind the blocked queue.
        XCTAssertTrue(mockHangsReceiver.hangStartedCalled)
        XCTAssertTrue(mockHangsReceiver.nonFatalHangReceivedCalled)
        XCTAssertFalse(mockIssueReporter.reportHangStartedCalled)
        XCTAssertFalse(mockIssueReporter.changeExistingHangReportCalled)

        recordingBlocked.signal()
        wrapper.recordingQueue.sync {}

        XCTAssertEqual(mockIssueReporter.reportHangStartedQueueLabel, wrapper.recordingQueue.label)
        XCTAssertEqual(mockIssueReporter.changeExistingHangReportQueueLabel, wrapper.recordingQueue.label)
        XCTAssertEqual(mockIssueReporter.changeExistingHangReportHangType, "ios_non_fatal_hang")
        XCTAssertEqual(mockIssueReporter.changeExistingHangReportStackTrace, "stack2")
        XCTAssertEqual(mockIssueReporter.changeExistingHangReportReportPath, "/path/to/report")
    }

    func testHangReports_stayOnOwnQueue_whenExperimentsResetMidHang() {
        PerformanceMonitoring.experiments = Experiments(recordCrashlyticsHangsOnOwnQueue: true)
        let mockIssueReporter = MockCrashlyticsIssueReporter()
        mockIssueReporter.reportHangStartedReturnValue = "/path/to/report"
        let wrapper = makeWrapper(issueReporter: mockIssueReporter)

        let recordingBlocked = DispatchSemaphore(value: 0)
        wrapper.recordingQueue.async {
            recordingBlocked.wait()
        }

        wrapper.hangStarted(info: HangInfo.with(callStack: "stack", duringStartup: false, duration: .seconds(1)))
        PerformanceMonitoring.experiments = Experiments()
        wrapper.nonFatalHangReceived(info: HangInfo.with(callStack: "stack2", duringStartup: false, duration: .seconds(3)))

        XCTAssertFalse(mockIssueReporter.changeExistingHangReportCalled)

        recordingBlocked.signal()
        wrapper.recordingQueue.sync {}

        XCTAssertEqual(mockIssueReporter.reportHangStartedQueueLabel, wrapper.recordingQueue.label)
        XCTAssertEqual(mockIssueReporter.changeExistingHangReportQueueLabel, wrapper.recordingQueue.label)
        XCTAssertEqual(mockIssueReporter.changeExistingHangReportReportPath, "/path/to/report")
    }

    private func makeWrapper(
        hangsReceiver: HangsReceiver = MockHangsReceiver(),
        issueReporter: CrashlyticsIssueReporting
    ) -> CrashlyticsHangsReceiverWrapper {
        CrashlyticsHangsReceiverWrapper(
            hangsReceiver: hangsReceiver,
            settings: CrashlyticsHangsSettings(),
            issueReporter: issueReporter
        )
    }

    func testHangStarted_callsHangsReceiverAndReportsHangStarted() {
        let mockHangsReceiver = MockHangsReceiver()
        let settings = CrashlyticsHangsSettings()
        let mockIssueReporter = MockCrashlyticsIssueReporter()
        let wrapper = CrashlyticsHangsReceiverWrapper(
            hangsReceiver: mockHangsReceiver,
            settings: settings,
            issueReporter: mockIssueReporter
        )

        let hangInfo = HangInfo.with(callStack: "stack", duringStartup: false, duration: .seconds(1))
        wrapper.hangStarted(info: hangInfo)

        XCTAssertTrue(mockHangsReceiver.hangStartedCalled)
        XCTAssertEqual(mockHangsReceiver.hangStartedInfo?.duringStartup, hangInfo.duringStartup)
        XCTAssertEqual(mockHangsReceiver.hangStartedInfo?.callStack, hangInfo.callStack)

        XCTAssertTrue(mockIssueReporter.reportHangStartedCalled)
        let expectedHangType = settings.hangTypeFormatter(true, hangInfo.duringStartup)
        XCTAssertEqual(mockIssueReporter.reportHangStartedHangType, expectedHangType)
        XCTAssertEqual(mockIssueReporter.reportHangStartedStackTrace, hangInfo.callStack)
    }

    func testNonFatalHangReceived_callsHangsReceiverAndChangesExistingHangReport() {
        let mockHangsReceiver = MockHangsReceiver()
        let settings = CrashlyticsHangsSettings()
        let mockIssueReporter = MockCrashlyticsIssueReporter()
        let wrapper = CrashlyticsHangsReceiverWrapper(
            hangsReceiver: mockHangsReceiver,
            settings: settings,
            issueReporter: mockIssueReporter
        )

        // Simulate that hangStarted was called earlier
        mockIssueReporter.reportHangStartedReturnValue = "/path/to/report"
        let hangStartedInfo = HangInfo.with(callStack: "stack", duringStartup: true, duration: .microseconds(120))
        wrapper.hangStarted(info: hangStartedInfo)

        let hangInfo = HangInfo.with(callStack: "stack2", duringStartup: false, duration: .microseconds(200))
        wrapper.nonFatalHangReceived(info: hangInfo)

        XCTAssertTrue(mockHangsReceiver.nonFatalHangReceivedCalled)
        XCTAssertEqual(mockHangsReceiver.nonFatalHangReceivedInfo?.duringStartup, false)
        XCTAssertEqual(mockHangsReceiver.nonFatalHangReceivedInfo?.callStack, "stack2")

        XCTAssertTrue(mockIssueReporter.changeExistingHangReportCalled)
        XCTAssertEqual(mockIssueReporter.changeExistingHangReportHangType, "ios_non_fatal_hang")
        XCTAssertEqual(mockIssueReporter.changeExistingHangReportStackTrace, hangInfo.callStack)
        XCTAssertEqual(mockIssueReporter.changeExistingHangReportReportPath, "/path/to/report")
    }

    func testNonFatalHangReceived_doesNotChangeExistingHangReportIfNoLastHangReport() {
        let mockHangsReceiver = MockHangsReceiver()
        let settings = CrashlyticsHangsSettings()
        let mockIssueReporter = MockCrashlyticsIssueReporter()
        let wrapper = CrashlyticsHangsReceiverWrapper(
            hangsReceiver: mockHangsReceiver,
            settings: settings,
            issueReporter: mockIssueReporter
        )

        let hangInfo = HangInfo.with(callStack: "stack", duringStartup: true, duration: .microseconds(200))
        wrapper.nonFatalHangReceived(info: hangInfo)

        XCTAssertTrue(mockHangsReceiver.nonFatalHangReceivedCalled)
        XCTAssertEqual(mockHangsReceiver.nonFatalHangReceivedInfo?.duringStartup, true)
        XCTAssertEqual(mockHangsReceiver.nonFatalHangReceivedInfo?.callStack, "stack")

        XCTAssertFalse(mockIssueReporter.changeExistingHangReportCalled)
    }

    func testFatalHangReceived_callsHangsReceiverAndDoesNotInteractWithIssueReporter() {
        let mockHangsReceiver = MockHangsReceiver()
        let settings = CrashlyticsHangsSettings()
        let mockIssueReporter = MockCrashlyticsIssueReporter()
        let wrapper = CrashlyticsHangsReceiverWrapper(
            hangsReceiver: mockHangsReceiver,
            settings: settings,
            issueReporter: mockIssueReporter
        )

        let hangInfo = HangInfo.with(callStack: "stack", duringStartup: false, duration: .microseconds(200))
        wrapper.fatalHangReceived(info: hangInfo)

        XCTAssertTrue(mockHangsReceiver.fatalHangReceivedCalled)
        XCTAssertEqual(mockHangsReceiver.fatalHangReceivedInfo?.duringStartup, hangInfo.duringStartup)
        XCTAssertEqual(mockHangsReceiver.fatalHangReceivedInfo?.callStack, hangInfo.callStack)

        XCTAssertFalse(mockIssueReporter.reportHangStartedCalled)
        XCTAssertFalse(mockIssueReporter.changeExistingHangReportCalled)
    }

    func testHangTypeFormatterIsUsedCorrectly() {
        let mockHangsReceiver = MockHangsReceiver()
        let customHangTypeFormatter: HangTypeFormatter = { fatal, startup in
            return "custom_\(fatal ? "fatal" : "nonfatal")_\(startup ? "startup" : "regular")"
        }
        let settings = CrashlyticsHangsSettings(hangTypeFormatter: customHangTypeFormatter)
        let mockIssueReporter = MockCrashlyticsIssueReporter()
        let wrapper = CrashlyticsHangsReceiverWrapper(
            hangsReceiver: mockHangsReceiver,
            settings: settings,
            issueReporter: mockIssueReporter
        )

        mockIssueReporter.reportHangStartedReturnValue = "/path/to/report"
        let hangStartedInfo = HangInfo.with(callStack: "stack", duringStartup: true, duration: .microseconds(100))
        wrapper.hangStarted(info: hangStartedInfo)

        XCTAssertTrue(mockIssueReporter.reportHangStartedCalled)
        let expectedHangTypeStarted = "custom_fatal_startup"
        XCTAssertEqual(mockIssueReporter.reportHangStartedHangType, expectedHangTypeStarted)

        let hangInfo = HangInfo.with(callStack: "stack2", duringStartup: true, duration: .microseconds(100))
        wrapper.nonFatalHangReceived(info: hangInfo)

        XCTAssertTrue(mockIssueReporter.changeExistingHangReportCalled)
        let expectedHangTypeReceived = "custom_nonfatal_startup"
        XCTAssertEqual(mockIssueReporter.changeExistingHangReportHangType, expectedHangTypeReceived)
    }
}


private class MockHangsReceiver: HangsReceiver {
    var fatalHangReceivedCalled = false
    var nonFatalHangReceivedCalled = false
    var hangStartedCalled = false

    var fatalHangReceivedInfo: HangInfo?
    var nonFatalHangReceivedInfo: HangInfo?
    var hangStartedInfo: HangInfo?

    func fatalHangReceived(info: HangInfo) {
        fatalHangReceivedCalled = true
        fatalHangReceivedInfo = info
    }

    func nonFatalHangReceived(info: HangInfo) {
        nonFatalHangReceivedCalled = true
        nonFatalHangReceivedInfo = info
    }

    func hangStarted(info: HangInfo) {
        hangStartedCalled = true
        hangStartedInfo = info
    }
}

private class MockCrashlyticsIssueReporter: CrashlyticsIssueReporting {

    var fatalHangsAsCrashes: Bool = false
    var firebaseHangReason: String = "reason"


    var reportHangStartedCalled = false
    var reportHangStartedHangType: String?
    var reportHangStartedStackTrace: String?
    var reportHangStartedReturnValue: String = ""
    var reportHangStartedQueueLabel: String?

    var changeExistingHangReportCalled = false
    var changeExistingHangReportHangType: String?
    var changeExistingHangReportStackTrace: String?
    var changeExistingHangReportReportPath: String?
    var changeExistingHangReportQueueLabel: String?

    func reportHangStarted(withType hangType: String, stackTrace: String) -> String {
        reportHangStartedCalled = true
        reportHangStartedQueueLabel = currentQueueLabel
        reportHangStartedHangType = hangType
        reportHangStartedStackTrace = stackTrace
        return reportHangStartedReturnValue
    }

    func changeExistingHangReport(toType hangType: String, stackTrace: String, reportPath: String) {
        changeExistingHangReportCalled = true
        changeExistingHangReportQueueLabel = currentQueueLabel
        changeExistingHangReportHangType = hangType
        changeExistingHangReportStackTrace = stackTrace
        changeExistingHangReportReportPath = reportPath
    }

    private var currentQueueLabel: String {
        String(cString: __dispatch_queue_get_label(nil))
    }
}
