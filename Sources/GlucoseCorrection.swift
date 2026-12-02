import Foundation

/// A fingerstick the user typed in. Kept apart from the sensor history, which is never altered.
struct ManualGlucose: Equatable, Identifiable, Codable {
    let id: UUID
    let date: Date
    let milligramsPerDeciliter: Double

    init(id: UUID = UUID(), date: Date, milligramsPerDeciliter: Double) {
        self.id = id
        self.date = date
        self.milligramsPerDeciliter = milligramsPerDeciliter
    }

    var reading: GlucoseReading { GlucoseReading(date: date, milligramsPerDeciliter: milligramsPerDeciliter) }

    static let validRange: ClosedRange<Double> = 20...600
}

/// Pulls sensor readings toward a fingerstick and lets them relax back to the sensor.
/// At the fingerstick the corrected value equals the finger value; the difference fades to zero over `fadeMinutes`
/// along a smootherstep curve, so the line has no kink where the fade starts or ends. Readings before the fingerstick are untouched.
enum GlucoseCorrection {
    static let fadeMinutes = 20.0
    /// How far from a fingerstick a sensor reading may be and still serve as its comparison.
    static let nearestLimit: TimeInterval = 10 * 60
    static let interpolationLimit: TimeInterval = 30 * 60

    /// 1 at the fingerstick, 0 at `fadeMinutes` and after; slope and curvature are zero at both ends.
    static func weight(minutesSince minutes: Double, fadeMinutes: Double = fadeMinutes) -> Double {
        guard minutes >= 0, minutes < fadeMinutes else { return 0 }
        let s = minutes / fadeMinutes
        return 1 - (s * s * s * (s * (s * 6 - 15) + 10))
    }

    /// The sensor's value at `date`: exact, interpolated between neighbours, or the closest reading within `nearestLimit`.
    static func sensorValue(at date: Date, in cgm: [GlucoseReading]) -> Double? {
        let before = cgm.last { $0.date <= date }
        let after = cgm.first { $0.date >= date }
        if let before, before.date == date { return before.milligramsPerDeciliter }
        if let before, let after, after.date.timeIntervalSince(before.date) <= interpolationLimit {
            let span = after.date.timeIntervalSince(before.date)
            let t = date.timeIntervalSince(before.date) / span
            return before.milligramsPerDeciliter + (after.milligramsPerDeciliter - before.milligramsPerDeciliter) * t
        }
        let nearest = [before, after].compactMap { $0 }.min { abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date)) }
        guard let nearest, abs(nearest.date.timeIntervalSince(date)) <= nearestLimit else { return nil }
        return nearest.milligramsPerDeciliter
    }

    /// Sensor readings with the fingersticks' corrections applied. `cgm` must be sorted by date.
    /// Each offset is measured against the raw sensor, so close fingersticks do not stack; the newest one in force wins.
    static func corrected(cgm: [GlucoseReading], manual: [ManualGlucose], fadeMinutes: Double = fadeMinutes) -> [GlucoseReading] {
        let offsets: [(date: Date, offset: Double)] = manual.sorted { $0.date < $1.date }.compactMap { m in
            sensorValue(at: m.date, in: cgm).map { (m.date, m.milligramsPerDeciliter - $0) }
        }
        guard !offsets.isEmpty else { return cgm }
        return cgm.map { reading in
            guard let active = offsets.last(where: { $0.date <= reading.date }) else { return reading }
            let w = weight(minutesSince: reading.date.timeIntervalSince(active.date) / 60, fadeMinutes: fadeMinutes)
            guard w > 0 else { return reading }
            return GlucoseReading(date: reading.date, milligramsPerDeciliter: reading.milligramsPerDeciliter + active.offset * w)
        }
    }

    /// Corrected sensor readings plus the fingersticks themselves, for models and the dose recommendation.
    /// A fingerstick replaces a sensor reading with exactly the same time.
    static func withManual(corrected: [GlucoseReading], manual: [ManualGlucose]) -> [GlucoseReading] {
        let times = Set(manual.map(\.date))
        return (corrected.filter { !times.contains($0.date) } + manual.map(\.reading)).sorted { $0.date < $1.date }
    }
}
