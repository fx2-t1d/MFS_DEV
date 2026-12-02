import XCTest
@testable import MFS

final class PredictionModelsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func readings(_ mgdl: Double = 120) -> [GlucoseReading] {
        (0...24).map { GlucoseReading(date: now.addingTimeInterval(Double($0 - 24) * 300), milligramsPerDeciliter: mgdl) }
    }

    private func last(_ series: [PredictionSeries]) -> Double { series[0].points.last!.milligramsPerDeciliter }

    func testDescartes1FoodRaisesAndInsulinLowers() throws {
        let model = Descartes1PredictionModel(formula: DoseFormula(), sensitivityMgdlPerUnit: 50)
        let food = FoodEvent(time: now, carbohydrates: 40, protein: 10, fat: 5)
        let flat = try model.predict(context: ForecastContext(readings: readings()), horizon: 7200, step: 300)
        let meal = try model.predict(context: ForecastContext(readings: readings(), foods: [food]), horizon: 7200, step: 300)
        let dosed = try model.predict(context: ForecastContext(readings: readings(), doses: [DoseEvent(time: now, units: 2)]),
                                      horizon: 7200, step: 300)
        XCTAssertEqual(last(flat), 120, accuracy: 0.001)
        XCTAssertGreaterThan(last(meal), 120)
        XCTAssertLessThan(last(dosed), 120)
    }

    func testDescartes1ShowsItsParameters() {
        let model = Descartes1PredictionModel(formula: DoseFormula(), sensitivityMgdlPerUnit: nil)
        XCTAssertEqual(model.parameters.first { $0.name == "Sensitivity" }?.value, "not set")
        XCTAssertNotNil(model.parametersNote)
    }

    func testStandardRegistryOffersTheMinimumSet() {
        let segment = ProfileSegment(startMinute: 0, basalUnitsPerHour: 1, sensitivityMgdlPerUnit: 50, carbRatioGramsPerUnit: 10, targetMgdl: 100)
        let ids = PredictionModelRegistry.standard(formula: DoseFormula(), profile: segment).models.map(\.id)
        XCTAssertTrue(ids.contains("flat"))
        XCTAssertTrue(ids.contains("descartes1"))
        #if canImport(JavaScriptCore)
        XCTAssertTrue(ids.contains("oref0"))
        XCTAssertTrue(ids.contains("oref1"))
        #endif
    }

    #if canImport(JavaScriptCore)
    func testOrefPredictsFromTheBundledScript() throws {
        let segment = ProfileSegment(startMinute: 0, basalUnitsPerHour: 1, sensitivityMgdlPerUnit: 50, carbRatioGramsPerUnit: 10, targetMgdl: 100)
        let registry = PredictionModelRegistry.standard(formula: DoseFormula(), profile: segment)
        for id in ["oref0", "oref1"] {
            let model = try XCTUnwrap(registry.model(id: id))
            let series = try model.predict(context: ForecastContext(readings: readings(130)), horizon: 7200, step: 300)
            XCTAssertFalse(series.isEmpty, id)
            XCTAssertTrue(series.allSatisfy { $0.points.allSatisfy { $0.date > now && $0.milligramsPerDeciliter.isFinite } }, id)
        }
    }

    func testOrefNeedsCarbRatioAndTarget() {
        let segment = ProfileSegment(startMinute: 0, basalUnitsPerHour: 1, sensitivityMgdlPerUnit: 50)
        let model = PredictionModelRegistry.standard(formula: DoseFormula(), profile: segment).model(id: "oref0")
        XCTAssertThrowsError(try model?.predict(context: ForecastContext(readings: readings()), horizon: 7200, step: 300))
    }
    #endif
}
