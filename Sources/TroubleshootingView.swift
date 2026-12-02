import AVFoundation
import CoreBluetooth
import LibreLoop
import SwiftData
import SwiftUI

/// Where data stops: sensor state, what reached the app, and the recent logs, with a way to share them.
struct TroubleshootingView: View {
    @ObservedObject var host: Libre3GlucoseHost
    @EnvironmentObject private var feed: GlucoseFeed
    @ObservedObject private var log = DiagnosticsLog.shared
    @ObservedObject private var libreLog = LibreLoopFileLogger.shared

    private var stats: PipelineStats { log.stats[host.diagnosticsName] ?? PipelineStats() }

    private func time(_ date: Date?) -> String {
        date.map { $0.formatted(date: .abbreviated, time: .standard) } ?? "never"
    }

    private var report: String {
        var text = "MFS FreeStyle Libre 3 troubleshooting report \(Date().formatted())\n\n"
        text += "Sensor\n" + host.diagnosticSnapshot.map { "\($0.0): \($0.1)" }.joined(separator: "\n")
        text += "\n\nReached MFS\nCallbacks: \(stats.callbacks)\nSamples received: \(stats.samplesReceived)\nSamples added to chart: \(stats.samplesMerged)\nLast result: \(stats.lastResult) at \(time(stats.lastResultAt))\nChart readings: \(feed.readings.count)"
        text += "\n\nMFS log\n" + log.lines.suffix(200).joined(separator: "\n")
        text += "\n\nLibreLoop log\n" + libreLog.recentLines.suffix(200).joined(separator: "\n")
        return text
    }

