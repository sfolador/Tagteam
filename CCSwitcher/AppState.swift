import SwiftUI
import Combine
import WidgetKit

private let log = FileLog("AppState")

/// Central app state managing accounts, usage data, and active sessions.
@MainActor
final class AppState: ObservableObject {
    // MARK: - Published State

    @Published var accounts: [Account] = []
    @Published var activeAccount: Account?
    @Published var accountUsage: [UUID: UsageAPIResponse] = [:]
    /// When each account's usage sample was actually taken. Accounts are polled
    /// round-robin (active + one other per cycle), so a card can be showing a
    /// reading several cycles old; without this the UI would render a stale
    /// percentage exactly like a live one, and auto-switch could not tell
    /// which samples this cycle actually verified.
    @Published var accountUsageSampledAt: [UUID: Date] = [:]
    @Published var usageSummary: UsageSummary = .empty
    @Published var recentActivity: [DailyActivity] = []
    @Published var activeSessions: [SessionInfo] = []
    @Published var isLoading = false
    @Published var isLoggingIn = false
    @Published var errorMessage: String?
    @Published var claudeAvailable = false
    @Published var lastUsageRefresh: Date?
    @Published var costSummary: CostSummary = .empty
    @Published var activityStats: ActivityStats = .empty

    // Store errors as special struct to surface in UI
    struct UsageErrorState {
        let isExpired: Bool
        let isRateLimited: Bool
        let message: String
    }
    
    @Published var accountUsageErrors: [UUID: UsageErrorState] = [:]

    // MARK: - Profiles & Codex (contract: see AppState+Profiles.swift)

    @Published var profiles: [Profile] = []
    /// nil = no profile active ("All accounts").
    @Published var activeProfileId: UUID?
    /// Live Codex account. `activeAccount` keeps meaning the live Claude account.
    @Published var activeCodexAccount: Account?
    @Published var codexUsage: [UUID: CodexUsage] = [:]
    @Published var codexUsageSampledAt: [UUID: Date] = [:]
    @Published var codexUsageErrors: [UUID: UsageErrorState] = [:]
    @Published var codexAvailable = false
    @Published var isSwitchingProfile = false
    @Published var isLoggingInCodex = false
    /// Running `codex` processes; non-zero means a switch may be undone by a live session.
    @Published var runningCodexSessions = 0
    /// The shared `codex app-server` daemon is up; it keeps the login it started with.
    @Published var codexAppServerRunning = false
    @Published var codexDesktopRunning = false

    // MARK: - Antigravity (contract: see AppState+Antigravity.swift)

    /// Live Antigravity account (the login in the `gemini`/`antigravity` keychain item).
    @Published var activeAntigravityAccount: Account?
    /// Last quota sample per account. Only the live account can be sampled
    /// (`agy usage`), so the others keep the reading taken while they were
    /// live; persisted so it survives a relaunch.
    @Published var antigravityUsage: [UUID: AntigravityUsage] = [:]
    @Published var antigravityUsageSampledAt: [UUID: Date] = [:]
    @Published var antigravityUsageErrors: [UUID: UsageErrorState] = [:]
    /// The `agy` CLI or the Antigravity app is installed.
    @Published var antigravityAvailable = false
    @Published var isLoggingInAntigravity = false
    /// Interactive `agy` sessions; each keeps the account it started with.
    @Published var runningAntigravitySessions = 0
    @Published var antigravityAppRunning = false

    // MARK: - Services

    private let claudeService = ClaudeService.shared
    private let statsParser = StatsParser.shared
    private let costParser = CostParser.shared
    private let activityParser = ActivityParser.shared
    private let keychain = KeychainService.shared
    private let claudeDesktop = ClaudeDesktopService()

    private let accountsKey = "com.ccswitcher.accounts"
    private let profilesKey = "com.ccswitcher.profiles"
    private let activeProfileIdKey = "com.ccswitcher.activeProfileId"
    private var refreshTimer: Timer?

    // MARK: - Usage polling state

    /// Re-entrancy guard: overlapping refreshes (timer + manual button + post-switch)
    /// would each burst per-account usage requests and trip the endpoint's rate limit.
    private var isRefreshing = false

    /// Round-robin cursor over non-active accounts: each refresh cycle fetches usage
    /// for the active account plus ONE other, instead of all of them. The usage
    /// endpoint's rate limit is tight and shared with every running Claude Code
    /// session's own polling, so fewer requests per cycle beats a full sweep.
    private var usageFetchCursor = 0

    /// Same round-robin, separate cursor for Codex accounts: the two providers'
    /// rate limits are unrelated, so neither should consume the other's turn.
    private var codexFetchCursor = 0

    /// Per-account "leave it alone until" timestamps. The usage endpoint enforces a
    /// long-window per-account quota - observed Retry-After values run into tens of
    /// minutes - so once an account is rate-limited, polling it again before the
    /// server-given deadline just burns more quota. Stale samples are kept meanwhile.
    private var usageRetryNotBefore: [UUID: Date] = [:]

    /// When the current/most recent refresh cycle began. Auto-switch uses it to
    /// tell which usage samples were taken by THIS cycle (already fresh — no
    /// verification request needed) versus retained from earlier ones.
    private var lastCycleStart: Date = .distantPast

    /// One switch (manual or automatic) may mutate live credentials at a time.
    /// `switchTo` suspends across subprocess and keychain work while the UI stays
    /// responsive, so without this a second switch — a user click during an
    /// auto-switch verification, or vice versa — could interleave keychain and
    /// ~/.claude.json writes with the first.
    /// Shared by Claude and Codex switches (and read by AppState+Profiles).
    @Published var isSwitching = false

    // MARK: - Auto-switch

    /// Whether proactive auto-switch is on (written by SettingsView via @AppStorage).
    private var autoSwitchEnabled: Bool {
        UserDefaults.standard.bool(forKey: "autoSwitchEnabled")
    }

    /// Utilization percentage at which we switch. Defaults to 90 when unset.
    private var autoSwitchThreshold: Double {
        let stored = UserDefaults.standard.double(forKey: "autoSwitchThreshold")
        return stored == 0 ? 90 : stored
    }

    /// A candidate must sit at least this far below the threshold to be eligible,
    /// so two accounts hovering at the line never ping-pong.
    private let autoSwitchHysteresis: Double = 10

    /// Minimum gap between two automatic switches, to avoid rapid flip-flopping.
    private let autoSwitchCooldown: TimeInterval = 300

    var lastAutoSwitchAt: Date?
    private var isEvaluatingAutoSwitch = false

    // MARK: - Initialization

    init() {
        log.info("[init] Loading accounts from UserDefaults...")
        loadAccounts()
        loadProfiles()
        loadAntigravityUsageCache()
        Task { await autoMapClaudeDesktopFolders() }
        log.info("[init] Loaded \(self.accounts.count) accounts, active: \(self.activeAccount?.id.uuidString ?? "none")")
    }

    // MARK: - Refresh

    /// Refresh everything, then decide whether to auto-switch.
    ///
    /// The two halves are deliberately separate: `refreshData()` holds the
    /// `isRefreshing` re-entrancy guard for its whole body, so evaluating
    /// auto-switch *inside* it would mean the `switchTo() -> refresh()` that
    /// follows an automatic switch gets swallowed by that guard — leaving the
    /// spinner stuck and the new active account showing pre-switch numbers.
    /// And when `refreshData()` did NOT run (login in progress, another refresh
    /// already running), auto-switch must not be evaluated either: it would act
    /// on state mid-mutation — swapping credentials during a login, or deciding
    /// on samples a concurrent refresh is rewriting.
    func refresh() async {
        guard await refreshData() else { return }
        await evaluateAutoSwitch()
    }

