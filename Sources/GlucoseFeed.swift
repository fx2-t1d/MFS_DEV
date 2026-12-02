import Foundation

/// Glucose readings shown by the UI, fed by whichever CGM host is active.
/// Every reading is kept on the device across launches and new builds.
///
/// `readings` are the sensor readings with fingerstick corrections applied (see `GlucoseCorrection`); the sensor history on disk is
/// never altered. Fingersticks are kept separately and appear in `manual`, `withManual` and `latest`.
final class GlucoseFeed: ObservableObject {
    @Published private(set) var readings: [GlucoseReading]
    @Published private(set) var manual: [ManualGlucose]
    private var raw: [GlucoseReading]
    private let store: HistoryStore<GlucoseReading>?
    private let manualStore: HistoryStore<ManualGlucose>?

    init(store: HistoryStore<GlucoseReading>? = HistoryStore(filename: "glucose-history.json"),
         manualStore: HistoryStore<ManualGlucose>? = HistoryStore(filename: "manual-glucose-history.json")) {
        self.store = store
        self.manualStore = manualStore
        let loaded = (store?.load() ?? []).sorted { $0.date < $1.date }
        let fingersticks = (manualStore?.load() ?? []).sorted { $0.date < $1.date }
        raw = loaded
        manual = fingersticks
        readings = GlucoseCorrection.corrected(cgm: loaded, manual: fingersticks)
    }

    /// Sensor readings as the sensor reported them.
    var sensorReadings: [GlucoseReading] { raw }

    /// Corrected sensor readings with the fingersticks included, for models and dosing.
    var withManual: [GlucoseReading] { GlucoseCorrection.withManual(corrected: readings, manual: manual) }

    /// The newest glucose, whether from the sensor or a fingerstick.
    var latest: GlucoseReading? { withManual.last }

    func merge(_ new: [GlucoseReading]) {
        let known = Set(raw.map(\.date))
        let added = new.filter { !known.contains($0.date) }
        guard !added.isEmpty else { return }
        raw = (raw + added).sorted { $0.date < $1.date }
        store?.save(raw)
        recompute()
    }

    @discardableResult
    func addManual(milligramsPerDeciliter: Double, at date: Date) -> ManualGlucose? {
        guard ManualGlucose.validRange.contains(milligramsPerDeciliter) else { return nil }
        let entry = ManualGlucose(date: date, milligramsPerDeciliter: milligramsPerDeciliter)
        manual = (manual + [entry]).sorted { $0.date < $1.date }
        manualStore?.save(manual)
        recompute()
        return entry
    }

    func removeManual(id: UUID) {
        guard manual.contains(where: { $0.id == id }) else { return }
        manual.removeAll { $0.id == id }
        manualStore?.save(manual)
        recompute()
    }

    private func recompute() {
        readings = GlucoseCorrection.corrected(cgm: raw, manual: manual)
    }
}