    var body: some View {
        List {
            Section("Sensor") {
                ForEach(host.diagnosticSnapshot, id: \.0) { LabeledContent($0.0, value: $0.1) }
                LabeledContent("Paired in app", value: host.isEnabled ? "yes" : "no")
            }
            Section {
                LabeledContent("Callbacks from sensor", value: "\(stats.callbacks)")
                LabeledContent("Samples received", value: "\(stats.samplesReceived)")
                LabeledContent("Added to chart", value: "\(stats.samplesMerged)")
                LabeledContent("Readings in chart", value: "\(feed.readings.count)")
                LabeledContent("Newest sample", value: time(stats.newestSampleDate))
                LabeledContent("Last result", value: stats.lastResult)
                LabeledContent("At", value: time(stats.lastResultAt))
            } header: {
                Text("Reached MFS")
            } footer: {
                Text("Latest reading set but samples received 0: the sensor produced data that never reached the app. Samples received above 0 but none added: they were duplicates. A new sensor can take about an hour to warm up before any reading.")
            }
            Section {
                ShareLink("Share report", item: report)
                Button("Check for new readings") { host.fetchNewData() }
                Button("Clear MFS log", role: .destructive) { log.clear() }
            }
            logSection("MFS log", lines: log.lines)
            logSection("LibreLoop log", lines: libreLog.recentLines)
        }
        .navigationTitle("Troubleshooting")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func logSection(_ title: String, lines: [String]) -> some View {
        Section(title) {
            if lines.isEmpty {
                Text("Nothing logged yet.").font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(Array(lines.suffix(100).reversed().enumerated()), id: \.offset) { _, line in
                Text(line).font(.system(size: 10, design: .monospaced)).textSelection(.enabled)
            }
        }
    }
}

/// Every logged line from all sources, reachable from Manage without opening a device screen.
struct AllLogsView: View {
    @ObservedObject private var log = DiagnosticsLog.shared

    var body: some View {
        List {
            Section {
                ShareLink("Share full log", item: log.lines.joined(separator: "\n"))
                Button("Clear log", role: .destructive) { log.clear() }
                Toggle("Trace every action", isOn: $log.traceEnabled)
            } footer: {
                Text("Tracing adds an [Action] line for each tap and screen; turn it off once things work. Everything MFS has logged (pairing, pod, sensors, database), newest first. Kept across restarts.")
            }
            Section("Log (\(log.lines.count))") {
                if log.lines.isEmpty { Text("Nothing logged yet.").font(.footnote).foregroundStyle(.secondary) }
                ForEach(Array(log.lines.reversed().enumerated()), id: \.offset) { _, line in
                    Text(line).font(.system(size: 10, design: .monospaced)).textSelection(.enabled)
                }
            }
        }
        .navigationTitle("Logs")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// App-wide health check: what DigitalMe can and cannot do right now, and what to try.
struct DigitalMeTroubleshootingView: View {
    @EnvironmentObject private var database: RecordDatabase
    @EnvironmentObject private var feed: GlucoseFeed
    @ObservedObject private var log = DiagnosticsLog.shared
    @State private var pendingUploads = 0
    @State private var recordCount = 0
    @State private var databaseError: String?

    private struct Check: Identifiable {
        let id = UUID()
        var title: String
        var ok: Bool
        var detail: String
        var fix: String?
    }

    private var checks: [Check] {
        var result: [Check] = []
        result.append(Check(title: "Record database", ok: !database.isMemoryOnly && databaseError == nil,
                            detail: database.isMemoryOnly ? "Could not open the on-disk store; entries are lost on restart."
                                : databaseError ?? "\(recordCount) records, \(pendingUploads) waiting to upload.",
                            fix: database.isMemoryOnly ? "Free storage space, then restart the app. If it persists, share the log." : nil))
        let age = feed.sensorReadings.last.map { Date().timeIntervalSince($0.date) }
        result.append(Check(title: "Glucose readings", ok: (age ?? .infinity) < 15 * 60,
                            detail: age.map { "Latest reading \(Int($0 / 60)) min ago." } ?? "No readings yet.",
                            fix: "Connect a sensor in Manage > Connect devices, or open its Troubleshooting screen."))
        let bluetooth = CBCentralManager.authorization
        result.append(Check(title: "Bluetooth permission", ok: bluetooth == .allowedAlways,
                            detail: bluetooth == .allowedAlways ? "Allowed." : bluetooth == .notDetermined ? "Not asked yet." : "Denied or restricted.",
                            fix: "Settings > Privacy & Security > Bluetooth > enable DigitalMe."))
        let camera = AVCaptureDevice.authorizationStatus(for: .video)
        result.append(Check(title: "Camera permission", ok: camera == .authorized,
                            detail: camera == .authorized ? "Allowed." : camera == .notDetermined ? "Not asked yet." : "Denied or restricted.",
                            fix: "Settings > Privacy & Security > Camera > enable DigitalMe (needed for food photos and barcodes)."))
        let errors = log.lines.suffix(100).filter { line in
            let lower = line.lowercased()
            return lower.contains("error") || lower.contains("fail") || lower.contains("could not")
        }
        result.append(Check(title: "Recent errors", ok: errors.isEmpty,
                            detail: errors.isEmpty ? "None in the last 100 log lines." : "\(errors.count) in the last 100 log lines; latest: \(errors.last ?? "")",
                            fix: "Open Manage > Logs and share the log."))
        return result
    }

    var body: some View {
        List {
            Section("Checks") {
                ForEach(checks) { check in
                    VStack(alignment: .leading, spacing: 4) {
                        Label(check.title, systemImage: check.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(check.ok ? .green : .orange)
                        Text(check.detail).font(.footnote)
                        if !check.ok, let fix = check.fix { Text("Try: \(fix)").font(.footnote).foregroundStyle(.secondary) }
                    }
                }
            }
            Section("Tools") {
                Toggle("Trace every action", isOn: $log.traceEnabled)
                NavigationLink("Logs") { AllLogsView() }
                ShareLink("Share full log", item: log.lines.joined(separator: "\n"))
            }
        }
        .navigationTitle("DigitalMe troubleshooting")
        .navigationBarTitleDisplayMode(.inline)
        .traceScreen("DigitalMe troubleshooting")
        .task { refreshCounts() }
    }

    private func refreshCounts() {
        do {
            recordCount = try database.context.fetchCount(FetchDescriptor<DataRecord>())
            pendingUploads = try database.pendingUpload(limit: 1000).count
            databaseError = nil
        } catch {
            databaseError = "Read failed: \(error.localizedDescription)"
            DiagnosticsLog.shared.record("Database", "Troubleshooting read failed: \(error)")
        }
    }
}
