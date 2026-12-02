import SwiftUI

/// "+ Add ▾" accessory for a provider group's title row. While a login is in
/// flight it turns into a spinner (with Cancel for Codex and Antigravity).
struct AddAccountMenu: View {
    let provider: AIProviderType
    /// Drives the inline "Add current login" confirm rendered by the group body.
    @Binding var showingAddConfirm: Bool
    @EnvironmentObject private var appState: AppState

    var body: some View {
        if isLoggingIn {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(waitingText)
                    .font(.caption)
                    .foregroundStyle(.textSecondary)
                if provider != .claudeCode {
                    Button("Cancel") {
                        if provider == .antigravity {
                            appState.cancelAntigravityLogin()
                        } else {
                            appState.cancelCodexLogin()
                        }
                    }
                        .buttonStyle(.plain)
                        .font(.caption)
                        .foregroundStyle(.brand)
                        .focusable(false)
                }
            }
        } else {
            Menu {
                switch provider {
                case .claudeCode:
                    Button("Log in new account…") {
                        Task { await appState.loginNewAccount() }
                    }
                    Button("Add current login") {
                        withAnimation { showingAddConfirm = true }
                    }
                case .codex:
                    Button("Log in new account…") {
                        Task { await appState.loginNewCodexAccount() }
                    }
                    Button("Import current Codex login") {
                        Task { await appState.importCurrentCodexLogin() }
                    }
                case .antigravity:
                    Button("Log in new account…") {
                        Task { await appState.loginNewAntigravityAccount() }
                    }
                    Button("Import current Antigravity login") {
                        Task { await appState.importCurrentAntigravityLogin() }
                    }
                }
            } label: {
                Label("Add", systemImage: "plus")
                    .font(.caption.weight(.medium))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .focusable(false)
            .disabled(appState.isCredentialActionBusy || !isAvailable)
        }
    }

    private var waitingText: LocalizedStringKey {
        provider == .antigravity ? "Waiting for sign-in in Terminal..." : "Waiting for browser login..."
    }

    private var isLoggingIn: Bool {
        switch provider {
        case .claudeCode: appState.isLoggingIn
        case .codex: appState.isLoggingInCodex
        case .antigravity: appState.isLoggingInAntigravity
        }
    }

    private var isAvailable: Bool {
        switch provider {
        case .claudeCode: appState.claudeAvailable
        case .codex: appState.codexAvailable
        case .antigravity: appState.antigravityAvailable
        }
    }
}

/// Inline confirm for capturing the currently logged-in Claude Code account.
struct AddCurrentLoginConfirm: View {
    @Binding var isPresented: Bool
    @EnvironmentObject private var appState: AppState

    var body: some View {
        VStack(spacing: 8) {
            Text("This will capture the currently logged-in Claude Code account.")
                .font(.caption)
                .foregroundStyle(.textSecondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                Button("Cancel") {
                    withAnimation { isPresented = false }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button("Add Account") {
                    isPresented = false
                    Task { await appState.addAccount() }
                }
                .buttonStyle(.borderedProminent)
                .tint(.brand)
                .controlSize(.small)
                .disabled(appState.isCredentialActionBusy)
            }
        }
        .frame(maxWidth: .infinity)
    }
}
