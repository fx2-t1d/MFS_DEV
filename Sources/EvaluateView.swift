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
    @State private var seriesExpanded = false
    /// The time the chart is laid out around, and the plotted points per series. Both are rebuilt when data changes or each minute,
    /// not on every redraw: scrolling redraws this view continuously, and recomputing insulin on board or reading `Date()` there froze the chart.
    @State private var snapshotNow = Date()
    /// Time of the marker placed by tapping the chart; dragging moves it.
    @State private var probeTime: Date?
    @State private var plotted: [EvaluateSeries: [(date: Date, value: Double)]] = [:]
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
        let now = snapshotNow
        return now.addingTimeInterval(-Self.historyHours * 3600)...now.addingTimeInterval(appearance.futureHours * 3600)
    }

    private var latestPosition: Date { snapshotNow.addingTimeInterval(appearance.futureHours * 3600 - visibleSeconds) }

    /// Glucose plus the logged meals and delivered boluses, for the models to use.
    private var predictionContext: ForecastContext {
        ForecastContext(
            readings: feed.withManual,
            foods: loggedMeals.map { FoodEvent(time: $0.mealTime, carbohydrates: $0.carbs, protein: $0.protein, fat: $0.fat) },
            doses: actions.insulinDoses.filter { $0.kind == .bolus }.map { DoseEvent(time: $0.start, units: $0.units) })
    }

    private var latestGlucose: GlucoseReading? { feed.latest }

    private struct DataKey: Equatable {
        var readings: Int
        var lastReading: Date?
        var manual: Int
        var pumpEvents: Int
        var biometricSamples: Int
        var futureHours: Double
    }

    private var dataKey: DataKey {
        DataKey(readings: feed.readings.count, lastReading: feed.readings.last?.date, manual: feed.manual.count,
                pumpEvents: (actions.omnipod?.history.count ?? 0) + actions.externalDoses.count,
                biometricSamples: biometrics.samples.values.reduce(0) { $0 + $1.count }, futureHours: appearance.futureHours)
    }

    private func computePoints(for series: EvaluateSeries, doses: [InsulinDose], in domain: ClosedRange<Date>) -> [(date: Date, value: Double)] {
        let all: [(date: Date, value: Double)]
        switch series {
        case .glucose:
            all = feed.readings.map { ($0.date, $0.milligramsPerDeciliter) }
        case .insulinOnBoard:
            all = doses.isEmpty ? [] : InsulinOnBoard.timeline(doses: doses, from: domain.lowerBound, to: domain.upperBound)
                .map { ($0.date, $0.units) }
        case .bolus:
            all = doses.filter { $0.kind == .bolus }.map { ($0.start, $0.units) }
        case .basal:
            all = doses.filter { $0.kind == .basal }.flatMap { [($0.start, $0.amount), ($0.end, $0.amount)] }
        case .heartRate, .heartRateVariability, .sleep:
            all = (series.metric.flatMap { biometrics.samples[$0] } ?? []).map { ($0.time, $0.value) }
        }
        return all.filter { domain.contains($0.date) }
    }

    private func rebuildPlot() {
        snapshotNow = Date()
        let window = domain
        let doses = actions.insulinDoses
        var result: [EvaluateSeries: [(date: Date, value: Double)]] = [:]
        for series in EvaluateSeries.allCases { result[series] = computePoints(for: series, doses: doses, in: window) }
        plotted = result
        if scrollPosition > window.upperBound { scrollPosition = latestPosition }
    }

    private func visible(_ series: EvaluateSeries) -> [(date: Date, value: Double)] { plotted[series] ?? [] }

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
            StatsSection(readings: feed.withManual, hours: hours)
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
                DisclosureGroup("Chart series", isExpanded: $seriesExpanded) {
                    seriesHeader("Glucose")
                    toggle(.glucose)
                    seriesHeader("Insulin")
                    ForEach(EvaluateSeries.insulinParts) { toggle($0) }
                    seriesHeader("Biometrics")
                    ForEach(EvaluateSeries.biometrics) { toggle($0) }
                    Text("Check one other measurement to plot it on the left axis; checking another replaces it. Insulin is from the paired pump's history, and insulin on board counts boluses only, using Loop's rapid-acting model (6 h, 75 min peak).\(biometrics.message.map { " " + $0 } ?? "")")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        .task { await biometrics.load() }
        .task(id: dataKey) { rebuildPlot() }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                rebuildPlot()
            }
        }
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

    private func seriesHeader(_ title: String) -> some View {
        Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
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

    /// The glucose reading nearest the marker.
    private var probeReading: GlucoseReading? {
        guard let probeTime else { return nil }
        return feed.readings.min { abs($0.date.timeIntervalSince(probeTime)) < abs($1.date.timeIntervalSince(probeTime)) }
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
            if showGlucose, let reading = probeReading {
                RuleMark(x: .value("Time", reading.date))
                    .foregroundStyle(Color.secondary.opacity(0.4))
                PointMark(x: .value("Time", reading.date), y: .value("mg/dl", reading.milligramsPerDeciliter))
                    .symbolSize(140)
                    .foregroundStyle(.black)
                    .annotation(position: .top, spacing: 4, overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) {
                        VStack(spacing: 0) {
                            Text("\(Int(reading.milligramsPerDeciliter.rounded())) mg/dl").font(.caption.bold())
                            Text(reading.date.formatted(date: .abbreviated, time: .shortened)).font(.caption2)
                        }
                        .padding(4)
                        .background(.background, in: RoundedRectangle(cornerRadius: 6))
                        .shadow(radius: 1)
                    }
            }
            if appearance.showNowMarker {
                RuleMark(x: .value("Now", snapshotNow))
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
        .chartOverlay { proxy in
            GeometryReader { geometry in
                if let plot = proxy.plotFrame {
                    let frame = geometry[plot]
                    Color.clear
                        .contentShape(Rectangle())
                        .gesture(
                            SpatialTapGesture().onEnded { tap in
                                probeTime = proxy.value(atX: tap.location.x - frame.origin.x, as: Date.self)
                            }
                        )
                    if let reading = probeReading, let x = proxy.position(forX: reading.date),
                       let y = proxy.position(forY: reading.milligramsPerDeciliter), x >= 0, x <= frame.width {
                        Color.clear
                            .frame(width: 44, height: 44)
                            .contentShape(Circle())
                            .position(x: frame.origin.x + x, y: frame.origin.y + y)
                            .gesture(
                                DragGesture(coordinateSpace: .local)
                                    .onChanged { drag in
                                        probeTime = proxy.value(atX: drag.location.x - frame.origin.x, as: Date.self)
                                    }
                            )
                    }
                }
            }
        }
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