    /// Returns true only when a full refresh actually ran.
    private func refreshData() async -> Bool {
        guard !isLoggingIn, !isLoggingInCodex, !isLoggingInAntigravity, !isSwitchingProfile else {
            log.info("[refresh] Skipping: login or profile switch in progress")
            return false
        }
        guard !isRefreshing else {
            log.info("[refresh] Skipping: refresh already in progress")
            return false
        }
        isRefreshing = true
        defer { isRefreshing = false }
        lastCycleStart = Date()
        isLoading = true
        errorMessage = nil

        claudeAvailable = await claudeService.isClaudeAvailable()
        log.info("[refresh] Claude available: \(self.claudeAvailable)")

        if claudeAvailable {
            do {
                let status = try await claudeService.getAuthStatus()
                updateActiveAccount(from: status)
            } catch {
                log.error("[refresh] getAuthStatus failed: \(error.localizedDescription)")
                errorMessage = error.localizedDescription
            }
        }

        await autoMapClaudeDesktopFolders()

        // Codex never breaks the Claude refresh: every failure inside is
        // caught and recorded per account.
        await refreshCodex()
        await refreshAntigravity()

        // Passive token health check (no CLI calls, keychain reads only)
        diagnoseTokenHealth()

        // Fetch usage limits for all accounts
        await fetchAllAccountUsage()
        lastUsageRefresh = Date()

        usageSummary = statsParser.getUsageSummary()
        recentActivity = statsParser.getRecentActivity(days: 7)
        activeSessions = statsParser.getActiveSessions()

        // JSONL parsing: walk filesystem once via the shared cache, then
        // pull aggregated outputs. The actor's executor is off the main
        // thread, so awaiting these does not block the UI.
        await SessionParseCacheV2.shared.refreshFromFilesystem()
        let cost = await costParser.getCostSummary()
        let activity = await activityParser.getTodayStats()
        costSummary = cost
        activityStats = activity

        log.info("[refresh] Usage: weekly=\(self.usageSummary.weeklyMessages) msgs, \(self.activeSessions.count) active sessions, today=$\(String(format: "%.2f", cost.todayCost)) turns=\(activity.conversationTurns)")

        updateWidgetData()
        isLoading = false
        return true
    }

