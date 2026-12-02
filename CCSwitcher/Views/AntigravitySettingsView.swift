import SwiftUI

/// Settings tab for Google Antigravity (the `agy` CLI and the Antigravity app):
/// status, accounts, login and the app-restart option.
struct AntigravitySettingsView: View {
    @EnvironmentObject private var appState: AppState
    @AppStorage("showFullEmail") private var showFullEmail = false
    @AppStorage(AppState.antigravityRestartAppKey) private var restartApp = true
    @State private var binaryPath: String?
    @State private var appInstalled = false
    @State private var pendingRemoval: Account?

    var body: some View {
        Form {
            Section("Antigravity") {
                LabeledContent("CLI (agy)") {
                    if let binaryPath {
                        Text(binaryPath.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    } else {
                        Label("Not found", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                }
                LabeledContent("App") {
                    if appInstalled {
                        Label("Installed", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    } else {
                        Label("Not found", systemImage: "circle")
                            .foregroundStyle(.secondary)
                    }
                }
                if binaryPath == nil {
                    Text("Install the Antigravity CLI (agy) to log in new accounts from Tagteam and to read usage. Switching works with the app alone.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                let accounts = appState.accounts(for: .antigravity)
                if accounts.isEmpty {
                    Text("No Antigravity accounts yet. Import the account Antigravity is already using, or log in a new one.")
                        .foregroundStyle(.secondary)
                }
                ForEach(accounts) { account in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(account.effectiveDisplayName(obfuscated: !showFullEmail))
                                if appState.activeAntigravityAccount?.id == account.id {
                                    Text("Live")
                                        .font(.caption2.weight(.semibold))
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Capsule().fill(.green.opacity(0.2)))
                                        .foregroundStyle(.green)
                                }
                            }
                            Text(account.displayEmail(obfuscated: !showFullEmail))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(role: .destructive) { pendingRemoval = account } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                        .help("Remove account")
                    }
                }
            } header: {
                Text("Accounts")
            }

            Section {
                HStack {
                    if appState.isLoggingInAntigravity {
                        ProgressView().controlSize(.small)
                        Text("Waiting for sign-in in Terminal...")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Cancel") { appState.cancelAntigravityLogin() }
                    } else {
                        Button("Import current Antigravity login") {
                            Task { await appState.importCurrentAntigravityLogin() }
                        }
                        Button("Log in new account") {
                            Task { await appState.loginNewAntigravityAccount() }
                        }
                        .disabled(binaryPath == nil)
                    }
                }
                .disabled(appState.isCredentialActionBusy && !appState.isLoggingInAntigravity)
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Logging in a new account signs Antigravity out (the current login is kept in Tagteam) and opens agy in Terminal: sign in there or in the Antigravity app, and Tagteam adds the account.")
                    Text("Switching accounts rewrites the Antigravity login in the keychain. Running agy sessions keep the previous account until they are restarted.")
                    if appState.runningAntigravitySessions > 0 {
                        Label("\(appState.runningAntigravitySessions) agy session(s) running now", systemImage: "exclamationmark.circle")
                            .foregroundStyle(.orange)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Section {
                Toggle("Quit and reopen the Antigravity app when switching", isOn: $restartApp)
            } footer: {
                Text("The app keeps the login in memory and would write the previous account back. Quitting it interrupts running agents.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .task {
            binaryPath = await AntigravityService.shared.agyBinaryPath()
            appInstalled = AntigravityService.shared.isAppInstalled()
        }
        .confirmationDialog(
            "Remove Antigravity account?",
            isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
            presenting: pendingRemoval
        ) { account in
            Button("Remove", role: .destructive) {
                appState.removeAccount(account)
                pendingRemoval = nil
            }
            Button("Cancel", role: .cancel) { pendingRemoval = nil }
        } message: { _ in
            Text("The stored credentials for this account are deleted from Tagteam.")
        }
    }
}
