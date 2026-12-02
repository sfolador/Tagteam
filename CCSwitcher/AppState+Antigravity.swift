import Foundation

private let log = FileLog("AppState+Antigravity")

/// Google Antigravity accounts: refresh, switch, login and import.
///
/// The live login is the `gemini`/`antigravity` keychain item shared by the
/// `agy` CLI and the Antigravity app; see `AntigravityService`.
extension AppState {
    private static let antigravityUsageCacheKey = "com.ccswitcher.antigravityUsage"
    /// Missing value = on: the app would otherwise keep the previous login.
    static let antigravityRestartAppKey = "antigravityRestartApp"

    /// Run a typed-throwing Antigravity call as a `Result`.
    func antigravityResult<T>(_ body: @autoclosure () async throws(AntigravityServiceError) -> T) async -> Result<T, AntigravityServiceError> {
        do throws(AntigravityServiceError) {
            return .success(try await body())
        } catch {
            return .failure(error)
        }
    }

    // MARK: - Refresh

    /// Antigravity half of a refresh cycle. Never throws and never touches
    /// other providers: failures only show up as per-account errors.
    func refreshAntigravity() async {
        let service = AntigravityService.shared
        let binary = await service.agyBinaryPath()
        antigravityAvailable = binary != nil || service.isAppInstalled()
        runningAntigravitySessions = await service.runningSessionCount()
        antigravityAppRunning = await service.isAppRunning()

        guard !accounts(for: .antigravity).isEmpty else { return }
        await syncLiveAntigravityAccount()

        // Only the live login can be sampled; the others keep their last reading.
        guard binary != nil, !isSwitching, !isLoggingInAntigravity,
              let live = activeAntigravityAccount, let key = live.providerAccountId else { return }
        switch await antigravityResult(try await service.fetchLiveUsage(expectedKey: key)) {
        case .success(let usage):
            guard activeAntigravityAccount?.id == live.id else { return }
            antigravityUsage[live.id] = usage
            antigravityUsageSampledAt[live.id] = Date()
            antigravityUsageErrors[live.id] = nil
            saveAntigravityUsageCache()
            let session = usage.tightestSession?.usedPercent ?? -1
            let weekly = usage.tightestWeekly?.usedPercent ?? -1
            log.info("[usage] \(live.id): session=\(session)%, weekly=\(weekly)%")
        case .failure(.notInstalled):
            break
        case .failure(let error):
            // Keep the last sample; show why it is not current.
            log.warning("[usage] \(live.id): \(error.localizedDescription)")
            antigravityUsageErrors[live.id] = UsageErrorState(isExpired: false, isRateLimited: false, message: error.localizedDescription)
        }
    }

    /// The user may sign in with another account in `agy` or the app. When
    /// the keychain now holds a login that matches a stored account, follow
    /// it; an unknown login is left alone (it is not ours to guess at).
    private func syncLiveAntigravityAccount() async {
        guard !isSwitching, !isLoggingInAntigravity else { return }
        guard case .success(.some(let identity)) = await antigravityResult(try await AntigravityService.shared.readLiveIdentity()),
              let index = accounts.firstIndex(where: { $0.provider == .antigravity && $0.providerAccountId == identity.providerKey })
        else { return }
        // The await above left the main actor free; `index` may be stale.
        guard !isSwitching, !isLoggingInAntigravity, accounts.indices.contains(index),
              accounts[index].provider == .antigravity,
              accounts[index].providerAccountId == identity.providerKey else { return }

        if accounts[index].isActive {
            let id = accounts[index].id
            if case .failure(let error) = await antigravityResult(try await AntigravityService.shared.refreshLiveBackupIfChanged(forAccountId: id)) {
                log.warning("[syncLive] Backup refresh failed for \(id): \(error.localizedDescription)")
            }
            return
        }
        markAntigravityLive(accounts[index].id, touchLastUsed: false)
        log.info("[syncLive] keychain now holds stored account \(self.activeAntigravityAccount?.id.uuidString ?? "?"); marked live")
    }

    // MARK: - Switch

    func switchAntigravity(to account: Account, refreshAfter: Bool) async -> Bool {
        if activeAntigravityAccount?.id == account.id {
            log.info("[switch] No switch needed (already live)")
            return true
        }
        guard !isSwitching, !isLoggingIn, !isLoggingInCodex, !isLoggingInAntigravity else {
            log.warning("[switch] Skipped: another switch or a login is in progress")
            return false
        }
        isSwitching = true
        isLoading = true
        log.info("[switch] ===== Switching Antigravity to \(account.id) =====")
        let restartApp = UserDefaults.standard.object(forKey: Self.antigravityRestartAppKey) as? Bool ?? true
        let result = await antigravityResult(try await AntigravityService.shared.switchAccount(
            to: account.id, from: activeAntigravityAccount?.id, restartApp: restartApp
        ))
        isSwitching = false

        let outcome: AntigravityService.SwitchOutcome
        switch result {
        case .failure(let error):
            errorMessage = error.localizedDescription
            isLoading = false
            log.error("[switch] Failed: \(error.localizedDescription)")
            return false
        case .success(let value):
            outcome = value
        }

        markAntigravityLive(account.id, touchLastUsed: true)
        recordLastActive(account)
        runningAntigravitySessions = await AntigravityService.shared.runningSessionCount()
        antigravityAppRunning = await AntigravityService.shared.isAppRunning()

        if refreshAfter {
            await refresh()
        } else {
            isLoading = false
        }
        // refresh() clears errorMessage, so surface the warning afterwards.
        if let detail = outcome.reopenFailed {
            errorMessage = String(localized: "Switched Antigravity account, but Antigravity could not be reopened: \(detail)", bundle: L10n.bundle)
        }
        log.info("[switch] ===== Switch completed =====")
        return true
    }

