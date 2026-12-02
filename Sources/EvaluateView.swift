import SwiftUI
import Charts
import SwiftData

/// One thing that can be overlaid on the Evaluate chart.
enum EvaluateSeries: String, CaseIterable, Identifiable {
    case glucose, insulinOnBoard, bolus, basal, heartRate, heartRateVariability, sleep

    var id: String { rawValue }

    var label: String {
        switch self {
        case .glucose: return "Glucose"
        case .insulinOnBoard: return "Insulin on board"
        case .bolus: return "Bolus"
        case .basal: return "Basal"
        case .heartRate: return "Heart rate"
        case .heartRateVariability: return "Heart rate variability"
        case .sleep: return "Sleep"
        }
    }

    var units: String {
        switch self {
        case .glucose: return "mg/dl"
        case .insulinOnBoard, .bolus: return "u"
        case .basal: return "u/h"
        case .heartRate: return "bpm"
        case .heartRateVariability: return "ms"
        case .sleep: return "min"
        }
    }

    var color: Color {
        switch self {
        case .glucose: return .blue
        case .insulinOnBoard: return .purple
        case .bolus: return .pink
        case .basal: return .teal
        case .heartRate: return .red
        case .heartRateVariability: return .orange
        case .sleep: return .indigo
        }
    }

    var metric: BiometricMetric? {
        switch self {
        case .heartRate: return .heartRate
        case .heartRateVariability: return .heartRateVariability
        case .sleep: return .sleepDuration
        default: return nil
        }
    }

    static let insulinParts: [EvaluateSeries] = [.insulinOnBoard, .bolus, .basal]
    static let biometrics: [EvaluateSeries] = [.heartRate, .heartRateVariability, .sleep]
}

/// Reads recent biometrics from Apple Health for display. Read-only; nothing is sent anywhere.
@MainActor
final class EvaluateBiometrics: ObservableObject {
    @Published private(set) var samples: [BiometricMetric: [BiometricSample]] = [:]
    @Published private(set) var message: String?

    func load() async {
        do {
            let batch = try await HealthBiometricReader().read(kinds: Set(HealthDataKind.allCases), state: BiometricSyncState())
            samples = Dictionary(grouping: batch.samples, by: \.metric).mapValues { $0.sorted { $0.time < $1.time } }
            message = batch.samples.isEmpty ? "No biometric data from Apple Health yet. Connect Apple Health under Service connections." : nil
        } catch {
            message = "Apple Health data is unavailable: \(error.localizedDescription)"
        }
    }
}

/// Glucose on the primary (right) axis in mg/dl, plus one optional secondary series on the left axis.
/// The secondary axis uses the same number of intervals, so the gridlines line up.
struct EvaluateView: View {
    @EnvironmentObject private var feed: GlucoseFeed
    @EnvironmentObject private var actions: DeviceActions
    @EnvironmentObject private var formulaStore: DoseFormulaStore
    @EnvironmentObject private var profileStore: InsulinProfileStore
    @Query private var loggedMeals: [FoodEntry]
    @StateObject private var biometrics = EvaluateBiometrics()
    @ObservedObject private var appearanceStore = ChartAppearanceStore.shared
    @State private var showGlucose = true
    @State private var secondary: EvaluateSeries?
    @State private var hours = 24
    @State private var scrollPosition = Date()
    @State private var pinchBase: Double?

    private static let rangeHours = [6, 12, 24, 72, 168]

    private var appearance: ChartAppearance { appearanceStore.evaluate }
    private static let historyHours = 168.0
    private var visibleSeconds: TimeInterval { TimeInterval(hours) * 3600 }

    /// All history plus the future margin; the chart scrolls through it.
    private var domain: ClosedRange<Date> {
        let now = Date()
        return now.addingTimeInterval(-Self.historyHours * 3600)...now.addingTimeInterval(appearance.futureHours * 3600)
    }

    private var latestPosition: Date { Date().addingTimeInterval(appearance.futureHours * 3600 - visibleSeconds) }

    /// Glucose plus the logged meals and delivered boluses, for the models to use.
    private var predictionContext: ForecastContext {
        ForecastContext(
            readings: feed.withManual,
            foods: loggedMeals.map { FoodEvent(time: $0.mealTime, carbohydrates: $0.carbs, protein: $0.protein, fat: $0.fat) },
            doses: actions.insulinDoses.filter { $0.kind == .bolus }.map { DoseEvent(time: $0.start, units: $0.units) })
    }

    private var latestGlucose: GlucoseReading? { feed.latest }

