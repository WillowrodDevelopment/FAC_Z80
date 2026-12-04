import XCTest
@testable import FAC_Z80

/// CA-09: the emulation counters are published to observers at a UI rate, not
/// at frame rate.
final class CounterPublishingTests: XCTestCase {

    func testPublishingCopiesTheCounters() {
        let controller = Z80Controller()
        controller.frameCount = 1_234
        controller.lastSecondValue = 50

        MainActor.assumeIsolated {
            controller.publishCounters()
        }

        XCTAssertEqual(controller.publishedFrameCount, 1_234)
        XCTAssertEqual(controller.publishedFPS, 50)
    }

    func testPublishedCountersOnlyMoveWhenPublishRuns() {
        let controller = Z80Controller()
        controller.frameCount = 10
        MainActor.assumeIsolated { controller.publishCounters() }
        XCTAssertEqual(controller.publishedFrameCount, 10)

        // The raw counter can advance all it likes between publishes.
        for _ in 0..<100 { controller.frameCount += 1 }
        XCTAssertEqual(controller.publishedFrameCount, 10)
    }

    func testDestinationRateIsAtMostTenHertz() {
        XCTAssertLessThanOrEqual(Z80Controller.publishHz, 10)
        XCTAssertGreaterThan(Z80Controller.publishHz, 0)
    }
}
