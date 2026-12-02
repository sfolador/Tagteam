import AppKit
import CryptoKit
import Foundation

private let log = FileLog("AntigravityService")

/// Manages Google Antigravity accounts by swapping the login in the keychain.
///
/// The Antigravity CLI (`agy`) and the Antigravity app keep their Google OAuth
/// login in ONE generic-password item (service `gemini`, account
/// `antigravity`), written by go-keyring through `/usr/bin/security`: the value
/// is `go-keyring-base64:` + base64 of `{"token":{…},"auth_method":…,
/// "id_token_email":…}`. Because the item is owned by the `security` binary,
/// Tagteam reads and writes it through the same CLI without keychain prompts.
///
/// Each account's value is kept verbatim in a Tagteam backup item, so a switch
/// writes back exactly what Antigravity wrote. Usage comes from
/// `agy usage --json`, which only knows the live account: Tagteam never sends
/// Antigravity's tokens anywhere itself.
actor AntigravityService {
    static let shared = AntigravityService()

    static let keychainService = "gemini"
    static let keychainAccount = "antigravity"
    static let appBundleId = "com.google.antigravity"

    private static let loginTimeout: TimeInterval = 5 * 60
    private static let loginPollInterval: Duration = .seconds(2)
    private static let usageTimeout: TimeInterval = 30
    private static let appQuitTimeout: TimeInterval = 15
    private static let shellLookupRetryInterval: TimeInterval = 10 * 60

    private let store: CodexCredentialStore
    private let keychain: AntigravityKeychain
    private let app: any AntigravityAppControlling
    private var cachedBinaryPath: String?
    private var shellLookupFailedAt: Date?

    private var loginInProgress = false
    private var loginCancelRequested = false
    /// What `discardPendingLogin()` must put back after a successful `login()`.
    private enum PendingLoginUndo {
        case restore(String)
        case remove
    }
    private var pendingLoginUndo: PendingLoginUndo?
    /// Accounts removed this session: a capture in flight must not write them back.
    private var removedAccountIds: Set<UUID> = []

    init(
        store: CodexCredentialStore = CodexCredentialStore(service: "CCSwitcher-antigravity-backups"),
        keychain: AntigravityKeychain = AntigravityKeychain(),
        app: any AntigravityAppControlling = SystemAntigravityApp(),
        binaryPathOverride: String? = nil
    ) {
        self.store = store
        self.keychain = keychain
        self.app = app
        self.cachedBinaryPath = binaryPathOverride
    }

    // MARK: - Installation

    /// Resolved `agy` path, or nil when the CLI is not installed. A login-shell
    /// miss is remembered for 10 minutes so polling never re-spawns `zsh -ilc`.
    func agyBinaryPath() async -> String? {
        if let cachedBinaryPath, FileManager.default.isExecutableFile(atPath: cachedBinaryPath) {
            return cachedBinaryPath
        }
        let home = NSHomeDirectory()
        let candidates = ["\(home)/.local/bin/agy", "/opt/homebrew/bin/agy", "/usr/local/bin/agy"]
        var found = candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
        if found == nil {
            if let failedAt = shellLookupFailedAt, Date().timeIntervalSince(failedAt) < Self.shellLookupRetryInterval {
                return nil
            }
            found = await Self.shellPathLookup()
            shellLookupFailedAt = found == nil ? Date() : nil
        }
        cachedBinaryPath = found
        if let found { log.info("agy binary: \(found)") } else { log.warning("agy binary not found") }
        return found
    }

    nonisolated func isAppInstalled() -> Bool {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.appBundleId) != nil
    }

    // MARK: - Identity & backups

    /// Identity of the live login, or nil when Antigravity is logged out.
    func readLiveIdentity() throws(AntigravityServiceError) -> AntigravityIdentity? {
        guard let raw = try readLive() else { return nil }
        guard let identity = Self.identity(ofRaw: raw) else {
            throw .invalidCredentials("the keychain item does not hold a Google login")
        }
        return identity
    }

    /// Copy the live login into the backup store under `accountId`.
    @discardableResult
    func captureLive(forAccountId accountId: UUID) throws(AntigravityServiceError) -> AntigravityIdentity {
        pendingLoginUndo = nil
        guard let raw = try readLive() else { throw .notLoggedIn }
        guard let identity = Self.identity(ofRaw: raw) else {
            throw .invalidCredentials("the keychain item does not hold a Google login")
        }
        try saveBackup(raw: raw, accountId: accountId)
        log.info("captured live login for \(accountId)")
        return identity
    }

    func hasStoredCredentials(forAccountId accountId: UUID) -> Bool {
        store.has(accountId.uuidString)
    }

    func removeStoredCredentials(forAccountId accountId: UUID) {
        removedAccountIds.insert(accountId)
        store.remove(accountId.uuidString)
    }

    /// Keep the live account's backup current: Antigravity refreshes its access
    /// token hourly and writes it back. Writes only when the live login belongs
    /// to `accountId` and changed. Returns true when the backup was updated.
    @discardableResult
    func refreshLiveBackupIfChanged(forAccountId accountId: UUID) throws(AntigravityServiceError) -> Bool {
        guard let liveRaw = try readLive(), let live = Self.identity(ofRaw: liveRaw) else { return false }
        let storedRaw: String
        switch store.lookup(accountId.uuidString) {
        case .found(let raw): storedRaw = raw
        case .missing: return false
        case .storeUnavailable: throw .storeUnavailable
        }
        guard Self.identity(ofRaw: storedRaw)?.providerKey == live.providerKey, storedRaw != liveRaw else { return false }
        try saveBackup(raw: liveRaw, accountId: accountId)
        log.info("refreshed backup of \(accountId) from the live login")
        return true
    }

    // MARK: - Switching

    struct SwitchOutcome: Equatable, Sendable {
        /// The Antigravity app was running, was quit and was opened again.
        var appReopened = false
        /// Short detail when the app could not be opened again.
        var reopenFailed: String?
    }

    /// Make `target` live. With `restartApp`, a running Antigravity app is quit
    /// first (it keeps the login in memory and writes it back on refresh), then
    /// reopened. The live login is re-captured into its owner's backup before
    /// it is overwritten; a login no stored account owns is never overwritten.
    func switchAccount(to target: UUID, from current: UUID?, restartApp: Bool) async throws(AntigravityServiceError) -> SwitchOutcome {
        pendingLoginUndo = nil
        // Read the target first: failing here must not have touched anything.
        let targetRaw: String
        switch store.lookup(target.uuidString) {
        case .found(let raw): targetRaw = raw
        case .missing: throw .noStoredCredentials
        case .storeUnavailable: throw .storeUnavailable
        }
        guard Self.identity(ofRaw: targetRaw) != nil else {
            throw .invalidCredentials("stored credentials for the target are corrupt")
        }

        let apps = restartApp ? await app.runningApps() : []
        try await quit(apps)

        do {
            if let liveRaw = try readLive(), try recaptureLive(liveRaw, preferring: current) == target {
                log.info("target \(target) is already live; backup refreshed")
            } else {
                try writeLive(targetRaw)
                log.info("switched the live Antigravity login to \(target)")
            }
        } catch {
            _ = await reopen(apps)
            throw error
        }

        var outcome = SwitchOutcome()
        if !apps.isEmpty {
            if let failure = await reopen(apps) {
                outcome.reopenFailed = failure
            } else {
                outcome.appReopened = true
            }
        }
        return outcome
    }

    /// Save the live login into the stored account that owns it (same email).
    /// Returns the owner, or nil when the item holds no usable login.
    private func recaptureLive(_ liveRaw: String, preferring current: UUID?) throws(AntigravityServiceError) -> UUID? {
        guard let live = Self.identity(ofRaw: liveRaw) else {
            log.warning("live login unusable; nothing to re-capture")
            return nil
        }
        let entries: [String: String]
        switch store.loadAll() {
        case .loaded(let dict): entries = dict
        case .empty: entries = [:]
        case .failed: throw .storeUnavailable
        }
        func key(of raw: String) -> String? { Self.identity(ofRaw: raw)?.providerKey }

        var owner: (id: UUID, raw: String)?
        if let current, let raw = entries[current.uuidString], key(of: raw) == live.providerKey {
            owner = (current, raw)
        } else {
            for (idString, raw) in entries.sorted(by: { $0.key < $1.key }) where key(of: raw) == live.providerKey {
                if let id = UUID(uuidString: idString) { owner = (id, raw); break }
            }
        }
        guard let owner else {
            log.warning("live login belongs to no stored account; refusing to overwrite it")
            throw .unmanagedLogin(email: live.email)
        }
        if liveRaw != owner.raw { try saveBackup(raw: liveRaw, accountId: owner.id) }
        return owner.id
    }

    // MARK: - Login

    /// Sign in a new account: the live login is saved into its owner's backup
    /// and removed from the keychain, then a Terminal window runs `agy`, whose
    /// sign-in (or the Antigravity app's) writes a new login. The previous
    /// login is put back if the sign-in is cancelled or times out.
    ///
    /// A login equal to the previous one (same refresh token) is ignored while
    /// waiting: that is a running `agy` session writing its old token back.
    func login() async throws(AntigravityServiceError) -> AntigravityIdentity {
        guard let binary = await agyBinaryPath() else { throw .notInstalled }
        guard !loginInProgress else { throw .loginFailed("A login is already in progress.") }
        loginInProgress = true
        loginCancelRequested = false
        pendingLoginUndo = nil
        defer { loginInProgress = false }

        let apps = await app.runningApps()
        try await quit(apps)

        let previousRaw: String?
        let previous: AntigravityIdentity?
        do throws(AntigravityServiceError) {
            previousRaw = try readLive()
            previous = previousRaw.flatMap(Self.identity(ofRaw:))
            if let previousRaw {
                // Never delete a value we cannot read: it may be the only copy.
                guard previous != nil else { throw AntigravityServiceError.invalidCredentials("the keychain item does not hold a Google login") }
                _ = try recaptureLive(previousRaw, preferring: nil)
            }
            try deleteLive()
        } catch {
            _ = await reopen(apps)
            throw error
        }

        let script: URL
        do {
            script = try Self.writeLoginScript(binary: binary)
        } catch {
            try? restoreIfLoggedOut(previousRaw)
            _ = await reopen(apps)
            throw .loginFailed(error.localizedDescription)
        }
        defer { try? FileManager.default.removeItem(at: script.deletingLastPathComponent()) }
        let opened = await MainActor.run { NSWorkspace.shared.open(script) }
        guard opened else {
            try? restoreIfLoggedOut(previousRaw)
            _ = await reopen(apps)
            throw .loginFailed("Could not open Terminal.")
        }
        log.info("[login] waiting for a new sign-in")

        let deadline = Date().addingTimeInterval(Self.loginTimeout)
        let result: Result<AntigravityIdentity, AntigravityServiceError>
        while true {
            try? await Task.sleep(for: Self.loginPollInterval)
            if loginCancelRequested {
                result = .failure(.loginCancelled)
                break
            }
            if let raw = try? readLive(), let identity = Self.identity(ofRaw: raw), identity != previous {
                result = .success(identity)
                break
            }
            if Date() >= deadline {
                result = .failure(.loginTimedOut)
                break
            }
        }

        switch result {
        case .failure(let error):
            try? restoreIfLoggedOut(previousRaw)
            _ = await reopen(apps)
            log.info("[login] ended: \(error.localizedDescription)")
            throw error
        case .success(let identity):
            pendingLoginUndo = previousRaw.map { .restore($0) } ?? .remove
            _ = await reopen(apps)
            log.info("[login] new sign-in found")
            return identity
        }
    }

    func cancelLogin() {
        loginCancelRequested = true
    }

    /// Undo the most recent successful `login()`: put the previous login back.
    func discardPendingLogin() throws(AntigravityServiceError) {
        guard let undo = pendingLoginUndo else { throw .loginFailed("no pending login") }
        switch undo {
        case .restore(let raw): try writeLive(raw)
        case .remove: try deleteLive()
        }
        pendingLoginUndo = nil
        log.info("discarded pending login; previous login restored")
    }

    private func restoreIfLoggedOut(_ previousRaw: String?) throws(AntigravityServiceError) {
        guard let previousRaw, try readLive() == nil else { return }
        try writeLive(previousRaw)
        log.info("[login] previous login restored")
    }

    // MARK: - Usage

    /// Quota of the live login, via `agy usage --json`. `expectedKey` guards
    /// against attributing another login's quota to the account.
    func fetchLiveUsage(expectedKey: String) async throws(AntigravityServiceError) -> AntigravityUsage {
        guard let binary = await agyBinaryPath() else { throw .notInstalled }
        guard let live = try readLiveIdentity() else { throw .notLoggedIn }
        guard live.providerKey == expectedKey else { throw .unmanagedLogin(email: live.email) }

        // A global flag, so it goes before the subcommand. Without it every
        // poll would add a log file to ~/.gemini/antigravity-cli/log.
        guard let result = await CapturedProcess().run(
            executable: binary,
            arguments: ["--log-file", "/dev/null", "usage", "--json"],
            timeout: Self.usageTimeout
        ) else {
            throw .usageFailed("agy timed out")
        }
        return try Self.parseUsage(result.output, status: result.status)
    }

    // MARK: - Processes

    /// Interactive `agy` sessions (with a tty). Each keeps its login in memory
    /// and writes its refreshed token back, which can undo a switch.
    func runningSessionCount() async -> Int {
        guard let result = await CapturedProcess().run(executable: "/bin/ps", arguments: ["-axo", "pid=,tty=,command="], timeout: 5) else {
            return 0
        }
        var count = 0
        for line in String(decoding: result.output, as: UTF8.self).split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard parts.count == 3 else { continue }
            let tty = parts[1]
            let first = parts[2].split(separator: " ").first.map(String.init) ?? ""
            if (first == "agy" || first.hasSuffix("/agy")) && tty != "??" && tty != "?" { count += 1 }
        }
        return count
    }

    func isAppRunning() async -> Bool {
        !(await app.runningApps()).isEmpty
    }

    private func quit(_ apps: [AntigravityApp]) async throws(AntigravityServiceError) {
        guard !apps.isEmpty else { return }
        log.info("[app] quitting Antigravity before changing the login")
        await app.quit(apps)
        let deadline = Date().addingTimeInterval(Self.appQuitTimeout)
        while true {
            let alive = apps.contains { kill($0.pid, 0) == 0 }
            if !alive, !(await app.helpersRunning()) { return }
            if Date() >= deadline {
                log.error("[app] Antigravity still running after \(Int(Self.appQuitTimeout)) s")
                throw .appStillRunning
            }
            try? await Task.sleep(for: .milliseconds(200))
        }
    }

    /// Nil on success, else a short failure detail.
    private func reopen(_ apps: [AntigravityApp]) async -> String? {
        var failure: String?
        for running in apps {
            do {
                try await app.reopen(running)
                log.info("[app] reopened Antigravity")
            } catch {
                log.error("[app] reopen failed: \(error.localizedDescription)")
                failure = error.localizedDescription
            }
        }
        return failure
    }

    // MARK: - Keychain I/O

    private func readLive() throws(AntigravityServiceError) -> String? {
        switch keychain.read() {
        case .found(let raw): return raw
        case .missing: return nil
        case .failed: throw .storeUnavailable
        }
    }

    private func writeLive(_ raw: String) throws(AntigravityServiceError) {
        guard keychain.write(raw) else { throw .keychainWriteFailed }
    }

    private func deleteLive() throws(AntigravityServiceError) {
        guard keychain.delete() else { throw .keychainWriteFailed }
    }

    private func saveBackup(raw: String, accountId: UUID) throws(AntigravityServiceError) {
        guard !removedAccountIds.contains(accountId) else {
            log.warning("refusing to save a backup for removed account \(accountId)")
            throw .noStoredCredentials
        }
        guard store.save(rawAuth: raw, forAccountId: accountId.uuidString) else { throw .storeUnavailable }
    }
}