    private func points(for series: EvaluateSeries) -> [(date: Date, value: Double)] {
        switch series {
        case .glucose:
            return feed.readings.map { ($0.date, $0.milligramsPerDeciliter) }
        case .insulinOnBoard:
            let doses = actions.insulinDoses
            return doses.isEmpty ? [] : InsulinOnBoard.timeline(doses: doses, from: domain.lowerBound, to: domain.upperBound)
                .map { ($0.date, $0.units) }
        case .bolus:
            return actions.insulinDoses.filter { $0.kind == .bolus }.map { ($0.start, $0.units) }
        case .basal:
            return actions.insulinDoses.filter { $0.kind == .basal }.flatMap { [($0.start, $0.amount), ($0.end, $0.amount)] }
        case .heartRate, .heartRateVariability, .sleep:
            return (series.metric.flatMap { biometrics.samples[$0] } ?? []).map { ($0.time, $0.value) }
        }
    }

    private func visible(_ series: EvaluateSeries) -> [(date: Date, value: Double)] {
        points(for: series).filter { domain.contains($0.date) }
    }

    /// Secondary axis: a nice step and a start so the same number of intervals as the glucose axis covers the data.
    private func secondaryAxis(_ series: EvaluateSeries) -> (min: Double, step: Double, intervals: Int)? {
        let values = visible(series).map(\.value)
        guard let low = values.min(), let high = values.max() else { return nil }
        let intervals = max(appearance.yTicks.count - 1, 1)
        let step = DualAxis.niceStep(lo: low, hi: high, intervals: intervals)
        return ((low / step).rounded(.down) * step, step, intervals)
    }

    /// Maps a secondary value onto the glucose axis so one set of gridlines serves both.
    private func onPrimary(_ value: Double, _ axis: (min: Double, step: Double, intervals: Int)) -> Double {
        let top = DualAxis.snappedMax(min: axis.min, step: axis.step, intervals: axis.intervals)
        return appearance.yMin + (value - axis.min) / max(top - axis.min, .leastNonzeroMagnitude) * (appearance.yMax - appearance.yMin)
    }

