import SwiftUI
import Charts
import SwiftData

/// Glucose trend with a movable meal marker, shown as sections inside the Manage list.
/// The chart scrolls sideways through history; the range under it sets how many hours are visible.
/// The prediction follows the selected dosing tab (see MealPrediction.swift).
struct GlucoseView: View {
    @EnvironmentObject private var feed: GlucoseFeed
    @EnvironmentObject private var store: AcceptedFoodStore
    @EnvironmentObject private var dosing: DosingStore
    @EnvironmentObject private var formulaStore: DoseFormulaStore
    @EnvironmentObject private var profileStore: InsulinProfileStore
    @EnvironmentObject private var actions: DeviceActions
    @Query private var loggedMeals: [FoodEntry]

    @ObservedObject private var appearanceStore = ChartAppearanceStore.shared
    private static let rangeHours = [1, 3, 6, 12, 24]

    /// Visible span in hours; the presets set it and pinching changes it.
    @State private var spanHours = 3.0
    @State private var pinchBase: Double?
    @State private var scrollPosition = Date()

    private var appearance: ChartAppearance { appearanceStore.manage }
    /// Time shown to the right of the latest reading, set in Appearance (0 to 6 h).
    private var window: TimeInterval { appearance.futureHours * 3600 }
    private var readings: [GlucoseReading] { feed.readings }
    private var anchor: Date { feed.latest?.date ?? Date() }
    private var mealTime: Date { store.mealTime ?? anchor }
    private var visibleLength: TimeInterval { spanHours * 3600 }
    /// Forecast shown past the latest reading; a short range shows a shorter stretch of it.
    private var lookahead: TimeInterval { min(window, visibleLength / 3) }
    private var domain: ClosedRange<Date> {
        let end = anchor.addingTimeInterval(window)
        let start = min(readings.first?.date ?? anchor, end.addingTimeInterval(-visibleLength))
        return start...end
    }
    private var latestPosition: Date { anchor.addingTimeInterval(lookahead - visibleLength) }

    private var context: ForecastContext {
        let foods = store.food.map {
            [FoodEvent(time: mealTime, carbohydrates: $0.totalCarbohydrates, protein: $0.totalProtein, fat: $0.totalFat)]
        } ?? []
        return ForecastContext(readings: feed.withManual, foods: foods, doses: [])
    }

    /// The selected dosing tab's meal rise and the dose chosen for it, on top of the latest reading.
    private var forecaster: GlucoseForecaster {
        let recommendation = DosingSummary.recommendation(
            mode: dosing.mode, food: store.food, formula: formulaStore.formula, profiles: profileStore,
            dosing: dosing, glucose: feed.latest, iob: RecordedInsulinOnBoard(doses: actions.insulinDoses))
        let logged = loggedMeals.contains { $0.groupID == store.meal?.id }
        let past = actions.insulinDoses.filter { $0.kind == .bolus }.map { DoseEvent(time: $0.start, units: $0.units) }
        return MealPrediction.forecaster(
            mode: dosing.mode, food: store.food, mealTime: mealTime, formula: formulaStore.formula,
            recommendation: recommendation, plannedUnits: logged ? nil : dosing.chosenBolus(recommendation),
            sensitivityMgdlPerUnit: profileStore.segment(at: Date())?.sensitivityMgdlPerUnit, pastDoses: past)
    }

    private var forecast: [ForecastPoint] { forecaster.points(context: context, horizon: window) }

