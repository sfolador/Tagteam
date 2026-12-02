import Foundation

/// Quota snapshot of a Google Antigravity account, as reported by
/// `agy usage --json`. Models are grouped ("Gemini Models", "Claude and GPT
/// models"); each group has a 5-hour and a weekly window.
struct AntigravityUsage: Codable, Equatable, Sendable {
    struct Window: Codable, Equatable, Sendable {
        /// Server bucket id, e.g. "gemini-5h" or "3p-weekly".
        let id: String
        let isWeekly: Bool
        /// 0...100.
        let usedPercent: Double
        /// nil when the window has not started (the server sends the epoch).
        let resetsAt: Date?
    }

    struct Group: Codable, Equatable, Sendable, Identifiable {
        let name: String
        let windows: [Window]

        var id: String { name }

        /// "Gemini Models" → "Gemini", "Claude and GPT models" → "Claude and GPT".
        var shortName: String {
            for suffix in [" Models", " models"] where name.hasSuffix(suffix) {
                return String(name.dropLast(suffix.count))
            }
            return name
        }

        var session: Window? { windows.first { !$0.isWeekly } }
        var weekly: Window? { windows.first { $0.isWeekly } }
    }

    let groups: [Group]

    /// The most-used 5-hour window across groups: the one that runs out first.
    var tightestSession: Window? {
        groups.compactMap(\.session).max { $0.usedPercent < $1.usedPercent }
    }

    /// The most-used weekly window across groups.
    var tightestWeekly: Window? {
        groups.compactMap(\.weekly).max { $0.usedPercent < $1.usedPercent }
    }
}

/// Who the login in the Antigravity keychain item belongs to.
struct AntigravityIdentity: Equatable, Sendable {
    /// Google account email (`id_token_email`); the stable account key.
    let email: String
    /// "consumer" for personal Google accounts; other values for Workspace/GCP logins.
    let authMethod: String?
    /// SHA-256 of the refresh token. Google keeps a refresh token for the life
    /// of a login, so an unchanged fingerprint means "same sign-in", while a
    /// new sign-in always gets a new one. The token itself is never kept here.
    let refreshTokenFingerprint: String?

    /// Stable key for de-duplicating accounts (`Account.providerAccountId`).
    var providerKey: String { email.lowercased() }
}

enum AntigravityServiceError: LocalizedError, Equatable {
    case notInstalled
    case notLoggedIn
    case noStoredCredentials
    case storeUnavailable
    case invalidCredentials(String)
    /// The keychain holds a login no stored account owns; overwriting it
    /// would destroy its only copy.
    case unmanagedLogin(email: String?)
    case keychainWriteFailed
    case loginFailed(String)
    case loginCancelled
    case loginTimedOut
    case appStillRunning
    case usageFailed(String)

    var errorDescription: String? {
        switch self {
        case .notInstalled: String(localized: "The Antigravity CLI (agy) was not found.", bundle: L10n.bundle)
        case .notLoggedIn: String(localized: "Antigravity is not logged in.", bundle: L10n.bundle)
        case .noStoredCredentials: String(localized: "No stored Antigravity credentials for this account.", bundle: L10n.bundle)
        case .storeUnavailable: String(localized: "Credential storage is temporarily unavailable.", bundle: L10n.bundle)
        case .invalidCredentials(let detail): String(localized: "Unreadable Antigravity login: \(detail)", bundle: L10n.bundle)
        case .unmanagedLogin: String(localized: "Antigravity is logged in with an account Tagteam does not manage. Import it first (Settings → Antigravity) so switching does not discard it.", bundle: L10n.bundle)
        case .keychainWriteFailed: String(localized: "Could not write the Antigravity login to the keychain.", bundle: L10n.bundle)
        case .loginFailed(let detail): String(localized: "Antigravity login failed: \(detail)", bundle: L10n.bundle)
        case .loginCancelled: String(localized: "Antigravity login was cancelled.", bundle: L10n.bundle)
        case .loginTimedOut: String(localized: "Timed out waiting for the Antigravity sign-in.", bundle: L10n.bundle)
        case .appStillRunning: String(localized: "Quit Antigravity to switch the Antigravity account — it would otherwise write the previous account back.", bundle: L10n.bundle)
        case .usageFailed(let detail): String(localized: "Could not read Antigravity usage: \(detail)", bundle: L10n.bundle)
        }
    }
}