    var body: some View {
        List {
            Section("Chart") {
                header
                chart
                Text("Right axis: glucose in mg/dl. Left axis: the checked measurement.")
                    .font(.footnote).foregroundStyle(.secondary)
                Picker("Range", selection: $hours.onChange { scrollPosition = latestPosition }) {
                    ForEach(Self.rangeHours, id: \.self) { Text($0 < 48 ? "\($0) h" : "\($0 / 24) d").tag($0) }
                }
                .pickerStyle(.segmented)
            }
            Section {
                NavigationLink("Predictions") {
                    PredictionEvaluationView(registry: PredictionModelRegistry.standard(formula: formulaStore.formula,
                                                                                         profile: profileStore.segment(at: Date())),
                                             context: predictionContext)
                }
            } footer: {
                Text("Compare a model's prediction at a chosen moment with what glucose actually did.")
            }
            Section {
                toggle(.glucose)
            } header: {
                Text("Glucose")
            } footer: {
                Text("Check one other measurement to plot it on the left axis. Checking another replaces it.")
            }
            Section {
                ForEach(EvaluateSeries.insulinParts) { toggle($0) }
            } header: {
                Text("Insulin")
            } footer: {
                Text("From the paired pump's history. Insulin on board counts boluses only, using Loop's rapid-acting model (6 h, 75 min peak).")
            }
            Section {
                ForEach(EvaluateSeries.biometrics) { toggle($0) }
            } header: {
                Text("Biometrics")
            } footer: {
                if let message = biometrics.message { Text(message) }
            }
        }
        .task { await biometrics.load() }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            if let latest = latestGlucose {
                Text(latest.milligramsPerDeciliter.formatted(.number.precision(.fractionLength(0)))).font(.largeTitle.bold())
                Text("mg/dl").foregroundStyle(.secondary)
                if let trend = GlucoseTrendCalculator.trend(of: feed.readings) {
                    Image(systemName: trend.symbolName).font(.title2)
                }
                Spacer()
                Text(latest.date, style: .time).foregroundStyle(.secondary)
            } else {
                Text("No glucose readings yet.").foregroundStyle(.secondary)
            }
        }
    }

    private func toggle(_ series: EvaluateSeries) -> some View {
        let count = visible(series).count
        return Toggle(isOn: Binding(
            get: { series == .glucose ? showGlucose : secondary == series },
            set: { on in
                if series == .glucose { showGlucose = on } else { secondary = on ? series : nil }
            })) {
            HStack {
                Circle().fill(series.color).frame(width: 10, height: 10)
                VStack(alignment: .leading, spacing: 2) {
                    Text(series.label)
                    Text(count == 0 ? "No data in range" : rangeText(series))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .toggleStyle(.checkbox)
    }

    private func rangeText(_ series: EvaluateSeries) -> String {
        let values = visible(series).map(\.value)
        guard let low = values.min(), let high = values.max() else { return "" }
        let format = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(0...1))
        return "\(low.formatted(format))–\(high.formatted(format)) \(series.units)"
    }

    private var chart: some View {
        let axis = secondary.flatMap(secondaryAxis)
        return Chart {
            if showGlucose {
                let shown = feed.readings.filter { domain.contains($0.date) }
                let glucoseSegments = ChartGaps.segmentIDs(shown.map(\.date))
                ForEach(Array(shown.enumerated()), id: \.element.id) { index, reading in
                    LineMark(x: .value("Time", reading.date), y: .value("mg/dl", reading.milligramsPerDeciliter),
                             series: .value("Series", "Glucose \(glucoseSegments[index])"))
                        .foregroundStyle(EvaluateSeries.glucose.color)
                }
            }
            if showGlucose {
                ForEach(feed.manual.filter { domain.contains($0.date) }) { entry in
                    PointMark(x: .value("Time", entry.date), y: .value("mg/dl", entry.milligramsPerDeciliter))
                        .symbol(.diamond)
                        .symbolSize(70)
                        .foregroundStyle(.red)
                }
            }
            if let series = secondary, let axis {
                let points = visible(series)
                let segments = ChartGaps.segmentIDs(points.map(\.date), paired: series == .basal)
                ForEach(Array(points.enumerated()), id: \.offset) { index, point in
                    if series == .sleep || series == .bolus {
                        PointMark(x: .value("Time", point.date), y: .value("Value", onPrimary(point.value, axis)))
                            .foregroundStyle(series.color)
                    } else {
                        LineMark(x: .value("Time", point.date), y: .value("Value", onPrimary(point.value, axis)),
                                 series: .value("Series", "\(series.label) \(segments[index])"))
                            .foregroundStyle(series.color)
                    }
                }
            }
            if appearance.showNowMarker {
                RuleMark(x: .value("Now", Date()))
                    .foregroundStyle(Color.secondary.opacity(0.6))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 3]))
            }
        }
        .chartXScale(domain: domain)
        .chartYScale(domain: appearance.yDomain)
        .chartYAxis {
            AxisMarks(position: .trailing, values: appearance.yTicks) { _ in
                if appearance.gridMode.showsHorizontal {
                    AxisGridLine().foregroundStyle(Color.primary.opacity(appearance.gridOpacity))
                }
                AxisValueLabel()
            }
            if let series = secondary, let axis {
                AxisMarks(position: .leading, values: appearance.yTicks) { value in
                    if value.index <= axis.intervals {
                        AxisValueLabel {
                            Text((axis.min + axis.step * Double(value.index)).formatted(.number.precision(.fractionLength(0...1))))
                                .foregroundStyle(series.color)
                        }
                    }
                }
            }
        }
        .chartXAxis {
            AxisMarks(values: .stride(by: .hour, count: ChartAxisLabels.tickHours(visibleHours: Double(hours)))) { value in
                if appearance.gridMode.showsVertical {
                    AxisGridLine().foregroundStyle(Color.primary.opacity(appearance.gridOpacity))
                }
                AxisTick()
                if let date = value.as(Date.self) {
                    AxisValueLabel(ChartAxisLabels.label(for: date, visibleHours: Double(hours)))
                }
            }
        }
        .chartScrollableAxes(.horizontal)
        .chartXVisibleDomain(length: visibleSeconds)
        .chartScrollPosition(x: $scrollPosition)
        .simultaneousGesture(
            MagnifyGesture()
                .onChanged { value in
                    let base = pinchBase ?? Double(hours)
                    pinchBase = base
                    hours = Int(ChartAppearance.clamp(base / value.magnification, 1, Self.historyHours).rounded())
                }
                .onEnded { _ in pinchBase = nil }
        )
        .frame(height: 260)
        .onAppear { scrollPosition = latestPosition }
    }
}

extension Binding {
    func onChange(_ action: @escaping () -> Void) -> Binding<Value> {
        Binding(get: { wrappedValue }, set: { wrappedValue = $0; action() })
    }
}

/// A checkbox look for `Toggle`, which iOS lacks.
struct CheckboxToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            HStack {
                Image(systemName: configuration.isOn ? "checkmark.square.fill" : "square")
                    .foregroundStyle(configuration.isOn ? Color.accentColor : Color.secondary)
                configuration.label
                Spacer()
            }
        }
        .buttonStyle(.plain)
    }
}

extension ToggleStyle where Self == CheckboxToggleStyle {
    static var checkbox: CheckboxToggleStyle { CheckboxToggleStyle() }
}
