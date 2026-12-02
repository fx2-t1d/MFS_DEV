import Foundation

enum ChartGridMode: String, Codable, CaseIterable, Identifiable {
    case none, horizontal, vertical, both
    var id: String { rawValue }
    var title: String {
        switch self {
        case .none: return "None"
        case .horizontal: return "Horizontal"
        case .vertical: return "Vertical"
        case .both: return "Both"
        }
    }
    var showsHorizontal: Bool { self == .horizontal || self == .both }
    var showsVertical: Bool { self == .vertical || self == .both }
}

/// Per-screen chart settings. Defaults live here only.
struct ChartAppearance: Codable, Equatable {
    static let maxFutureHours = 6.0

    var futureHours: Double = 2 { didSet { futureHours = Self.clamp(futureHours, 0, Self.maxFutureHours) } }
    var gridMode: ChartGridMode = .horizontal
    var gridOpacity: Double = 0.25 { didSet { gridOpacity = Self.clamp(gridOpacity, 0, 1) } }
    /// Glucose axis bounds and tick step in mg/dl.
    var yMin: Double = 40
    var yMax: Double = 300
    var yStep: Double = 50
    var showNowMarker = true

    static func clamp(_ v: Double, _ lo: Double, _ hi: Double) -> Double { min(max(v, lo), hi) }

    /// Tick values from yMin by yStep, always including the top.
    var yTicks: [Double] {
        let step = max(yStep, 1)
        var ticks = Array(stride(from: yMin, through: yMax, by: step))
        if let last = ticks.last, last < yMax { ticks.append(yMax) }
        return ticks
    }

    var yDomain: ClosedRange<Double> { yMin...max(yMax, yMin + 10) }
}

enum ChartScreen: String { case manage, evaluate }

@MainActor
final class ChartAppearanceStore: ObservableObject {
    static let shared = ChartAppearanceStore()

    @Published var manage: ChartAppearance { didSet { save(manage, .manage) } }
    @Published var evaluate: ChartAppearance { didSet { save(evaluate, .evaluate) } }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        manage = Self.load(defaults, .manage)
        evaluate = Self.load(defaults, .evaluate)
    }

    private static func key(_ s: ChartScreen) -> String { "MFS.ChartAppearance.\(s.rawValue)" }

    private static func load(_ d: UserDefaults, _ s: ChartScreen) -> ChartAppearance {
        d.data(forKey: key(s)).flatMap { try? JSONDecoder().decode(ChartAppearance.self, from: $0) } ?? ChartAppearance()
    }

    private func save(_ a: ChartAppearance, _ s: ChartScreen) {
        defaults.set(try? JSONEncoder().encode(a), forKey: Self.key(s))
    }
}

/// Time axis labels: a day letter at midnight, hours otherwise, minutes when zoomed in.
enum ChartAxisLabels {
    static let dayLetters = ["Su", "M", "T", "W", "Th", "F", "Sa"] // Calendar weekday 1...7

    static func label(for date: Date, visibleHours: Double, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.weekday, .hour, .minute], from: date)
        let hour = c.hour ?? 0, minute = c.minute ?? 0
        if hour == 0 && minute == 0 { return dayLetters[((c.weekday ?? 1) - 1) % 7] }
        if visibleHours <= 2 { return String(format: "%d:%02d", hour, minute) }
        return "\(hour)"
    }

    /// Hours between major ticks for the visible span.
    static func tickHours(visibleHours: Double) -> Int {
        switch visibleHours {
        case ...8: return 1
        case ...14: return 2
        case ...30: return 3
        case ...80: return 12
        default: return 24
        }
    }
}

/// Aligns a secondary axis to the primary axis's tick count so gridlines coincide.
enum DualAxis {
    static func snappedMax(min: Double, step: Double, intervals: Int) -> Double {
        min + step * Double(intervals)
    }

    /// A "nice" step so `intervals` steps cover [lo, hi].
    static func niceStep(lo: Double, hi: Double, intervals: Int) -> Double {
        let raw = Swift.max(hi - lo, 1) / Double(Swift.max(intervals, 1))
        let mag = pow(10, floor(log10(raw)))
        for m in [1.0, 2, 2.5, 5, 10] where m * mag >= raw { return m * mag }
        return 10 * mag
    }
}

/// Splits a time-ordered series wherever the gap between neighbours exceeds `maxGap`, so the chart
/// draws separate segments instead of a line across missing data.
enum ChartGaps {
    static let maxGap: TimeInterval = 30 * 60

    /// Segment number for each date; it increases after every gap larger than `maxGap`.
    /// With `paired`, points come as (start, end) spans and only the gap from one span's end to the next start counts.
    static func segmentIDs(_ dates: [Date], maxGap: TimeInterval = ChartGaps.maxGap, paired: Bool = false) -> [Int] {
        var id = 0
        var result: [Int] = []
        for (index, date) in dates.enumerated() {
            if paired && index % 2 == 1 { result.append(id); continue }
            if index > 0, date.timeIntervalSince(dates[index - 1]) > maxGap { id += 1 }
            result.append(id)
        }
        return result
    }
}
