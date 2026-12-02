import SwiftData
import SwiftUI
import Charts
import AVFoundation
import Vision
import UIKit
import G7SensorKit
import OmnipodKit

private enum MFSSection: String, CaseIterable, Identifiable {
    case manage = "Manage"
    case food = "Food"
    case evaluate = "Evaluate"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .manage: return "slider.horizontal.3"
        case .food: return "fork.knife"
        case .evaluate: return "chart.bar.xaxis"
        }
    }
}

@main
struct MFSApp: App {
    @StateObject private var foodStore = AcceptedFoodStore()
    @StateObject private var profileStore = InsulinProfileStore()
    @StateObject private var serviceStore = ServiceConnectionStore()
    @StateObject private var formulaStore = DoseFormulaStore()
    @StateObject private var dosingStore = DosingStore()
    @StateObject private var database = RecordDatabase.openOrFallback()
    @StateObject private var biometricStream = BiometricStream(read: { kinds, state in
        try await HealthBiometricReader().read(kinds: kinds, state: state)
    })
    @StateObject private var glucoseFeed: GlucoseFeed
    private let cgmHosts: [AnyObject]
    private let fetchGlucose: () -> Void
    @StateObject private var deviceActions: DeviceActions
    @State private var selectedSection: MFSSection = .manage
    @State private var managePath = NavigationPath()
    @State private var foodPath = NavigationPath()
    @State private var evaluatePath = NavigationPath()

    init() {
        let feed = GlucoseFeed()
        _glucoseFeed = StateObject(wrappedValue: feed)
        let sourceName: String
        var g7Host: G7GlucoseHost?
        var omnipodReader: OmnipodHistoryReader?
        // Like LoopKit's example host, don't start device managers when hosting XCTest.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            cgmHosts = []
            fetchGlucose = {}
            sourceName = "None"
        } else if MockGlucoseHost.isEnabled {
            let host = MockGlucoseHost(feed: feed)
            cgmHosts = [host]
            fetchGlucose = { host.fetchNewData() }
            sourceName = "Mock CGM"
        } else {
            let host = G7GlucoseHost(feed: feed)
            let libreHost = Libre3GlucoseHost(feed: feed)
            cgmHosts = [host, libreHost]
            g7Host = host
            fetchGlucose = {
                host.fetchNewData()
                libreHost.fetchNewData()
            }
            sourceName = "Dexcom G7 / Stelo / FreeStyle Libre 3"
        }
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            omnipodReader = OmnipodHistoryReader()
        }
        let fetch = fetchGlucose
        let libreHost = cgmHosts.compactMap { $0 as? Libre3GlucoseHost }.first
        _deviceActions = StateObject(wrappedValue: DeviceActions(sourceName: sourceName, g7: g7Host, libre3: libreHost, omnipod: omnipodReader, refreshGlucose: fetch))
    }

    var body: some Scene {
        WindowGroup {
            TabView(selection: $selectedSection) {
                NavigationStack(path: $managePath) {
                    SectionRootView(section: .manage)
                }
                .tabItem {
                    Label(MFSSection.manage.rawValue, systemImage: MFSSection.manage.symbol)
                }
                .tag(MFSSection.manage)

                NavigationStack(path: $foodPath) {
                    SectionRootView(section: .food)
                }
                .tabItem {
                    Label(MFSSection.food.rawValue, systemImage: MFSSection.food.symbol)
                }
                .tag(MFSSection.food)

                NavigationStack(path: $evaluatePath) {
                    SectionRootView(section: .evaluate)
                }
                .tabItem {
                    Label(MFSSection.evaluate.rawValue, systemImage: MFSSection.evaluate.symbol)
                }
                .tag(MFSSection.evaluate)
            }
            .tint(Color(red: 0.16, green: 0.39, blue: 0.82))
            .preferredColorScheme(.light)
            .environmentObject(foodStore)
            .environmentObject(formulaStore)
            .environmentObject(dosingStore)
            .environmentObject(database)
            .modelContainer(database.container)
            .environmentObject(profileStore)
            .environmentObject(serviceStore)
            .environmentObject(biometricStream)
            .environmentObject(glucoseFeed)
            .environmentObject(deviceActions)
            .onAppear {
                fetchGlucose()
                biometricStream.connections = { [serviceStore] in serviceStore.connections }
                biometricStream.onSecurityChange = { [serviceStore] connection, snapshot, change in
                    var updated = connection
                    updated.lastSnapshot = snapshot
                    serviceStore.save(updated)
                    serviceStore.logSecurity(["Biometric stream: \(change.summary) Sent under \(snapshot.level.shortLabel)."], for: connection.id, at: snapshot.checkedAt)
                }
            }
            .onChange(of: selectedSection) { _, section in trace("Tab", section.rawValue) }
            .onChange(of: glucoseFeed.readings.last?.date) { _, date in
                guard date != nil else { return }
                if let reading = glucoseFeed.readings.last { SafetyAlertsStore.shared.check(reading) }
                Task { await biometricStream.readingArrived() }
            }
            .onChange(of: foodStore.food?.id) { _, id in
                guard id != nil else { return }
                managePath = NavigationPath()
                selectedSection = .manage
            }
        }
    }
}

