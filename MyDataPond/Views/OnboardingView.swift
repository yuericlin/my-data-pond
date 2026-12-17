import SwiftUI

/// First-run welcome (polish): what the app does, in plain
/// words. Shown once, skippable, reopenable from Settings >
/// About. No account, no cloud: files stay on this device
/// and the drive.
struct OnboardingView: View {
    /// Called on Get Started / Skip (first run marks it seen).
    var onFinish: (() -> Void)?

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    VStack(alignment: .leading, spacing: 8) {
                        Image(systemName: "externaldrive.fill")
                            .font(.largeTitle)
                            .foregroundStyle(.tint)
                            .accessibilityHidden(true)
                        Text("Welcome to My Data Pond")
                            .font(.title2)
                            .fontWeight(.bold)
                        Text("Archive photos and files from this \(PondDevice.name) to a USB-C thumb drive — and bring them back when you need them.")
                            .foregroundStyle(.secondary)
                    }

                    step(
                        icon: "cable.connector",
                        title: "1. Plug in your drive",
                        detail: "Connect a USB-C thumb drive, then tap Connect Drive and select the drive itself. You only do this once — the app remembers it.")
                    step(
                        icon: "archivebox",
                        title: "2. Archive or Migrate",
                        detail: "Archive keeps a copy on both \(PondDevice.name) and drive. Migrate moves files to the drive to free up space.")
                    step(
                        icon: "arrow.down.doc",
                        title: "3. Retrieve anytime",
                        detail: "Files on the drive can be retrieved back to this \(PondDevice.name) whenever the drive is plugged in.")
                    step(
                        icon: "lock.shield",
                        title: "Your files stay yours",
                        detail: "No account and no cloud. Files stay on this \(PondDevice.name) and your drive; nothing is sent anywhere. Photos access is only used to show and archive your library.")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 8) {
                    Button {
                        finish()
                    } label: {
                        Text("Get Started")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    if onFinish != nil {
                        Button("Skip") { finish() }
                    }
                }
                .padding()
                .background(.bar)
            }
            .navigationTitle("Welcome")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if onFinish == nil {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
            }
        }
    }

    private func step(
        icon: String, title: String, detail: String
    ) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(.tint)
                .frame(minWidth: 32)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.headline)
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func finish() {
        onFinish?()
        dismiss()
    }
}

/// Shared empty state: icon, short title, one-line detail,
/// optional action. Minimal wording (polish).
struct PondEmptyStateView: View {
    var icon: String
    var title: String
    var detail: String
    var actionTitle: String?
    var action: (() -> Void)?

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.title)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(title)
                .font(.headline)
            Text(detail)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(.bordered)
                    .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
        .listRowSeparator(.hidden)
    }
}