    var body: some View {
        Group {
            Section("Glucose") {
                if let latest = feed.latest {
                    header(latest)
                    chart
                    rangePicker
                    Text(store.food == nil
                         ? "Prediction is the latest reading held flat until a meal is accepted."
                         : "Prediction: latest reading plus the \(dosing.mode.label) tab's meal rise and the dose you chose. Not fitted to data. Meal specific has no meal model yet, so only the dose shows there.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    Text("No glucose readings yet.")
                        .foregroundStyle(.secondary)
                }
            }
            if store.food != nil, !readings.isEmpty {
                Section("Meal time") {
                    Text(mealTimeDescription)
                    Text("Drag the dot on the chart in 5-minute steps.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    if store.mealTime != nil {
                        Button("Reset to now") { store.mealTime = nil }
                    }
                }
            }
        }
    }

    private func header(_ latest: GlucoseReading) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(latest.milligramsPerDeciliter.formatted(.number.precision(.fractionLength(0))))
                .font(.largeTitle.bold())
            Text("mg/dl").foregroundStyle(.secondary)
            if let trend = GlucoseTrendCalculator.trend(of: readings) {
                Image(systemName: trend.symbolName).font(.title2)
            }
            Spacer()
            Text(latest.date, style: .time).foregroundStyle(.secondary)
        }
    }

    private var rangePicker: some View {
        HStack(spacing: 6) {
            Spacer()
            ForEach(Self.rangeHours, id: \.self) { hours in
                Button {
                    spanHours = Double(hours)
                    scrollPosition = latestPosition
                } label: {
                    Text("\(hours)")
                        .font(.caption.weight(.semibold))
                        .frame(minWidth: 26, minHeight: 22)
                        .background(Int(spanHours.rounded()) == hours ? Color.accentColor : Color.secondary.opacity(0.15), in: Capsule())
                        .foregroundStyle(Int(spanHours.rounded()) == hours ? Color.white : Color.primary)
                }
                .buttonStyle(.plain)
            }
            Text("h").font(.caption).foregroundStyle(.secondary)
            Spacer()
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Chart range in hours")
    }

    private var chart: some View {
        Chart {
            let glucoseSegments = ChartGaps.segmentIDs(readings.map(\.date))
            ForEach(Array(readings.enumerated()), id: \.element.id) { index, reading in
                LineMark(x: .value("Time", reading.date),
                         y: .value("mg/dl", reading.milligramsPerDeciliter),
                         series: .value("Series", "Glucose \(glucoseSegments[index])"))
                    .foregroundStyle(.blue)
            }
            ForEach(feed.manual.filter { domain.contains($0.date) }) { entry in
                PointMark(x: .value("Time", entry.date), y: .value("mg/dl", entry.milligramsPerDeciliter))
                    .symbol(.diamond)
                    .symbolSize(70)
                    .foregroundStyle(.red)
            }
            if appearance.showNowMarker {
                RuleMark(x: .value("Now", Date()))
                    .foregroundStyle(Color.secondary.opacity(0.6))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 3]))
            }
            ForEach(forecast) { point in
                LineMark(x: .value("Time", point.date),
                         y: .value("mg/dl", point.milligramsPerDeciliter),
                         series: .value("Series", "Prediction"))
                    .foregroundStyle(.orange)
                    .lineStyle(StrokeStyle(lineWidth: 2, dash: [4, 3]))
            }
        }
        .chartXScale(domain: domain)
        .chartYScale(domain: yDomain)
        .chartYAxis {
            AxisMarks(position: .trailing, values: appearance.yTicks) { _ in
                if appearance.gridMode.showsHorizontal {
                    AxisGridLine().foregroundStyle(Color.primary.opacity(appearance.gridOpacity))
                }
                AxisValueLabel()
            }
        }
        .chartXAxis {
            AxisMarks(values: .stride(by: .hour, count: ChartAxisLabels.tickHours(visibleHours: spanHours))) { value in
                if appearance.gridMode.showsVertical {
                    AxisGridLine().foregroundStyle(Color.primary.opacity(appearance.gridOpacity))
                }
                AxisTick()
                if let date = value.as(Date.self) {
                    AxisValueLabel(ChartAxisLabels.label(for: date, visibleHours: spanHours))
                }
            }
        }
        .simultaneousGesture(
            MagnifyGesture()
                .onChanged { value in
                    let base = pinchBase ?? spanHours
                    pinchBase = base
                    spanHours = ChartAppearance.clamp(base / value.magnification, 0.5, 48)
                }
                .onEnded { _ in pinchBase = nil }
        )
        .chartScrollableAxes(.horizontal)
        .chartXVisibleDomain(length: visibleLength)
        .chartScrollPosition(x: $scrollPosition)
        .chartOverlay { proxy in mealMarker(proxy) }
        .frame(height: 260)
        .onAppear { scrollPosition = latestPosition }
        .onChange(of: readings.last?.date) { old, _ in
            // Follow new readings only while the chart is showing the latest.
            if let old, abs(scrollPosition.timeIntervalSince(old.addingTimeInterval(lookahead - visibleLength))) < 60 {
                scrollPosition = latestPosition
            }
        }
    }

    private var yDomain: ClosedRange<Double> {
        appearance.yDomain
    }

    /// A translucent black dot at the meal time, so the reading under it stays visible. Drag it to move the meal.
    @ViewBuilder
    private func mealMarker(_ proxy: ChartProxy) -> some View {
        if store.food != nil, let plotFrame = proxy.plotFrame {
            GeometryReader { geometry in
                let frame = geometry[plotFrame]
                if let x = proxy.position(forX: mealTime), let y = proxy.position(forY: glucose(at: mealTime)),
                   x >= 0, x <= frame.width {
                    Circle()
                        .fill(Color.black.opacity(0.35))
                        .frame(width: 14, height: 14)
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                        .position(x: frame.origin.x + x, y: frame.origin.y + y)
                        .gesture(
                            DragGesture(coordinateSpace: .named("glucoseOverlay"))
                                .onChanged { drag in
                                    guard let date: Date = proxy.value(atX: drag.location.x - frame.origin.x) else { return }
                                    let clamped = min(max(date, domain.lowerBound), domain.upperBound)
                                    store.mealTime = clamped.snapped(toFiveMinutesFrom: anchor)
                                }
                        )
                }
            }
            .coordinateSpace(name: "glucoseOverlay")
        }
    }

    /// Glucose or forecast value nearest to the given time.
    private func glucose(at date: Date) -> Double {
        let candidates = readings.map { ($0.date, $0.milligramsPerDeciliter) }
            + forecast.map { ($0.date, $0.milligramsPerDeciliter) }
        return candidates.min { abs($0.0.timeIntervalSince(date)) < abs($1.0.timeIntervalSince(date)) }?.1 ?? 0
    }

    private var mealTimeDescription: String {
        let minutes = Int((mealTime.timeIntervalSince(anchor) / 60).rounded())
        switch minutes {
        case 0: return "Now (latest reading)"
        case ..<0: return "Started \(-minutes) min before the latest reading"
        default: return "Starting \(minutes) min after the latest reading"
        }
    }
}