final class AcceptedFoodStore: ObservableObject {
    /// The whole accepted record, combined into one food for totals, charts and Tidepool.
    @Published private(set) var food: AcceptedFood?
    @Published private(set) var meal: AcceptedMeal?
    @Published private(set) var tidepoolDraft: TidepoolPreparedFood?
    /// When eating started (or will start). nil means "now", following the latest glucose reading.
    @Published var mealTime: Date?

    func accept(_ food: AcceptedFood) {
        accept(AcceptedMeal(items: [food]))
    }

    func accept(_ meal: AcceptedMeal) {
        mealTime = nil
        tidepoolDraft = TidepoolPreparedFood(food: meal.combined)
        self.meal = meal
        food = meal.combined
    }
}

/// Carbs are written in c and protein in p; fat stays in g.
private func gramsText(_ grams: Double?, unit: String = "g") -> String {
    grams.map { "\($0.formatted()) \(unit)" } ?? "—"
}

struct MacroPieChart: View {
    let food: AcceptedFood
    var height: CGFloat = 180
    var compact = false

    private var slices: [(name: String, grams: Double)] {
        [("Carbs", food.totalCarbohydrates), ("Protein", food.totalProtein), ("Fat", food.totalFat)]
            .compactMap { name, grams in grams.map { (name, $0) } }
            .filter { $0.grams > 0 }
    }

    var body: some View {
        if slices.isEmpty {
            Text("No carbs, protein or fat to chart.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        } else {
            Chart(slices, id: \.name) { slice in
                SectorMark(angle: .value("Grams", slice.grams))
                    .foregroundStyle(by: .value("Nutrient", slice.name))
            }
            .chartLegend(compact ? .hidden : .automatic)
            .frame(width: compact ? height : nil, height: height)
        }
    }
}

private struct ManageView: View {
    @EnvironmentObject private var store: AcceptedFoodStore
    @State private var showDevices = false
    @State private var showProfiles = false
    @State private var showServices = false
    @State private var showStream = false
    @State private var showLog = false
    @State private var showLogs = false
    @State private var showLimits = false
    @State private var showTroubleshooting = false
    @State private var confirmLog = false
    @State private var doseError: String?
    @EnvironmentObject private var database: RecordDatabase
    @Query private var loggedMeals: [FoodEntry]
    @EnvironmentObject private var dosing: DosingStore
    @EnvironmentObject private var formulaStore: DoseFormulaStore
    @EnvironmentObject private var profileStore: InsulinProfileStore
    @EnvironmentObject private var feed: GlucoseFeed
    @EnvironmentObject private var actions: DeviceActions

