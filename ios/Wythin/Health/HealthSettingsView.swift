import SwiftUI

struct HealthSettingsSection: View {
    @Environment(\.locale) private var appLocale
    @State private var health = HealthSyncCoordinator.shared
    @State private var confirmCloud = false
    @State private var confirmDelete = false

    var body: some View {
        let _ = appLocale
        Section("APPLE HEALTH") {
            Label("Workouts from Apple Watch and Health", systemImage: "heart.text.clipboard")
            Text("Add Health workouts to Activities only when Wythin recorded Polar H10 heart rate during them. Compare Wythin measurements before, during and after. Health source details remain available separately.")
                .font(.footnote).foregroundStyle(Theme.dim)
            if health.available {
                if health.enabled {
                    Button(L10n.text(health.isWorking ? "Syncing…" : "Sync now")) { Task { await health.synchronize() } }
                        .disabled(health.isWorking)
                    Button("Disconnect Apple Health") { Task { await health.disconnect() } }
                } else {
                    if health.pendingDeletion {
                        Button("Retry cloud deletion") { Task { await health.synchronize() } }.disabled(health.isWorking)
                    } else {
                        Button("Connect Apple Health") { Task { await health.connect() } }.disabled(health.isWorking)
                    }
                }
                Text(L10n.text(health.status)).font(.footnote).foregroundStyle(Theme.dim)
                if let date = health.lastSync { Text("Last checked: \(date.formatted(Date.FormatStyle(date: .numeric, time: .shortened).locale(L10n.locale)))").font(.caption).foregroundStyle(Theme.dim) }
                Toggle("Save Health data to Wythin cloud", isOn: Binding(get: { health.cloudEnabled }, set: { on in
                    if on { confirmCloud = true } else { Task { await health.setCloudEnabled(false) } }
                })).disabled(!health.enabled)
                if health.cloudEnabled && health.pendingCount > 0 {
                    Text("\(health.pendingCount) changes waiting to upload").font(.caption).foregroundStyle(Theme.dim)
                }
                Text("Read access is managed in Health → your profile → Apps → Wythin. Disconnecting here keeps your saved history. Background updates depend on iOS and may arrive later.")
                    .font(.caption).foregroundStyle(Theme.dim)
                Button("Delete imported Health data", role: .destructive) { confirmDelete = true }
            } else {
                Text("HealthKit is unavailable on this device.").foregroundStyle(Theme.dim)
            }
            if let error = health.lastError { Text(L10n.text(error)).font(.footnote).foregroundStyle(Theme.warn) }
        }
        .listRowBackground(Theme.card)
        .alert("Save Health data to Wythin cloud?", isPresented: $confirmCloud) {
            Button("Keep on this iPhone", role: .cancel) {}
            Button("Allow cloud sync") { Task { await health.setCloudEnabled(true) } }
        } message: {
            Text("Wythin will send imported workouts, measurements, source information and their analysis to \(health.serverURL.host ?? L10n.text("your Wythin server")) for storage. Your Apple Health permission alone does not enable this. This archive belongs to this iPhone installation. You can disable syncing or delete it here.")
        }
        .alert("Delete imported Health data?", isPresented: $confirmDelete) {
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) { Task { await health.deleteImportedData() } }
        } message: {
            Text("Remove imported workouts and measurements from Wythin on this iPhone and its Health cloud archive, and stop syncing. Your records in Apple Health and manually logged Wythin activities remain. If offline, cloud deletion finishes when the connection returns.")
        }
    }
}

struct HealthActivityRow: View {
    @Environment(\.locale) private var appLocale
    let entry: ActivityLog
    var body: some View {
        let _ = appLocale
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Label(entry.displayName, systemImage: "figure.run").font(Theme.monoBody)
                Spacer()
                Text(entry.durationString).font(Theme.monoLabel).foregroundStyle(Theme.dim)
            }
            Label("Apple Health · Polar H10", systemImage: "heart.fill").font(.caption).foregroundStyle(Theme.breathe)
            HStack {
                pulseWindow("BEFORE", value: entry.beforeHR)
                pulseWindow("DURING", value: entry.duringHR)
                pulseWindow("AFTER", value: entry.afterHR)
            }
            Text(entry.startedAt.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(L10n.locale))).font(.caption).foregroundStyle(Theme.dim)
        }.padding(.vertical, 8).foregroundStyle(Theme.text)
    }

    private func pulseWindow(_ label: String, value: Float?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(L10n.text(label)).font(.caption2).foregroundStyle(Theme.dim)
            Text(value.map { L10n.format("%.0f bpm", $0) } ?? "—")
                .font(Theme.monoLabel)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
