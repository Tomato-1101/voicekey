import Speech
import XCTest
@testable import voicekey

@available(macOS 26.0, *)
final class SpeechReportingOptionsTests: XCTestCase {

    func testFastResultsRetainVolatileResults() {
        let options = SpeechRecognizer.reportingOptions(prefersFastResults: true)
        XCTAssertEqual(options, [.volatileResults, .fastResults])
    }

    func testDisablingFastResultsRetainsVolatileResults() {
        let options = SpeechRecognizer.reportingOptions(prefersFastResults: false)
        XCTAssertEqual(options, [.volatileResults])
    }

    func testLocalDictationDisablesFastResults() {
        XCTAssertFalse(LocalSpeechTranscriber.prefersFastResults)
    }
}