    // MARK: - Login & import

    /// Sign in a new account through `agy` in Terminal (or the Antigravity
    /// app) and add it; it joins the active profile, if any.
    func loginNewAntigravityAccount() async {
        guard !isSwitching, !isLoggingIn, !isLoggingInCodex, !isLoggingInAntigravity else {
            log.warning("[login] Skipped: a switch or another login is in progress")
            return
        }
        isLoggingInAntigravity = true
        errorMessage = nil

        var adopted = false
        switch await antigravityResult(try await AntigravityService.shared.login()) {
        case .failure(.loginCancelled):
            log.info("[login] Cancelled")
        case .failure(let error):
            errorMessage = error.localizedDescription
            log.error("[login] \(error.localizedDescription)")
        case .success(let identity):
            adopted = await adoptAntigravityIdentity(identity)
            if !adopted, case .failure(let error) = await antigravityResult(try await AntigravityService.shared.discardPendingLogin()) {
                log.error("[login] discardPendingLogin failed: \(error.localizedDescription)")
            }
        }
        isLoggingInAntigravity = false
        if adopted {
            await refresh()
        }
    }

    /// Adopt the login Antigravity already uses as an account.
    func importCurrentAntigravityLogin() async {
        guard !isSwitching, !isLoggingIn, !isLoggingInCodex, !isLoggingInAntigravity else {
            log.warning("[import] Skipped: a switch or login is in progress")
            return
        }
        isLoggingInAntigravity = true
        errorMessage = nil

        var adopted = false
        switch await antigravityResult(try await AntigravityService.shared.readLiveIdentity()) {
        case .failure(let error):
            errorMessage = error.localizedDescription
        case .success(nil):
            errorMessage = AntigravityServiceError.notLoggedIn.localizedDescription
        case .success(.some(let identity)):
            adopted = await adoptAntigravityIdentity(identity)
        }
        isLoggingInAntigravity = false
        if adopted {
            await refresh()
        }
    }

    func cancelAntigravityLogin() {
        Task { await AntigravityService.shared.cancelLogin() }
    }

    /// Store the live login as a (new or existing) account and make it live.
    /// De-duplicated by the Google account email.
    private func adoptAntigravityIdentity(_ identity: AntigravityIdentity) async -> Bool {
        let key = identity.providerKey
        let existing = accounts.firstIndex { $0.provider == .antigravity && $0.providerAccountId == key }
        let accountId = existing.map { accounts[$0].id } ?? UUID()

        switch await antigravityResult(try await AntigravityService.shared.captureLive(forAccountId: accountId)) {
        case .failure(let error):
            errorMessage = error.localizedDescription
            log.error("[adopt] Capture failed: \(error.localizedDescription)")
            return false
        case .success(let captured) where captured.providerKey != key:
            // The login changed between reading and capturing it.
            if existing == nil {
                await AntigravityService.shared.removeStoredCredentials(forAccountId: accountId)
            }
            errorMessage = String(localized: "The Antigravity login changed while it was being added. Try again.", bundle: L10n.bundle)
            return false
        case .success:
            break
        }

        let account: Account
        if let existing {
            accounts[existing].providerAccountId = key
            account = accounts[existing]
            log.info("[adopt] Existing account \(account.id); backup refreshed")
        } else {
            account = Account(
                id: accountId,
                email: identity.email,
                displayName: identity.email,
                provider: .antigravity,
                providerAccountId: key
            )
            accounts.append(account)
            joinActiveProfile(account)
            log.info("[adopt] Created Antigravity account \(account.id)")
        }
        markAntigravityLive(account.id, touchLastUsed: true)
        recordLastActive(account)
        return true
    }

    private func markAntigravityLive(_ id: UUID, touchLastUsed: Bool) {
        for i in accounts.indices where accounts[i].provider == .antigravity {
            accounts[i].isActive = (accounts[i].id == id)
            if touchLastUsed, accounts[i].id == id {
                accounts[i].lastUsed = Date()
            }
        }
        activeAntigravityAccount = accounts.first { $0.id == id }
        saveAccounts()
    }

    // MARK: - Usage cache

    private struct CachedUsage: Codable {
        let usage: AntigravityUsage
        let sampledAt: Date
    }

    func loadAntigravityUsageCache() {
        guard let data = UserDefaults.standard.data(forKey: Self.antigravityUsageCacheKey),
              let decoded = try? JSONDecoder().decode([String: CachedUsage].self, from: data) else { return }
        let known = Set(accounts.filter { $0.provider == .antigravity }.map(\.id))
        for (key, entry) in decoded {
            guard let id = UUID(uuidString: key), known.contains(id) else { continue }
            antigravityUsage[id] = entry.usage
            antigravityUsageSampledAt[id] = entry.sampledAt
        }
    }

    private func saveAntigravityUsageCache() {
        var entries: [String: CachedUsage] = [:]
        for (id, usage) in antigravityUsage {
            guard let sampledAt = antigravityUsageSampledAt[id] else { continue }
            entries[id.uuidString] = CachedUsage(usage: usage, sampledAt: sampledAt)
        }
        if let data = try? JSONEncoder().encode(entries) {
            UserDefaults.standard.set(data, forKey: Self.antigravityUsageCacheKey)
        }
    }

    /// Drop a removed account's readings so a re-added account starts clean.
    func forgetAntigravityUsage(_ id: UUID) {
        guard antigravityUsage[id] != nil || antigravityUsageErrors[id] != nil else { return }
        antigravityUsage[id] = nil
        antigravityUsageSampledAt[id] = nil
        antigravityUsageErrors[id] = nil
        saveAntigravityUsageCache()
    }
}
