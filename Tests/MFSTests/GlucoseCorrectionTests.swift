import XCTest
@testable import MFS

final class GlucoseCorrectionTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func cgm(_ values: [Double]) -> [GlucoseReading] {
        values.enumerated().map { GlucoseReading(date: t0.addingTimeInterval(Double($0.offset) * 300), milligramsPerDeciliter: $0.element) }
    }

    func testWeightRunsOneToZeroWithFlatEnds() {
        XCTAssertEqual(GlucoseCorrection.weight(minutesSince: 0), 1, accuracy: 1e-9)
        XCTAssertEqual(GlucoseCorrection.weight(minutesSince: 10), 0.5, accuracy: 1e-9)
        XCTAssertEqual(GlucoseCorrection.weight(minutesSince: 20), 0)
        XCTAssertEqual(GlucoseCorrection.weight(minutesSince: -1), 0)
        XCTAssertGreaterThan(GlucoseCorrection.weight(minutesSince: 0.1), 0.9999)
    }

    func testReadingsBeforeAFingerstickAreUntouchedAndLaterOnesFade() {
        let sensor = cgm([100, 100, 100, 100, 100, 100, 100, 100])
        let finger = ManualGlucose(date: t0.addingTimeInterval(600), milligramsPerDeciliter: 130)
        let out = GlucoseCorrection.corrected(cgm: sensor, manual: [finger])
        XCTAssertEqual(out[0].milligramsPerDeciliter, 100)
        XCTAssertEqual(out[1].milligramsPerDeciliter, 100)
        XCTAssertEqual(out[2].milligramsPerDeciliter, 130, accuracy: 1e-9)
        XCTAssertGreaterThan(out[3].milligramsPerDeciliter, out[4].milligramsPerDeciliter)
        XCTAssertGreaterThan(out[3].milligramsPerDeciliter, 100)
        XCTAssertEqual(out[6].milligramsPerDeciliter, 100, accuracy: 1e-9)
        XCTAssertEqual(sensor[2].milligramsPerDeciliter, 100)
    }

    func testOffsetUsesInterpolatedSensorValueBetweenReadings() {
        let sensor = cgm([100, 120])
        let finger = ManualGlucose(date: t0.addingTimeInterval(150), milligramsPerDeciliter: 130)
        XCTAssertEqual(GlucoseCorrection.sensorValue(at: finger.date, in: sensor)!, 110, accuracy: 1e-9)
        let withManual = GlucoseCorrection.withManual(corrected: GlucoseCorrection.corrected(cgm: sensor, manual: [finger]), manual: [finger])
        XCTAssertEqual(withManual.map(\.milligramsPerDeciliter).count, 3)
        XCTAssertEqual(withManual[1].milligramsPerDeciliter, 130)
    }

    func testNoCorrectionWhenSensorIsFarAway() {
        let sensor = cgm([100])
        let finger = ManualGlucose(date: t0.addingTimeInterval(3 * 3600), milligramsPerDeciliter: 150)
        XCTAssertNil(GlucoseCorrection.sensorValue(at: finger.date, in: sensor))
        XCTAssertEqual(GlucoseCorrection.corrected(cgm: sensor, manual: [finger]), sensor)
    }

    func testNewerFingerstickReplacesOlderInsteadOfStacking() {
        let sensor = cgm([100, 100, 100, 100])
        let first = ManualGlucose(date: t0, milligramsPerDeciliter: 120)
        let second = ManualGlucose(date: t0.addingTimeInterval(600), milligramsPerDeciliter: 110)
        let out = GlucoseCorrection.corrected(cgm: sensor, manual: [first, second])
        XCTAssertEqual(out[2].milligramsPerDeciliter, 110, accuracy: 1e-9)
    }

    func testFeedAddsAndRemovesFingersticksWithoutChangingSensorHistory() {
        let feed = GlucoseFeed(store: nil, manualStore: nil)
        feed.merge(cgm([100, 100, 100]))
        XCTAssertNil(feed.addManual(milligramsPerDeciliter: 5, at: t0))
        let entry = feed.addManual(milligramsPerDeciliter: 140, at: t0.addingTimeInterval(300))!
        XCTAssertEqual(feed.latest?.date, feed.readings.last?.date)
        XCTAssertGreaterThan(feed.readings.last!.milligramsPerDeciliter, 100)
        XCTAssertEqual(feed.withManual.first { $0.date == entry.date }?.milligramsPerDeciliter, 140)
        XCTAssertEqual(feed.sensorReadings.map(\.milligramsPerDeciliter), [100, 100, 100])
        feed.removeManual(id: entry.id)
        XCTAssertEqual(feed.readings.map(\.milligramsPerDeciliter), [100, 100, 100])
        XCTAssertTrue(feed.manual.isEmpty)
    }

    func testFingerstickIsNewestWhenTakenAfterTheLastReading() {
        let feed = GlucoseFeed(store: nil, manualStore: nil)
        feed.merge(cgm([100, 100]))
        feed.addManual(milligramsPerDeciliter: 150, at: t0.addingTimeInterval(420))
        XCTAssertEqual(feed.latest?.milligramsPerDeciliter, 150)
    }
}
