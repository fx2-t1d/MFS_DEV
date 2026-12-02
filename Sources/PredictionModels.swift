import Foundation

/// Descartes1: the latest reading plus the dose formula's food effect (read as mg/dl of rise per minute)
/// and the insulin from past doses lowering glucose by units x sensitivity along the insulin action curve.
/// A draft. Its factors are fixed values from the dose formula and the insulin profile, not fitted to data.
struct Descartes1PredictionModel: PredictionModel {
    var id = "descartes1"
    var name = "Descartes1"
    var formula: DoseFormula
    /// mg/dl per unit from the insulin profile; nil means insulin has no effect in this model.
    var sensitivityMgdlPerUnit: Double?
    var insulin = InsulinActionModel()

    func predict(context: ForecastContext, horizon: TimeInterval, step: TimeInterval) throws -> [PredictionSeries] {
        var forecaster = GlucoseForecaster()
        forecaster.foodInfluence = RiseInfluence.formula(formula, foods: context.foods)
        if let sensitivity = sensitivityMgdlPerUnit, sensitivity > 0 {
            forecaster.doseInfluence = InsulinFallInfluence(doses: context.doses, sensitivityMgdlPerUnit: sensitivity, model: insulin)
        }
        let points = forecaster.points(context: context, horizon: horizon, step: step)
            .map { PredictionPoint(date: $0.date, milligramsPerDeciliter: $0.milligramsPerDeciliter) }
        guard !points.isEmpty else { throw PredictionError.noReadings }
        return [PredictionSeries(name: name, points: points)]
    }

    var parameters: [PredictionParameter] {
        let number = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(0...2))
        func minutes(_ value: Double) -> String { "\(value.formatted(number)) min" }
        return [
            .init(name: "Fast peak (carbs)", value: minutes(formula.fastPeakMinutes)),
            .init(name: "Slow center (protein)", value: minutes(formula.slowCenterMinutes)),
            .init(name: "Fat smear", value: "\(formula.smearMinutesPerGramFat.formatted(number)) min per g"),
            .init(name: "Fast amplitude", value: formula.fastAmplitude.formatted(number)),
            .init(name: "Slow amplitude", value: formula.slowAmplitude.formatted(number)),
            .init(name: "Scale", value: formula.scale.formatted(number)),
            .init(name: "Offset", value: formula.offset.formatted(number)),
            .init(name: "Sensitivity", value: sensitivityMgdlPerUnit.map { "\($0.formatted(number)) mg/dl per u" } ?? "not set"),
            .init(name: "Insulin action", value: "\(Int(insulin.actionDuration / 3600)) h, peak \(Int(insulin.peakActivityTime / 60)) min"),
        ]
    }

    var parametersNote: String? {
        "Draft. These come from Manage > Dose formula and your insulin profile and do not adapt yet. Fiber is not subtracted."
    }
}

extension RiseInfluence {
    /// The dose formula's curve for each food, starting at the food's time.
    static func formula(_ formula: DoseFormula, foods: [FoodEvent]) -> RiseInfluence {
        RiseInfluence(events: foods.map { food in
            let perMinute = formula.curve(carbohydrate: food.carbohydrates ?? 0, protein: food.protein ?? 0, fat: food.fat ?? 0)
                .map { max($0 - formula.offset, 0) }
            return Event(start: food.time, cumulative: running(perMinute))
        })
    }
}

extension PredictionModelRegistry {
    /// The models offered in Evaluate > Predictions: Flat, Descartes1, and oref0 and oref1 where JavaScript is available.
    static func standard(formula: DoseFormula, profile: ProfileSegment?) -> PredictionModelRegistry {
        var models: [PredictionModel] = [
            ForecasterPredictionModel(id: "flat", name: "Flat"),
            Descartes1PredictionModel(formula: formula, sensitivityMgdlPerUnit: profile?.sensitivityMgdlPerUnit),
        ]
        #if canImport(JavaScriptCore)
        let wire = profile.flatMap { segment -> PredictionWire.Request.Profile? in
            guard let ratio = segment.carbRatioGramsPerUnit, let target = segment.targetMgdl else { return nil }
            return .init(isf: segment.sensitivityMgdlPerUnit, carbRatio: ratio, basal: segment.basalUnitsPerHour,
                         target: target, dia: InsulinActionModel().actionDuration / 3600)
        }
        let number = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(0...2))
        let settings: [PredictionParameter] = wire.map { [
            .init(name: "Sensitivity", value: "\($0.isf.formatted(number)) mg/dl per u"),
            .init(name: "Carb ratio", value: "\($0.carbRatio.formatted(number)) c per u"),
            .init(name: "Basal", value: "\($0.basal.formatted(number)) u/h"),
            .init(name: "Target", value: "\($0.target.formatted(number)) mg/dl"),
            .init(name: "Insulin action", value: "\($0.dia.formatted(number)) h"),
        ] } ?? [.init(name: "Insulin profile", value: "needs carb ratio and target")]
        for (id, name, detail) in [("oref0", "Oref0", "oref0 determine-basal predictions."),
                                   ("oref1", "Oref1", "oref1: same, with UAM and SMB settings on.")] {
            models.append(ScriptPredictionModel(
                id: id, name: name, transport: JavaScriptPredictionTransport(source: OrefBundle.source(variant: id)),
                profile: wire, settings: settings,
                note: "\(detail) Values come from the main insulin profile. Only the predicted curves are used; no suggestion is acted on. Boluses only, no temp basal history."))
        }
        #endif
        return PredictionModelRegistry(models: models)
    }
}
