## Tagteam 2.1.2

### Codex stays logged in when you switch profiles

Switching profiles no longer leaves the Codex account you come back to logged out. Tagteam used to renew the tokens of idle Codex accounts every hour, including the one you had just switched away from. A Codex session still open on that account would then reuse an old token, and OpenAI revoked the whole login, so every daily switch ended in "token revoked" and a new `codex login`. Idle accounts are now renewed only when their access token actually expires (about every 10 days) or the usage check is rejected.

If an account is already revoked, log in to it once more after updating; later switches keep it working. When a renewal does fail, Tagteam's log now records OpenAI's reason (for example `refresh_token_reused`).

**Full Changelog**: https://github.com/sfolador/Tagteam/compare/v2.1.1...v2.1.2