// MARK: - Parsing

extension AntigravityService {
    private static let base64Prefix = "go-keyring-base64:"
    private static let hexPrefix = "go-keyring-encoded:"

    /// Identity of a raw keychain value, or nil when it is not a Google login.
    static func identity(ofRaw raw: String) -> AntigravityIdentity? {
        guard let data = decodeKeyringValue(raw),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let email = root["id_token_email"] as? String, !email.isEmpty else { return nil }
        let refresh = (root["token"] as? [String: Any])?["refresh_token"] as? String
        return AntigravityIdentity(
            email: email,
            authMethod: root["auth_method"] as? String,
            refreshTokenFingerprint: refresh.map(fingerprint)
        )
    }

    /// go-keyring stores `go-keyring-base64:<base64>` (current) or
    /// `go-keyring-encoded:<hex>` (older); plain values are taken as-is.
    static func decodeKeyringValue(_ raw: String) -> Data? {
        if raw.hasPrefix(base64Prefix) {
            return Data(base64Encoded: String(raw.dropFirst(base64Prefix.count)))
        }
        if raw.hasPrefix(hexPrefix) {
            return hexData(String(raw.dropFirst(hexPrefix.count)))
        }
        return raw.data(using: .utf8)
    }

    static func hexData(_ text: String) -> Data? {
        guard !text.isEmpty, text.count % 2 == 0, text.allSatisfy(\.isHexDigit) else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(text.count / 2)
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(index, offsetBy: 2)
            guard let byte = UInt8(text[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return Data(bytes)
    }

    private static func fingerprint(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private struct UsageEnvelope: Decodable {
        let status: String?
        let response: String?
        let command: Command?

        struct Command: Decodable { let data: Payload? }
        struct Payload: Decodable { let groups: [Group]? }
        struct Group: Decodable {
            let name: String
            let buckets: [Bucket]?
        }
        struct Bucket: Decodable {
            let id: String?
            let window: String?
            let remainingFraction: Double?
            let resetTime: String?

            enum CodingKeys: String, CodingKey {
                case id, window
                case remainingFraction = "remaining_fraction"
                case resetTime = "reset_time"
            }
        }
    }

    static func parseUsage(_ data: Data, status: Int32) throws(AntigravityServiceError) -> AntigravityUsage {
        guard let envelope = try? JSONDecoder().decode(UsageEnvelope.self, from: data) else {
            let text = String(decoding: data, as: UTF8.self)
            if text.localizedCaseInsensitiveContains("not logged in") { throw .notLoggedIn }
            let line = text.split(whereSeparator: \.isNewline).last.map { String($0.prefix(200)) }
            throw .usageFailed(line ?? "agy exited with status \(status)")
        }
        guard envelope.status == "SUCCESS", let groups = envelope.command?.data?.groups else {
            let detail = envelope.response?.split(whereSeparator: \.isNewline).first.map { String($0.prefix(200)) }
            if detail?.localizedCaseInsensitiveContains("not logged in") == true { throw .notLoggedIn }
            throw .usageFailed(detail ?? envelope.status ?? "unexpected response")
        }

        let formatter = ISO8601DateFormatter()
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        // Unstarted windows report the epoch.
        let earliestReal = Date(timeIntervalSince1970: 86_400)

        return AntigravityUsage(groups: groups.map { group in
            let windows: [AntigravityUsage.Window] = (group.buckets ?? []).compactMap { bucket in
                guard let remaining = bucket.remainingFraction, remaining.isFinite else { return nil }
                let id = bucket.id ?? bucket.window ?? ""
                let isWeekly = bucket.window == "weekly" || id.hasSuffix("weekly")
                let reset = bucket.resetTime.flatMap { formatter.date(from: $0) ?? fractional.date(from: $0) }
                return AntigravityUsage.Window(
                    id: id,
                    isWeekly: isWeekly,
                    usedPercent: min(max((1 - remaining) * 100, 0), 100),
                    resetsAt: reset.flatMap { $0 > earliestReal ? $0 : nil }
                )
            }
            return AntigravityUsage.Group(name: group.name, windows: windows)
        })
    }
}

// MARK: - Login script & binary lookup

private extension AntigravityService {
    /// A `.command` file opens in the user's terminal app without needing
    /// Automation permission. It lives in its own temp folder, removed after.
    static func writeLoginScript(binary: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tagteam-agy-login-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let url = dir.appendingPathComponent("Antigravity sign-in.command")
        let quoted = "'" + binary.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let banner = String(localized: "Tagteam: sign in to Antigravity with the account you want to add. Tagteam picks it up automatically; then close this window.", bundle: L10n.bundle)
        let quotedBanner = "'" + banner.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let script = """
        #!/bin/zsh
        clear
        printf '%s\\n\\n' \(quotedBanner)
        exec \(quoted)

        """
        guard FileManager.default.createFile(atPath: url.path, contents: Data(script.utf8), attributes: [.posixPermissions: 0o700]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return url
    }

    static func shellPathLookup() async -> String? {
        guard let result = await CapturedProcess().run(executable: "/bin/zsh", arguments: ["-ilc", "command -v agy"], timeout: 3),
              result.status == 0 else { return nil }
        let raw = String(decoding: result.output, as: UTF8.self)
        let candidate = raw.split(whereSeparator: \.isNewline).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        guard candidate.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: candidate) else { return nil }
        return candidate
    }
}

// MARK: - Live keychain item

/// The `gemini`/`antigravity` generic-password item, through `/usr/bin/security`
/// like go-keyring itself, so its ACL keeps trusting the CLI both sides use.
struct AntigravityKeychain: Sendable {
    enum Read: Equatable {
        case found(String)
        case missing
        case failed
    }

    var service = AntigravityService.keychainService
    var account = AntigravityService.keychainAccount

    func read() -> Read {
        let result = run(["find-generic-password", "-s", service, "-a", account, "-w"])
        // 44 = errSecItemNotFound as reported by the security CLI.
        if result.status == 44 { return .missing }
        guard result.status == 0 else {
            log.error("[keychain] read exited \(result.status)")
            return .failed
        }
        let text = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? .missing : .found(text)
    }

    /// Writes through `security -i` so the secret never shows up in a process
    /// list, then reads it back: interactive mode does not report failures in
    /// its exit status.
    func write(_ raw: String) -> Bool {
        // The interactive parser splits on whitespace and quotes; go-keyring
        // values only ever use these characters.
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "+/=:_-"))
        guard !raw.isEmpty, raw.unicodeScalars.allSatisfy(allowed.contains) else {
            log.error("[keychain] refusing to write a value in an unexpected format")
            return false
        }
        let command = "add-generic-password -U -s \(service) -a \(account) -w \(raw)\n"
        _ = run(["-i"], stdin: command)
        let ok = read() == .found(raw)
        if !ok { log.error("[keychain] write did not stick") }
        return ok
    }

    func delete() -> Bool {
        let status = run(["delete-generic-password", "-s", service, "-a", account]).status
        return status == 0 || status == 44
    }

    private func run(_ args: [String], stdin: String? = nil) -> (status: Int32, output: String) {
        let process = Process()
        let out = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = args
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        let input = stdin.map { _ in Pipe() }
        process.standardInput = input ?? FileHandle.nullDevice
        do {
            try process.run()
            if let input, let stdin {
                input.fileHandleForWriting.write(Data(stdin.utf8))
                try? input.fileHandleForWriting.close()
            }
            let data = out.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, String(data: data, encoding: .utf8) ?? "")
        } catch {
            log.error("[keychain] launch failed: \(error.localizedDescription)")
            return (-1, "")
        }
    }
}

