# Tagteam Agent Guidelines

(The app is named **Tagteam**; the Xcode target, scheme, source folders and bundle id keep the `CCSwitcher` name.)

**Rules**:
- `project.yml` is the ONLY source of truth. NEVER edit `.pbxproj` or `Info.plist` directly. Run `xcodegen generate` after changes.
- `CCSwitcher.xcodeproj` is disposable (git-ignored).

**App**: Minimalist macOS menu bar app for managing/switching Claude Code accounts.
**Features**: Terminal-free login (Process/Pipe interception), zero-interaction token refresh (`security` CLI workaround), API usage tracking.

**Architecture & Files**:
- **Docs**: `ARCHITECTURE.md` (token flow), `BUILD_GUIDE.md`, `project.yml` (Xcode config).
- **Entry**: `CCSwitcherApp.swift` (MenuBarExtra, lifecycle), `AppState.swift` (@MainActor state).
- **Services**: 
  - `ClaudeService.swift`: Wraps `claude` CLI (auth/status).
  - `KeychainService.swift`: Manages OAuth tokens via `/usr/bin/security`.
  - `*Parser.swift`: Parses `~/.claude/` JSON caches (Activity/Cost/Stats).
  - `CodexService.swift` / `CodexCredentialStore.swift`: Codex accounts (`~/.codex/auth.json` swap, keychain backups).
  - `AntigravityService.swift`: Google Antigravity accounts (`gemini`/`antigravity` keychain item swap, `agy usage`); state in `AppState+Antigravity.swift`.
- **Models**: `Account.swift`, `*Data.swift` (usage/cost/activity).
- **Views**: `MainMenuView.swift` (dropdown), `SettingsView.swift` (native window), `HiddenWindowView.swift` (LSUIElement keepalive workaround).
