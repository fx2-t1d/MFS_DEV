import SwiftUI

/// Manage > Fingerstick: type in a meter reading. It wins over the sensor at its own moment, and the sensor line eases back to
/// itself over `GlucoseCorrection.fadeMinutes`. Sensor history is not changed.
struct ManualGlucoseSection: View {
    @EnvironmentObject private var feed: GlucoseFeed
    @EnvironmentObject private var database: RecordDatabase
    @State private var showEntry = false
    @State private var error: String?

    private var recent: [ManualGlucose] {
        let since = Date().addingTimeInterval(-24 * 3600)
        return feed.manual.filter { $0.date >= since }.sorted { $0.date > $1.date }
    }

    var body: some View {
        Section {
            Button("Add fingerstick", systemImage: "drop.fill") { trace("Tapped", "Add fingerstick"); showEntry = true }
            ForEach(recent) { entry in
                LabeledContent(entry.date.formatted(date: .omitted, time: .shortened)) {
                    Text("\(Int(entry.milligramsPerDeciliter.rounded())) mg/dl")
                }
                .swipeActions {
                    Button("Delete", role: .destructive) { delete(entry) }
                }
            }
            if let error { Text(error).font(.footnote).foregroundStyle(.red) }
        } header: {
            Text("Fingerstick")
        } footer: {
            Text("A fingerstick replaces the sensor value at its time; sensor readings after it ease back over \(Int(GlucoseCorrection.fadeMinutes)) minutes. Swipe an entry to delete it.")
        }
        .sheet(isPresented: $showEntry) { ManualGlucoseEntry(onSave: save) }
    }

    private func save(_ mgdl: Double, _ date: Date) {
        guard let entry = feed.addManual(milligramsPerDeciliter: mgdl, at: date) else { return }
        trace("Saved", "Fingerstick \(Int(mgdl)) mg/dl")
        do { try database.logManualGlucose(entry); error = nil } catch {
            self.error = "Saved, but not written to the record database: \(error.localizedDescription)"
        }
    }

    private func delete(_ entry: ManualGlucose) {
        trace("Tapped", "Delete fingerstick")
        feed.removeManual(id: entry.id)
        do { try database.deleteManualGlucose(id: entry.id); error = nil } catch {
            self.error = "Removed, but the record database entry could not be deleted: \(error.localizedDescription)"
        }
    }
}

private struct ManualGlucoseEntry: View {
    let onSave: (Double, Date) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var date = Date()

    private var value: Double? { Double(text.replacingOccurrences(of: ",", with: ".")).flatMap { ManualGlucose.validRange.contains($0) ? $0 : nil } }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        TextField("Glucose", text: $text).keyboardType(.decimalPad)
                        Text("mg/dl").foregroundStyle(.secondary)
                    }
                    DatePicker("Time", selection: $date, in: ...Date(), displayedComponents: [.date, .hourAndMinute])
                } footer: {
                    Text("Allowed \(Int(ManualGlucose.validRange.lowerBound))–\(Int(ManualGlucose.validRange.upperBound)) mg/dl. The time defaults to now; change it for a reading taken earlier.")
                }
            }
            .navigationTitle("Fingerstick")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        if let value { onSave(value, date); dismiss() }
                    }
                    .disabled(value == nil)
                }
            }
        }
    }
}