// MARK: - Antigravity app

struct AntigravityApp: Equatable, Sendable {
    let pid: Int32
    let bundleURL: URL
}

/// App operations behind a seam so the switch sequence can be tested without the real app.
protocol AntigravityAppControlling: Sendable {
    func runningApps() async -> [AntigravityApp]
    /// Politely asks the apps to quit (never a force-kill).
    func quit(_ apps: [AntigravityApp]) async
    /// Whether the app's language server (which holds the login) is still running.
    func helpersRunning() async -> Bool
    func reopen(_ app: AntigravityApp) async throws
}

struct SystemAntigravityApp: AntigravityAppControlling {
    private static let helperMarker = "Antigravity.app/Contents/Resources/bin/language_server"

    func runningApps() async -> [AntigravityApp] {
        await MainActor.run {
            NSWorkspace.shared.runningApplications.compactMap { app in
                guard app.bundleIdentifier == AntigravityService.appBundleId, !app.isTerminated,
                      let url = app.bundleURL else { return nil }
                return AntigravityApp(pid: app.processIdentifier, bundleURL: url)
            }
        }
    }

    func quit(_ apps: [AntigravityApp]) async {
        let pids = apps.map(\.pid)
        await MainActor.run {
            for pid in pids { NSRunningApplication(processIdentifier: pid)?.terminate() }
        }
    }

    func helpersRunning() async -> Bool {
        guard let result = await CapturedProcess().run(executable: "/bin/ps", arguments: ["-axo", "command="], timeout: 5) else { return false }
        return String(decoding: result.output, as: UTF8.self).contains(Self.helperMarker)
    }

    func reopen(_ app: AntigravityApp) async throws {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        _ = try await openApplication(at: app.bundleURL, configuration: configuration)
    }

    @MainActor
    private func openApplication(at url: URL, configuration: NSWorkspace.OpenConfiguration) async throws -> NSRunningApplication {
        try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
    }
}