    func startAutoRefresh(interval: TimeInterval = 300) {
        stopAutoRefresh()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                await self.refresh()
            }
        }
    }

    func stopAutoRefresh() {
        refreshTimer?.invalidate()
        refreshTimer = nil
    }

    // MARK: - Account Management

    func addAccount() async {
        log.info("[addAccount] Starting add current account flow...")
        guard claudeAvailable else {
            errorMessage = String(localized: "Claude CLI not found", bundle: L10n.bundle)
            log.error("[addAccount] Aborted: Claude CLI not found")
            return
        }

        do {
            let status = try await claudeService.getAuthStatus()
            guard status.loggedIn else {
                errorMessage = String(localized: "Not logged in to Claude. Run 'claude auth login' first.", bundle: L10n.bundle)
                log.error("[addAccount] Aborted: not logged in")
                return
            }
            guard let email = status.email else {
                errorMessage = shadowedIdentityMessage(status)
                log.error("[addAccount] Aborted: CLI reports authMethod=\(status.authMethod ?? "nil") without an account identity")
                return
            }
            log.info("[addAccount] Current auth: logged in, sub=\(status.subscriptionType ?? "nil")")

            if accounts.contains(where: { $0.provider == .claudeCode && $0.email == email }) {
                errorMessage = String(localized: "Account already exists", bundle: L10n.bundle)
                log.warning("[addAccount] Aborted: duplicate account")
                return
            }

            let account = Account(
                email: email,
                displayName: status.orgName ?? email,
                provider: .claudeCode,
                orgName: status.orgName,
                subscriptionType: status.subscriptionType,
                isActive: !accounts.contains { $0.provider == .claudeCode }
            )
            log.info("[addAccount] Created account model, id=\(account.id)")

            log.info("[addAccount] Capturing token from keychain...")
            let captured = claudeService.captureCurrentCredentials(forAccountId: account.id.uuidString)
            if !captured {
                errorMessage = String(localized: "Could not capture auth token from keychain", bundle: L10n.bundle)
                log.error("[addAccount] Token capture failed!")
                return
            }
            log.info("[addAccount] Token captured successfully")

            if account.isActive {
                activeAccount = account
                log.info("[addAccount] First Claude account, setting as active")
            }

            accounts.append(account)
            saveAccounts()
            joinActiveProfile(account)
            log.info("[addAccount] Account saved. Total accounts: \(self.accounts.count)")
        } catch {
            errorMessage = error.localizedDescription
            log.error("[addAccount] Error: \(error.localizedDescription)")
        }
    }

    func loginNewAccount() async {
        log.info("[loginNewAccount] ===== Starting login new account flow =====")
        guard claudeAvailable else {
            errorMessage = String(localized: "Claude CLI not found", bundle: L10n.bundle)
            log.error("[loginNewAccount] Aborted: Claude CLI not found")
            return
        }
        // One credential mutation at a time (same guard as switchTo). A login
        // entering while a switch is suspended mid-swap would back up the
        // WRONG live credential under the old active account's id — quietly
        // destroying that account's usable backup. Also blocks double-clicks.
        guard !isSwitching, !isLoggingIn, !isLoggingInCodex, !isLoggingInAntigravity else {
            log.warning("[loginNewAccount] Skipped: a switch or another login is in progress")
            return
        }

        isLoggingIn = true
        errorMessage = nil

        do {
            // 1. Back up current account (token + oauthAccount) before login overwrites them
            if let current = activeAccount {
                log.info("[loginNewAccount] Step 1: Backing up current account (\(current.email))...")
                let backed = claudeService.captureCurrentCredentials(forAccountId: current.id.uuidString)
                log.info("[loginNewAccount] Step 1: Backup result: \(backed)")
            } else {
                log.info("[loginNewAccount] Step 1: No active account, skipping backup")
            }

            // 2. Run `claude auth login` — this overwrites both keychain and ~/.claude.json
            log.info("[loginNewAccount] Step 2: Running `claude auth login`...")
            try await claudeService.login()
            log.info("[loginNewAccount] Step 2: Login process completed")

            // 3. Read the new identity from ~/.claude.json
            log.info("[loginNewAccount] Step 3: Reading post-login state...")
            let status = try await claudeService.getAuthStatus()
            guard status.loggedIn else {
                errorMessage = String(localized: "Login did not complete", bundle: L10n.bundle)
                log.error("[loginNewAccount] Step 3: Not logged in after login!")
                isLoggingIn = false
                return
            }
            guard let email = status.email else {
                errorMessage = shadowedIdentityMessage(status)
                log.error("[loginNewAccount] Step 3: CLI reports authMethod=\(status.authMethod ?? "nil") without an account identity")
                isLoggingIn = false
                return
            }
            log.info("[loginNewAccount] Step 3: Logged in as \(email)")

            // 4. Check for duplicate — if exists, refresh its backup and make it
            // the active account. The login DID change what the CLI is
            // authenticated as; returning without updating our model left the
            // menu bar and switcher presenting an account the CLI was no longer
            // using. The capture CAN also fail (e.g. the backup store refuses
            // writes while unreadable); claiming "credentials refreshed" then
            // would leave a stale backup behind an explicit success message.
            if let existing = accounts.firstIndex(where: { $0.provider == .claudeCode && $0.email == email }) {
                log.info("[loginNewAccount] Step 4: Account already exists, refreshing backup and marking it active")
                let captured = claudeService.captureCurrentCredentials(forAccountId: accounts[existing].id.uuidString)
                for i in accounts.indices where accounts[i].provider == .claudeCode {
                    accounts[i].isActive = (i == existing)
                }
                accounts[existing].lastUsed = Date()
                activeAccount = accounts[existing]
                // A login is a deliberate account choice; grant it the same
                // auto-switch grace period a manual switch gets.
                lastAutoSwitchAt = Date()
                saveAccounts()
                if captured {
                    errorMessage = String(localized: "Account already exists - credentials refreshed", bundle: L10n.bundle)
                } else {
                    log.error("[loginNewAccount] Step 4: Backup capture FAILED for existing account")
                    errorMessage = String(localized: "Could not capture credentials", bundle: L10n.bundle)
                }
                isLoggingIn = false
                return
            }

            // 5. Create new account and capture credentials (token + oauthAccount)
            let account = Account(
                email: email,
                displayName: status.orgName ?? email,
                provider: .claudeCode,
                orgName: status.orgName,
                subscriptionType: status.subscriptionType,
                isActive: true
            )
            log.info("[loginNewAccount] Step 5: Created account, id=\(account.id)")

            let captured = claudeService.captureCurrentCredentials(forAccountId: account.id.uuidString)
            if !captured {
                errorMessage = String(localized: "Could not capture credentials", bundle: L10n.bundle)
                log.error("[loginNewAccount] Step 5: Capture failed!")
                isLoggingIn = false
                return
            }

            // 6. Mark new account as active
            for i in accounts.indices where accounts[i].provider == .claudeCode {
                accounts[i].isActive = false
            }
            accounts.append(account)
            activeAccount = account
            joinActiveProfile(account)
            // A login is a deliberate account choice; grant it the same
            // auto-switch grace period a manual switch gets.
            lastAutoSwitchAt = Date()
            saveAccounts()
            log.info("[loginNewAccount] Step 6: New account active. Total: \(self.accounts.count)")

            isLoggingIn = false
            await refresh()
            log.info("[loginNewAccount] ===== Login completed =====")
        } catch {
            errorMessage = error.localizedDescription
            isLoggingIn = false
            log.error("[loginNewAccount] Error: \(error.localizedDescription)")
        }
    }

    func updateAccountLabel(_ account: Account, label: String?) {
        guard let index = accounts.firstIndex(where: { $0.id == account.id }) else { return }
        let trimmed = label?.trimmingCharacters(in: .whitespaces)
        accounts[index].customLabel = (trimmed?.isEmpty == true) ? nil : trimmed
        if accounts[index].isActive {
            setLive(accounts[index])
        }
        saveAccounts()
        updateWidgetData()
        log.info("[updateAccountLabel] Set label for \(account.email): \(trimmed ?? "nil")")
    }

    func setExcludedFromAutoSwitch(_ account: Account, excluded: Bool) {
        guard let index = accounts.firstIndex(where: { $0.id == account.id }) else { return }
        accounts[index].excludedFromAutoSwitch = excluded ? true : nil
        if accounts[index].isActive {
            setLive(accounts[index])
        }
        saveAccounts()
        log.info("[setExcludedFromAutoSwitch] \(account.id) excluded=\(excluded)")
    }

    func removeAccount(_ account: Account) {
        log.info("[removeAccount] Removing account \(account.id)")
        switch account.provider {
        case .codex:
            Task { await CodexService.shared.removeStoredCredentials(forAccountId: account.id) }
        case .antigravity:
            Task { await AntigravityService.shared.removeStoredCredentials(forAccountId: account.id) }
        case .claudeCode:
            keychain.removeAccountBackup(forAccountId: account.id.uuidString)
        }
        accounts.removeAll { $0.id == account.id }
        scrubFromProfiles(account.id)
        // Drop every per-account cache too, or a re-added account inherits the
        // removed one's readings, error banner and rate-limit park.
        accountUsage[account.id] = nil
        accountUsageSampledAt[account.id] = nil
        accountUsageErrors[account.id] = nil
        usageRetryNotBefore[account.id] = nil
        codexUsage[account.id] = nil
        codexUsageSampledAt[account.id] = nil
        codexUsageErrors[account.id] = nil
        forgetAntigravityUsage(account.id)
        if account.provider == .antigravity {
            // Same as Codex: the login may still be in the keychain item, and
            // with no live account recorded it is not re-captured.
            if account.isActive {
                activeAntigravityAccount = nil
                if let next = profileAccounts(for: .antigravity).first ?? accounts(for: .antigravity).first {
                    log.info("[removeAccount] Removed live Antigravity account, switching to next remaining")
                    Task { await switchTo(next) }
                }
            }
        } else if account.provider == .codex {
            // The removed login may still sit in auth.json; with no live
            // account recorded, switchTo(_:) skips re-capturing it into a
            // backup we just deleted.
            if account.isActive {
                activeCodexAccount = nil
                if let next = profileAccounts(for: .codex).first ?? accounts(for: .codex).first {
                    log.info("[removeAccount] Removed live Codex account, switching to next remaining")
                    Task { await switchTo(next) }
                }
            }
        } else if account.isActive, let first = accounts.first(where: { $0.provider == account.provider }) {
            let firstIndex = accounts.firstIndex(where: { $0.id == first.id })!
            accounts[firstIndex].isActive = true
            activeAccount = accounts[firstIndex]
            log.info("[removeAccount] Removed active account, switching to first remaining")
            Task { await switchTo(first) }
        }
        saveAccounts()
        log.info("[removeAccount] Done. Remaining accounts: \(self.accounts.count)")
    }

    func switchTo(_ account: Account) async {
        _ = await performSwitch(account, refreshAfter: true)
    }

    /// Switch routed by provider. Returns true when `account` is live afterwards.
    /// `refreshAfter: false` lets `activateProfile` switch two providers and
    /// refresh once. On failure `errorMessage` is set (except for no-op paths).
    func performSwitch(_ account: Account, refreshAfter: Bool) async -> Bool {
        switch account.provider {
        case .codex:
            return await switchCodex(to: account, refreshAfter: refreshAfter)
        case .antigravity:
            return await switchAntigravity(to: account, refreshAfter: refreshAfter)
        case .claudeCode:
            return await switchClaude(to: account, refreshAfter: refreshAfter)
        }
    }

    private func switchClaude(to account: Account, refreshAfter: Bool) async -> Bool {
        guard let currentActive = activeAccount, currentActive.id != account.id else {
            log.info("[switchTo] No switch needed (same account or no active account)")
            return activeAccount?.id == account.id
        }

        log.info("[switchTo] ===== Switching from \(currentActive.email) to \(account.email) =====")

        // One credential mutation at a time: a switch already in flight (its
        // awaits leave the main actor free) or a running login must finish
        // before another switch may touch the keychain and ~/.claude.json.
        guard !isSwitching, !isLoggingIn, !isLoggingInCodex, !isLoggingInAntigravity else {
            log.warning("[switchTo] Skipped: another switch or a login is in progress")
            return false
        }
        isSwitching = true
        defer { isSwitching = false }

        // Pre-switch: resolve the target's backup ONCE and hand it down.
        // "The store is briefly unreadable" and "no backup exists" are
        // different problems with different fixes — don't send the user to
        // re-authenticate over a locked keychain. Passing the resolved backup
        // into switchAccount also removes its second lookup, which collapsed
        // exactly this distinction one layer down.
        let targetBackup: AccountBackup
        switch keychain.lookupAccountBackup(forAccountId: account.id.uuidString) {
        case .found(let backup):
            targetBackup = backup
        case .missing:
            log.error("[switchTo] ABORT: no backup for target account")
            errorMessage = String(localized: "No stored credentials for \(account.displayEmail(obfuscated: !UserDefaults.standard.bool(forKey: "showFullEmail"))). Use re-authenticate to fix.", bundle: L10n.bundle)
            return false
        case .storeUnavailable:
            log.error("[switchTo] ABORT: backup store unreadable right now")
            errorMessage = String(localized: "Credential storage is temporarily unavailable. Try again shortly.", bundle: L10n.bundle)
            return false
        }

        // Any switch, deliberate or automatic, restarts the auto-switch cooldown:
        // a user who knowingly picks an account sitting at 95% must not be
        // auto-switched away from it seconds later by the refresh that follows.
        lastAutoSwitchAt = Date()

        isLoading = true
        do {
            let outcome = try await claudeService.switchAccount(from: currentActive, to: account, targetBackup: targetBackup)

            // Only Claude accounts: a Codex account stays live independently.
            for i in accounts.indices where accounts[i].provider == account.provider {
                accounts[i].isActive = (accounts[i].id == account.id)
                if accounts[i].id == account.id {
                    accounts[i].lastUsed = Date()
                }
            }
            activeAccount = account
            saveAccounts()
            recordLastActive(account)

            if refreshAfter {
                await refresh()
            }
            // The Claude Code switch is done and stays done whatever happens to the desktop app.
            let desktopWarning = await followClaudeDesktop(to: account)
            // `refresh()` clears errorMessage, so surface the warning afterwards.
            if let shadowedBy = outcome.shadowedBy {
                errorMessage = String(localized: "Switched to \(account.displayEmail(obfuscated: !UserDefaults.standard.bool(forKey: "showFullEmail"))), but the Claude CLI is authenticating via \(shadowedBy) instead of the stored login, so it will not use this account.", bundle: L10n.bundle)
            }
            if let desktopWarning {
                errorMessage = [errorMessage, desktopWarning].compactMap { $0 }.joined(separator: "\n")
            }
            log.info("[switchTo] ===== Switch completed =====")
            return true
        } catch {
            errorMessage = error.localizedDescription
            isLoading = false
            log.error("[switchTo] Switch failed: \(error.localizedDescription)")
            return false
        }
    }

    /// Codex switch: swaps `~/.codex/auth.json`. A nil live account (none yet,
    /// or just removed) is allowed — there is simply nothing to re-capture.
    private func switchCodex(to account: Account, refreshAfter: Bool) async -> Bool {
        if activeCodexAccount?.id == account.id {
            log.info("[switchCodex] No switch needed (already live)")
            return true
        }
        guard !isSwitching, !isLoggingIn, !isLoggingInCodex, !isLoggingInAntigravity else {
            log.warning("[switchCodex] Skipped: another switch or a login is in progress")
            return false
        }
        isSwitching = true
        defer { isSwitching = false }

        let currentId = activeCodexAccount?.id
        log.info("[switchCodex] ===== Switching Codex to \(account.id) =====")
        isLoading = true
        // Missing value = on: the daemon would otherwise keep the old account.
        let restartAppServer = UserDefaults.standard.object(forKey: "codexRestartAppServer") as? Bool ?? true
        let restart: CodexService.SwitchOutcome
        if restartAppServer {
            switch await codexResult(try await CodexService.shared.switchAccountRestartingAppServer(to: account.id, from: currentId)) {
            case .failure(let error):
                errorMessage = error.localizedDescription
                isLoading = false
                log.error("[switchCodex] Switch failed: \(error.localizedDescription)")
                return false
            case .success(let outcome):
                restart = outcome
            }
        } else {
            switch await codexResult(try await CodexService.shared.switchAccount(to: account.id, from: currentId)) {
            case .failure(let error):
                // .unmanagedLogin included: state stays untouched, the views offer
                // the deep link to Codex settings.
                errorMessage = error.localizedDescription
                isLoading = false
                log.error("[switchCodex] Switch failed: \(error.localizedDescription)")
                return false
            case .success:
                restart = CodexService.SwitchOutcome()
            }
        }
        if case .restartFailed(let detail) = restart.daemon {
            errorMessage = String(localized: "Switched Codex account, but the Codex app-server could not be restarted: \(detail). Restart it with `codex app-server daemon restart`.", bundle: L10n.bundle)
        } else if let detail = restart.reopenFailed {
            errorMessage = String(localized: "Switched Codex account, but ChatGPT (Codex) could not be reopened: \(detail)", bundle: L10n.bundle)
        }

        for i in accounts.indices where accounts[i].provider == .codex {
            accounts[i].isActive = (accounts[i].id == account.id)
            if accounts[i].id == account.id {
                accounts[i].lastUsed = Date()
            }
        }
        activeCodexAccount = accounts.first { $0.id == account.id }
        saveAccounts()
        recordLastActive(account)
        runningCodexSessions = await CodexService.shared.runningCodexProcessCount()
        codexAppServerRunning = await CodexService.shared.isAppServerDaemonRunning()
        codexDesktopRunning = await CodexService.shared.isDesktopAppRunning()

        if refreshAfter {
            await refresh()
        }
        log.info("[switchCodex] ===== Switch completed =====")
        return true
    }

    // MARK: - Claude desktop app

    /// Missing value = on: without it the desktop app keeps the previous login.
    var claudeDesktopFollowEnabled: Bool {
        UserDefaults.standard.object(forKey: "claudeDesktopFollow") as? Bool ?? true
    }

    /// Existing `Claude*` user-data folders, for the settings picker.
    func discoverClaudeDesktopFolders() async -> [ClaudeDesktopService.Folder] {
        await claudeDesktop.discoverFolders()
    }

    /// Gives every Claude account without a folder the `Claude*` folder whose
    /// `lastKnownAccountUuid` equals the account's `oauthAccount.accountUuid`.
    /// The folder scan is a few tiny reads; the keychain is only touched when an
    /// unclaimed folder with a UUID exists.
    func autoMapClaudeDesktopFolders() async {
        let pending = accounts.filter { $0.provider == .claudeCode && $0.claudeDesktopDataDir == nil }
        guard !pending.isEmpty else { return }
        let claimed = Set(accounts.compactMap(\.claudeDesktopDataDir))
        let folders = await claudeDesktop.discoverFolders().filter { $0.accountUuid != nil && !claimed.contains($0.name) }
        guard !folders.isEmpty else { return }

        var uuids: [UUID: String] = [:]
        for account in pending {
            if let backup = keychain.getAccountBackup(forAccountId: account.id.uuidString),
               let uuid = backup.oauthAccount["accountUuid"]?.value as? String {
                uuids[account.id] = uuid
            }
        }
        let mapping = ClaudeDesktopService.autoMap(accountUuids: uuids, folders: folders, claimed: claimed)
        guard !mapping.isEmpty else { return }
        // Re-read by id: the awaits above may have let `accounts` change.
        var changed = false
        for (id, folder) in mapping {
            guard let i = accounts.firstIndex(where: { $0.id == id }), accounts[i].claudeDesktopDataDir == nil,
                  !accounts.contains(where: { $0.claudeDesktopDataDir == folder }) else { continue }
            accounts[i].claudeDesktopDataDir = folder
            changed = true
        }
        if changed {
            saveAccounts()
            log.info("[claudeDesktop] Auto-mapped \(mapping.count) account(s) to desktop folders")
        }
    }

    /// Folder for `account`, minting and storing a fresh `Claude-<slug>` when none
    /// is set. nil = the user opted this account out.
    private func claudeDesktopFolder(for account: Account) -> String? {
        guard let index = accounts.firstIndex(where: { $0.id == account.id }) else { return nil }
        switch accounts[index].claudeDesktopDataDir {
        case .some(ClaudeDesktopService.unmanaged): return nil
        case .some(let dir): return dir
        case .none:
            let name = newClaudeDesktopFolderName(for: accounts[index])
            accounts[index].claudeDesktopDataDir = name
            saveAccounts()
            return name
        }
    }

    private func newClaudeDesktopFolderName(for account: Account) -> String {
        let used = Set(accounts.compactMap(\.claudeDesktopDataDir))
            .union(claudeDesktop.scanFolders().map(\.name))
            .union([ClaudeDesktopService.defaultDataDir])
        return ClaudeDesktopService.newFolderName(label: account.customLabel, email: account.email, existing: used)
    }

    /// Settings picker: a folder name, `ClaudeDesktopService.unmanaged` (""), or nil to decide at the next switch.
    func setClaudeDesktopDataDir(_ account: Account, to dir: String?, newFolder: Bool = false) {
        guard let index = accounts.firstIndex(where: { $0.id == account.id }) else { return }
        if newFolder {
            accounts[index].claudeDesktopDataDir = newClaudeDesktopFolderName(for: accounts[index])
        } else {
            accounts[index].claudeDesktopDataDir = dir
        }
        saveAccounts()
    }

    /// What the settings picker offers for "New folder".
    func proposedClaudeDesktopFolderName(for account: Account) -> String {
        newClaudeDesktopFolderName(for: account)
    }

    /// Called after a successful Claude switch. Returns a message for the user, nil when
    /// nothing went wrong (including "nothing to do").
    private func followClaudeDesktop(to account: Account) async -> String? {
        guard claudeDesktopFollowEnabled, await claudeDesktop.isInstalled(),
              let folder = claudeDesktopFolder(for: account) else { return nil }
        return claudeDesktopMessage(for: await claudeDesktop.follow(dataDir: folder))
    }

    /// "Open Claude desktop as this account": quit/reopen on the account's folder
    /// without touching the Claude Code credentials.
    func openClaudeDesktop(as account: Account) async {
        guard account.provider == .claudeCode, !isSwitching else { return }
        guard await claudeDesktop.isInstalled() else {
            errorMessage = claudeDesktopMessage(for: .notInstalled)
            return
        }
        isSwitching = true
        defer { isSwitching = false }
        let folder: String
        if let dir = account.claudeDesktopDataDir, !dir.isEmpty {
            folder = dir
        } else {
            // Not decided yet, or opted out: asking to open it as this account is an explicit choice.
            setClaudeDesktopDataDir(account, to: nil, newFolder: true)
            guard let dir = accounts.first(where: { $0.id == account.id })?.claudeDesktopDataDir else { return }
            folder = dir
        }
        if let message = claudeDesktopMessage(for: await claudeDesktop.follow(dataDir: folder, launchIfClosed: true)) {
            errorMessage = message
        }
    }

    private func claudeDesktopMessage(for outcome: ClaudeDesktopService.Outcome) -> String? {
        switch outcome {
        case .notRunning, .alreadyOnTarget, .relaunched:
            return nil
        case .notInstalled:
            return String(localized: "Claude desktop app is not installed.", bundle: L10n.bundle)
        case .quitTimedOut:
            return String(localized: "The Claude desktop app did not quit in time and still uses its previous login.", bundle: L10n.bundle)
        case .launchFailed(let detail):
            return String(localized: "The Claude desktop app could not be reopened: \(detail)", bundle: L10n.bundle)
        }
    }

    // MARK: - Auto-switch

    /// Whether an account can be switched to right now: it must have a stored
    /// backup token and not be flagged expired (an expired backup would fail the
    /// switch verification, or silently swap in a dead session).
    private func isSwitchable(_ account: Account) -> Bool {
        guard keychain.getAccountBackup(forAccountId: account.id.uuidString) != nil else { return false }
        if let error = accountUsageErrors[account.id], error.isExpired { return false }
        return true
    }

    /// Evaluate whether the active account has reached the threshold and, if so,
    /// switch to the same-provider account with the most quota left.
    /// Called after every completed refresh. Safe to call repeatedly.
    ///
    /// Candidates are ranked from whatever samples we hold, then the chosen one
    /// is VERIFIED before committing: round-robin polling can leave a candidate's
    /// sample several cycles old, and quota may have been consumed on it from
    /// another device meanwhile. A sample taken by this very cycle counts as
    /// verified; otherwise one fresh reading is taken — a single request per
    /// (rare, threshold-gated, cooldown-gated) switch attempt, not the per-cycle
    /// burst the round-robin exists to prevent.
    private func evaluateAutoSwitch() async {
        guard autoSwitchEnabled, !isEvaluatingAutoSwitch else { return }
        guard !isLoggingIn, !isLoggingInCodex, !isLoggingInAntigravity, !isSwitching, !isSwitchingProfile, let active = activeAccount else { return }
        // An opted-out account is never left automatically either: the user
        // chose to be on it deliberately (e.g. a work account).
        guard !active.isExcludedFromAutoSwitch else { return }

        // Cooldown: never auto-switch more than once per window.
        if let last = lastAutoSwitchAt, Date().timeIntervalSince(last) < autoSwitchCooldown {
            return
        }

        // Only consider same-provider accounts (a Claude switch never touches
        // Codex/Gemini), restricted to the active profile's members when one is set.
        let candidates = profileAccounts(for: active.provider).filter {
            $0.id != active.id && !$0.isExcludedFromAutoSwitch
        }
        let activeSampledThisCycle = (accountUsageSampledAt[active.id] ?? .distantPast) >= lastCycleStart
        let ranked = AutoSwitchEngine.rankedTargets(
            active: active,
            candidates: candidates,
            usageByAccount: accountUsage,
            isSwitchable: { [unowned self] in self.isSwitchable($0) },
            activeSampledThisCycle: activeSampledThisCycle,
            threshold: autoSwitchThreshold,
            hysteresisPct: autoSwitchHysteresis
        )
        guard !ranked.isEmpty else { return }

        isEvaluatingAutoSwitch = true
        defer { isEvaluatingAutoSwitch = false }

        let activeUtil = AutoSwitchEngine.bindingUtilization(accountUsage[active.id]) ?? -1
        let ceiling = autoSwitchThreshold - autoSwitchHysteresis
        log.info("[autoSwitch] Active \(active.id) at \(String(format: "%.0f", activeUtil))% (threshold \(String(format: "%.0f", self.autoSwitchThreshold))%); \(ranked.count) candidate(s)")

        // At most ONE fresh verification request per evaluation. Later ranked
        // candidates only qualify via samples this cycle already took.
        var freshRequestBudget = 1
        for target in ranked {
            let usage: UsageAPIResponse?
            if let sampledAt = accountUsageSampledAt[target.id], sampledAt >= lastCycleStart {
                // Sampled by this very cycle — that IS a fresh reading.
                usage = accountUsage[target.id]
            } else if freshRequestBudget > 0 {
                freshRequestBudget -= 1
                usage = await fetchUsageNow(for: target)
                if let usage {
                    accountUsage[target.id] = usage
                    accountUsageSampledAt[target.id] = Date()
                    accountUsageErrors[target.id] = nil
                }
            } else {
                continue
            }

            guard let verifiedUtil = AutoSwitchEngine.bindingUtilization(usage),
                  verifiedUtil <= ceiling else {
                log.info("[autoSwitch] Candidate \(target.id) failed verification (\(AutoSwitchEngine.bindingUtilization(usage).map { String(format: "%.0f%%", $0) } ?? "no reading")); trying next")
                continue
            }

            // Re-check volatile state: the verification await above can span a
            // login starting, a timer-tick refresh beginning, or a manual switch
            // the user just clicked (which updates `activeAccount` only after
            // its subprocess work finishes — hence the explicit isSwitching).
            guard !isLoggingIn, !isRefreshing, !isSwitching, activeAccount?.id == active.id else {
                log.info("[autoSwitch] State changed during verification; standing down")
                return
            }

            log.info("[autoSwitch] Switching to \(target.id), verified at \(String(format: "%.0f", verifiedUtil))%")
            lastAutoSwitchAt = Date()
            // switchTo() calls refresh() -> evaluateAutoSwitch() again, but the
            // re-entrancy flag + the freshly-set cooldown make that a no-op.
            // The active account visibly changes in the menu bar as feedback.
            await switchTo(target)
            return
        }
        log.info("[autoSwitch] Threshold reached but no candidate verified; staying put")
    }

    /// Take one fresh usage reading for an account right now, refreshing its
    /// stored credential in place first if the access token has expired.
    /// Returns nil when no reading could be taken. 429s are parked with the same
    /// scheme the polling loop uses, so verification can never leak around it.
    private func fetchUsageNow(for account: Account) async -> UsageAPIResponse? {
        if let notBefore = usageRetryNotBefore[account.id], notBefore > Date() {
            log.info("[fetchUsageNow] \(account.id) is rate-limit parked; no fresh reading available")
            return nil
        }

        let tokenJSON = account.isActive
            ? keychain.readClaudeToken()
            : keychain.getAccountBackup(forAccountId: account.id.uuidString)?.token
        guard let tokenJSON, let accessToken = ClaudeService.extractAccessToken(from: tokenJSON) else {
            return nil
        }

        do {
            return try await claudeService.getUsageLimits(accessToken: accessToken)
        } catch ClaudeService.UsageError.expired where !account.isActive {
            // Handle every refresh outcome, not just success: collapsing a dead
            // grant (or a lost rotation) to a plain nil here would leave the
            // account looking healthy — stale usage still shown, still eligible
            // for auto-switch — until a later polling pass happened to notice.
            switch await refreshBackupInPlace(for: account) {
            case .refreshed(let refreshed):
                guard let newToken = ClaudeService.extractAccessToken(from: refreshed) else { return nil }
                return await usageRespectingParking(accessToken: newToken, account: account)
            case .grantRejected, .noBackup, .rotationLost:
                accountUsage[account.id] = nil
                accountUsageSampledAt[account.id] = nil
                accountUsageErrors[account.id] = UsageErrorState(isExpired: true, isRateLimited: false, message: String(localized: "Session expired. Re-authenticate (↻) to fix.", bundle: L10n.bundle))
                return nil
            case .storeUnavailable:
                // Nothing spent, nothing lost; keep the stale sample and retry
                // on a later cycle.
                return nil
            }
        } catch ClaudeService.UsageError.rateLimited(let retryAfter) {
            park(account, retryAfter: retryAfter)
            return nil
        } catch {
            log.warning("[fetchUsageNow] \(account.id): \(error.localizedDescription)")
            return nil
        }
    }

    /// Re-authenticate an account by running `claude auth login` and capturing fresh credentials.
    func reauthenticateAccount(_ account: Account) async {
        log.info("[reauth] ===== Re-authenticating account \(account.id) (\(account.email)) =====")
        guard claudeAvailable else {
            errorMessage = String(localized: "Claude CLI not found", bundle: L10n.bundle)
            return
        }
        // One credential mutation at a time — see loginNewAccount for why a
        // login during a suspended switch destroys a backup.
        guard !isSwitching, !isLoggingIn, !isLoggingInCodex, !isLoggingInAntigravity else {
            log.warning("[reauth] Skipped: a switch or another login is in progress")
            return
        }

        isLoggingIn = true
        errorMessage = nil

        do {
            // 1. Back up current active account before login overwrites it
            if let current = activeAccount, current.id != account.id {
                log.info("[reauth] Backing up current account before login...")
                _ = claudeService.captureCurrentCredentials(forAccountId: current.id.uuidString)
            }

            // 2. Run login
            log.info("[reauth] Running `claude auth login`...")
            try await claudeService.login()

            // 3. Verify the login result matches the target account
            let status = try await claudeService.getAuthStatus()
            guard status.loggedIn else {
                errorMessage = String(localized: "Login did not complete", bundle: L10n.bundle)
                isLoggingIn = false
                return
            }
            guard let email = status.email else {
                errorMessage = shadowedIdentityMessage(status)
                log.error("[reauth] CLI reports authMethod=\(status.authMethod ?? "nil") without an account identity")
                isLoggingIn = false
                return
            }

            guard email == account.email else {
                errorMessage = String(localized: "Logged in as \(UserDefaults.standard.bool(forKey: "showFullEmail") ? email : email.obfuscatedEmail()), but expected \(account.displayEmail(obfuscated: !UserDefaults.standard.bool(forKey: "showFullEmail"))). Credentials not updated.", bundle: L10n.bundle)
                log.error("[reauth] Email mismatch: got \(email), expected \(account.email)")
                isLoggingIn = false
                return
            }

            // 4. Capture the fresh token
            let captured = claudeService.captureCurrentCredentials(forAccountId: account.id.uuidString)
            log.info("[reauth] Token capture result: \(captured)")

            // 5. Update account metadata. Done even when the capture failed —
            // the CLI really is on this account now — but a failed capture must
            // be surfaced, not folded into "completed": the stored backup is
            // still the OLD credential, so a later switch away and back would
            // fail while the UI claimed everything was refreshed.
            if let index = accounts.firstIndex(where: { $0.id == account.id }) {
                accounts[index].orgName = status.orgName
                accounts[index].subscriptionType = status.subscriptionType

                // Mark this account as active (it's what the CLI is now using)
                for i in accounts.indices where accounts[i].provider == .claudeCode {
                    accounts[i].isActive = (i == index)
                }
                activeAccount = accounts[index]
                // A re-authentication is a deliberate account choice; grant it
                // the same auto-switch grace period a manual switch gets.
                lastAutoSwitchAt = Date()
                saveAccounts()
            }

            isLoggingIn = false
            await refresh()
            if captured {
                log.info("[reauth] ===== Re-authentication completed =====")
            } else {
                // Set AFTER refresh() — refresh clears errorMessage.
                errorMessage = String(localized: "Could not capture credentials", bundle: L10n.bundle)
                log.error("[reauth] ===== Re-authentication finished, but the backup capture FAILED =====")
            }
        } catch {
            errorMessage = error.localizedDescription
            isLoggingIn = false
            log.error("[reauth] Error: \(error.localizedDescription)")
        }
    }

    // MARK: - Usage

    /// Fetch usage with a single retry on 429 - but only when Retry-After is short.
    /// Observed Retry-After values run into tens of minutes (long-window per-account
    /// quota); retrying against those just burns more quota, so we rethrow instead
    /// and let the caller park the account until the deadline.
    private func fetchUsageWithRetry(accessToken: String) async throws -> UsageAPIResponse {
        do {
            return try await claudeService.getUsageLimits(accessToken: accessToken)
        } catch ClaudeService.UsageError.rateLimited(let retryAfter) {
            let delay = retryAfter ?? 15
            guard delay <= 30 else {
                throw ClaudeService.UsageError.rateLimited(retryAfter: retryAfter)
            }
            // Floor of 3s: "Retry-After: 0" is a momentary burst limiter, and an
            // immediate (~1s) retry was observed to fail again.
            log.warning("[fetchUsage] Rate-limited, retrying in \(String(format: "%.0f", max(delay, 3)))s...")
            try? await Task.sleep(nanoseconds: UInt64(max(delay, 3) * 1_000_000_000))
            return try await claudeService.getUsageLimits(accessToken: accessToken)
        }
    }

    /// Park an account until the server-given deadline (floor 60s — "Retry-After:
    /// 0" burst rejections must still park; cap 1h; default 2min when no
    /// Retry-After was sent). Every path that observes a 429 goes through here.
    private func park(_ account: Account, retryAfter: TimeInterval?) {
        let parkFor = min(max(retryAfter ?? 120, 60), 3600)
        usageRetryNotBefore[account.id] = Date().addingTimeInterval(parkFor)
        log.warning("[fetchUsage] \(account.id) rate-limited; parked for \(String(format: "%.0f", parkFor))s")
    }

    /// Fetch usage, honouring a 429 by parking the account. The post-refresh
    /// recovery paths previously wrapped this call in `try?`, which swallowed a
    /// 429 without parking it — leaking around the parking scheme and re-hitting
    /// a rate-limited account every cycle.
    private func usageRespectingParking(accessToken: String, account: Account) async -> UsageAPIResponse? {
        do {
            return try await claudeService.getUsageLimits(accessToken: accessToken)
        } catch ClaudeService.UsageError.rateLimited(let retryAfter) {
            park(account, retryAfter: retryAfter)
            return nil
        } catch {
            log.warning("[fetchUsage] Post-refresh retry failed for \(account.id): \(error.localizedDescription)")
            return nil
        }
    }

    private enum BackupRefreshOutcome {
        /// New credential JSON, persisted to the store.
        case refreshed(String)
        /// The endpoint decided the grant is invalid: the refresh token is dead
        /// (rotated elsewhere or revoked). Only re-authentication fixes this.
        case grantRejected
        /// No stored backup exists for this account at all.
        case noBackup
        /// The store cannot be read or written right now. Nothing was spent;
        /// heals by itself on a later cycle.
        case storeUnavailable
        /// Worst case: the rotation succeeded but the result could not be
        /// persisted even after a retry. The old refresh token is spent and the
        /// new credential is gone — only re-authentication brings this account
        /// back. Deliberately NOT held in memory: a credential that exists only
        /// in volatile state while some paths read the (dead) stored one is the
        /// split-brain that broke the previous attempt at this feature.
        case rotationLost
    }

    /// Refresh a non-active account's stored credential in place via the OAuth
    /// token endpoint — no keychain swap, so no race with running Claude Code
    /// sessions.
    private func refreshBackupInPlace(for account: Account) async -> BackupRefreshOutcome {
        let accountId = account.id.uuidString

        let backup: AccountBackup
        switch keychain.lookupAccountBackup(forAccountId: accountId) {
        case .found(let found):
            backup = found
        case .missing:
            log.warning("[refreshBackup] No stored backup for \(account.id)")
            return .noBackup
        case .storeUnavailable:
            log.warning("[refreshBackup] Store unreadable for \(account.id); trying again next cycle")
            return .storeUnavailable
        }

        // Prove the store is writable BEFORE spending the refresh token: the
        // endpoint can rotate it, and a rotation that cannot be persisted kills
        // the account (old token dead server-side, new one lost, manual re-login
        // the only way back). Re-saving what was just read is idempotent, and
        // the failures that matter here (locked keychain, denied prompt) are
        // conditions rather than blips, so this turns them into a harmless
        // "try again next cycle".
        guard keychain.saveAccountBackup(token: backup.token, oauthAccount: backup.oauthAccount, forAccountId: accountId) else {
            log.error("[refreshBackup] Store not writable; skipping refresh for \(account.id) so its refresh token stays valid")
            return .storeUnavailable
        }

        switch await claudeService.refreshOAuthCredentials(backup.token) {
        case .success(let refreshed):
            if keychain.saveAccountBackup(token: refreshed, oauthAccount: backup.oauthAccount, forAccountId: accountId) {
                return .refreshed(refreshed)
            }
            // The probe passed moments ago, so this is likely a blip — one retry.
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            if keychain.saveAccountBackup(token: refreshed, oauthAccount: backup.oauthAccount, forAccountId: accountId) {
                return .refreshed(refreshed)
            }
            log.error("[refreshBackup] Rotation succeeded but the store write failed twice for \(account.id); the account needs re-authentication")
            return .rotationLost

        case .rejected:
            log.warning("[refreshBackup] Refresh grant rejected for \(account.id); the refresh token is dead")
            return .grantRejected

        case .transient:
            log.warning("[refreshBackup] Refresh attempt for \(account.id) failed transiently (network/server); will retry")
            return .storeUnavailable
        }
    }

    private func fetchAllAccountUsage() async {
        // Pick this cycle's targets: the active account (always) + one non-active
        // account in round-robin order. Stale samples for the others are kept.
        // Accounts parked by a server-given Retry-After deadline are skipped.
        let now = Date()
        let eligible = accounts.filter { $0.provider == .claudeCode && (usageRetryNotBefore[$0.id] ?? .distantPast) <= now }
        let others = eligible.filter { !$0.isActive }
        var targets = eligible.filter { $0.isActive }
        if !others.isEmpty {
            targets.append(others[usageFetchCursor % others.count])
            usageFetchCursor += 1
        }

        // Only clear error state for the accounts we are about to sample;
        // the others keep both their stale usage and their error flags.
        for target in targets {
            accountUsageErrors[target.id] = nil
        }

        // For active account: use live keychain token (with delegated refresh on expiry)
        // For other accounts: use backup token (refreshed in place when expired)
        var isFirstRequest = true
        for account in targets {
            // Stagger requests: a back-to-back burst (one request per account within
            // ~100ms) reliably gets all but one of them 429'd by the usage endpoint.
            if !isFirstRequest {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
            }
            isFirstRequest = false

            let tokenJSON: String?
            if account.isActive {
                tokenJSON = keychain.readClaudeToken()
            } else {
                tokenJSON = keychain.getAccountBackup(forAccountId: account.id.uuidString)?.token
            }
            guard let tokenJSON, let accessToken = ClaudeService.extractAccessToken(from: tokenJSON) else {
                log.warning("[fetchUsage] No token for \(account.email), skipping")
                continue
            }
            do {
                let usage = try await fetchUsageWithRetry(accessToken: accessToken)
                accountUsage[account.id] = usage
                accountUsageSampledAt[account.id] = Date()
                accountUsageErrors[account.id] = nil
                log.info("[fetchUsage] \(account.email): session=\(usage.fiveHour?.utilization ?? -1)%, weekly=\(usage.sevenDay?.utilization ?? -1)%")
            } catch ClaudeService.UsageError.forbidden {
                // No active Pro/Max subscription on this account (e.g. the plan
                // lapsed) - usage is meaningless until it recovers. Observed as:
                // {"error":{"type":"permission_error","message":"OAuth
                // authentication is currently not allowed for this organization."}}
                log.warning("[fetchUsage] \(account.email) forbidden (no active subscription?)")
                accountUsage[account.id] = nil
                accountUsageSampledAt[account.id] = nil
                accountUsageErrors[account.id] = UsageErrorState(isExpired: false, isRateLimited: false, message: String(localized: "No active subscription on this account (OAuth not allowed).", bundle: L10n.bundle))
            } catch ClaudeService.UsageError.rateLimited(let retryAfter) {
                // Rate-limited: park the account until the server-given deadline
                // and keep the last known sample - a stale percentage carrying
                // its "Updated Xm ago" label beats an error banner. The sample
                // timestamp is deliberately NOT bumped, so the UI keeps telling
                // the truth about how old the number is.
                park(account, retryAfter: retryAfter)
                if accountUsage[account.id] == nil {
                    accountUsageErrors[account.id] = UsageErrorState(isExpired: false, isRateLimited: true, message: String(localized: "API Rate Limited. Try again later.", bundle: L10n.bundle))
                }
            } catch ClaudeService.UsageError.expired {
                log.warning("[fetchUsage] Token expired for \(account.email)")
                if account.isActive {
                    // Active account: delegated refresh via `claude auth status` is safe (no keychain swap)
                    do {
                        _ = try await claudeService.getAuthStatus()
                        log.info("[fetchUsage] Delegated refresh completed for active account.")
                        // Re-read refreshed token and retry
                        if let refreshedJSON = keychain.readClaudeToken(),
                           let refreshedToken = ClaudeService.extractAccessToken(from: refreshedJSON),
                           let usage = await usageRespectingParking(accessToken: refreshedToken, account: account) {
                            accountUsage[account.id] = usage
                            accountUsageSampledAt[account.id] = Date()
                            accountUsageErrors[account.id] = nil
                            log.info("[fetchUsage] Recovered \(account.email) via delegated refresh.")
                        }
                    } catch {
                        log.error("[fetchUsage] Delegated refresh failed for active account: \(error.localizedDescription)")
                        accountUsage[account.id] = nil
                        accountUsageSampledAt[account.id] = nil
                        accountUsageErrors[account.id] = UsageErrorState(isExpired: true, isRateLimited: false, message: String(localized: "Token expired. Switch to refresh.", bundle: L10n.bundle))
                    }
                } else {
                    // Non-active account: refresh the backup credential in place via
                    // the OAuth token endpoint - no keychain swap, so no race with
                    // running Claude Code sessions. Access tokens only live a few
                    // hours, so without this every non-active account would sit in
                    // a permanent "Token expired" state between switches.
                    switch await refreshBackupInPlace(for: account) {
                    case .refreshed(let refreshed):
                        log.info("[fetchUsage] Silently refreshed backup for \(account.email); retrying usage")
                        if let newToken = ClaudeService.extractAccessToken(from: refreshed),
                           let usage = await usageRespectingParking(accessToken: newToken, account: account) {
                            accountUsage[account.id] = usage
                            accountUsageSampledAt[account.id] = Date()
                            accountUsageErrors[account.id] = nil
                            log.info("[fetchUsage] \(account.email): session=\(usage.fiveHour?.utilization ?? -1)%, weekly=\(usage.sevenDay?.utilization ?? -1)%")
                        }
                    case .grantRejected, .noBackup, .rotationLost:
                        // Only re-authentication mints a new refresh token or a
                        // new backup — an honest dead end until the user acts.
                        // (.rotationLost is the loudest of the three; its log
                        // line already says exactly what was lost and why.)
                        accountUsage[account.id] = nil
                        accountUsageSampledAt[account.id] = nil
                        accountUsageErrors[account.id] = UsageErrorState(isExpired: true, isRateLimited: false, message: String(localized: "Session expired. Re-authenticate (↻) to fix.", bundle: L10n.bundle))
                    case .storeUnavailable:
                        // Nothing was spent and nothing is lost; this heals by
                        // itself on a later cycle. Keep the stale sample.
                        accountUsageErrors[account.id] = UsageErrorState(isExpired: false, isRateLimited: false, message: String(localized: "Could not save the refreshed sign-in; will retry automatically.", bundle: L10n.bundle))
                    }
                }
            } catch {
                log.error("[fetchUsage] Failed to get usage for \(account.email): \(error.localizedDescription)")
                accountUsage[account.id] = nil
                accountUsageSampledAt[account.id] = nil
                accountUsageErrors[account.id] = UsageErrorState(isExpired: false, isRateLimited: false, message: String(localized: "Could not fetch usage: \(error.localizedDescription)", bundle: L10n.bundle))
            }
        }
    }

    // MARK: - Diagnostics

    /// Message for the case where the CLI *is* authenticated but reports no
    /// account, because a credential source outranking the stored claude.ai login
    /// is in play. Without this the user only saw "Not logged in" / "Login did not
    /// complete" and re-authorized in a loop that could never help (issue #18).
    private func shadowedIdentityMessage(_ status: AuthStatus) -> String {
        let method = status.shadowingAuthMethod ?? "unknown"
        return String(localized: "Claude CLI is authenticating via \(method) instead of a stored claude.ai login, so it reports no account. Unset ANTHROPIC_AUTH_TOKEN / CLAUDE_CODE_OAUTH_TOKEN / ANTHROPIC_PROFILE and remove any apiKeyHelper, then try again.", bundle: L10n.bundle)
    }

    /// Passive health check — verifies backup existence and identity consistency.
    private func diagnoseTokenHealth() {
        let claudeAccounts = accounts(for: .claudeCode)
        guard !claudeAccounts.isEmpty else { return }

        log.info("[diagnose] === Health Check ===")
        log.info("[diagnose] Accounts: \(claudeAccounts.count), active: \(self.activeAccount?.email ?? "none")")

        // Check live oauthAccount identity
        if let liveOAuth = keychain.readOAuthAccount() {
            let liveEmail = (liveOAuth["emailAddress"]?.value as? String) ?? "?"
            log.info("[diagnose] Live oauthAccount: \(liveEmail)")
        } else {
            log.warning("[diagnose] Live oauthAccount: MISSING")
        }

        // Check each account has a backup
        for account in claudeAccounts {
            if let backup = keychain.getAccountBackup(forAccountId: account.id.uuidString) {
                let backupEmail = (backup.oauthAccount["emailAddress"]?.value as? String) ?? "?"
                log.info("[diagnose] Backup [\(account.email)]: OK (email=\(backupEmail))")
            } else {
                log.warning("[diagnose] Backup [\(account.email)]: MISSING — switch will fail")
            }
        }

        log.info("[diagnose] === End Health Check ===")
    }

    // MARK: - Widget

    private func updateWidgetData() {
        let widgetAccounts = accounts(for: .claudeCode).map { account in
            let usage = accountUsage[account.id]
            let error = accountUsageErrors[account.id]
            return WidgetAccountData(
                email: account.displayEmail(obfuscated: !UserDefaults.standard.bool(forKey: "showFullEmail")),
                displayName: account.effectiveDisplayName(obfuscated: !UserDefaults.standard.bool(forKey: "showFullEmail")),
                subscriptionType: account.displaySubscriptionType,
                isActive: account.isActive,
                sessionUtilization: usage?.fiveHour?.utilization,
                sessionResetTime: usage?.fiveHour?.resetTimeString,
                weeklyUtilization: usage?.sevenDay?.utilization,
                weeklyResetTime: usage?.sevenDay?.resetTimeString,
                extraUsageEnabled: usage?.extraUsage?.isEnabled,
                hasError: error != nil,
                errorMessage: error?.message
            )
        }

        let data = WidgetData(
            accounts: widgetAccounts,
            todayCost: costSummary.todayCost,
            conversationTurns: activityStats.conversationTurns,
            activeCodingTime: activityStats.activeCodingTimeString,
            linesWritten: activityStats.linesWritten,
            modelUsage: activityStats.modelUsage,
            lastUpdated: Date()
        )
        data.save()
        WidgetCenter.shared.reloadAllTimelines()
        log.debug("[updateWidgetData] Widget data saved and timelines reloaded")
    }

    // MARK: - Persistence

    private func loadAccounts() {
        guard let data = UserDefaults.standard.data(forKey: accountsKey),
              let decoded = try? JSONDecoder().decode([Account].self, from: data) else {
            log.info("[loadAccounts] No saved accounts found")
            return
        }
        accounts = decoded
        activeAccount = accounts.first { $0.isActive && $0.provider == .claudeCode }
        activeCodexAccount = accounts.first { $0.isActive && $0.provider == .codex }
        activeAntigravityAccount = accounts.first { $0.isActive && $0.provider == .antigravity }
        log.info("[loadAccounts] Loaded \(decoded.count) accounts")
    }

    func saveAccounts(refreshWidget: Bool = false) {
        if let data = try? JSONEncoder().encode(accounts) {
            UserDefaults.standard.set(data, forKey: accountsKey)
            log.debug("[saveAccounts] Saved \(self.accounts.count) accounts to UserDefaults")
        }
        if refreshWidget {
            updateWidgetData()
        }
    }

    private func updateActiveAccount(from status: AuthStatus) {
        guard status.loggedIn, let email = status.email else { return }

        // Match Claude accounts only: a Codex account may share the email.
        if let index = accounts.firstIndex(where: { $0.provider == .claudeCode && $0.email == email }) {
            for i in accounts.indices where accounts[i].provider == .claudeCode {
                accounts[i].isActive = (i == index)
            }
            accounts[index].orgName = status.orgName
            accounts[index].subscriptionType = status.subscriptionType
            activeAccount = accounts[index]
            saveAccounts()
            log.info("[updateActiveAccount] Matched existing account at index \(index)")
        } else if !accounts.contains(where: { $0.provider == .claudeCode }) {
            let account = Account(
                email: email,
                displayName: status.orgName ?? email,
                provider: .claudeCode,
                orgName: status.orgName,
                subscriptionType: status.subscriptionType,
                isActive: true
            )
            accounts.append(account)
            activeAccount = account
            joinActiveProfile(account)
            _ = claudeService.captureCurrentCredentials(forAccountId: account.id.uuidString)
            saveAccounts()
            log.info("[updateActiveAccount] Auto-created first account, id=\(account.id)")
        } else {
            log.info("[updateActiveAccount] Logged-in account not in our list (might be new)")
        }
    }

    // MARK: - Codex

    /// Run a typed-throwing Codex call as a `Result`, so call sites can switch
    /// on `CodexServiceError` without `do throws(...)` ceremony.
    func codexResult<T>(_ body: @autoclosure () async throws(CodexServiceError) -> T) async -> Result<T, CodexServiceError> {
        do throws(CodexServiceError) {
            return .success(try await body())
        } catch {
            return .failure(error)
        }
    }

    /// Mirror an account into the published live-account slot of its provider.
    func setLive(_ account: Account) {
        switch account.provider {
        case .claudeCode: activeAccount = account
        case .codex: activeCodexAccount = account
        case .antigravity: activeAntigravityAccount = account
        }
    }

    /// Codex half of a refresh cycle. Never throws and never touches Claude
    /// state: a missing/broken Codex install only shows up as per-account errors.
    private func refreshCodex() async {
        let service = CodexService.shared
        codexAvailable = await service.codexBinaryPath() != nil
        runningCodexSessions = await service.runningCodexProcessCount()
        codexAppServerRunning = await service.isAppServerDaemonRunning()
        codexDesktopRunning = await service.isDesktopAppRunning()

        let codexAccounts = accounts(for: .codex)
        guard !codexAccounts.isEmpty else { return }

        await syncLiveCodexAccount()

        // Same scheme as Claude: live account every cycle + one other round-robin,
        // skipping accounts parked by a server-given Retry-After.
        let now = Date()
        let eligible = accounts(for: .codex).filter { (usageRetryNotBefore[$0.id] ?? .distantPast) <= now }
        let others = eligible.filter { !$0.isActive }
        var targets = eligible.filter { $0.isActive }
        if !others.isEmpty {
            targets.append(others[codexFetchCursor % others.count])
            codexFetchCursor += 1
        }
        for target in targets {
            codexUsageErrors[target.id] = nil
        }

        var isFirstRequest = true
        for account in targets {
            if !isFirstRequest {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
            }
            isFirstRequest = false

            // A switch may have run during the sleep: judge liveness now, not
            // from the snapshot taken before the loop.
            guard !isSwitching else {
                log.info("[codexUsage] Switch started mid-refresh; skipping remaining fetches")
                break
            }
            let isLive = activeCodexAccount?.id == account.id

            switch await codexResult(try await service.fetchUsage(forAccountId: account.id, isLive: isLive)) {
            case .success(let usage):
                codexUsage[account.id] = usage
                codexUsageSampledAt[account.id] = Date()
                codexUsageErrors[account.id] = nil
                log.info("[codexUsage] \(account.id): primary=\(usage.primary?.usedPercent ?? -1)%, secondary=\(usage.secondary?.usedPercent ?? -1)%")
            case .failure(let error):
                handleCodexUsageError(error, for: account, isLive: isLive)
            }
        }
    }

    private func handleCodexUsageError(_ error: CodexServiceError, for account: Account, isLive: Bool) {
        switch error {
        case .notImplemented, .notInstalled:
            // Nothing to show: the CLI is simply not usable here.
            log.info("[codexUsage] \(account.id): skipped (\(error.localizedDescription))")
        case .rateLimited(let retryAfter):
            // Keep the last sample; only surface a banner when there is none.
            park(account, retryAfter: retryAfter)
            if codexUsage[account.id] == nil {
                codexUsageErrors[account.id] = UsageErrorState(isExpired: false, isRateLimited: true, message: String(localized: "API Rate Limited. Try again later.", bundle: L10n.bundle))
            }
        case .unauthorized where isLive:
            // The CLI rotates the live login itself; keep the stale sample and
            // wait for it instead of flagging the account expired.
            log.info("[codexUsage] \(account.id): live account unauthorized, waiting for the CLI to refresh")
            codexUsageErrors[account.id] = UsageErrorState(isExpired: false, isRateLimited: false, message: String(localized: "Waiting for the Codex CLI to refresh its session", bundle: L10n.bundle))
        case .unauthorized, .notLoggedIn, .noStoredCredentials:
            log.warning("[codexUsage] \(account.id): \(error.localizedDescription)")
            codexUsage[account.id] = nil
            codexUsageSampledAt[account.id] = nil
            codexUsageErrors[account.id] = UsageErrorState(isExpired: true, isRateLimited: false, message: error.localizedDescription)
        default:
            // Transient (store, network, HTTP): keep the stale sample, show why.
            log.warning("[codexUsage] \(account.id): \(error.localizedDescription)")
            codexUsageErrors[account.id] = UsageErrorState(isExpired: false, isRateLimited: false, message: error.localizedDescription)
        }
    }

    /// The user may switch Codex login from the CLI. When auth.json now holds
    /// a login that matches a stored account, follow it; otherwise leave the
    /// recorded live account alone (an unknown login is not ours to guess at).
    private func syncLiveCodexAccount() async {
        guard !isSwitching, !isLoggingInCodex else { return }
        guard case .success(.some(let identity)) = await codexResult(try await CodexService.shared.readCurrentIdentity()),
              !identity.isApiKey,
              let index = accounts.firstIndex(where: { $0.provider == .codex && $0.providerAccountId == identity.providerKey }) else { return }
        // The await above left the main actor free: a switch or login may have
        // started meanwhile, and `index` may be stale.
        guard !isSwitching, !isLoggingInCodex,
              accounts.indices.contains(index),
              accounts[index].provider == .codex,
              accounts[index].providerAccountId == identity.providerKey else { return }

        if accounts[index].isActive {
            // Same login still live: the CLI rotates tokens in auth.json, so
            // keep our backup current.
            let id = accounts[index].id
            switch await codexResult(try await CodexService.shared.refreshLiveBackupIfChanged(forAccountId: id)) {
            case .success(let changed):
                if changed { log.info("[syncLiveCodex] Backup refreshed for live account \(id)") }
            case .failure(let error):
                log.warning("[syncLiveCodex] Backup refresh failed for \(id): \(error.localizedDescription)")
            }
            return
        }
        for i in accounts.indices where accounts[i].provider == .codex {
            accounts[i].isActive = (i == index)
        }
        activeCodexAccount = accounts[index]
        saveAccounts()
        log.info("[syncLiveCodex] auth.json now matches stored account \(accounts[index].id); marked live")
    }

    // MARK: - Profile persistence

    private func loadProfiles() {
        if let data = UserDefaults.standard.data(forKey: profilesKey),
           let decoded = try? JSONDecoder().decode([Profile].self, from: data) {
            profiles = decoded
        }
        if let raw = UserDefaults.standard.string(forKey: activeProfileIdKey),
           let id = UUID(uuidString: raw),
           profiles.contains(where: { $0.id == id }) {
            activeProfileId = id
        }
        log.info("[loadProfiles] Loaded \(self.profiles.count) profiles, active: \(self.activeProfileId?.uuidString ?? "none")")
    }

    func saveProfiles() {
        if let data = try? JSONEncoder().encode(profiles) {
            UserDefaults.standard.set(data, forKey: profilesKey)
        }
        if let activeProfileId {
            UserDefaults.standard.set(activeProfileId.uuidString, forKey: activeProfileIdKey)
        } else {
            UserDefaults.standard.removeObject(forKey: activeProfileIdKey)
        }
    }
}
