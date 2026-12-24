---
status: active
date: 2026-11-04
source: docs/prd-bendit-flow-identity.md, .bendit-flow/bendit-flow-identity-1/artifacts/design.md
tags: [harness-server, identity, slack-hook, chat-dispatcher, event-store]
---

# bendit-flow keeps its own users, signed in with GitHub, to attribute runs; Caddy's password still decides who gets in

## Context and Problem Statement

The server had one shared password and one `gh` login, so every PR a run opened was authored by the box owner and no run recorded who started it. ADR 0027 kept bendit-flow free of any login, and the first PRD draft only mapped a Slack member id straight to a GitHub token.

## Considered Options

- A bendit-flow user record (`HOME/users.json`, mode 0600) that people sign in to with GitHub, holding one entry per provider account in `accounts` (the account's id and login, plus its token while bendit-flow holds access), keyed by provider so another provider is one more key, with Slack linked to it and the run's owner stored as `user` on the registry run
- A Slack member id mapped straight to a GitHub token, with no bendit-flow user
- Replacing Caddy's basic auth with bendit-flow sessions

## Decision Outcome

Chosen: a bendit-flow user record, because every entry point (Slack now, the dashboard or a CLI later) resolves to the same person and their accounts, where a Slack-to-token map would be rebuilt for each new entry point. The session cookie and every OAuth `state` are HMAC-signed values with a purpose and an expiry. All the new pages (`/login`, `/auth/*`, `/link/*`, `/settings`) stay behind Caddy's password with no new exemption, so only the team can create users. Amends 0027: bendit-flow now keeps sessions, but they say who someone is and never whether they may reach the server.

## Consequences

`registry.json` runs carry a `source` (`api`, `slack` or `trigger`; absent on runs saved before it, which read as `api`) and an optional `user` (the bendit-flow user who started the run, absent when none did), which ADR 0034 had avoided. Every agent session's env goes through `sessionEnv`, which gives a Slack run its starter's isolated GitHub env, or an empty one when no bendit-flow user started it.

> Amended by [0045](0045-bendit-flow-checks-the-caller-on-every-route-of-a-gated-server.md) and [0046](0046-sign-in-is-decided-by-github-org-or-a-super-admin-login.md): Caddy's password no longer decides who gets in; bendit-flow does. On a gated server every route needs a caller, a user's `access_revoked_at` refuses them by cookie, by token and in Slack, and runs and projects record the user who started or added them from an API caller as well as from Slack. Attribution now sits beside a real gate and is no longer all a user record is for. A bendit-flow token never reaches an agent session: `sessionEnv` sets `BENDIT_FLOW_SERVER_TOKEN` to an empty string, as it does for `GH_TOKEN`.