    var body: some View {
        List {
            GlucoseView()
            ManualGlucoseSection()
            DosingSection()
            if let food = store.food {
                Section("Accepted food") {
                    Text(food.product.name)
                    if let data = food.photoJPEG, let image = UIImage(data: data) {
                        Image(uiImage: image).resizable().scaledToFit().frame(maxHeight: 160)
                    }
                    if let items = store.meal?.items, items.count > 1 {
                        ForEach(items) { item in
                            LabeledContent(item.product.name, value: "\(item.servings.formatted()) × \(gramsText(item.totalCarbohydrates, unit: "c")) carbs")
                        }
                    } else {
                        LabeledContent("Servings", value: food.servings.formatted())
                    }
                    MacroPieChart(food: food)
                    Button(alreadyLogged ? "Logged" : (DosingBuild.allowsDelivery ? "Dose and log" : "Log dose"), systemImage: "lock.doc") { trace("Tapped", "Log dose"); confirmLog = true }
                        .disabled(store.meal == nil || alreadyLogged)
                    LabeledContent("Total carbs", value: gramsText(food.totalCarbohydrates, unit: "c"))
                    LabeledContent("Net carbs", value: gramsText(food.netCarbohydrates, unit: "c"))
                    LabeledContent("Protein", value: gramsText(food.totalProtein, unit: "p"))
                    LabeledContent("Fat", value: gramsText(food.totalFat))
                }
                if let draft = store.tidepoolDraft {
                    Section("Tidepool preparation") {
                        Text(draft.nutritionJSON == nil ? "Needs more information" : "Nutrition prepared locally")
                        Text("Not uploaded. A complete food event still needs meal and event details.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        ForEach(Array(draft.issues.enumerated()), id: \.offset) { _, issue in
                            Text(issue).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
            } else {
                Text("Scan a food and tap Accept to bring it here.")
                    .foregroundStyle(.secondary)
            }
        }
        .scrollIndicators(.visible)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            DosingFooter(food: store.food)
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                ScreenMenu(name: "Manage", chart: .manage) {
                    Button("Dose log") { trace("Menu", "Dose log"); showLog = true }
                    Button("Troubleshooting") { trace("Menu", "Troubleshooting"); showTroubleshooting = true }
                    Button("Logs") { trace("Menu", "Logs"); showLogs = true }
                    Button("Connect devices") { trace("Menu", "Connect devices"); showDevices = true }
                    Button("Insulin profiles") { trace("Menu", "Insulin profiles"); showProfiles = true }
                    Button("Service connections") { trace("Menu", "Service connections"); showServices = true }
                    Button("Biometric stream") { trace("Menu", "Biometric stream"); showStream = true }
                    Button("Safety limits") { trace("Menu", "Safety limits"); showLimits = true }
                }
            }
        }
        .onChange(of: store.food?.id) { _, _ in dosing.doseOverride = nil }
        .onChange(of: dosing.mode) { _, _ in dosing.doseOverride = nil }
        .confirmationDialog(DosingBuild.allowsDelivery ? "Send \(unitsMessage) to the pod and log it?" : "Lock this meal and the numbers shown into the dose log?",
                            isPresented: $confirmLog, titleVisibility: .visible) {
            Button(DosingBuild.allowsDelivery ? "Dose and log" : "Log dose") {
                trace("Confirmed", DosingBuild.allowsDelivery ? "Dose and log" : "Log dose")
                Task { await logMeal() }
            }
        } message: {
            Text(DosingBuild.allowsDelivery ? "The pod delivers this bolus now. The entry cannot be edited." : "The entry cannot be edited. Nothing is sent to a pump.")
        }
        .alert("Dose not sent", isPresented: Binding(get: { doseError != nil }, set: { if !$0 { doseError = nil } })) {
            Button("OK") { doseError = nil }
        } message: {
            Text(doseError ?? "")
        }
        .sheet(isPresented: $showLog) { DoseLogView() }
        .sheet(isPresented: $showLogs) { NavigationStack { AllLogsView() } }
        .sheet(isPresented: $showTroubleshooting) { NavigationStack { DigitalMeTroubleshootingView() } }
        .sheet(isPresented: $showDevices) { ConnectDevicesView() }
        .sheet(isPresented: $showProfiles) { InsulinProfilesView() }
        .sheet(isPresented: $showLimits) { SafetyLimitsView() }
        .sheet(isPresented: $showServices) { ServiceConnectionsView() }
        .sheet(isPresented: $showStream) { BiometricStreamView() }
    }
}

extension ManageView {
    fileprivate var alreadyLogged: Bool { loggedMeals.contains { $0.groupID == store.meal?.id } }

    fileprivate var unitsMessage: String {
        guard let meal = store.meal else { return "no dose" }
        let recommendation = DosingSummary.recommendation(
            mode: dosing.mode, food: meal.combined, formula: formulaStore.formula, profiles: profileStore,
            dosing: dosing, glucose: feed.latest, iob: RecordedInsulinOnBoard(doses: actions.insulinDoses))
        return dosing.chosenBolus(recommendation).map { "\($0.formatted(.number.precision(.fractionLength(0...2)))) u" } ?? "no dose"
    }

    /// Logs the meal and, in a build with the dosing switch on, sends the chosen bolus to the pod first.
    /// If the pod does not accept the dose, nothing is logged.
    @MainActor
    fileprivate func logMeal() async {
        guard let meal = store.meal else { return }
        let glucose = feed.latest
        let recommendation = DosingSummary.recommendation(
            mode: dosing.mode, food: meal.combined, formula: formulaStore.formula, profiles: profileStore,
            dosing: dosing, glucose: glucose, iob: RecordedInsulinOnBoard(doses: actions.insulinDoses))
        let chosen = dosing.chosenBolus(recommendation)
        var delivered: Double?
        if DosingBuild.allowsDelivery, let chosen, chosen > 0 {
            guard let limit = profileStore.main.maxBolusUnits else {
                doseError = "Set a maximum bolus in Manage > Safety limits before dosing."
                return
            }
            guard chosen <= limit else {
                doseError = "\(chosen.formatted()) u is above your maximum bolus of \(limit.formatted()) u."
                return
            }
            guard let omnipod = actions.omnipod else {
                doseError = "No Omnipod DASH is connected."
                return
            }
            do {
                try await omnipod.deliverBolus(units: chosen, recommended: recommendation.bolusUnits)
                delivered = chosen
            } catch {
                doseError = error.localizedDescription
                return
            }
        }
        let snapshot = DosingSnapshot(
            glucoseMgdl: glucose?.milligramsPerDeciliter, profileName: profileStore.active.name,
            dosingMode: recommendation.mode.label, recommendedBolusUnits: recommendation.bolusUnits,
            enhancedBasalUnitsPerHour: recommendation.enhancedBasalUnitsPerHour,
            enhancedBasalMinutes: recommendation.enhancedBasalMinutes, formula: formulaStore.formula,
            chosenBolusUnits: chosen, deliveredBolusUnits: delivered)
        do {
            try database.logMeal(meal, mealTime: store.mealTime ?? Date(), dosing: snapshot)
        } catch {
            DiagnosticsLog.shared.record("Database", "Could not log meal: \(error.localizedDescription)")
        }
    }
}

/// Lets views trigger a CGM fetch without knowing which host is active.
final class DeviceActions: ObservableObject {
    let sourceName: String
    let refreshGlucose: () -> Void
    /// nil when the real G7 host is not running (tests, mock CGM).
    let g7: G7GlucoseHost?
    let libre3: Libre3GlucoseHost?
    let omnipod: OmnipodHistoryReader?

