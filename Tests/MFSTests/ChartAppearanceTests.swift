import XCTest
@testable import MFS

final class ChartAppearanceTests: XCTestCase {
    func testFutureMarginClampedToSixHours() {
        var a = ChartAppearance()
        a.futureHours = 9
        XCTAssertEqual(a.futureHours, 6)
        a.futureHours = -1
        XCTAssertEqual(a.futureHours, 0)
    }

    func testYTicksIncludeTop() {
        var a = ChartAppearance()
        a.yMin = 50; a.yMax = 150; a.yStep = 10
        XCTAssertEqual(a.yTicks.count, 11)
        XCTAssertEqual(a.yTicks.last, 150)
    }

    func testAxisLabels() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let midnight = Date(timeIntervalSince1970: 1_699_920_000) // Tue 14 Nov 2023 00:00 UTC
        XCTAssertEqual(ChartAxisLabels.label(for: midnight, visibleHours: 6, calendar: cal), "T")
        let nine = midnight.addingTimeInterval(9 * 3600)
        XCTAssertEqual(ChartAxisLabels.label(for: nine, visibleHours: 6, calendar: cal), "9")
        XCTAssertEqual(ChartAxisLabels.label(for: nine.addingTimeInterval(1800), visibleHours: 1, calendar: cal), "9:30")
    }

    func testDualAxisSnaps() {
        XCTAssertEqual(DualAxis.snappedMax(min: 50, step: 10, intervals: 10), 150)
        XCTAssertEqual(DualAxis.niceStep(lo: 50, hi: 150, intervals: 10), 10)
    }

    func testGapsSplitSegments() {
        let t = Date(timeIntervalSince1970: 0)
        let dates = [0, 5, 10, 50, 55].map { t.addingTimeInterval(Double($0) * 60) }
        XCTAssertEqual(ChartGaps.segmentIDs(dates), [0, 0, 0, 1, 1])
        XCTAssertEqual(ChartGaps.segmentIDs(dates.prefix(3).map { $0 }), [0, 0, 0])
    }

    func testPairedSpansKeepLongDeliveriesConnected() {
        let t = Date(timeIntervalSince1970: 0)
        let dates = [0, 60, 70, 130, 200, 260].map { t.addingTimeInterval(Double($0) * 60) }
        XCTAssertEqual(ChartGaps.segmentIDs(dates, paired: true), [0, 0, 0, 0, 1, 1])
    }
}
