import SwiftUI
import HealthKit

/// Trial sources let someone preview MFS without pairing a device: glucose and insulin that Loop or iAPS wrote to Apple Health,
/// or LoopKit's built-in simulator. Everything is read-only, held in memory and never added to the saved glucose history.
@MainActor
final class TrialController: ObservableObject {
    static let healthSource = "Apple Health"
    static let simulatorSource = "Simulator"

    @Published var healthOn = UserDefaults.standard.bool(forKey: "MFS.trial.health") {
        didSet { UserDefaults.standard.set(healthOn, forKey: "MFS.trial.health"); healthOn ? startHealth() : stopHealth() }
    }
    @Published var simulatorOn = UserDefaults.standard.bool(forKey: "MFS.trial.simulator") {
        didSet { UserDefaults.standard.set(simulatorOn, forKey: "MFS.trial.simulator"); simulatorOn ? startSimulator() : stopSimulator() }
    }
    @Published private(set) var healthStatus = "Off"
    @Published private(set) var simulatorStatus = "Off"

    private let feed: GlucoseFeed
    private let actions: DeviceActions
    private let store = HKHealthStore()
    private var healthTask: Task<Void, Never>?
    private var simulatorTask: Task<Void, Never>?
    private var simulator: MockGlucoseHost?
    private var healthDoses: [InsulinDose] = []
    private var simulatedDoses: [InsulinDose] = []

    init(feed: GlucoseFeed, actions: DeviceActions) {
        self.feed = feed
        self.actions = actions
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil { return }
        if healthOn { startHealth() }
        if simulatorOn { startSimulator() }
    }

    private func publishDoses() { actions.externalDoses = (healthDoses + simulatedDoses).sorted { $0.start < $1.start } }

    // MARK: Apple Health

    private func startHealth() {
        guard HKHealthStore.isHealthDataAvailable() else { healthStatus = "Health is not available on this device"; return }
        healthStatus = "Asking for access..."
        healthTask?.cancel()
        healthTask = Task { [weak self] in
            guard let self else { return }
            let glucose = HKQuantityType(.bloodGlucose), insulin = HKQuantityType(.insulinDelivery)
            do { try await store.requestAuthorization(toShare: [], read: [glucose, insulin]) } catch {
                healthStatus = "Access failed: \(error.localizedDescription)"
                return
            }
            while !Task.isCancelled {
                await refreshHealth()
                try? await Task.sleep(for: .seconds(300))
            }
        }
    }

    private func stopHealth() {
        healthTask?.cancel()
        healthTask = nil
        healthDoses = []
        feed.setTrial(source: Self.healthSource, [])
        publishDoses()
        healthStatus = "Off"
    }

    func refreshHealth() async {
        let since = Date().addingTimeInterval(-3 * 86400)
        let glucoseSamples = await samples(.bloodGlucose, since: since)
        let insulinSamples = await samples(.insulinDelivery, since: since)
        guard healthOn else { return }
        let mgdl = HKUnit.gramUnit(with: .milli).unitDivided(by: .literUnit(with: .deci))
        let readings = glucoseSamples.map { GlucoseReading(date: $0.endDate, milligramsPerDeciliter: $0.quantity.doubleValue(for: mgdl)) }
        let insulin = insulinSamples.map {
            HealthInsulinSample(start: $0.startDate, end: $0.endDate, units: $0.quantity.doubleValue(for: .internationalUnit()),
                                isBolus: TrialMapping.isBolus(reason: ($0.metadata?[HKMetadataKeyInsulinDeliveryReason] as? NSNumber)?.intValue))
        }
        feed.setTrial(source: Self.healthSource, readings)
        healthDoses = TrialMapping.doses(from: insulin)
        publishDoses()
        healthStatus = readings.isEmpty && insulin.isEmpty
            ? "No glucose or insulin found. Turn on Health sharing in Loop or iAPS, and allow MFS in Settings > Health."
            : "\(readings.count) glucose, \(insulin.count) insulin records, updated \(Date().formatted(date: .omitted, time: .shortened))"
    }

    private func samples(_ id: HKQuantityTypeIdentifier, since: Date) async -> [HKQuantitySample] {
        await withCheckedContinuation { continuation in
            let query = HKSampleQuery(sampleType: HKQuantityType(id), predicate: HKQuery.predicateForSamples(withStart: since, end: nil),
                                      limit: HKObjectQueryNoLimit, sortDescriptors: nil) { _, results, _ in
                continuation.resume(returning: (results as? [HKQuantitySample]) ?? [])
            }
            store.execute(query)
        }
    }

    // MARK: Simulator

    private func startSimulator() {
        let host = MockGlucoseHost(feed: feed)
        host.trialSource = Self.simulatorSource
        simulator = host
        simulatedDoses = TrialMapping.simulatedDoses(now: Date())
        publishDoses()
        simulatorStatus = "Running: LoopKit simulated CGM (sine curve) and a simulated pump history"
        simulatorTask?.cancel()
        simulatorTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(300))
                guard let self, simulatorOn else { return }
                host.fetchNewData()
                simulatedDoses = TrialMapping.simulatedDoses(now: Date())
                publishDoses()
            }
        }
        host.fetchNewData()
    }

    private func stopSimulator() {
        simulatorTask?.cancel()
        simulatorTask = nil
        simulator = nil
        simulatedDoses = []
        feed.setTrial(source: Self.simulatorSource, [])
        publishDoses()
        simulatorStatus = "Off"
    }
}

struct TrialView: View {
    @EnvironmentObject private var trial: TrialController
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Apple Health (Loop or iAPS)", isOn: $trial.healthOn)
                    Text(trial.healthStatus).font(.footnote).foregroundStyle(.secondary)
                } header: {
                    Text("Preview with Loop or iAPS")
                } footer: {
                    Text("Reads glucose and insulin delivery that Loop or iAPS save to Apple Health. Read-only. Pod and sensor expiry are not in Health, so those rows stay empty.")
                }
                Section {
                    Toggle("Simulator", isOn: $trial.simulatorOn)
                    Text(trial.simulatorStatus).font(.footnote).foregroundStyle(.secondary)
                } header: {
                    Text("Simulator")
                } footer: {
                    Text("Uses LoopKit's built-in simulated CGM. The insulin is a fixed simulated pattern for now; driving LoopKit's mock pump is planned.")
                }
                Section {
                    Text("Trial data is shown on the charts and used for insulin on board, but it is never saved to the glucose history. Turn a source off to remove it.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Trial")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}