    init(sourceName: String, g7: G7GlucoseHost? = nil, libre3: Libre3GlucoseHost? = nil, omnipod: OmnipodHistoryReader? = nil, refreshGlucose: @escaping () -> Void) {
        self.sourceName = sourceName
        self.g7 = g7
        self.libre3 = libre3
        self.omnipod = omnipod
        self.refreshGlucose = refreshGlucose
    }
}

private struct ConnectDevicesView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                ForEach(DeviceCategory.allCases) { category in
                    NavigationLink(category.title) { DeviceListView(category: category) }
                }
            }
            .navigationTitle("Connect devices")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}

private struct DeviceListView: View {
    let category: DeviceCategory

    var body: some View {
        List(DeviceKind.allCases.filter { $0.category == category }) { kind in
            NavigationLink(kind.title) { DevicePairingView(kind: kind) }
        }
        .navigationTitle(category.title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// One screen per device. Each case owns its guidance and pairing flow, so they can grow independently.
private struct DevicePairingView: View {
    @EnvironmentObject private var actions: DeviceActions
    let kind: DeviceKind
    @StateObject private var podPresenter = OmnipodPresenter()

    var body: some View {
        List {
            Section("Before you start") {
                ForEach(kind.guidance, id: \.self) { Text($0).font(.footnote).foregroundStyle(.secondary) }
            }
            switch kind {
            case .dexcomG7:
                if let g7 = actions.g7 {
                    G7Section(host: g7, refresh: actions.refreshGlucose)
                } else {
                    unavailable("Pairing is unavailable with this glucose source (\(actions.sourceName)).")
                }
            case .freestyleLibre3:
                if let libre3 = actions.libre3 {
                    Libre3Section(host: libre3, refresh: actions.refreshGlucose)
                    Section {
                        NavigationLink("Troubleshooting") { TroubleshootingView(host: libre3) }
                    }
                } else {
                    unavailable("Unavailable in this build.")
                }
            case .omnipodDash:
                if let omnipod = actions.omnipod {
                    OmnipodSection(reader: omnipod, presenter: podPresenter)
                } else {
                    unavailable("Unavailable in this build.")
                }
            }
        }
        .traceScreen("Device: \(kind.title)")
        .omnipodFlows(podPresenter, reader: actions.omnipod)
        .navigationTitle(kind.title)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func unavailable(_ text: String) -> some View {
        Section { Text(text).font(.footnote).foregroundStyle(.secondary) }
    }
}

private struct Libre3Section: View {
    @ObservedObject var host: Libre3GlucoseHost
    let refresh: () -> Void

    var body: some View {
        Section("Status") {
            if host.isEnabled {
                LabeledContent("Status", value: "Connected directly through LibreLoop")
                Button("Check for new readings") { trace("Tapped", "Check for new readings"); refresh() }
                Button("Disconnect", role: .destructive) { trace("Tapped", "Disconnect"); host.disconnect() }
            } else {
                Text("LibreLoop pairs directly with a FreeStyle Libre 3 sensor over NFC and Bluetooth.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                if host.pairingInProgress {
                    ProgressView("Hold the phone to the sensor")
                } else {
                    Button("Start direct LibreLoop pairing") { trace("Tapped", "Start pairing / search"); host.connectNew() }
                }
                if let error = host.pairingError {
                    Text(error).font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
    }
}

private struct G7Section: View {
    @ObservedObject var host: G7GlucoseHost
    @EnvironmentObject private var feed: GlucoseFeed
    let refresh: () -> Void
    @State private var confirmRepair = false

    var body: some View {
        Section("Status") {
            switch host.pairing {
            case .notPaired:
                LabeledContent("Status", value: "Not paired")
                instructions
                Button("Pair a new sensor") { trace("Tapped", "Start pairing / search"); host.connectNew() }
            case .searching:
                HStack {
                    Text("Searching for a sensor")
                    Spacer()
                    ProgressView()
                }
                instructions
                Button("Search again") { trace("Tapped", "Start pairing / search"); host.connectNew() }
            case let .paired(name, lifecycle):
                LabeledContent("Sensor", value: isStelo(name) ? "Dexcom Stelo (\(name))" : name)
                if isStelo(name) {
                    Text("Stelo does not send glucose alerts through MFS; use the Stelo app for alerts.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                LabeledContent("Status", value: statusText(lifecycle))
                if let expires = host.sensorExpiresAt {
                    LabeledContent("Expires", value: expires.formatted(date: .abbreviated, time: .shortened))
                }
                if let latest = feed.sensorReadings.last {
                    LabeledContent("Last reading") {
                        Text("\(Int(latest.milligramsPerDeciliter.rounded())) mg/dl, \(latest.date.formatted(date: .omitted, time: .shortened))")
                    }
                }
                Button("Check for new readings") { trace("Tapped", "Check for new readings"); refresh() }
                Button("Pair a different sensor", role: .destructive) { trace("Tapped", "Pair a different sensor"); confirmRepair = true }
            }
        }
        .confirmationDialog("Forget this sensor and search for a new one?", isPresented: $confirmRepair, titleVisibility: .visible) {
            Button("Forget and search", role: .destructive) { trace("Tapped", "Start pairing / search"); host.connectNew() }
        }
    }

    private func isStelo(_ name: String) -> Bool { name.hasPrefix("DX01") }

    private var instructions: some View {
        Text("Keep Bluetooth on and this phone next to the sensor. Start a new G7, ONE+ or Stelo sensor; it is picked up automatically when it begins advertising, so no code is needed. Close the Dexcom app first if it is running so it does not take the sensor.")
            .font(.footnote)
            .foregroundStyle(.secondary)
    }

    private func statusText(_ lifecycle: G7SensorLifecycleState) -> String {
        let base: String
        switch lifecycle {
        case .searching: base = "Searching"
        case .unpaired: base = "Not paired"
        case .connecting: base = "Connecting"
        case .warmup: base = "Warming up"
        case .ok: base = "Active"
        case .failed: base = "Sensor failed"
        case .gracePeriod: base = "Grace period"
        case .expired: base = "Expired"
        }
        return host.isConnected ? base + ", connected" : base
    }
}

private struct SectionRootView: View {
    let section: MFSSection

    var body: some View {
        Group {
            if section == .food {
                FoodSectionView()
            } else if section == .manage {
                ManageView()
            } else if section == .evaluate {
                EvaluateView()
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            ScreenMenu(name: "Evaluate", chart: .evaluate) {}
                        }
                    }
            } else {
                ZStack {
                    Color(red: 0.96, green: 0.97, blue: 0.99)
                        .ignoresSafeArea()

                    VStack(spacing: 16) {
                        Image(systemName: section.symbol)
                            .font(.system(size: 28, weight: .medium))
                            .foregroundStyle(Color(red: 0.16, green: 0.39, blue: 0.82))
                            .frame(width: 72, height: 72)
                            .background(.white, in: RoundedRectangle(cornerRadius: 22, style: .continuous))

                        Text(section.rawValue)
                            .font(.system(size: 24, weight: .semibold, design: .rounded))
                            .foregroundStyle(Color(red: 0.10, green: 0.14, blue: 0.22))
                    }
                }
            }
        }
        .navigationTitle(section.rawValue)
        .navigationBarTitleDisplayMode(.large)
    }
}

private struct FoodSectionView: View {
    @State private var showLog = false
    @State private var showLogs = false

    var body: some View {
        GeometryReader { geometry in
            let panelWidth = min(geometry.size.width * 0.86, 440.0)
            let panelHeight = min(geometry.size.height * 0.88, 740.0)
            let tileWidth = min(panelWidth * 0.45, 158.0)
            let tileHeight = min(panelHeight * 0.22, 150.0)

            ZStack {
                Color(red: 0.96, green: 0.97, blue: 0.99)
                    .ignoresSafeArea()

                Rectangle()
                    .fill(Color.white.opacity(0.45))
                    .overlay {
                        Rectangle().stroke(.black, lineWidth: 4)
                    }
                    .frame(width: panelWidth, height: panelHeight)
                    .overlay {
                        GeometryReader { panel in
                            ZStack {
                                NavigationLink {
                                    ManualFoodView()
                                } label: {
                                    FoodMenuTile(title: "Text", color: Color(red: 0.98, green: 0.66, blue: 0.04), width: tileWidth, height: tileHeight)
                                }
                                .position(x: panel.size.width * 0.34, y: panel.size.height * 0.30)

                                NavigationLink {
                                    FoodScanView()
                                } label: {
                                    FoodMenuTile(title: "Scan", color: Color(red: 0.10, green: 0.43, blue: 0.91), width: tileWidth, height: tileHeight)
                                }
                                .position(x: panel.size.width * 0.68, y: panel.size.height * 0.52)

                                NavigationLink {
                                    FoodOptionView(title: "Image Match", symbol: "photo.on.rectangle.angled")
                                } label: {
                                    FoodMenuTile(title: "Image Match", color: Color(red: 0.20, green: 0.72, blue: 0.18), width: tileWidth, height: tileHeight)
                                }
                                .position(x: panel.size.width * 0.36, y: panel.size.height * 0.75)
                            }
                        }
                    }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationTitle("Food")
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                ScreenMenu(name: "Food", chart: nil) {
                    Button("Dose log") { trace("Menu", "Food dose log"); showLog = true }
                    Button("Logs") { trace("Menu", "Food logs"); showLogs = true }
                }
            }
        }
        .sheet(isPresented: $showLog) { DoseLogView() }
        .sheet(isPresented: $showLogs) { NavigationStack { AllLogsView() } }
    }
}

private struct FoodMenuTile: View {
    let title: String
    let color: Color
    let width: CGFloat
    let height: CGFloat

    var body: some View {
        Text(title)
            .font(.system(size: 17, weight: .semibold, design: .rounded))
            .foregroundStyle(.black)
            .multilineTextAlignment(.center)
            .frame(width: width, height: height)
            .background(color)
            .overlay {
                Rectangle().stroke(.black, lineWidth: 4)
            }
            .contentShape(Rectangle())
    }
}

private struct FoodOptionView: View {
    let title: String
    let symbol: String

    var body: some View {
        ZStack {
            Color(red: 0.96, green: 0.97, blue: 0.99)
                .ignoresSafeArea()

            Image(systemName: symbol)
                .font(.system(size: 44, weight: .regular))
                .foregroundStyle(Color(red: 0.16, green: 0.39, blue: 0.82))
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct FoodScanView: View {
    @EnvironmentObject private var foodStore: AcceptedFoodStore
    @StateObject private var camera = FoodCameraModel()
    @FocusState private var editingServings: Bool
    private let ink = Color(red: 0.10, green: 0.14, blue: 0.22)
    private let green = Color(red: 0.20, green: 0.72, blue: 0.18)

    var body: some View {
        ZStack {
            Color(red: 0.96, green: 0.97, blue: 0.99)
                .ignoresSafeArea()

            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if !editingServings { cameraPreview }
                    if let productName = camera.productName {
                        productSummary(productName)
                    }
                    servingsArea
                    nutritionFacts
                }
                .padding(.horizontal, 12)
                .padding(.top, 6)
                .padding(.bottom, 12)
                .frame(maxWidth: 620)
                .frame(maxWidth: .infinity)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if !editingServings { actionButtons }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") { editingServings = false }
            }
        }
        .navigationTitle("Scan")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { camera.start() }
        .onDisappear { camera.stop() }
    }

    private var cameraPreview: some View {
        ZStack(alignment: .bottomLeading) {
            CameraPreview(session: camera.session)
                .frame(height: 120)
                .background(Color.black)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

            if !camera.isReady {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.black.opacity(0.70))
                    .overlay {
                        Text(camera.cameraMessage)
                            .font(.system(size: 15, weight: .medium, design: .rounded))
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                            .padding(20)
                    }
            }

            Text("Center barcode here")
                .font(.system(size: 13, weight: .semibold, design: .rounded))
                .foregroundStyle(.white)
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .background(.black.opacity(0.55), in: Capsule())
                .padding(12)
        }
        .frame(height: 120)
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(ink.opacity(0.16), lineWidth: 1)
        }
    }

    private func productSummary(_ name: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(name)
                .font(.system(size: 15, weight: .semibold, design: .rounded))
                .foregroundStyle(ink)
            if let barcode = camera.barcode {
                Text("Barcode: \(barcode)")
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(.white, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var servingsArea: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("Number of servings")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                TextField("Count", text: $camera.servingsText)
                    .font(.system(size: 14))
                    .keyboardType(.decimalPad)
                    .focused($editingServings)
                    .multilineTextAlignment(.trailing)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 90)
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("scan.servings")
                    .disabled(camera.isScanning || camera.productName == nil)
            }
            if let size = camera.servingSize {
                Text("Serving size: \(size)")
                    .font(.system(size: 12))
            }
            Text(camera.packageServings.map {
                "Package total: \($0.formatted(.number.precision(.fractionLength(0...4)))) servings."
            } ?? "Package count unavailable — enter servings.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            if !camera.servingsText.isEmpty && camera.selectedServings == nil {
                Text("Enter a number greater than zero.")
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
            }
        }
        .foregroundStyle(ink)
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.white, in: RoundedRectangle(cornerRadius: 16))
    }

    private var nutritionFacts: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Nutrition Facts")
                    .font(.system(size: 14, weight: .bold, design: .rounded))
                    .foregroundStyle(ink)
                Text("Open Food Facts")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)

            Rectangle().fill(ink.opacity(0.75)).frame(height: 2)

            HStack(spacing: 8) {
                Text("Nutrient").frame(maxWidth: .infinity, alignment: .leading)
                Text("1 serving").frame(width: 76)
                Text("Per package").frame(width: 76)
            }
            .font(.system(size: 12, weight: .semibold))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)

            VStack(spacing: 0) {
                ForEach(NutritionField.allCases) { field in
                    nutritionRow(field)
                }
            }

            Link("About Open Food Facts data", destination: URL(string: "https://world.openfoodfacts.org/data")!)
                .font(.system(size: 12, weight: .medium))
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
        }
        .background(.white)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Color(red: 0.84, green: 0.86, blue: 0.90), lineWidth: 1)
        }
    }

    private func nutritionRow(_ field: NutritionField) -> some View {
        HStack(spacing: 8) {
            Text(field.label)
                .font(.system(size: 12, weight: .semibold))
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(camera.servingValues[field] ?? "—")
                .frame(width: 76)
            Text(camera.packageValues[field] ?? "—")
                .frame(width: 76)
        }
        .font(.system(size: 12, weight: .medium, design: .rounded))
        .foregroundStyle(ink)
        .padding(.horizontal, 12)
        .frame(minHeight: 30)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color(red: 0.86, green: 0.88, blue: 0.91)).frame(height: 1)
        }
    }

    private var actionButtons: some View {
        VStack(spacing: 8) {
            if let message = camera.statusMessage {
                Text(message)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(camera.scanFailed ? .red : ink)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
            }

            HStack(spacing: 14) {
                Button {
                    editingServings = false
                    if let food = camera.acceptResults() { foodStore.accept(food) }
                } label: {
                    Text(camera.didAccept ? "Accepted" : "Accept")
                        .font(.system(size: 14, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(green, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(camera.values.isEmpty || camera.selectedServings == nil || camera.isScanning)
                .opacity(camera.values.isEmpty || camera.selectedServings == nil || camera.isScanning ? 0.55 : 1)

                Button {
                    editingServings = false
                    camera.captureAndReadLabel()
                } label: {
                    HStack(spacing: 8) {
                        if camera.isScanning {
                            ProgressView().tint(.white)
                        }
                        Text(camera.isScanning ? "Scanning…" : "Scan")
                    }
                    .font(.system(size: 14, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(green, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(!camera.isReady || camera.isScanning)
                .opacity((!camera.isReady || camera.isScanning) ? 0.6 : 1)
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .padding(.bottom, 10)
        .frame(maxWidth: 620)
        .frame(maxWidth: .infinity)
        .background(.ultraThinMaterial)
    }
}

private final class FoodCameraModel: NSObject, ObservableObject, AVCapturePhotoCaptureDelegate {
    let session = AVCaptureSession()

    @Published private(set) var isReady = false
    @Published private(set) var cameraMessage = "Starting camera…"
    @Published private(set) var isScanning = false
    @Published private(set) var statusMessage: String?
    @Published private(set) var scanFailed = false
    @Published private(set) var values: [NutritionField: String] = [:]
    @Published private(set) var productName: String?
    @Published private(set) var barcode: String?
    @Published private(set) var didAccept = false
    @Published var servingsText = "" {
        didSet {
            if didAccept { statusMessage = "Servings changed. Tap Accept to confirm." }
            didAccept = false
            acceptedServings = nil
        }
    }
    @Published private(set) var servingValues: [NutritionField: String] = [:]
    @Published private(set) var packageValues: [NutritionField: String] = [:]
    @Published private(set) var packageServings: Double?
    @Published private(set) var servingSize: String?
    private(set) var acceptedServings: Double?
    private var scannedProduct: OpenFoodFactsProduct?

    var selectedServings: Double? {
        let text = servingsText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = try? Double(text, format: .number.locale(.current)),
              value.isFinite, value > 0 else { return nil }
        return value
    }


    private let sessionQueue = DispatchQueue(label: "com.example.mfs.food-camera")
    private let photoOutput = AVCapturePhotoOutput()
    private var isConfigured = false

    func start() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            configureAndStart()
        case .notDetermined:
            cameraMessage = "Requesting camera access…"
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                guard let self else { return }
                if granted {
                    self.configureAndStart()
                } else {
                    DispatchQueue.main.async {
                        self.cameraMessage = "Camera access is off. Allow it in Settings to scan a barcode."
                    }
                }
            }
        case .denied, .restricted:
            cameraMessage = "Camera access is off. Allow it in Settings to scan a barcode."
        @unknown default:
            cameraMessage = "Camera access is unavailable."
        }
    }

    func stop() {
        sessionQueue.async { [weak self] in
            guard let self, self.session.isRunning else { return }
            self.session.stopRunning()
        }
    }

    func captureAndReadLabel() {
        guard isReady, !isScanning else { return }
        isScanning = true
        didAccept = false
        scanFailed = false
        statusMessage = "Taking photo…"
        let settings = AVCapturePhotoSettings()
        photoOutput.capturePhoto(with: settings, delegate: self)
    }

    func acceptResults() -> AcceptedFood? {
        guard !values.isEmpty, !isScanning, let selectedServings, let scannedProduct else { return nil }
        acceptedServings = selectedServings
        didAccept = true
        statusMessage = "Nutrition values accepted for \(selectedServings.formatted()) servings."
        scanFailed = false
        return AcceptedFood(product: scannedProduct, servings: selectedServings)
    }

    private func configureAndStart() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            guard !self.isConfigured else {
                if !self.session.isRunning { self.session.startRunning() }
                DispatchQueue.main.async { self.isReady = true }
                return
            }

            self.session.beginConfiguration()
            self.session.sessionPreset = .photo
            do {
                guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) else {
                    self.session.commitConfiguration()
                    DispatchQueue.main.async { self.cameraMessage = "No camera is available on this device." }
                    return
                }
                let input = try AVCaptureDeviceInput(device: device)
                guard self.session.canAddInput(input) else {
                    self.session.commitConfiguration()
                    DispatchQueue.main.async { self.cameraMessage = "The camera could not be started." }
                    return
                }
                self.session.addInput(input)
                guard self.session.canAddOutput(self.photoOutput) else {
                    self.session.commitConfiguration()
                    DispatchQueue.main.async { self.cameraMessage = "Photo capture is unavailable." }
                    return
                }
                self.session.addOutput(self.photoOutput)
                self.session.commitConfiguration()
                self.isConfigured = true
                self.session.startRunning()
                DispatchQueue.main.async { self.isReady = true }
            } catch {
                self.session.commitConfiguration()
                DispatchQueue.main.async { self.cameraMessage = "Could not start the camera: \(error.localizedDescription)" }
            }
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        guard error == nil, let data = photo.fileDataRepresentation() else {
            DispatchQueue.main.async {
                self.isScanning = false
                self.scanFailed = true
                self.statusMessage = error?.localizedDescription ?? "The camera could not capture an image. Try again."
            }
            return
        }

        processCapturedImage(data)
    }

    func processCapturedImage(_ data: Data) {
        isScanning = true
        scanFailed = false
        statusMessage = "Reading barcode and looking up Open Food Facts…"
        servingsText = ""
        packageServings = nil
        servingSize = nil
        acceptedServings = nil
        scannedProduct = nil
        didAccept = false
        values = [:]
        servingValues = [:]
        packageValues = [:]
        productName = nil
        barcode = nil

        Task {
            do {
                let product = try await NutritionBarcodeScanner.lookupProduct(
                    fromCapturedImage: data,
                    using: OpenFoodFactsClient()
                )
                await MainActor.run {
                    self.isScanning = false
                    self.didAccept = false
                    guard let product else {
                        self.productName = nil
                        self.barcode = nil
                        self.values = [:]
                        self.scanFailed = true
                        self.statusMessage = "Product not found in Open Food Facts."
                        return
                    }
                    self.scannedProduct = product
                    self.productName = product.name
                    self.barcode = product.barcode
                    self.values = product.nutritionValues
                    self.servingValues = product.nutritionPerServing
                    self.packageValues = product.nutritionPerPackage
                    self.servingSize = product.servingSize
                    self.packageServings = product.servingsInPackage
                    self.servingsText = product.servingsInPackage.map {
                        $0.formatted(.number.grouping(.never).precision(.fractionLength(0...8)))
                    } ?? ""
                    self.scanFailed = product.nutritionValues.isEmpty
                    self.statusMessage = product.nutritionValues.isEmpty
                        ? "Found the product, but it has no nutrition data."
                        : "Product found."
                }
            } catch {
                await MainActor.run {
                    self.isScanning = false
                    self.scanFailed = true
                    self.statusMessage = error.localizedDescription
                }
            }
        }
    }
}

private struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession

    func makeUIView(context: Context) -> CameraPreviewView {
        let view = CameraPreviewView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        return view
    }

    func updateUIView(_ view: CameraPreviewView, context: Context) {
        if view.previewLayer.session !== session {
            view.previewLayer.session = session
        }
    }
}

private final class CameraPreviewView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
}
