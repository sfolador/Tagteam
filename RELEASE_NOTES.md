## Tagteam 2.2.0

### Google Antigravity accounts

Tagteam now switches Google Antigravity accounts too, next to Claude Code and Codex. The `agy` CLI and the Antigravity app share one login in the keychain; Tagteam keeps a copy of each account's login and swaps it in with one click.

- **Add accounts:** import the login Antigravity already uses, or choose **Log in new account**. Tagteam keeps the current login, signs Antigravity out and opens `agy` in Terminal: sign in there or in the Antigravity app, and the account is added. Cancelling puts the previous login back.
- **Switch:** the current login is saved into the account it belongs to before it is replaced, and a login Tagteam doesn't manage is never overwritten. A running Antigravity app is closed gracefully and reopened (you can turn this off in Settings → Antigravity). Open `agy` sessions keep their account until you restart them; the popover shows how many are running.
- **Quotas:** each account shows its 5-hour and weekly limits per model group (Gemini, and Claude and GPT), read with `agy usage`. Only the account in use can be read, so the others show their last reading.
- Antigravity accounts work with profiles, and the new strings are translated into all five languages. Tagteam never sends Antigravity's tokens anywhere itself.

Once you add an Antigravity account, don't go back to an older Tagteam version: it cannot read the account list.

**Full Changelog**: https://github.com/sfolador/Tagteam/compare/v2.1.2...v2.2.0
