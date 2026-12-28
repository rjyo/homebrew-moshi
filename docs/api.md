# `moshi-hook` API Reference

Wire protocols `moshi-hook` participates in. Five surfaces:

1. **Local socket** — hooks ↔ daemon. Newline-delimited JSON over Unix socket.
2. **Moshi HTTP** — daemon ↔ Moshi server. JSON over HTTPS, bearer auth.
3. **Moshi WebSocket** — daemon ↔ Moshi server. JSON frames, bearer on upgrade.
4. **Host gateway HTTP** — Moshi app ↔ `moshi-hook serve` over an SSH local forward. Diff viewer JSON/static HTTP on localhost, no bearer auth.
5. **CLI JSON** — clients ↔ CLI subcommands over SSH preflight. Stdout JSON for server discovery, terminal context, and cwd-list.

Go clients get the gateway's wire types from the exported package `github.com/rjyo/moshi/app-hook/gatewayapi` (standard library only): the `/events` frames, workspaces and their mutations, transcripts, pty, prompt/keys/paste/answer bodies, files and upload, the diff app API, servers and host forwards, integrations, settings, update status, the doctor report, and composer/session-options data. `internal/gateway` (and `diffapp`, `tui`, `install`, `cli`) alias those types, so they are exactly what the daemon encodes. Add new wire structs there. A few payloads stay untyped on purpose: `/v1/update/manifest` is the CDN release feed served verbatim, the `{ok, settings}` / `{ok, update}` envelopes wrap controller values the gateway sees as `any`, and `pendingPrompt` / `agent.prompt` are passed through as raw JSON (decode them into `gatewayapi.PendingPrompt`).

## Transport doctrine

Use HTTP for bounded request/response operations. Use WebSockets for state or
ordered data that changes over time and must reach the client without polling.

| Operation | Transport | Contract |
|---|---|---|
| Read one snapshot, query, page, or blob | HTTP `GET` | One request produces one bounded response. Reads may be cached or retried when their resource semantics allow it. |
| Perform a user-initiated mutation | HTTP `POST` | One request produces an acknowledgement or a typed HTTP error. Non-idempotent commands are not retried automatically. |
| Observe live state | WebSocket | The server publishes initial state and subsequent changes. This stream is the source of truth; do not poll an equivalent HTTP endpoint. |
| Follow ordered or append-only data | WebSocket | One subscription produces multiple ordered results over its lifetime. |
| Subscribe, unsubscribe, or page an existing stream | WebSocket control frame | The message controls that socket's existing stream; it is not a general RPC mechanism. |

Commands and their resulting state deliberately use different transports. For
example, `POST /v1/keys` returning `ok` proves that the bounded Escape command
was delivered, not that the agent stopped. The `/events` WebSocket publishes
the authoritative later `agentStatus` transition. Clients must not infer the
state transition from the POST acknowledgement.

Do not use a WebSocket as a general request/response bus. If an operation would
need newly invented request IDs, status codes, timeouts, and retry rules, it
belongs on HTTP. Conversely, do not add HTTP polling for state already
published by `/events` or another live stream; parallel transports create two
sources of truth and race during session changes.

The following narrow cases are intentional:

- WebSocket endpoints appear as `GET` in this reference because WebSocket starts
  as an HTTP Upgrade request. After upgrade they follow the streaming contract,
  not the HTTP read contract.
- `GET /setup/host/:setupId/wait` is bootstrap polling before the host has the
  identity and secret needed to open its long-lived WebSocket. Its setup session
  is short-lived and it is not an alternative source of live host state.
- `/events` watch messages and `/v1/transcripts` `older` messages configure or
  page an already-open stream. New user mutations still use bounded HTTP POSTs.
- The cloud approval bridge carries a blocking hook request and its asynchronous
  decision over the already-required host WebSocket. The phone's user command
  remains an HTTP POST; the socket routes the resulting server-initiated
  decision to the waiting daemon.

## How the pieces fit

Approval round-trip across all four components. Numbers reference the steps below.

```
  user's host                                 cloud                user's phone

  +------------+
  | coding     |  Claude / Codex / Grok / OpenCode / Pi / OMP / Kimi
  | agent      |
  +-----+------+
        | (1) hook fires; agent spawns short-lived subprocess
        v
  +------------+
  | moshi-hook |  one process per hook invocation
  | <subcmd>   |  (claude-hook, codex-hook, opencode-permission, ...)
  +-----+------+
        | (2) approval.request, newline JSON over Unix socket
        v
  +------------+   (3) pending-action.open        +-------------+
  | moshi-hook | ----------- WSS ---------------> |  Moshi      |
  | serve      |   bearer hostSecret              |  server     | ---+
  | (daemon)   |                                  |             |    | (4) push
  |            |   (6) action.approve / .deny     |             |    |
  |            | <----------- WSS --------------- |             | <--+
  +-----+------+                                  +------+------+    |
        | (7) approval.response                          ^           v
        |     back over Unix socket                      |    +-----------+
        v                                                |    | iPhone /  |
  +------------+                                         |    | Mac app   |
  | moshi-hook |  (8) writes decision JSON to stdout,    |    +-----+-----+
  | <subcmd>   |      exits; agent unblocks (or blocks)  |          |
  +------------+                                         +----------+
                                                          (5) user taps
                                                              Approve / Deny;
                                                              decision POSTed
                                                              to server (HTTPS)
```

- **Steps 1–2**: process boundary on the local host. Section [1. Local socket](#1-local-socket).
- **Steps 3 & 6**: long-lived bidirectional WebSocket. Section [3. Moshi WebSocket bridge](#3-moshi-websocket-bridge).
- **Step 5**: the iPhone / Mac client posts the decision back to the server. Out of scope for this document — see the Moshi server reference.
- **Steps 4, 5–6**: notification fan-out and decision routing happen on the server side; `moshi-hook` only sees them as inbound WS frames.

A daemon that's never told to forward (no pending approval) still maintains the WebSocket so it can receive other server-initiated frames (session subscriptions, future remote-trigger events).

---

## 1. Local socket

- **Address**: see [paths](usage.md#paths). Override with `MOSHI_SOCKET_PATH`.
- **Framing**: newline-delimited JSON. One object per line.
- **Auth**: filesystem (`chmod 0600`). Owner-only.
- **Lifetime**: one logical exchange per connection.

### Envelope

Every frame uses the same shape. Fields are optional, interpreted per `type`. Unknown fields are ignored.

```jsonc
{
  "type": "approval.request",
  "source": "opencode",                  // blocking approval adapters; "ext:<id>" for scripts
  "sourceLabel": "Release script",       // ext sources only: name shown on the card
  "url": "http://localhost:3000/t/42",   // ext sources only: card link (notify/job start --url)
  "silent": false,                       // true: inbox update without a visible push
  "sessionId": "abc-123",
  "actionId": "act_01HXY…",              // correlates request/response

  // approval.request context
  "eventName": "PreToolUse",
  "phase": "pre_tool",
  "category": "shell",
  "cwd": "/Users/jyo/projects/foo",
  "projectName": "foo",
  "terminalKind": "zellij",              // "tmux" | "zellij" | "herdr" | a mux driver kind
  "zellijSession": "main",
  "zellijPane": "terminal_1",
  "herdrSession": "main",
  "herdrPane": "w6533c030139461-1",
  "tmuxSession": "main",                 // present when terminalKind is "tmux"
  "tmuxWindow": "0",
  "tmuxPane": "%7",
  "tmuxSocket": "/private/tmp/tmux-501/default", // server socket; forwarded in pushes
  "muxSession": "work",                  // mux drivers (terminalKind "tern", "tuios", …):
  "muxWindow": "0",                      //   one set of fields for every driver-backed
  "muxPane": "7e02c7a1-…",               //   multiplexer; which are set depends on it
  "muxSocket": "/tmp/tuios-501/tuios.sock",
  "muxEnv": {"TERN_PANE": "5"},          // in-process plugins only: driver env the daemon
                                         //   detects from on intake; never forwarded
  "toolName": "Bash",
  "modelName": "claude-opus-4-7",
  "contextPercent": 42,                  // 0..100, 0 = unknown
  "title": "Run shell command",
  "subtitle": "rm -rf node_modules",
  "message": "claude wants to run …",
  "expiresAt": "2026-04-26T12:01:00Z",
  "requestedAt": "2026-04-26T12:00:00Z",
  "options": [{"id":"0","label":"Run"}], // multiple-choice approval.request (2–6)

  // approval.response
  "accepted": true,
  "decision": "approve",                 // "approve" | "deny"
  "reason": "user accepted on iPhone",
  "choice": "0",                         // option id, only with options + approve

  // error
  "error": "daemon shutting down"
}
```

### Message types

| Direction | `type` | Purpose |
|---|---|---|
| Hook → daemon | `approval.request` | Block until daemon returns a decision. Used by blocking approval adapters. |
| Hook → daemon | `session.update` | Notify daemon of session state change. Claude/Codex/Hermes terminal approvals use this with `category:"approval_required"` and, when a terminal target is available, `actionId` + `phase:"waitingForApproval"`. |
| Hook → daemon | `session.closed` | Session ended. |
| Hook → daemon | `status.request` | Ask whether the daemon is paired and its WebSocket to Moshi is connected. Answered with `status.response` (`paired`, `connected`). Used by `moshi-hook ask` before blocking. |
| Hook → daemon | `session.bind` | The terminal pane in the envelope now shows `sessionId` (OpenCode 2 TUI plugin; `agentPid` is the TUI process). The daemon moves that pane off every other session without ending them; an empty `sessionId` only releases the pane. Never published as a push. |
| Daemon → hook | `approval.response` | Decision for prior `approval.request` (matched by `actionId`). |
| Daemon → hook | `status.response` | Reply to `status.request`. |
| Daemon → hook | `ack` | Ack of a fire-and-forget message. For an `ext:` source it carries `publish`, the outcome of the first publish attempt (see [Script sources](#script-sources-ext)). |
| Daemon → hook | `error` | Protocol/transport error. |

### Example

```jsonc
// → daemon
{"type":"session.update","source":"claude","sessionId":"s1","actionId":"act_1",
 "phase":"waitingForApproval","category":"approval_required","toolName":"Bash",
 "title":"Run shell","message":"rm -rf …","terminalKind":"tmux","tmuxPane":"%7",
 "requestedAt":"2026-04-26T12:00:00Z"}

// ← daemon
{"type":"ack","sessionId":"s1"}
```

### Script sources (`ext:`)

`moshi-hook notify`, `ask` and `job` publish for scripts and internal tools
rather than agents. Their `source` is `ext:<id>` (`<id>` matches
`^[a-z0-9][a-z0-9._-]{0,31}$`) and they always send `sourceLabel` (1–40
characters), the name clients show instead of an agent brand. They carry no
transcript and never bind a terminal pane; the terminal location, when the
command ran inside one, is only there so tapping the push opens it.

| Command | `type` | `category` | Notes |
|---|---|---|---|
| `notify` | `session.update` | `info` (`error` with `--error`) | `silent` with `--silent`; `url` with `--url` |
| `ask` | `approval.request` | `approval_required` | `actionId` + `expiresAt` from `--timeout`; `options` with `--options` |
| `job start` / `update` | `session.update` | `session_started` / `tool_running` | always `silent`; updates are coalesced to one per 15 s; `url` from `start --url` |
| `job end` | `session.update` | `task_complete` (`error` with `--error`) | `url` from `start --url` |

The daemon treats ext sources differently from agents in four ways:

- The `ack` waits up to 5 s for the publish outcome and reports it in
  `publish`: `published`, `pending` (no outcome yet; the daemon may still be
  retrying), or a drop: `not_paired`, `rate_limited`, `no_push_token`,
  `suppressed`, `rejected`, `failed` (every retry failed). A transient
  failure is not an outcome: the daemon retries (3 attempts over about
  2.5 s, 10 s each at most) and reports how they ended. With
  `"waitPublish": true` (`notify --strict`) the ack waits up to 35 s, long
  enough for every retry. Older daemons may also answer `retrying`.
- An ext `approval.request` waits for its own `expiresAt` (capped at 24 h)
  instead of the daemon's default approval timeout. When its push is dropped
  it resolves at once with `decision: "undeliverable"` and the drop reason
  in `reason`, and publishes no resolution row.
- Ext approvals stay audible when `suppress-push-while-unlocked` is on: the
  user ran `ask` to be asked on their phone.
- Ext `tool_running` events (job progress) are published; agents' are not.
- Only an ext source's `url` is published, and only when it passes the same
  check as `--url` (see [Card links](#card-links-url)); otherwise it is
  dropped and the event published without it.

```jsonc
// → daemon
{"type":"approval.request","source":"ext:deploy","sourceLabel":"Prod deploy",
 "sessionId":"ext-4f…","actionId":"9c1…","category":"approval_required",
 "title":"Deploy api to prod?","message":"Deploy api to prod?",
 "expiresAt":"2026-10-05T12:10:00Z"}

// ← daemon
{"type":"approval.response","actionId":"9c1…","accepted":true,"decision":"approve","reason":"remote"}
```

#### Multiple choice

`ask --options` adds `options` to the request: 2–6 `{id, label}` pairs, ids
`"0"`…`"5"` in order, labels 1–40 characters. The phone answers `approve`
with a `choice` (one of the ids) or `deny` to cancel, and the response
carries that `choice`. The request `message` also lists the options as text
(`Options: Run · Dry run · Skip`) for apps that predate multiple choice.

An approve without a valid `choice` — an older app's plain Approve, a local
Chat View approve, an unknown id — resolves as `deny`. It never picks an
option. The resolution row is titled `Answered: <label>` for a choice.

```jsonc
// → daemon
{"type":"approval.request","source":"ext:migrate","sourceLabel":"Migrations",
 "actionId":"7d2…","category":"approval_required","title":"Migrate DB?",
 "message":"Migrate DB?\n\nOptions: Run · Dry run · Skip",
 "options":[{"id":"0","label":"Run"},{"id":"1","label":"Dry run"},{"id":"2","label":"Skip"}]}

// ← daemon
{"type":"approval.response","actionId":"7d2…","accepted":true,"decision":"approve","reason":"remote","choice":"1"}
```

#### Card links (`url`)

`notify --url` and `job start --url` add `url` to the envelope: an absolute
`http`/`https` URL with a host, at most 2048 bytes, no `user:pass@`, no
spaces or control characters. The scheme and host are lowercased. The daemon
re-checks it and copies it to the published event's `url`
([`POST /hosts/:hostId/events`](#post-hostshostidevents)). When the card is
tapped, apps open it in the browser preview: a loopback link is forwarded
over the host's connection, any other address is loaded by the phone
directly. Clients must validate it again before opening (http/https only).

```jsonc
// → daemon
{"type":"session.update","source":"ext:inbox","sourceLabel":"Inbox",
 "sessionId":"ext-91…","eventName":"Notify","category":"info",
 "title":"Question waiting","message":"Question waiting",
 "url":"http://localhost:19432/inbox/t/42"}
```

Compatibility: `url` is omitted when no link was given. An older daemon drops
it (the event is published without it); servers that predate it strip the
unknown field (for plaintext hosts the server must forward it in the inbox
row and push before apps see it); apps that predate it ignore it and open the inbox. With E2EE
on it is sealed with the rest of the content.

---

## 2. Moshi HTTP API

Base URL: `https://api.getmoshi.app/api/v1` (override with `--base-url` / `MOSHI_API_BASE`). Auth: `Authorization: Bearer <hostSecret>` on daemon runtime endpoints.

### `POST /setup/host` -> `GET /setup/host/:setupId/wait`

Easy Pair creates a short-lived setup session. The phone claims it with the user's app token and public SSH key. The host polls `wait` with the setup secret; after claim, the response includes the public key plus the host-scoped `hostSecret`.

```jsonc
{"hostId":"host_aBcD…","hostSecret":"secret_…","displayName":"jyo-mbp",
 "publicKey":"ssh-ed25519 …","publicKeyFingerprint":"SHA256:…"}
```

The hook stores `hostId`, `hostSecret`, and `displayName`; it does not store the phone's user token.

### `POST /hosts/register`

Manual daemon pairing/re-pairing. Authenticated with the **pairing token**.

```jsonc
// request
{"hostId":"host_existing","hostSecret":"secret_existing","displayName":"jyo-mbp","platform":"macos"}
// hostId optional — pass to rotate secret; omit on first pair.
// hostSecret optional — pass with hostId to prove ownership when re-attaching
// the host to a new pairing token/license after subscription changes.
// platform: "macos" | "linux" | "other"

// response
{"hostId":"host_aBcD…","hostSecret":"hs_…","displayName":"jyo-mbp",
 "platform":"macos","registeredAt":"2026-04-26T12:00:00Z"}
```

`hostSecret` is shown once; the daemon stores it in the platform secret store.

### `POST /hosts/:hostId/events`

Publish an agent event.

```jsonc
{
  "eventId": "evt_01HXY…",
  "source": "claude",                    // or "ext:<id>" for scripts
  "sourceLabel": "Release script",       // ext sources only (1–40 chars)
  "url": "http://localhost:3000/t/42",   // ext sources only: card link, http(s); sealed under E2EE
  "silent": false,                       // true: update the inbox without a visible push
  "eventType": "pre_tool",
  "sessionId": "s1",
  "category": "shell",
  "title": "Run shell command",
  "message": "rm -rf node_modules",
  "projectName": "foo",
  "tmuxSession": "main",
  "tmuxWindow": "0",
  "tmuxWindowName": "discovery",          // the window's tmux name, read at publish; server caps it at 128 chars
  "modelName": "claude-opus-4-7",
  "toolName": "Bash",
  "pendingActionId": "act_…",            // present when a decision is required
  "expiresAt": "2026-04-26T12:01:00Z",
  "contextPercent": 42,
  "accountId": "claude:plan_max"         // <source>:<id>; omit if signed out or agent usage collection is off
}
```

This plaintext shape is what hosts without E2EE send. With E2EE on, every content field (title, message, projectName, the tmux/herdr/mux location including `tmuxWindowName`, …) travels sealed inside `enc`, and only the routing fields (`eventId`, `source`, `eventType`, `sessionId`, `category`, `hostId`, `pendingActionId`, `expiresAt`, `silent`) stay in the clear.

Returns `200 OK` with `{}`. `hostId` in the URL is authoritative.

### `POST /hosts/:hostId/usage`

Push usage snapshots.

```json
{
  "snapshots": [{
    "accountId": "claude:plan_max",
    "accountLabel": "Claude Max",
    "agent": "claude",
    "hostName": "jyo-mbp",
    "capturedAt": "2026-04-26T12:00:00Z",
    "windows": [{"label":"5h","usedPercentage":42.0,"resetsAt":"2026-04-26T17:00:00Z"}]
  }]
}
```

Returns the sync count plus the server's current view of this host's license
attachment. The daemon prints this so users can distinguish "usage synced" from
"the app is reading a different license bucket".

```jsonc
{
  "success": true,
  "count": 1,
  "host": {
    "hostId": "host_aBcD…",
    "displayName": "jyo-mbp",
    "premiumAttached": true,
    "licenseAttached": true,
    "licenseUsable": true,
    "licenseStatus": "active",
    "usageScope": "license",              // "license" | "direct"
    "reason": "license_active",
    "message": "This host is attached to an active Moshi Pro license."
  }
}
```

### `GET /hosts/:hostId/status`

Host-secret authenticated status check used by `moshi-hook status` (human/TTY output only — `status --json` answers entirely from local state so high-frequency programmatic probes never hit the API).

```jsonc
{
  "hostId": "host_aBcD…",
  "displayName": "jyo-mbp",
  "premiumAttached": false,
  "licenseAttached": false,
  "licenseUsable": false,
  "usageScope": "direct",
  "reason": "no_license",
  "message": "This host is not attached to a Moshi Pro license. Usage sync is private to the paired device."
}
```

### Errors

```json
{ "error": "human-readable message" }
```

---

## 3. Moshi WebSocket bridge

A long-lived bidirectional link from the daemon to the Moshi server, scoped to one host.

```
GET wss://api.getmoshi.app/api/v1/hosts/<hostId>/connect
Authorization: Bearer <hostSecret>
```

The bearer is validated on the upgrade itself — no separate mint round-trip. Reconnects with bounded exponential backoff (1s → 30s); the secret is re-read from the keystore on each attempt, so re-pairing is picked up without restart.

### Frames

Both directions share one shape:

```jsonc
{
  "type": "approval.request",
  "hostId": "host_aBcD…",
  "actionId": "act_01HXY…",
  "decision": "approve",                 // "approve" | "deny"
  "title": "Run shell command",
  "message": "rm -rf node_modules",
  "expiresAt": "2026-04-26T12:01:00Z",
  "requestedAt": "2026-04-26T12:00:00Z",
  "options": [{"id":"0","label":"Run"},{"id":"1","label":"Skip"}] // ext approval_required only
}
```

### Frame types

| Direction | `type` | Purpose |
|---|---|---|
| Daemon → server | `hello` | Sent immediately after connect, only when the upgrade response has no `X-Moshi-Features` header (older servers). `features` lists the daemon's capabilities. |
| Server → daemon | `hello.ack` | `features`: the announced capabilities the server supports. |
| Server → daemon | `usage.pull` | Asks for current usage (`requestId`). Sent only when `usage.pull` was acked. |
| Daemon → server | `usage.snapshot` | Reply to `usage.pull`: same `requestId`, `snapshots`. |
| Daemon → server | `pending-action.open` | A blocking approval is waiting (forwarded hook request, TUI bridge prompt or script `ask`). `actionId`, title/message, `expiresAt`; `options` for a multiple-choice ask. |
| Daemon → server | `pending-action.closed` | The approval resolved or expired on the host; the server drops it. |
| Server → daemon | `action.approve` / `action.deny` | The user's decision: `actionId` + `decision` + `requestedAt`; `choice` (option id) on a multiple-choice approve. |
| Daemon → server | `ack` | The decision reached its pending approval. |
| Daemon → server | `ping` | Keepalive, byte-exact `{"type":"ping"}`. |
| Server → daemon | `pong` | Answered at the Cloudflare edge (`setWebSocketAutoResponse`) without waking the Durable Object. |

The daemon announces its capabilities on the upgrade request as `X-Moshi-Features: usage.pull` (comma-separated). The server answers with the same header on the 101 response, listing those it supports (empty for none), and the daemon then sends no `hello`. On Cloudflare the first message on a new socket can keep the Durable Object billed as active for minutes, so a connection that has nothing else to say should send nothing.

Unknown types are logged and ignored — receivers must be lenient so the server can ship new frames ahead of daemon upgrades.

---

## 4. Host Gateway HTTP

`moshi-hook serve` starts a localhost-only API/diff gateway in the same daemon process as the Unix socket and WebSocket bridge. It does not expose the general web UI; bare `moshi` runs that UI as a separate foreground process on `127.0.0.1:24544` and proxies its API traffic here.

Listen-address precedence:

1. `moshi-hook serve --gateway-listen 127.0.0.1:24543`
2. `MOSHI_HOOK_GATEWAY_LISTEN=127.0.0.1:24543`
3. `~/.config/moshi/config.toml`

```toml
[gateway]
listen = "127.0.0.1:24543"
# Discovery keeps running on a 45-second cadence when no gateway client is
# attached, so the app can list servers without a terminal session. On by
# default; set false to opt out. Prefer the CLI over hand-editing:
#   moshi-hook set always-on-discovery off
always_on_discovery = true
# Background agent usage collection calls the Claude/Codex/Kimi/Grok/Antigravity
# account APIs about once a minute (default 1m) with the user's signed-in
# credentials to show rate limits in Moshi, and uploads the snapshots. On by
# default; set false to opt out, or set a duration (minimum 1m) through the
# same CLI setting:
#   moshi-hook set agent-usage-collection off
#   moshi-hook set agent-usage-collection 5m
# Off also stops the daemon from looking up which agent account fired each
# event (for Claude: a Keychain read plus Anthropic's /api/oauth/profile), so
# events carry no accountId. Manual `moshi-hook usage` still works when this
# is off. Older files spell the key usage_collection; it is still read, and
# the next `set` renames the line.
agent_usage_collection = true
usage_poll_interval = "5m"
# Background agent cost collection adds up tokens and estimated cost from the
# Claude Code and Codex transcripts on this machine (no provider calls). It
# needs agent_usage_collection, which names the accounts. On by default:
#   moshi-hook set agent-cost-collection off
agent_cost_collection = true
# Fresh installs leave the two keys above unset until `moshi-hook set
# --first-run` (install.sh) or an interactive setup/serve/pair/install
# command. Homebrew users keep defaults until one of those runs.
#
# An agent launched by another agent (a Codex started from inside a Claude
# session, say) notifies as if you had started it yourself. Set true to
# silence those. Off by default, and deliberately not part of first-run:
# it hides their approval requests too, so a blocked nested agent is
# invisible from the phone.
#   moshi-hook set suppress-nested-agent-push on
suppress_nested_agent_push = false
# While an agent has an open Chief task (`chief tell` / `chief launch`), drop
# its routine lifecycle events (session_started, task_complete, error,
# session_ended) so they do not duplicate the Chief's updates or overwrite the
# Live Activity. approval_required (tool approvals, questions, plans) still
# notifies the phone directly, and its resolution goes silently to clear it
# there. On by default; applies to the next event.
#   moshi-hook set suppress-chief-subagent-push off
suppress_chief_subagent_push = true
# On macOS, keep publishing events to Moshi but make them silent while the
# local console is unlocked. "Unlocked" is only an OS lock-state signal; it
# does not prove somebody is looking at the display. If lock state cannot be
# read, the push is sent.
#   moshi-hook set suppress-push-while-unlocked on
suppress_push_while_unlocked = false
# Silence visible pushes for agents running outside tmux/zellij/herdr or a
# mux driver: the phone has no pane to open for them, so the notification can
# only be dismissed. Events still publish silently so the inbox stays current.
# Approvals the phone can answer and `moshi-hook notify`/`ask` stay audible.
# On by default.
#   moshi-hook set suppress-push-without-mux off
suppress_push_without_mux = true
# Mute every agent session on this host: completions and errors publish
# silently (inbox and Live Activities stay current); approvals and
# `moshi-hook notify`/`ask` still notify.
# Off by default. Applies to the next event. One session can be muted on its
# own from the app (POST /v1/agents/mute).
#   moshi-hook set mute-push on
mute_push = false
# Install the moshi-visuals skill next to the Claude Code and Codex hooks, at
# <claude config dir>/skills/moshi-visuals/SKILL.md and
# <codex home>/skills/moshi-visuals/SKILL.md, so those agents can answer with
# a ::moshi-visual{...} line the Moshi apps render inline. On by default and
# applied at once: on writes the skill wherever their global hooks are
# installed, off removes it. `install --local` never writes it, `uninstall`
# removes it, and a missing or outdated copy marks the agent stale in the
# hook status the app shows (Update fixes it).
#   moshi-hook set inline-visuals off
inline_visuals = true
# Periodically `git fetch` the upstream branch of repos shown in workspace
# summaries and diff sessions, so "behind" counts include commits pushed
# elsewhere. Off by default: fetching uses your git credentials, and an SSH
# agent (1Password, Secretive) or Keychain may ask for approval each time.
# A repo whose fetch fails is not retried until the daemon restarts. With it
# off, behind counts are as of your own last fetch.
#   moshi-hook set git-background-fetch on
git_background_fetch = false
# Let the Moshi app's Servers tab stream this machine's CPU, memory, network
# and top programs, keeping its last 3 minutes of CPU, memory and network for
# the graphs (about 0.25 ms of CPU every 2 s; the process walk runs only while
# the tab watches). Applies at once, also to
# a stream already running.
#   moshi-hook set host-metrics off
host_metrics = true
# macOS only: run the bundled mata host so Moshi can stream and control
# simulators and emulators. Applies after a daemon restart.
#   moshi-hook set mata off
mata = true
# Optional HTTP probe allowlist for Browser Preview discovery. Omit it (or use
# "all") to scan every eligible loopback listener. An empty array disables
# HTTP probing entirely. Entries are single ports or inclusive "lo-hi" ranges,
# so listing the range you want is also how you leave other ports alone.
#   moshi-hook set scan-ports 3000,5173,8000
#   moshi-hook set scan-ports 3000,8000-8010
#   moshi-hook set scan-ports none
scan_ports = "all"
# How many big transcripts (2 MB and up) stay indexed in memory, 16-512. With
# more sessions than this open in turn, going back to one reads its whole
# file again. A gigabyte transcript's index takes a few MB. Applies as
# transcripts are opened.
#   moshi-hook set transcript-cache 64
transcript_cache = 16
# Extra tmux servers to offer in the mux picker, as `tmux -S` socket paths.
# Servers in tmux's own socket directory (every `tmux -L <name>`) are found
# without this; only sockets kept elsewhere need listing.
#   moshi-hook set tmux-sockets ~/.tmux/agents.sock
#   moshi-hook set tmux-sockets none
tmux_sockets = []
# Names or shell globs (matched against one entry name, not a path) the diff
# app's Files browser never lists. Omit it (or use "default") for .git,
# node_modules and common dependency/cache folders; an empty array lists
# everything except .git. Other gitignored entries are always listed, flagged
# `ignored: true` so clients can mute them.
#   moshi-hook set files-exclude node_modules,.git,*.pyc
#   moshi-hook set files-exclude default
files_exclude = "default"
# Folders outside the home directory the Files browser may also open, e.g. a
# WSL project under /mnt/c. The working folder of a live agent session (one
# whose agent process and start time the hooks recorded, and that is still
# running; macOS and Linux) is allowed without listing it. Entries must be absolute; "/" and other
# filesystem roots are refused, and nothing under /mnt is allowed by default.
# Inside these folders a symlink may not lead outside the folder (or into
# anything but home); everything else is answered 403 "outside allowed folders".
#   moshi-hook set files-roots /mnt/c/Users/me/proj,/mnt/d/data
#   moshi-hook set files-roots none
files_roots = []
# Loopback connections from other accounts on this machine are refused: the
# gateway reads and writes the user's files. Set true only when every account
# on the machine is trusted.
allow_other_users = false
# Extra hostnames (no port) a browser may use to reach the gateway or
# `moshi-hook web` besides loopback: a LAN name, or a tunnel that keeps the
# browser's Host (Cloudflare Tunnel, Tailscale Serve). Trusted the same as
# localhost; this is not authentication. Prefer the CLI:
#   moshi-hook set allowed-hosts moshi.example.com
allowed_hosts = []
# Exact browser origins (scheme://host[:port]) allowed besides the server's
# own. A loopback page on another port, such as a local dev server, is
# refused otherwise. Pages on these origins can drive the daemon:
#   moshi-hook set allowed-origins http://127.0.0.1:3000
allowed_origins = []

[rex]
# The Rex server the daemon (and `moshi-hook rex attach`) talks to when its
# environment has no REX_SERVER — a brew or systemd service never sees the
# shell's. A socket path or Rex's unix:// address; "default" is Rex.app's
# own server (the per-user one on Linux). Read within a few seconds.
#   moshi-hook set rex-server ~/rex/server.sock
server = "default"
```

4. Default `127.0.0.1:24543`

Gateway HTTP is loopback-only and does not require `Authorization`. Clients reach it through SSH local forwarding. Two checks stand in for auth (`internal/localguard`):

- A loopback connection is accepted only from a socket owned by the daemon's user (or root), looked up in the kernel's socket table (Linux `/proc/net/tcp{,6}`, macOS `net.inet.tcp.pcblist_n`; not yet on Windows). When the table can't name the owner (macOS 27 shows non-root callers only their own sockets), the daemon instead checks through libproc that one of its user's own processes holds the client end, and refuses the connection when none does; in that mode a root-owned client is refused too, since its sockets aren't visible. sshd's port forward, the web client, the desktop apps and `ssh -W` all connect as that user. `[gateway] allow_other_users = true` turns this off.
- A request is refused with `403` when its `Host` is not loopback or in `allowed_hosts` (DNS rebinding), its `Origin` is present and is neither the request's own origin (the same loopback host and port as `Host`), a host in `allowed_hosts` on the same port as `Host` (or on its default port behind a proxy that rewrites `Host` to loopback), nor listed in `allowed_origins` (cross-site pages, `null`, and other local servers such as `http://localhost:3000`), or it has no `Origin` and `Sec-Fetch-Site: cross-site` or `same-site` and is not a GET/HEAD navigation (embedding a gateway URL in a frame stays allowed; the framing page can't read it). `moshi-hook web` with a non-loopback `--listen` also accepts IP-literal Hosts and same-origin pages on them. Proxies in front of a guarded server (`moshi-hook web`, the `/hosts/<h>/` bridge) check the browser request themselves, then forward it with a loopback Host and without `Origin`/`Sec-Fetch-*`. Host/account auth remains limited to daemon-to-Moshi server calls that deliver pushes, usage, approvals, and WebSocket frames.

The HTTP gateway serves diff and bounded control actions for servers surfaced by discovery. Pull-only host inspection is intentionally not exposed here: `GET /v1/capabilities`, `GET /v1/servers`, and `GET /v1/sessions/context` return `404`. Use the SSH preflight CLI commands below instead.

### Client mode: embedded web UI + SSH host bridge

See `docs/design/client-mode.md` for the full design. Bare `moshi` serves the embedded Moshi Web client and proxies its API traffic to the persistent daemon gateway. SSH is both auth and transport for remote hosts, and no machine opens a non-loopback port:

- The built app-moshi assets (populate with `scripts/build-webapp.sh`) are served by the foreground web listener on `127.0.0.1:24544`; extensionless paths fall back to the SPA shell. `/gateway/*`, `/events`, `/hosts/*`, `/v1/*`, and `/apps/*` proxy to the daemon at `127.0.0.1:24543`, preserving same-origin HTTP and WebSocket behavior. Ctrl-C stops the web listener without stopping agent hooks.
- `/hosts/<name>/<rest>` reverse-proxies `<rest>` (HTTP and WebSocket) to `127.0.0.1:24543` on `<name>` via `ssh -W` with `ControlMaster` reuse. `<name>` is any syntactically safe ssh destination (optional `user@` + hostname — config aliases and MagicDNS names alike; the daemon reads no ssh config of its own, clients remember their own host lists); unsafe names are `404`, ssh failures are `502` with the last ssh stderr line included (e.g. `Permission denied (publickey)`). BatchMode is forced: hosts needing interactive auth (passwords, locked agents like 1Password) fail fast — verify with plain `ssh <name>` first.
- `GET /v1/pty?mux=<driver kind>[&muxSession=<name>]` attaches a mux driver's client for multiplexers that have one (TUIOS: `tuios attach -c <name>`, or the most recent session without a name); `pane=` is rejected for them, and an unknown or non-attachable kind answers 400 naming the attachable ones. See [mux-drivers.md](internal/mux-drivers.md).
- `GET /v1/pty?mux=herdr&hideSidebar=true` sets `[ui] sidebar_collapsed_mode = "hidden"` in the host’s shared Herdr config and reloads the selected session before attaching; `false` sets `"compact"`. This affects other clients using that config and only changes the collapsed rail: collapse the sidebar in Herdr to hide it. Omit the parameter to leave configuration untouched. Requires a Herdr version supporting `sidebar_collapsed_mode` (no `--hide-sidebar` flag); works on macOS, Linux and Windows. Respects `HERDR_CONFIG_PATH` and `XDG_CONFIG_HOME` (else `%APPDATA%` on Windows). For SSH hosts the remote moshi-hook applies it via `POST /v1/herdr/sidebar` (older remote daemons: the attach proceeds unchanged and POST reports the hook is too old). A failed config update never blocks the attach. POST to the same URL applies the setting and reloads config without opening or closing a PTY. The app uses POST when the preference changes, including for parked terminals. Use your Herdr prefix followed by B (or your custom sidebar binding) to collapse or expand.
- `POST /v1/herdr/sidebar?mode=hidden|compact[&muxSession=<name>]` applies that collapsed rail mode to this daemon's own Herdr config and reloads the session (204; 422 with `error` on failure). Remote gateways call it over the SSH bridge before a remote attach.
- `GET /v1/pty?mux=tmux:<server>[&muxSession=…][&pane=…]` attaches to a non-default tmux server — pass the `GET /v1/muxes` id as `mux`. Locally the server must be one the daemon lists (it attaches with `-S <socket>`; unknown servers are `422`); with `host=` the remote tmux resolves it (`-L <name>` or `-S <path>`).
- `GET /v1/pty?mux=…&host=<name>` runs the multiplexer attach through `ssh -t <name>` on a locally-owned PTY; terminal bytes never transit the remote gateway.
- `GET /v1/pty/command?mux=…[&muxSession=…][&hideSidebar=…]` answers the argv `/v1/pty` would run on this machine for the same query, `{"argv": ["/opt/homebrew/bin/tmux", "attach", "-t", "main"]}`, with the binary's absolute path, for a client that runs it in a terminal of its own here (an osewa session; capability `pty.command`). herdr's sidebar is applied as for an attach. `host=`, `pane=` and `snapshot=` have no command and are `400`; an unknown mux is `400` as for `/v1/pty`.
- `POST /v1/hosts/forward` `{"host": "<name>", "ports": [3000, …]}` opens same-port ssh local forwards (`127.0.0.1:<p>` → remote `localhost:<p>`, so IPv4, wildcard and `[::1]`-only listeners all answer; max 16 per request) on the host's ControlMaster, so the client can load a remote dev server or simulator preview at `http://localhost:<p>` per the same-port doctrine (no path-prefix reverse proxy — see Transport under `/events`). Idempotent per live master; forwards die with it (ControlPersist reaps an idle master after 10 minutes) and the next request re-establishes them. Unsafe host names are `400`, ssh failures `502` with the last stderr line. A local port collision is detected before the mux request and surfaces as a plain-language `502` (a leftover forward held by the live master is cancelled and re-added instead). So does a port the system won't let the user listen on, usually one below 1024 such as 80 or 443, with its own message. The URL is never rewritten to a different port.
- `GET /v1/hosts/forwards` lists the live tunnels on this machine as `{"forwards": [{"host", "port", "pid"?}]}` — daemon bookkeeping (pruned when the local port has come free) merged with every discovered ssh-owned listener (hand-rolled `ssh -L`, or daemon forwards a restart forgot; `host` is parsed best-effort from the ssh command line, `pid` is the listener's). `POST /v1/hosts/unforward` `{"host", "port", "pid"?}` tears one down: a bridgeable host gets a mux cancel; otherwise the pid — verified to still be an ssh listener on that port — is terminated. Idempotent, judged by the local port coming free rather than ssh's unreliable `-O cancel` exit code. Both act on the LOCAL daemon only; tunnels are invisible to the remote gateway. Discovery never lists ssh-owned listeners as dev servers — a tunnel answers probes with the remote end's content and belongs in the tunnels list.

### `GET /events`

Opens the local WebSocket carrying the current terminal context, discovered
web servers in `servers`, and serve-sim previews in the optional `simulators`
array. A serve-sim preview is never duplicated in `servers`. For a working
agent in Herdr or tmux, the context may include a
replaceable, non-persisted terminal preview:

The first snapshot identifies the hook and its additive API capabilities:

```json
{
  "gateway": {
    "version": "0.3.1",
    "protocolVersion": 1,
    "capabilities": [
      "events.watch.workspaces",
      "events.watch.agent-status",
      "events.license",
      "transcripts.limit",
      "transcripts.v2",
      "transcripts.file.video",
      "terminal.prompt",
      "terminal.keys",
      "workspaces.live-session",
      "workspaces.layout",
      "workspaces.layout.focus",
      "workspaces.cycle",
      "approvals.answer",
      "events.watch.usage",
      "usage.cost",
      "events.watch.metrics",
      "agents.mute",
      "events.doctor",
      "update.check",
      "update.apply",
      "settings",
      "restart",
      "osewa.enroll",
      "osewa.port",
      "osewa.reconcile"
    ]
  }
}
```

Clients should select API paths by capability rather than comparing release
versions. `version` is still useful for diagnostics, UI, and coarse handling of
older daemons that omit `gateway`; `protocolVersion` versions the envelope and
does not change for additive fields or capabilities.

### `GET /v1/version`

The same `gateway` object, served over plain HTTP (added in 0.3.1). Exists for
one job: a pre-connect compatibility probe over the ssh host bridge, before
the client commits to a host switch. A remote daemon answering `404` here is
by definition older than 0.3.1 (pre watch-protocol) — clients block the switch
and tell the user to upgrade that host's moshi-hook instead of connecting with
degraded behavior.

```jsonc
{
  "context": {
    "kind": "herdr",
    "agent": {
      "name": "kimi",
      "status": "working",
      "session": "agent-session-id",
      "pane": "w1:p1",
      "ephemeral": {
        "type": "working",
        "lines": [
          "Reading internal/gateway/events.go…"
        ]
      }
    }
  }
}
```

`ephemeral` is current display state, not a transcript message. Clients replace
it on each context update and discard it when the agent stops working. The
gateway polls terminal text every 250 ms. Herdr previews compare the last ten
visible rows and publish the latest changed row. Tmux previews inspect the last
ten non-empty rows from the live pane buffer, scan upward, and publish the
newest trusted agent status line. If no trusted tmux line is present, clients
keep showing their generic Working label. Herdr reads intentionally omit the
`--lines` option so previews also work with versions before 0.7.5.

When a blocked agent is showing a numbered plan-decision menu, `agent` may
also contain `planMenu`. Its title and option labels are extracted from that
session's live terminal. They are not inferred from the agent name, account
tier, or a version profile:

```json
{
  "planMenu": {
    "title": "Implement this plan?",
    "options": ["Approve", "Keep planning"]
  }
}
```

#### Watch protocol

A connected client can send a watch request at any time to subscribe to
server-side pushes. On a session-scoped `/events` connection (SSH, Mosh, or
ET lookup), workspace trees follow the resolved terminal’s mux/session,
including its tmux socket. The watch `mux` selection is ignored for those
connections. Without a session lookup, workspace trees use the loopback mux
selection (Herdr by default); `context: true` enables loopback context pushes.

```jsonc
{ "watch": { "workspaces": true, "agent": { "source": "claude", "session": "agent-session-id" }, "context": true, "usage": true, "metrics": true } }
```

The gateway acks with `{"watching": {"workspaces": true, "agent": true, "context": true, "usage": true, "metrics": true}}`
and then pushes frames whenever their content changes (workspaces and context
on a tick, agent status on a 250 ms tick, all deduped by JSON). The workspace
tree rebuilds every 5 s at rest and every 1 s for 3 s after any hook event,
which also wakes the agent watch:

```jsonc
// the loopback mux tree, same shape as GET /v1/workspaces
{ "workspaces": { "kind": "herdr", "groups": [ /* … */ ] } }

// the loopback mux's terminal context — the same TerminalContext shape the
// session-scoped context mode serves iOS, detected for the daemon's own
// machine (herdr's focused pane; copyMode/scrollPosition drive the web
// terminal's scroll-to-bottom control). Currently herdr only.
{ "context": { "kind": "herdr", "herdr": {
    "session": "work", "paneId": "wB:p6", "copyMode": true,
    "scrollPosition": 42, "historySize": 900 }, "cwd": "/Users/me/proj" } }

// one agent session's live state: status + model from the hook stamps,
// the scraped status line while working, the plan menu while blocked,
// and any pending interactive prompt (the hook-captured agent.prompt blob)
{ "agentStatus": {
    "source": "claude", "session": "agent-session-id",
    "status": "working", "modelName": "fable-5",
    "statusChangedAt": 1787219601.2,     // when "status" began; see /v1/workspaces
    "title": "Fix login redirect loop",  // conversation title, see /v1/workspaces
    "contextRemaining": 42,  // % of context window left, 1..100; omitted = unknown
    "commands": [
      { "name": "clear", "description": "Clear conversation history" },
      { "name": "compact", "description": "Summarize and compact the conversation", "inputHint": "[instructions]", "openTerminalOnRun": true }
    ],
    "ephemeral": { "type": "working", "lines": ["✳ Thinking… (12s)"] },
    "planMenu": { "title": "Implement this plan?", "options": ["Approve", "Keep planning"] },
    "pendingPrompt": { "kind": "question", "toolUseId": "…", "questions": [ /* … */ ] },
    "pendingPromptAt": 1787219608.6,
    "promptSuggestion": "run the tests you just wrote",
    "updateInstalled": true,
    "updateRestartable": true,
    "pendingApproval": {
      "actionId": "122fa92b…",
      "title": "Bash command",
      "message": "touch /tmp/probe",
      "toolName": "Bash",
      "openedAt": 1787219608.6
    }
} }
```

`usage: true` (capability `events.watch.usage`) pushes this machine's agent
account rate-limit windows — the same local reads as `moshi-hook usage`, taken
from each agent's own credential/cache files, never from the Moshi server, so
it works unpaired. The current list arrives right after the ack (once the
daemon has collected), then again whenever it changes. While usage collection
is off the ack says `"usage": false` and no list ever arrives, so clients can
hide their usage UI. The list replaces the previous one:

```jsonc
{ "usage": [ {
    "accountId": "…", "accountLabel": "Max", "agent": "claude-code",
    "hostName": "laptop", "capturedAt": "2026-09-25T03:00:00Z",
    "windows": [ { "label": "5h", "usedPercentage": 42, "resetsAt": "2026-09-25T06:00:00Z" } ]
} ] }
```

Each account may also carry `cost`: its tokens over the rolling 7 days on
this host with an API-equivalent estimate (`window`, `computedAt`,
`totalTokens`, `estimatedCostUsd` (null when nothing could be priced),
`unpricedTokens`, `complete` (false while older transcripts are still being
read), `historyFrom`, `pricingVersion`). It is absent until the first
transcript scan.

`GET /v1/usage/cost` (capability `usage.cost`) is the same scan broken down
by day and model: each account's last 30 calendar days in this host's zone,
oldest first, refreshed after every scan pass. `ready` is false until the
first pass; while agent usage collection or agent cost collection is off it
answers 404.

```jsonc
{ "ready": true, "accounts": [ {
    "accountId": "…", "computedAt": "2026-12-03T06:00:00Z", "complete": true,
    "historyFrom": "2026-11-02T01:00:00Z", "pricingVersion": "2026-12-03",
    "days": [ { "date": "2026-12-03", "models": [
      { "model": "claude-opus-5", "totalTokens": 120000000, "estimatedCostUsd": 81.2, "unpricedTokens": 0 }
    ] } ]
} ] }
```

`metrics: true` (capability `events.watch.metrics`; samples on macOS, Linux and Windows) pushes this
machine's CPU, memory, load, network and disk space every 2 seconds, first about half a
second after the ack. One sampler serves every socket. `moshi-hook serve` also
samples unwatched (CPU, memory and network only, no process walk) and keeps
the last 90 readings: a new watch gets them first as one
`{"metricsHistory": {"intervalSeconds": 2, "cpu": [...], "memory": [...],
"rxBytesPerSec": [...], "txBytesPerSec": [...]}}` frame (memory is used
percent of total; oldest first, ending just before the watch's first metrics
frame, which comes at once), so graphs open with the last 3 minutes. Where it
can't sample, the ack says `"metrics": false`; when the host turned them off
(`moshi-hook set host-metrics off`) it also says `"metricsDisabled": true`,
and turning the switch off mid-stream ends it with a fresh ack saying the
same. Each frame is complete and
replaces the last; the daemon keeps no history, so graphs are the client's.
`memory.used` is total minus available, so cache doesn't read as pressure;
`buffers` and `cached` are Linux-only. `network` leaves out loopback, tunnels
and container bridges. `programs` is the top three programs by CPU and by
memory; processes sharing a name count as one program (`processes` says how
many), a macOS app bundle names all its helpers, and `cpuPercent` is of one
core, as `top` shows it. It is absent from a frame with no earlier reading to
measure CPU against, and on macOS covers only the daemon user's processes.
`disks` is free/used space per mounted drive, in bytes, re-read every 30
seconds while watched (frames in between repeat the last reading). It is
absent from frames before the watch's first reading lands (the frame handed
over at once never has it; the next one usually does), on daemons before it,
and where no drive could be read. Used percent
is `used / (used + free)`, as `df` shows it: `free` is what a user can still
write, so Linux's root-reserved blocks count in neither and `used + free` can
fall short of `total`. Linux lists block devices and ZFS datasets once per
device (bind mounts, snaps, container layers, `/run` but for removable drives
under `/run/media`, `/boot/efi` and network
shares left out; a container with none reports `/` alone); macOS lists the
local volumes Finder shows (`/` and drives under `/Volumes`), where `used` is
the whole APFS container's, as Finder counts it. `/` comes first, then by
mount; at most 12:

```jsonc
{ "metrics": {
    "at": "2026-11-07T03:00:00Z",
    "info": { "os": "linux", "kernel": "7.0.0-38-generic", "cpuModel": "AMD Ryzen 7 8845HS" },
    "uptimeSeconds": 2494740, "load": [7.64, 9.66, 15.08], "processes": 1047,
    "cpu": { "percent": 15.5, "cores": [12.5, 8, 40.1] },
    "memory": { "total": 92556054528, "used": 21045379072, "available": 71510675456,
                "buffers": 2362232012, "cached": 41016937267,
                "swapTotal": 60129542144, "swapUsed": 22870385459 },
    "network": { "rxBytesPerSec": 9728, "txBytesPerSec": 22528,
                 "interfaces": [ { "name": "eno1", "rxBytesPerSec": 4915, "txBytesPerSec": 6656 } ] },
    "programs": {
      "byCpu": [ { "name": "node", "processes": 4, "cpuPercent": 132.5, "memoryBytes": 1288490188 } ],
      "byMemory": [ { "name": "postgres", "processes": 9, "cpuPercent": 2.1, "memoryBytes": 4294967296 } ] },
    "disks": [ { "mount": "/", "device": "/dev/nvme0n1p2", "fsType": "ext4",
                 "total": 982820896768, "used": 412316860416, "free": 520446472192 } ]
} }
```

A `pendingPrompt` question option is `{label, description, preview?}`.
`preview` (Claude `AskUserQuestion`, OMP `ask`) is the markdown Claude draws
monospaced beside the choices — a mockup, snippet or draft — capped at 8 KiB
and ending in `…` when cut; a question with any previews also has
`hasPreview: true`.

`pendingApproval` is the live tool-approval interaction from the daemon's TUI
bridge — the same verified prompt the phone inbox sees — so Chat View can
render an approve/deny card for terminal permission dialogs. It is never set
alongside `pendingPrompt` — the richer native question/plan card wins — but it
may coexist with `planMenu`, whose numbered-menu scraper matches permission
dialogs too. Answer it via `POST /v1/approvals/answer`
(capability `approvals.answer`); the frame drops the field within a tick of
the dialog resolving, however it was answered. The appointed chief's session
also carries the ask its `moshi-hook chief run --confirm` / `chief answer
--confirm` has open (source `ext:chief`) when it has no approval of its own, so
its chat can approve the ask inline (`askedBy: "chief"` marks it); answer it
under the chief's own source and session.

`promptSuggestion` (Claude only) is the agent's own guess at the next prompt:
the dim text its TUI shows in the empty prompt box after a turn, which → or
Tab takes. It is the exact text the terminal shows, forwarded by the moshi
Claude plugin, and present only while the agent is idle and the terminal still
offers it: the next submitted prompt, `/clear`, or typing in the terminal's
prompt box drops it. Sending it is an ordinary prompt submission.

`updateInstalled` (Claude only) is true while the terminal's footer says
"Update installed · /restart to apply"; omitted otherwise. It is read from the
pane every 5 seconds while the agent is idle and with the status line while it
works. Sending `/restart` as an ordinary prompt applies the update.
`updateRestartable` comes with it while the agent is idle at an empty input:
offer the restart only then. With a draft, in shell mode or with a dialog open,
`/v1/prompt` answers a Claude `/restart` with `409` and types nothing, as it
does for one sent with pasted text or images.

`commands` is a complete replacement snapshot for the active terminal agent's
Chat View slash-command menu. Names omit the leading `/`. The daemon owns this
agent-specific catalog so desktop and mobile clients do not maintain divergent
lists. Catalogs are deliberately version-tolerant and describe commands to send
to the already-running TUI; they are not ACP capability claims. Clients should
replace their cached list whenever a new `agentStatus` frame arrives.
`openTerminalOnRun: true` means the command's result belongs to the agent TUI:
after dispatching it, clients should immediately reveal the owning terminal
instead of leaving Chat View waiting for a JSONL row. Session-boundary
commands (`/new`, `/clear`) omit the flag — Chat View renders their outcome
itself (session follow → fresh empty chat). Custom skills may be
presented alongside this list, but must retain their agent-native
prefix (`/` or `$`) and should not overwrite a built-in command with the same
name.

A Pi session's list also carries the commands its extensions registered at
runtime (`pi.getCommands()`, such as pi-goal's `/goal`), which its hook
reports whenever they change. Like the catalog's, they run in the TUI
(`openTerminalOnRun: true`), and never replace a catalog command.

### `GET /v1/composer/suggestions?source=<agent>&session=<id>&kind=commands|files|skills[&query=<text>&limit=<n>]`

Returns the host-owned autocomplete data for one live Chat View session. This
is a bounded UI read rather than general filesystem access: `source` and
`session` must resolve to hook-written session state, and the workspace root is
always taken from that state. Callers cannot supply a path to scan. `limit`
defaults to 20 and is capped at 50.

`kind=files` lists the session cwd's subtree (git's index in a repo, so
`.gitignore` applies) and returns it fuzzy-ranked, best first: every
whitespace-separated word must match as a subsequence, preferring the file
name, word boundaries and camelCase humps; words of 5+ letters forgive one
typo (two from 8), so `mian.rs` finds `main.rs`; and files modified lately
rank above otherwise comparable matches. Clients should show the items in
the order given rather than re-filter them by substring. The listing is
cached for a few seconds per workspace, so a file created just now can take
one refresh to appear.

```jsonc
// kind=commands
{
  "source": "codex", "sessionId": "agent-session-id", "kind": "commands",
  "items": [{
    "kind": "command", "name": "compact", "prefix": "/",
    "description": "Compact the conversation", "openTerminalOnRun": true
  }]
}

// kind=files&query=app
{
  "source": "codex", "sessionId": "agent-session-id", "kind": "files",
  "items": [{ "kind": "file", "name": "src/App.tsx", "path": "src/App.tsx", "prefix": "@" }]
}

// kind=skills&query=review
{
  "source": "codex", "sessionId": "agent-session-id", "kind": "skills",
  "items": [{
    "kind": "skill", "name": "review", "prefix": "$", "scope": "project",
    "description": "Review the current changes carefully",
    "path": "/Users/me/project/.codex/skills/review/SKILL.md"
  }]
}
```

`kind=commands` merges the built-in catalog with user-authored custom commands
discovered on disk: Claude Code `.claude/commands/*.md` (project) and
`<config>/commands/*.md` (user, honoring a session-specific
`CLAUDE_CONFIG_DIR`), Codex `$CODEX_HOME/prompts/*.md`, OpenCode
`.opencode/command/*.md` plus its config-dir `command/*.md`, Pi prompt
templates `.pi/prompts/*.md` plus `$PI_CODING_AGENT_DIR/prompts/*.md` (direct
children only; commands a Pi extension registers in code come from its hook, as
in the `agentStatus` list),
and Gemini/Qwen `commands/*.toml` (nested TOML directories namespace with `:`,
e.g. `/git:commit`). Custom entries carry `scope: "project" | "user"` and a `path`,
never shadow a same-named built-in, and omit `openTerminalOnRun` because they
expand to prompts that produce transcript rows. Custom-command discovery is
best effort: a missing root or unresolved cwd drops the custom entries, never
the catalog.

File results are relative to the session workspace, never follow symlinks, and
skip common generated/vendor directories. Skill discovery reads `SKILL.md`
frontmatter from the active agent's project and profile roots, including a
session-specific `CLAUDE_CONFIG_DIR`, `$CODEX_HOME`, and `$GROK_HOME`. Project
skills win name collisions over user and bundled skills. Codex skills use `$`;
other currently supported skill surfaces use `/`. Codex results also include
the skills of plugins enabled in `$CODEX_HOME/config.toml`
(`[plugins."<plugin>@<marketplace>"]`), read from the plugin's active version
under `$CODEX_HOME/plugins/cache` and named `<plugin>:<skill>` (e.g.
`mattpocock-skills:tdd`, inserted as `$mattpocock-skills:tdd`), with
`scope: "user"`. A query that prefixes the part after `:` ranks as a prefix
match. `truncated: true` means the
result or bounded filesystem walk reached a limit and the client should refine
`query`.

### `GET /v1/session/options?source=<agent>&session=<id>`

Returns the model and model-dependent option catalog for one live Chat View
session. The catalog follows Orca IDE's session-option structure
and covers Claude, Codex, Gemini, Cursor, Grok, and Antigravity. Other recognized agents
return `supported: false` with an empty `models` array, so clients can hide the
picker without maintaining their own support list.

```jsonc
{
  "source": "codex",
  "sessionId": "agent-session-id",
  "catalogSource": "curated",
  "catalogVersion": "2026-08-23",
  "authoritative": false,
  "supported": true,
  "current": { "model": "gpt-5.6-sol", "effort": "high" },
  "models": [{
    "id": "gpt-5.6-sol",
    "label": "GPT-5.6 Sol",
    "options": [{
      "id": "effort",
      "label": "Reasoning effort",
      "category": "thought_level",
      "type": "select",
      "defaultValue": "medium",
      "choices": [
        { "value": "minimal", "label": "Minimal" },
        { "value": "low", "label": "Low" },
        { "value": "medium", "label": "Medium" },
        { "value": "high", "label": "High" },
        { "value": "xhigh", "label": "Extra high" },
        { "value": "max", "label": "Max" },
        { "value": "ultra", "label": "Ultra" }
      ],
      "apply": {
        "enabled": false,
        "mode": "agent-picker",
        "command": "/model",
        "openTerminalOnRun": true
      }
    }]
  }],
  "modelApply": {
    "enabled": false,
    "mode": "agent-picker",
    "command": "/model",
    "openTerminalOnRun": true
  }
}
```

`current` is read from durable agent state and, where available, refined from
the latest native transcript events so a model changed inside the TUI is not
reported from stale hook state. Grok is refined from its session `summary.json`
(`current_model_id`, `reasoning_effort`) instead: Grok rewrites that file the
moment `/model` or `/effort` runs, while the transcript's `_meta.modelId` is
stamped per user message, never revised, and carries no effort at all.
Antigravity is refined from the newest `gen_metadata` row in its conversation
SQLite database, splitting the effort suffix (`-low`, `-medium`, `-high`,
`-xhigh`, `-max`) into `current.model` and `current.effort`. A
current model need not appear in `models`:
catalogs are versioned suggestions, while account-specific and custom model IDs
remain valid session state.

The `apply` fields reserve the eventual live-update transport. They are
deliberately returned with `enabled: false` in this API slice: clients may render
the picker but must not yet submit mutations. `mode: "command"` means a future
implementation can send the formatted command to the TUI; `agent-picker` means
the harness must own the final choice and the client should reveal Terminal View.

Re-sending `watch` reconfigures the subscription (one agent session at a
time; `"agent": null` clears it) and always answers with a fresh snapshot.

### `GET /v1/integrations`

Reports the hook install state of every supported agent, for the web Settings
→ Integrations list. Same probe as `moshi-hook pair --json`'s `hooks` rows:
`not_found` means the agent's config root doesn't exist on this machine,
`stale` means the agent exists but its hook config is missing entries (a
reinstall fixes it), `current` means everything the installer would write is
present.

```jsonc
{
  "integrations": [
    { "target": "claude", "status": "current", "path": "/Users/me/.claude/settings.json" },
    { "target": "codex", "status": "stale", "path": "/Users/me/.codex/hooks.json",
      "missing": ["SessionStart"] },
    { "target": "kimi", "status": "not_found" }
    // "error" rows carry an "error" string; "advisories" list prerequisites
    // a reinstall cannot supply (e.g. an external binary to install).
  ]
}
```

### `POST /v1/integrations/install`

Runs the implicit `moshi-hook install` over HTTP: each requested target whose
agent config root exists gets its hooks (re)written; agents never configured on
this machine are skipped, not created. Body is `{}` for all targets or
`{ "targets": ["claude", "codex"] }` for a subset. Responds with per-target
results plus the refreshed status list so clients update in one round trip.

```jsonc
{
  "results": [
    { "target": "claude", "action": "installed" },
    { "target": "codex", "action": "skipped", "reason": "agent not found" }
    // "error" actions carry the failure in "reason"
  ],
  "integrations": [ /* same shape as GET /v1/integrations */ ]
}
```

### `GET /v1/mic/driver`

macOS only. Reports the Moshi Microphone, the virtual input device that mata
plays a viewer's mic into (`WS /mata/sim/{id}/audio`).

```jsonc
{
  "status": "installed",  // installed | outdated | not_installed | unsupported (not macOS)
  "installed": true,
  "version": "1",         // the installed driver's CFBundleVersion
  "releaseVersion": "1"   // the version this hook's release ships; absent when offline
}
```

`outdated` means this hook's release ships a different driver. The client
asks the user "Update Moshi Microphone?" and, if they agree, calls `install`
again. To answer, the hook downloads the release's driver zip (about 25 KB)
once per daemon run.

### `POST /v1/mic/driver/install`

Downloads the driver and installs it. Call it only after the user agreed. The
usual trigger is the mic button: the audio socket answers
`0x01 {ready:false, reason:"no-driver"}`, the client asks "Install Moshi
Microphone?", and the client calls this.

1. **Download.** The hook fetches `MoshiMicrophone.driver.zip` from
   `https://cdn.getmoshi.app/hook/v<its version>/`. A dev build uses the
   version in `hook/latest/version.txt` instead. The zip's SHA-256 must match
   the release's `checksums.txt`, the same check `moshi-hook update` makes.
   This works the same whether moshi-hook came from Homebrew, install.sh, or
   an update.
2. **Install.** The Mac shows its own admin password dialog, which the user
   answers through the screen view. As root, the hook doesn't trust any
   file the user can write. It copies the zip into a private root-only
   directory and checks the SHA-256 again on that copy. It unpacks it there
   and makes it root-owned and unwritable by anyone else. It then refuses the
   bundle unless it is `app.getmoshi.microphone` signed with a Developer ID
   Application certificate of team FL442366Y7. Only then does it swap the
   bundle into `/Library/Audio/Plug-Ins/HAL/` and restart `coreaudiod`, which
   briefly interrupts the Mac's audio. If the swap fails, the old driver is
   put back.

No body. The request blocks until the dialog is answered, up to 5 minutes.
If the client disconnects, the install still goes ahead. Afterwards the client
reopens the audio socket, because mata rechecks for the device on every new
socket.

```jsonc
{ "ok": true, "driver": { /* GET /v1/mic/driver */ } }
// failure:
{ "ok": false, "reason": "canceled", "error": "the password dialog was canceled on the Mac", "driver": { } }
```

| `reason` | HTTP | Meaning |
|---|---|---|
| `canceled` | 409 | The user pressed Cancel in the password dialog |
| `busy` | 409 | Another install is already in progress |
| `download-failed` | 502 | The download failed, or the zip didn't match `checksums.txt` |
| `timeout` | 504 | Nobody answered the dialog within 5 minutes |
| `unsupported` | 404 | Not macOS |
| `failed` | 500 | The install failed (including a bad signature); `error` has the output |

### `POST /v1/mic/driver/uninstall`

Removes the driver and restarts `coreaudiod`, behind the same admin dialog.
If the Mac was on Moshi Microphone, macOS picks another input by itself.
No body. The answer has the same shape and reasons as `install`, without
`download-failed`. From a terminal, `moshi-hook mic uninstall` does the same
and asks for the password with `sudo`.

### `POST /v1/diff/start`

Starts or reuses a diff viewer session for a directory. A Git
`cwd` normalizes to its repository root; any other directory is its own root,
reported with `"git": false`: file browsing (`api/source/*`) works there, the
diff and history surfaces don't.

```jsonc
// request
{ "cwd": "/Users/me/projects/foo" }

// response
{ "diffSessionId": "diff_abc123", "url": "/apps/diff/diff_abc123/", "git": true }
```

Diff sessions are served under `/apps/diff/:sessionId/`. A session idle for 15 minutes is freed, but its URL keeps working: the daemon remembers which root each id it handed out serves (the 256 most recently used, in `diff-sessions.json` in the state dir) and revives the session under the same id on the next request, including after a daemon restart. Starting a session for a remembered root returns its existing id. An id the daemon never handed out, one it has since forgotten, or one whose root no longer exists answers 404; clients should start a new session then. Diff payloads are read from the host filesystem and never sent to the Moshi backend.

`/apps/diff/:sessionId/api/events` is a WebSocket of JSON `{"type": …}`
messages: `ready` once the watches are installed, `repository` when
git-visible state moved (`.git` changes, or a once-a-second status poll for
working-tree edits), and `tree` when entries were only created, removed or
renamed in a folder a client listed through `api/source/tree` — gitignored
files and non-Git directories included. Clients refetch everything on
`repository` and only file listings on `tree`. Listed folders are polled by
directory mtime (no file descriptors are held), at most 256 per root.

`/apps/diff/:sessionId/api/source/files` lists every file under the root in
one response, for a client's quick open to fuzzy-match locally:
`{"files": ["src/main.go", …], "root": "/abs/root", "truncated": false}`,
relative and slash-separated. In a Git work tree it is `git ls-files --cached
--others --exclude-standard` (tracked files plus untracked ones `.gitignore`
keeps); a non-Git directory is walked, skipping `node_modules`, `vendor`,
`dist`, `build`, `target`, `.next`, `.cache` and VCS directories. The Files
exclude patterns apply to every path segment. The list stops at 200,000 files
(a walk at 400,000 entries) with `"truncated": true`.

### `POST /v1/questions/answer`

Submits a complete Chat View answer form to the live Claude Code, Codex, Cursor,
Grok Build, Hermes, Kimi, Pi, OMP, or OpenCode terminal prompt in tmux, Herdr, or a mux driver's pane. The request
uses the same SSH/Mosh/ET session query parameters as `/events`. The answer goes
to the pane the hooks recorded for `source`/`sessionId`, once that pane is
proven to run the session now; the caller's terminal, named by those
parameters, is used only when it cannot be. The daemon checks the agent name,
agent session id, first question, option labels, and native TUI prompt markers
before injecting any keys, and checks the pane, session and prompt again while
holding the pane's input lock. A changed/stale prompt returns `409` without
sending input. `/v1/plans/answer` finds its pane the same way.

The session-lookup params are optional for loopback callers (same rule as
`/v1/prompt`): without them there is no terminal to fall back to (`404` when no
state exists).

Either way the pane must name this very session; one whose session is unknown
gets `409`, since the form on screen can look the same in another session. Every
agent that can be answered names its session in tmux, Herdr and the mux drivers'
panes, so none is exempt. Zellij panes resolve no agent, so answers there
are refused (`409`, or `422` without the lookup params).
OpenCode names its session while the server its plugin recorded is running.

Cursor is answered one question per request: its form draws a single question at
a time and Enter advances to the next, so `questions` must hold exactly the
question the app is showing. The form itself submits once every question has an
answer.

```jsonc
{
  "source": "claude",
  "sessionId": "agent-session-id",
  "toolUseId": "toolu_123",
  "questions": [
    { "question": "Choose one?", "options": ["Alpha", "Beta"] },
    { "question": "Choose colors?", "multiSelect": true, "options": ["Red", "Blue", "Green"] }
  ],
  "answers": [
    { "optionIndexes": [1] },
    { "optionIndexes": [0, 2] }
  ]
}
```

Option indexes are zero-based. Every question must have at least one selection;
single-select questions require exactly one.

OMP's Ask dialog opens its cursor on the recommended option, which an OMP
`pendingPrompt` question names as `recommendedIndex`. A question may echo it;
when it does not and the form matches the hook-captured prompt (same
`toolUseId`, questions and labels), the bridge takes it from there.

Claude Code, OMP and OmO answers may carry free text instead (capability
`questions.text`): `{ "optionIndexes": [], "text": "Something else" }`. The
bridge types it into the form's own text row, Claude's "Type something", OMP's
"Other (type your own)" or OmO's "Type your own answer...", flattened to one
line and at most 4096 bytes. Saving OmO's text row drops the question's
selections, so an OmO multi-select answer sends its option labels in the text.
An OmO question may have no options, and then only text answers it.

An OmO question the model did not wait for sits behind a widget above the
composer. The bridge opens its form first, which needs an empty composer: a
draft there returns 409 rather than being sent to the agent.

Pi asks through third-party extensions, and the Pi hook names the one whose
form is open as the `pendingPrompt`'s `form`: `rpiv`
(`@juicesharp/rpiv-ask-user-question`'s `ask_user_question`), `pi-ask-user`
or `pi-agent-extensions` (each registers `ask_user`), `pi-example` (Pi's
example `question` / `questionnaire`), or `pi-plan-mode` (`plan_mode_question`).
A question that ends in the form's free-text row carries `formOther: true`,
and only those take `text`; a `pi-ask-user` or `pi-agent-extensions` question
without options is Pi's own input box and takes text alone. The bridge
answers these forms only when the request matches the hook-captured prompt,
and only on the untouched first question. `rpiv` and `pi-ask-user` take
multi-select answers; `pi-ask-user`'s typed answer replaces its selections,
so it takes options or text. `pi-plan-mode`'s questionnaire, an `rpiv`
question with previews and a `pi-ask-user` batch page without options return
`400`: answer those in the terminal.

A single-select answer is either an option or text; a multi-select answer may
add text to its options. Text is refused with `400` when the visible question
draws no such row; for Claude also for a preview question and for a
multi-question form the hook did not capture (later tabs cannot be checked).
Other harnesses take options only. Codex does not support
multi-select questions. Herdr uses the same harness-specific answer sequence;
the bridge translates it through `herdr pane send-keys` after resolving and
verifying the focused pane.

### `POST /v1/plans/answer`

Selects one option from a live ExitPlanMode / plan-review menu through the
same verified TUI bridge. It supports Claude Code, Codex, Kimi, Pi, OMP, and
OpenCode. The app sends the complete
visible menu and the plan markdown, not a raw key. The daemon verifies the
agent session, menu title, every numbered option label, and a visible
fingerprint from the plan before it selects anything. OMP's plan review menu
is unnumbered and skips rows it has disabled, so for OMP the bridge moves the
cursor one row at a time, re-reading where it landed, and refuses an option it
cannot reach; the OMP extension records the plan card when the review opens
(its `write` to `xd://propose`) and retires it on the next turn, session
switch or exit. As with question
answers, the session-lookup params are optional for loopback callers, which
resolve the pane and captured prompt from the recorded agent state instead.

```jsonc
{
  "source": "codex",
  "sessionId": "agent-session-id",
  "toolUseId": "plan-call-id",
  "prompt": {
    "title": "Implement this plan?",
    "plan": "# Plan\n\n1. Add the endpoint.\n2. Cover it end to end.",
    "options": [
      "Yes, implement this plan",
      "Yes, clear context and implement",
      "No, stay in Plan mode"
    ],
    "optionIndex": 0
  }
}
```

`optionIndex` is zero-based. Claude, Codex, Kimi, and OpenCode menus use their
numbered choice bindings. Pi and OMP use the native arrow-and-confirm
sequence, paced as separate terminal events so redraws cannot swallow input.
A stale plan, changed menu, or different agent session returns `409`; an
unavailable pane also fails without sending a partial decision.

### `POST /v1/approvals/answer`

Routes a Chat View approve/deny into the agent's native terminal permission
dialog through the daemon's TUI bridge (capability `approvals.answer`). The
`actionId` comes from the `pendingApproval` field of the `/events` agentStatus
frame. The bridge re-verifies the visible screen before typing — the same
verification the phone's remote decision path runs — so a stale card cannot
answer a different question.

Pi has no approvals of its own: its hook turns an extension's
`ctx.ui.confirm` dialog (pi-automode's permission ask, pi-goal's "Replace
goal?") into an approval whose message is the dialog's title. Approve presses
Enter on its Yes row; deny presses Esc, which the dialog reports as No. Any
other blocking extension dialog only marks the session blocked ("Pi is waiting
for input"), with nothing to answer from the app.

```jsonc
{
  "source": "claude",
  "sessionId": "agent-session-id",
  "actionId": "122fa92b…",
  "decision": "approve"                  // "approve" | "deny"
}
```

Returns `200` with `{"ok": true, …}` once the keys are delivered. A changed,
superseded, or already-answered approval returns `409`; a missing pane `422`;
a daemon running without its TUI bridge `503`. A `409` body carries a `code`
next to `error`: `approval_changed` (the session's pending approval is another
one or none) and `approval_gone` (answered or expired) mean the approval has
settled, so a client can retire its card; `prompt_unverified` means it is
still pending but the terminal did not show the expected prompt (not painted
yet, or changed), so the card stays answerable. Older daemons send no `code`. The resolved state reaches
clients as the next agentStatus frame (the `pendingApproval` field disappears
and the status leaves `blocked`).

### `GET /v1/update/status`, `POST /v1/update/check`, `POST /v1/update/apply`

The daemon's release updater (capabilities `update.check` and `update.apply`).
Its state also rides the `doctor` frame on `/events` as `doctor.update`, so a
client that shows the doctor report sees installs progress without polling.

```jsonc
{
  "ok": true,
  "update": {
    "current": "v0.4.8",
    "latest": "v0.4.9",                  // absent until the first check
    "available": true,
    "mode": "ask",                       // auto_update: "off" | "ask" | "auto"
    "canApply": true,                    // false for dev builds and Homebrew
                                         // installs outside a Cellar layout
    "install": "homebrew",               // "homebrew" | "standalone" | "dev"
    "state": "idle",                     // idle | checking | waiting |
                                         // installing | restarting
    "error": "install failed: …",        // last check/install failure
    "checkedAt": "2026-09-29T10:00:00Z"
  }
}
```

`status` returns the current state. `check` asks the CDN now — whatever the
mode, `off` included — and answers `200` with the result (or the unchanged
state after 20 seconds). `apply` is the user's explicit go-ahead: it re-checks,
and when a newer release exists installs it (`brew upgrade` for Homebrew
installs, the checksummed CDN archive otherwise), runs the new binary's
`version` to confirm it, waits until no approval or terminal prompt is
pending, and restarts the daemon in place. It answers `202` with the state
at the time of the request; an install that cannot update itself answers
`409`, a daemon without an updater `503`. The gateway drops briefly during the
restart; clients reconnect and read the new `version`.

With `auto_update = "ask"` the daemon also sends one silent
`update_available` host event per new release, so the app can flag the host
without a connection open:

```jsonc
// POST /hosts/:hostId/events
{
  "type": "agent_state_update",
  "category": "update_available",
  "hostId": "…",
  "currentVersion": "0.4.8",
  "latestVersion": "0.4.9",
  "updatedAt": "2026-09-29T10:00:00Z"
}
```

### `GET /v1/osewa/status`, `POST /v1/osewa/enroll`, `POST /v1/osewa/port`, `POST /v1/osewa/reconcile`

Prepare this host for [osewa](https://osewa.dev) terminals (capabilities
`osewa.enroll` and `osewa.port`). The app opens and drives the terminals
itself over osewa's own port; these calls only check the host, set the port
and enroll the phone's device key. osewa itself is the user's to install,
as mosh-server is; the daemon never downloads it. Field names are osewa's (snake_case): `build` is exactly what
`osewa version --json` and the app's `osewa_build_info()` print, and two
builds interoperate iff `version`, `ghostty` and `snapshot_version` match.

The daemon runs `MOSHI_OSEWA_BIN` when set, else the `osewa` beside its own
executable, else `~/.local/bin/osewa`, else the first on `PATH`. osewa runs with a cleaned
environment (home, user, shell, `PATH`, locale, XDG and `OSEWA_*`
directories, `TERM=xterm-256color`), since a server it starts hands that
environment to every shell it opens.

```jsonc
// GET /v1/osewa/status
{
  "installed": true,
  "path": "/home/u/.local/bin/osewa",    // "" when not installed
  "build": {                             // null when not installed, or when
    "osewa": "0.1.0",                    // this osewa predates
    "version": 0,                        // `version --json`
    "ghostty": "83fb9562…",
    "snapshot_version": 1
  },
  "running": true,                       // a server holds osewa's server.pid lock
  "port": 7322,                          // the configured port
  "platform": "linux-amd64"              // "" when osewa has no build for it
}
```

```jsonc
// POST /v1/osewa/enroll
{
  "name": "iPhone",                             // 1-64 bytes, no control characters
  "key": "<base64 Ed25519 public key>",
  "build": { "osewa": "0.1.0", "version": 0, "ghostty": "83fb9562…", "snapshot_version": 1 }
}
// 200
{
  "server_key": "<base64 Ed25519 public key>",
  "port": 7322,
  "version": 0,                          // osewa wire protocol
  "build": { … }                         // the host's, or null if unknown
}
```

Enroll runs `osewa enroll --port <port>` with `{"name","key"}` on stdin and
takes the last JSON line of its output that carries a `server_key`.
Enrolling the same key or name again replaces that device's entry, so a
retry is safe. If no server is running enroll then runs
`osewa service install --listen :<port>` (launchd or a systemd user unit,
which survives reboots) and, if that leaves none running,
`osewa server --daemon --listen :<port>`. The daemon does the same a few
seconds after it starts, on a host with an enrolled device and no server
running, unless the service is the user's (below): a reboot takes a
`--daemon` server with it. A running server of the binary
in use, on the configured port, rereads its devices on every connection
and is left alone; one running another build (another path with other
content, a replaced or deleted file, or on macOS a binary changed after it
started) or listening on another port (its command line's `-listen` or
`--listen`, read as osewa's flags are; none is osewa's default, 7322) is
restarted: `osewa service restart` when the
installed service already runs this binary on this port, else
`osewa service install --listen :<port>`, else it is stopped (SIGTERM,
then waiting for its lock) and started with `--daemon --listen :<port>`.
No restart falls back to osewa's default port, and the port is reread
once the request holds the osewa lock, so a request that waited out a port
change uses the new one (an unreadable `[osewa] port` is a `500`, never
7322). A login service the daemon didn't install (no record of it, or the
service file no longer runs the binary it was installed with) is the
user's, with their own flags (the plist is read as launchd does, `Program`
before `ProgramArguments[0]`, comments ignored; the unit's one effective
`ExecStart=` under `[Service]`, with drop-ins that leave it alone or point
it back at the same binary; anything unclear, a duplicated key, a prefixed
or continued `ExecStart`, `ExecStartPre`/`ExecStartPost`, or a drop-in that
otherwise changes the command, counts as the user's): it is restarted in place only when it
already runs the binary in use on the configured port, and never
rewritten, stopped or shadowed by a `--daemon`. Anything more is
`409 {"error":"service_conflict","path":"<unit or plist>","message":"…"}`.
When the daemon's
environment overrides osewa's directories (`OSEWA_CONFIG_DIR`,
`OSEWA_RUN_DIR`, `XDG_CONFIG_HOME`, `XDG_STATE_HOME`, a non-standard
`XDG_RUNTIME_DIR`) no service is used, since it wouldn't carry them: only
the `--daemon` way. Every osewa call runs in its own process group with a
timeout, killed whole on expiry (a detached server has its own session and
survives); the whole request is bounded at 60 seconds, including the wait
behind another enroll, port change or uninstall. Those all hold one lock,
an flock on `<state dir>/osewa.lock` (the state dir is
`~/Library/Application Support/Moshi` on macOS, `$XDG_STATE_HOME/moshi` or
`~/.local/state/moshi` on Linux, or `MOSHI_STATE_DIR`), so the daemon and a `moshi-hook` command never
interleave.

Errors: `404 {"error":"not_installed"}` when the host has no osewa;
`409 {"error":"incompatible","build":{…host's…}}` when the host's build
can't talk to the request's `build` (nothing is enrolled);
`409 {"error":"service_conflict",…}` as above; `400` for a bad body, name,
key or build; `500 {"error":"<message>"}` when osewa fails or
no server could be started. A host whose build can't be read (an osewa
without `version --json`) is not refused; `build` is then `null`.

```jsonc
// POST /v1/osewa/port
{ "port": 7400 }                         // 1024-65535, else 400
// 200: the status, as GET /v1/osewa/status
```

Port saves `port` under `[osewa]` in config.toml (`moshi-hook set
osewa-port` does the same from a shell) and moves osewa onto it: a running
server, kept on the binary it runs, is restarted as enroll restarts one
listening on another port; with none running, a service the daemon
installed is reinstalled; otherwise the port is used at the next start.
Saving and moving are one step under the osewa lock. When the user's own
service would have to move, nothing is saved and the answer is
`409 service_conflict`. Sessions live in their holders and survive the restart
(but see the systemd caveat below). Errors as enroll's.

```jsonc
// POST /v1/osewa/reconcile (capability osewa.reconcile)
{ "creator": "moshi-ios-…", "keep": ["<card key>", …] }  // creator: the app's osewa client_id
// 200: the sessions it ended
{ "sessions": [{ "id": "…", "tag": "<card key>", "creator": "moshi-ios-…", "created": 1793450000, "exited": false }] }
```

Reconcile ends the sessions `creator` started with a tag (an app card's
key) that isn't in `keep` (at most 1024), by running
`osewa local reconcile` with the body on stdin: no osewa server or enrolled
device is needed, so it works when the phone's osewa link doesn't.
Untagged sessions, other clients' and ones under 2 minutes old stay. It
takes no lock and is bounded at 20 seconds. Errors: `400` for a bad body,
creator or too many tags, `404 not_installed`, `501 {"error":"unsupported"}`
when the host's osewa predates `osewa local`, `500` when osewa fails.

`moshi-hook uninstall` (all agents, not `--target` or `--local`) also
removes what the daemon set up of osewa: the service, when the daemon ran
`service install` itself and the service file still runs the binary it
ran (`osewa service uninstall`), then `<state dir>/osewa`, which holds the
record of it. The osewa binary, a service the user installed and its
server are left alone. On Linux, stopping or restarting the systemd
unit (`service uninstall`, `service restart`) ends the unit's whole cgroup,
the sessions' holders with it; launchd and `--daemon` servers leave holders
running.

### `GET /v1/settings`, `POST /v1/settings`

The daemon's `moshi-hook set` settings (capability `settings`), for the app's
hooks sheet. `GET` returns every on/off option this OS supports, except
CLI-only ones (`allow-other-users`, `herdr-autostart`), plus the auto-update mode. `scan-ports`
appears as a switch: on is anything but `none`; `off` writes `none`, and `on`
writes `all` only when it was `none` (a CLI port list stays as set):

```jsonc
{
  "ok": true,
  "settings": {
    "options": [
      {
        "name": "git-background-fetch",   // `moshi-hook set` spelling
        "summary": "fetch upstream every 5m …",
        "value": true,
        "default": false,
        "pending": true                   // saved, applies on next restart
      }
    ],
    "autoUpdate": "ask"                   // "off" | "ask" | "auto"
  }
}
```

`POST {"name": "git-background-fetch", "value": "on"}` writes config.toml the
way `moshi-hook set` does (comments and other keys preserved) and answers with
the same shape. Options take `on`/`off`; `auto-update` takes `off`, `ask`, or
`auto` and applies at once (a non-`off` mode also triggers a release check, so
`auto` installs a waiting release). An unknown name or bad value answers
`400`, a daemon without the controller `503`.

### `POST /v1/restart`

Restarts the daemon in place (capability `restart`), so `pending` settings take
effect without `moshi-hook service restart`. The daemon answers `202
{"ok": true}`, shuts down cleanly, and execs the same binary with the same
flags (Windows: the update supervisor starts it again), keeping its PID under
launchd/systemd; a Homebrew install restarts through its stable `opt/` path.
While an approval or terminal prompt waits on the user, or an update is
installing, it answers `409` and stays up. A request while a restart is
already underway succeeds without starting another. A daemon still starting,
or without the restarter, answers `503`.

### `POST /v1/prompt[?<session lookup>]`

Types a free-form prompt into the pane running the given agent session and
submits it with Enter, so a chat client can message the agent without owning a
terminal connection. Unlike question and plan answers there is no on-screen
form to replay, so no screen-content verification happens — the text lands in
whatever state the agent's composer is in.

The session-lookup query params are optional here. With them (`ssh-connection`,
`mosh-port`[+`mosh-host`], `et-client-id`, or `osewa-session`), the caller's terminal is
resolved live, and a terminal that no
longer runs the expected agent or session returns `409` without injecting
anything. Without them — a local loopback client has no SSH session — the pane
is resolved from the hook-recorded state for that agent session (tmux and
herdr only), and the pane's existence is re-checked before any input is sent.

```jsonc
// request
{ "source": "claude", "sessionId": "agent-session-id", "text": "fix the failing test" }

// response
{ "ok": true, "source": "claude", "sessionId": "agent-session-id" }
```

Desktop/web composers can preserve clipboard blocks separately from the typed
instruction in the same request:

```json
{ "source": "claude", "sessionId": "agent-session-id", "text": "Summarize this", "textMode": "typed", "pastedText": ["reference text"] }
```

`pastedText` accepts up to 16 nonempty blocks. Each is delivered as bracketed
paste before `text`, and `text` starts on a new line after them; one final
Enter submits the whole message. With
`textMode: "typed"`, the instruction is written once without paste markers;
line breaks use Meta-Enter to avoid submitting early. Native agents may still
classify large writes as pasted input. Omitting `textMode` preserves the
existing multiline bracketed-paste behavior. Paste-only requests may use an
empty `text`. The JSON body limit remains 1 MiB. Invalid blocks are rejected
before injection. Do not automatically retry failed submissions: earlier
blocks may already be in the native composer. Older daemons reject these new
fields before writing any input.

`"sendNow": true` submits with the agent's send-now key instead of Enter, so
a message typed while the agent works goes to the model at once (with any
messages already waiting in its queue) instead of after the turn. With no
`text`, `pastedText` or `images`, it only presses the key, sending the waiting
messages. Daemons that take it advertise the `prompt.send-now` capability;
older ones reject the field before writing any input. Only Claude Code has a
send-now key: the daemon sends its `ctrl+x ctrl+s` chord (bound to
`chat:sendNow` beside `ctrl+enter`, which tmux passes on only with extended
keys). Other agents answer `400` before any input. An open question (recorded,
or Claude's form on screen) answers `409` before any input, digit or not: the
agent waits on the answer, and a digit would pick an option.

```json
{ "source": "claude", "sessionId": "agent-session-id", "text": "use the v2 API instead", "sendNow": true }
```

For an agent with no observable session ID yet (for example Codex after
`/new`), send `{ "source": "codex", "pane": "<pane-id>", "text": "hello" }`.
With a session lookup, the pane must exactly match the caller's resolved live
terminal, which must still run the expected agent without a session ID.
A mismatch returns `409` before input; remote tab-only addresses are rejected
with `400`. The resolved context supplies the mux session and socket, so a
pane address cannot select a different terminal. Loopback clients may address
an agent by pane or tab, checked against the live mux agent list.

Multi-line text is wrapped in bracketed-paste markers so harnesses that enable
bracketed paste keep the newlines in the composer instead of submitting on
each one; the submitting Enter is sent as its own terminal event after a short
render window. Codex text is always bracketed, typed or not: its paste-burst
heuristic otherwise turns an Enter that follows fast input into a newline. For
Claude and Codex the daemon looks at the pane once after the Enter, and if the
prompt's last line is still in the composer with no working indicator, sends
one more Enter (never for `/` or `!` commands or very short text). Failure codes: `400` missing `source`/`sessionId`/`text` or bad
lookup params; `404` no live terminal (with lookup) or no recorded state for
the session (without); `409` the live terminal changed agent or session, or a
Claude `/restart` found its input not empty; `422`
the terminal kind cannot take injected text; `500` the pane vanished or the
multiplexer command failed.

Without a lookup, a session whose recorded end no later activity outlives
goes only to a pane that shows that session now; otherwise it returns `409`
with `"code": "session_ended"` before any input. A relayed call checks every
recorded pane that way and returns `409` with `"code": "agent_not_running"`
when it no longer runs the agent or shows another of its sessions. A
multiplexer the check cannot read returns `503` (retryable). The same applies
to `/v1/keys`, `/v1/questions/answer`, `/v1/plans/answer`, `/v1/rewind` and
`/v1/paste`.

### `POST /v1/agents/prompt`

`/v1/prompt` addressed only by agent session: the same body and response,
but `source` and `sessionId` are required, and a `pane`, `tab`, session
lookup or `images` returns `400` before any input. The pane resolves as for
a loopback `/v1/prompt`: Claude's live attachment and herdr's live mapping
outrank the hook-recorded stamp. The pane it resolves (except one Claude's
own registry supplied) is checked on every call, direct or relayed: an ended
session returns `409` `session_ended`, a pane that no longer runs the agent
or shows another of its sessions returns `409` `agent_not_running`, and a
multiplexer the check cannot read returns `503`.

It exists for relayed clients that require those checks. Older daemons
answer the sealed call with the error code `unsupported` before any input:
v0.4.54 seals it itself (the path is not on its relay allowlist); daemons
older than that have no relayed calls, and the realtime server answers for
them with the same code.

### Agent places: `POST /v1/agents/place/prompt`, `/v1/agents/place/reply`, `/v1/agents/inbox`

These routes address an agent by where it runs, for clients that keep a target
across the agent's sessions (Siri, Shortcuts). All three are POST and
relayed. A daemon older than these routes answers the sealed call
`unsupported`.

A **place** is three things: the mux (the tree's `mux` selector), the agent
kind, and the directory the session was launched in. The launch directory is
`startCwd`, written once per session; state from older hooks falls back to
`cwd`, and a pane with no session uses the pane's own directory. Agent tree
rows (`MuxSnapshotTreeAgent.placeKey`) and inbox items carry its `placeKey`,
an opaque string that starts with `pk1.`. Compare keys; never parse them. Two
agents of one kind in one directory share a key.

Both place routes take the session last seen there (`sessionId`, the hint)
and, optionally, its `placeKey`. Without a `placeKey` nothing is followed.
With one, the routes resolve in this order:

1. **The hint itself**, with the checks `/v1/agents/prompt` runs. A tmux pane
   taken from the hint's stamp counts only on the server that recorded it:
   the hook records `$TMUX`'s server pid. On another server, or with no
   server recorded (state from older hooks), the pane counts only when its
   agent names the hint itself, not when hook state matched it there.
2. **A pane takeover.** The hook records it on the old session
   (`supersededBy`, with the new agent's pid and start stamp) when an agent
   binds a pane whose previous agent exited. On tmux it records one only
   within one server's life. The new agent must be that process, launched in
   the same directory. On tmux both sessions must carry the same server pid.
   On herdr and other drivers, which stamp no instance, the record is followed
   only when no sibling (below) shared the place. When the recorded session
   has since rotated (`/clear`, `/new`), its process's current session is
   followed, as for the hint's own process.
3. **The same process.** A live session of the hint's own agent process,
   matched by pid and start stamp, is followed. This covers `/clear` and
   `/new`, including a Codex `/new` that has no session id yet.
4. **An agent started after the hint died**, once the hint's process is
   gone. The daemon reads the process table once a minute. It records, for
   each hook-recorded agent process (pid plus start stamp), the last read
   that found it running and the first successful read that found it gone.
   The death lies between the two: failed reads, a sleeping host or a stalled
   daemon only widen that window; a later read that finds the process again
   undoes the miss. A recorded session end, or the host's boot, also bounds
   the death from above. An end stamp is never taken as activity: the hook
   stamps it when another agent takes the pane over (no later than that
   agent's start), which can be long after the death. The one agent at the
   place that started after the window is followed.
   - An agent that started before the hint's last sign of life is never
     followed, even if the hint had sat idle since then.
   - Two or more such agents, or one that started inside the window in which
     the hint died, answer `409` `{"code":"ambiguous"}`. The exception is a
     single agent in the hint's own tmux pane on the same server.
   - Without a known death (no read saw the process go, no end recorded, no
     reboot since), only an agent in the hint's own tmux pane on the same
     server is followed; any other agent is ambiguous.
   - If another agent of the kind, launched in the same directory by another
     process, started before the hint's last sign of life and was still alive
     then (by its last sighting, its miss or its end), any successor is
     ambiguous. After
     a reboot that brings back only the reviewer, that one agent is not the
     hint's.

A session id that only hook state matched to a pane (its stamp) does not
count as the hint or as a successor's id. It counts only when the stamp was
recorded on the same tmux server and its agent process still runs. The pane
that is picked is checked again to run the agent before anything is typed.
A mux, pane or agent process that can't be read answers `503` rather than
narrowing the candidates.

The other errors are the same as `/v1/agents/prompt`'s:

- `404` when there is no state.
- `409` `session_ended` or `agent_not_running`.
- `503` when a mux or process can't be read.

#### `POST /v1/agents/place/prompt`

Takes `{source, sessionId, placeKey?, text, textMode?}`. Unknown fields are
`400`; images, panes and session lookups are not accepted.

Answers `{ok, source, sessionId, followed, newSession?}`. `sessionId` is the
session the text went to. `newSession` is set (with `sessionId` `""`) when
the agent there names no session yet.

#### `POST /v1/agents/place/reply`

Takes `{source, sessionId, placeKey?, maxChars?}`. It never types.

Answers `{source, sessionId, followed, newSession?, status, turnEndedAt?,
pending?, reply, replyCode?}`:

- `status`: `working`, `blocked`, `idle` or `done`, from the trees Home
  shows. `ended` means no agent runs at the place now; the hint's
  conversation is read instead. Any resolution failure other than
  `ambiguous` or an unreadable mux falls back to that.
- `pending`: `approval`, `question` or `plan` while the agent waits on one.
- `reply`: `{text, at, truncated?}`, the newest agent text without thinking,
  read through the `/v2/transcripts` hub. The session is shared with Chat
  View and lingers afterwards. `text` is markdown, cut to `maxChars` runes
  (default and maximum 4000) at a paragraph or line, with an open code fence
  closed.
- `reply` is `null` with a `200` in these cases:
  - the conversation loaded and holds no agent text;
  - the session has no transcript yet;
  - a `newSession` (it hasn't replied yet);
  - with `replyCode: "not_recent"`, the pages read (the loaded tail plus up
    to three older pages) hold no agent text, as after a long run of tool
    calls.
- A conversation that did not load within about 2.5 s is `503`
  `{"code":"loading"}`. `503` `{"code":"busy"}` means the transcript stream
  caps were reached. A hint with neither state nor a transcript is `404`.

#### `POST /v1/agents/inbox`

Takes `{maxItems?}`: default 32, maximum 64; an empty body is fine.

Answers `{items, truncated?, partial?}`. `partial` means a running mux
could not be read, so its agents are missing. Items are ordered blocked,
then done and unseen, then working, then the rest; the newest change comes
first within each group.

Each item is `{placeKey?, mux, source, sessionId?, tabId?, paneId?, title?,
project?, status?, statusChangedAt?, turnEndedAt?, seenAt?, unseen?,
pending?, approval?, muted?, mutedAt?, model?, contextRemaining?,
branch?}`. No transcript is read.

`model` and `contextRemaining` (percent of the context window left) are the
agent's, as on tree rows; `branch` is its workspace's checkout, when the mux
reports one (herdr worktree groups). Model and branch are clipped to 40 runes,
and only the first 32 items carry these three, so a full inbox stays small.

`approval` is the open approval the agent waits on (`{actionId, title?,
message?, toolName?, openedAt?, expiresAt?, options?}`, as on tree rows), so
a client can answer it at `/v1/approvals/answer` with the item's `source` and
`sessionId`. Its `title` and `message` are clipped to 200 runes. Like a
snapshot's approvals, only the first 16 items carry one, within 12 KB; a later
item still says `pending: "approval"`, and hooks before this field never send
it.

### `POST /v1/agents/mute`

Capability `agents.mute`. Takes `{source, sessionId, muted}` (`muted`
required) and answers `{muted, mutedAt}`. `mutedAt` is when the session's
mute last changed, in host Unix seconds, and only moves forward; tree rows
and inbox items carry it too, so a client holding its own change can tell a
tree taken after it from an older one. A muted session's `task_complete` and `error` events still
publish, so the inbox and Live Activities stay current, but as silent
events with no banner; approvals and `moshi-hook notify`/`ask` keep theirs. The mark is stored in the
session's hook state on this host, so every device sees it as `muted` on
agent tree rows and inbox items. It lasts as long as the session id: a new
session (and agents that change id on `/clear`) starts unmuted. Only sessions
the hooks recorded can be muted (`404` otherwise). Relayed. To mute every
session on the host, use the `mute-push` setting.

### Chief: `/v1/chief`, `/v1/chief/{start,tell,tasks,launch,answer,shells,run,timers}`, `/v1/panes/tag`

Capability `chief`. One agent per host, appointed by the user, drives the
others through `moshi-hook chief` (whose `manual` subcommand prints its
brief). The appointment is held in `chief.json` in the state dir.

- `GET /v1/chief` answers `{chief}`: `{source, sessionId, placeKey?,
  appointedAt}` or null. `POST /v1/chief` takes `{source, sessionId,
  placeKey?}` to appoint (only sessions the hooks recorded: `404`
  otherwise), or `{clear: true}`. Appointing replaces any other chief and
  drops its watches. Relayed, so a phone appoints from an agent's menu. Tree
  rows and inbox items carry `chief: true` for the chief's session.
- The daemon types `[moshi] You are the Chief …` into the chief
  when appointed, and again whenever its place resolves to a new session
  (`/clear`, a restart); the briefing points it at `chief manual`, `chief
  memory` and `chief tasks`. The user customizes the chief through two files
  in the chief folder: `AGENTS.md`, their rules and conventions (how the
  chief works, what is particular to the machine), and `MEMORY.md`,
  standing instructions and facts, which the chief itself keeps up to date
  as it learns. The chief reads both at every briefing and follows them over
  the reference's defaults, but they can't lift its rules. The chief folder
  (`moshi-hook chief dir`) is `~/.moshi/chief/` unless `config.toml` sets
  `[chief] dir` (absolute, `~/` expanded), or `chief/` in `MOSHI_STATE_DIR`
  when that is set. A folder from before, `<state dir>/chief/`, is moved
  there in one rename the first time the folder is looked up while
  `~/.moshi/chief` is missing; an old folder that is a link, or holds one,
  is not moved, and if the move fails (or the new path can't be looked at)
  the old folder stays in use. `chief manual` prints the built-in
  reference, then the user's role from the folder's `AGENTS.md` (the
  built-in default role when there is none; nothing when it is empty), then
  the playbooks in
  `.agents/skills/<name>/SKILL.md` (name, description, path). It only
  reads; `moshi-hook chief init` creates the missing `AGENTS.md` (the
  default role), `CLAUDE.md` (`@AGENTS.md`), `.claude/settings.json`
  (`SLASH_COMMAND_TOOL_CHAR_BUDGET` 2000 in `env`: a small skills-listing
  budget for a Claude Code chief; optional, so it is skipped, never
  blocking a start, when `.claude` is a file or link or is the user's
  Claude Code config folder) and `.agents/skills/`, never overwriting a
  file. Each sweep runs shortly after hook activity, and every 20 s
  anyway.
- The routes that drive others (`tell`, `launch`, `answer`, `run`, and
  `timers` other than `list`) answer `409` without a chief and `403` unless
  the caller's pane (headers `X-Moshi-Caller-Kind`, `-Pane`, `-Scope`, sent
  by `moshi-hook chief`) is the one the chief's hook recorded. A guard
  against mistakes, not against a local process.
- `POST /v1/chief/tell` takes the `/v1/agents/place/prompt` body and
  answers like it, plus `taskId`. It opens a task (replacing an open one on
  the same agent) and the agent is watched. When it starts waiting on an
  approval, question or plan, when a turn ends after the tell (the note
  carries the start of its reply), when it has been working for 20 minutes
  with no tool event, prompt, status change or transcript write, or once
  two sweeps in a row miss it, a `[moshi] …` note is queued. Queued notes
  are typed into the chief together once it is idle (not working, nothing
  pending).
- `GET /v1/chief/tasks` answers `{open: [ChiefTask], ended: [ChiefTask]}`:
  `{id, handle, source, sessionId?, mux?, paneId?, brief, state, startedAt,
  endedAt?, summary?}`, `state` one of running, waiting, stalled (open) or
  finished, gone, unstarted, replaced, closed (ended); `mux`/`paneId` name a
  launched agent's pane until its session is known. The last 20 ended tasks
  are kept. A task ends on its own as gone once two sweeps miss its agent
  (it exited, its pane closed), and as unstarted when a launched agent has
  not named a session 10 minutes after its launch; either way one note is
  queued and the pane is left alone.
- `POST /v1/chief/tasks/close` `{id, reason?}` (chief only) ends an open
  task by hand as closed, `reason` kept as its summary, and drops its queued
  notes; it never touches the pane. Answers the ended ChiefTask; 404 for no
  such task, 409 when it already ended.
- The pushed mux snapshot's `trees[].groups[]` list, beside `agents`, the
  `terminals` that `shells` counts: `{tabId, paneId?, label?, tabLabel?, cwd?,
  command?, depth?}`, opened by the same ids as an agent row. `command` is
  absent at the prompt. tmux rows are agent-less windows and have no
  `paneId`. `terminalsTruncated: true` means the size budget left some or all
  out (`shells` still counts them); terminals are the first thing trimmed,
  once the trees pass 28 KiB. `terminals` is `[]` when there are none; absent
  means an older hook.
- The pushed mux snapshot carries `chief` beside `trees` (only while a phone
  asks for trees): `{source, sessionId, tasks: [ChiefTask], timers:
  [ChiefTimer]}`, absent without a chief. `tasks` are the open ones (at most
  12, those waiting on the user first) then those ended in the last 24 h (at most 5, newest first, none
  replaced), without `summary`, briefs clipped to 100 runes (dropped past
  4 KB). `timers` (at most 10) are reminders `{id, kind, createdAt, text,
  dueAt}`, soonest first, then checks `{id, kind, createdAt, label,
  everySeconds, untilExit0?, expiresAt}` (`label` falls back to the
  command); a check's runs never change it. A snapshot whose JSON would pass
  44 KiB with it goes without it.
- `POST /v1/chief/start` (capability `chief.start`; relayed, for the
  phone's onboarding; `moshi-hook chief start <agent> [--mux]`) takes
  `{agent, mux?}`. It creates what is missing in the chief folder (as
  `chief init`), starts the agent there in a multiplexer, types the briefing
  as its first prompt, and appoints it once its hooks name the session
  (no second briefing). It answers `{ok, chief, agent, mux, paneId,
  workspace?, newWorkspace?, dir}`.
  - **Multiplexer:** `mux` (a `GET /v1/muxes` id), else `[chief] mux` from
    `config.toml` when that one is running, else the only running one.
    When several are running it answers `409` with code `choose_mux` and
    `muxes` (the running options) for the user to pick. When none is
    running but tmux is installed, making the workspace starts tmux. The
    multiplexer used is written to `[chief] mux`.
  - **Pane:** a new tab in the workspace already open on the chief folder,
    else a new workspace there.
    When the new pane's shell starts that agent by itself (a line in
    `~/.bashrc`, say), it is used as it is; when the shell starts another
    agent, or is not at its prompt within 5 s, nothing is typed and the
    answer is `failed`. `chief/launch` does the same.
  - **Errors** are `{error, code, muxes?, mux?, paneId?}`. Codes:
    `chief_exists`, `busy`, `unknown_agent`, `unknown_mux`, `choose_mux`,
    `mux_not_running`, `no_mux`, `folder`, `not_installed`, `trust`,
    `asks`, `not_ready`, `exited`, `no_session`, `failed`.
  - **`trust`:** the agent asks whether to trust the folder. The daemon
    never answers that; the user answers it in the pane named by
    `mux`/`paneId`. The next start with the same agent (within 30 min)
    goes on in that pane instead of making another. **`asks`** is the
    same for another startup question (Claude Code's "use this API key?").
- `POST /v1/chief/launch` takes `{agent, dir, task, worktree?, mux?,
  newWorkspace?, trust?, focus?, resumePane?}`. It starts the allowlisted agent CLI
  (`agentLaunchCommand`) at `dir` (absolute; `~` expanded) on the mux the
  chief runs in, else the first running herdr, else tmux, else a running
  driver mux (`mux` pins one): in a new tab of the workspace already open
  on `dir` (a tab or pane whose cwd is `dir`, or inside it when `dir` is a
  repo's top level; an exact cwd wins, then a workspace labelled like
  `dir`), else in a new workspace rooted there. `newWorkspace` always makes
  a new one. With `worktree`, the daemon first runs `git worktree add -b
  <worktree> <worktrees.directory>/<repo>/<slug> HEAD` in `dir` and
  launches there, in a new workspace. It waits up to 45 s for the agent's TUI to
  settle, types `task` as its first prompt, and opens a task watched by
  pane until the hooks name the session. Answers `{ok, agent, mux, paneId,
  sessionId?, taskId, cwd, branch?, workspace?, newWorkspace?}`
  (`workspace` is the label of the workspace the tab is in). Errors: 400 bad agent, dir, task or
  branch; 409 a trust prompt on screen, or the worktree branch or path
  exists; 422 no running mux, or the agent's command is not installed; 502
  a mux call failed; 504 the agent never became ready (the pane stays, the
  task was not typed). The mux's focus stays where it is unless `focus` is
  set, on every mux. With `trust`, a
  folder trust prompt is answered yes and the wait goes on: only that
  agent's own trust prompt (Claude Code, Codex, Antigravity), the cursor
  moved onto its yes option and read back there before Enter; any other
  screen, an agent whose prompt is not known, or a second trust prompt is
  the 409 with nothing typed. `resumePane` (with `mux`, without `dir`,
  `worktree`, `newWorkspace`, `focus`; `agent` optional) starts nothing: it gives
  `task` to the agent already in that pane with no session yet (404 no
  such pane, 409 another or no agent there, it has a session, it changed
  during the wait, or another resume is running; 400 the chief's own pane)
  and opens the task as a launch does; `chief tell` takes this route for a sessionless `<agent>@<pane>`.
- `POST /v1/chief/answer` with `{source, sessionId}` answers `{source,
  sessionId, pending?}`: what the agent waits on now, `{kind:
  approval|question|plan, id, approval | prompt}` (`id` is the actionId or
  toolUseId; `prompt` is the tree row's AgentTreePrompt). Adding `kind` and
  `id` answers it: `decision` (`approve`|`deny`) and `choice` for an
  approval, `answers` (QuestionAnswer, one per question) for a question,
  `optionIndex` (zero-based) for a plan. If `kind`/`id` no longer name the
  live item: `409 {code: "pending_changed"}` and nothing is typed.
  Otherwise the daemon echoes the questions or plan menu from live state
  into `/v1/approvals/answer`, `/v1/questions/answer` or
  `/v1/plans/answer`, whose errors pass through, and answers `{answered:
  true}`. `moshi-hook chief answer --confirm` asks the user
  (`moshi-hook ask --require-remote`) before sending the answer.
- `POST /v1/chief/shells` answers `{shells: [{handle, mux, paneId,
  project?, label?, cwd?, command?, idle, tags?}]}`. These are the panes not
  running an agent, on every running tmux, herdr and driver mux (zellij is
  not listed). `idle` means the foreground program is a shell. `handle` is
  `<mux>#<pane>`.
- `POST /v1/chief/run` takes `{mux, paneId, command, waitSeconds?}`. It
  types the one-line command into an idle shell pane, followed by
  `; echo __moshi_done_<nonce>_<status>` in that shell's syntax, and reads
  the pane until the marker prints. `waitSeconds` defaults to 120, max 900.
  It answers `{done, exitCode?, output, truncated?}`, and `409` for a pane
  that is not at a shell prompt. `moshi-hook chief run --confirm` first
  calls it with `check: true`, which only says whether the run could start
  now and types nothing, then asks the user (`moshi-hook ask
  --require-remote`), and runs only once they approve.
- `POST /v1/chief/timers` (GET is `list`) takes `{op: add-reminder |
  add-check | list | cancel, ...}`. `add-reminder` takes `when` (a duration
  such as "30m"/"2d", or a host-local clock time such as "15:30"/"3pm",
  tomorrow once it has passed; at most 7 days) and `text`. `add-check`
  takes `command` (one line, ≤ 800 bytes), `cwd` (absolute),
  `everySeconds` (30 s – 24 h), and optionally `forSeconds` (default 6 h,
  max 24 h), `untilExit0` and `label`. `cancel` takes `id`. Every answer is
  `{timers: [ChiefTimer], timer?}`, `timer` being the one added or
  cancelled. At most 20 reminders and 10 checks (409 when full). The daemon
  runs a check with `/bin/sh -c` under its own environment, 60 s per run
  in a process group of its own. It queues a note when a reminder comes
  due, when a check's cleaned output (last 4 KiB) or exit status differs
  from the previous run (the first run is only the baseline), when an
  `untilExit0` check exits 0, and when a check's lifetime ends. State is
  `chief-timers.json` in the state dir; everything is dropped when the
  chief changes or is cleared.
- `POST /v1/panes/tag` takes `{kind, pane, session?, socket?, pid, tag,
  remove?}`, sent by `moshi-hook pane tag|untag <tag>` from inside the pane.
  A tag lives while `pid` (the shell that ran the command) runs. munlock
  tags its shell `unlocked`.

All but `/v1/chief` refuse relayed calls (`403`). Besides `run` (after the
user approves it) and the chief's own checks, the daemon never runs an
arbitrary command.

### `POST /v1/keys[?<session lookup>]`

Injects a short sequence of named control/navigation keys (interrupt, mode
toggles, menu movement) into the pane running the given agent session — the
raw-control counterpart to `/v1/prompt`, with the same dual pane resolution
(verified live terminal with lookup params, hook-recorded state for loopback
callers). Keys come from a fixed allowlist: `Enter`, `Escape`, `Tab`, `BTab`,
arrows, `Space`, `Home`/`End`, `PageUp`/`PageDn`, `BSpace`, `C-a`…`C-z`
chords, and single printable characters; at most 8 per request, paced as
separate terminal events. Free-form text is rejected — it belongs to
`/v1/prompt`.
Through the relay only `Escape` and `Enter` are accepted; any other key is
`403` before input.

```jsonc
// request
{ "source": "claude", "sessionId": "agent-session-id", "keys": ["Escape"] }

// response
{ "ok": true, "source": "claude", "sessionId": "agent-session-id" }
```

### `POST /v1/rewind[?<session lookup>]`

Rewinds a Claude session to just before one of its prompts, as Claude's own
`/rewind` (Esc Esc) does, with the same dual pane resolution as `/v1/keys`.
Every step is read off the live screen before the next key: the daemon
refuses unless Claude is idle with an empty input (a placeholder counts as
input: a capture can't tell them apart), walks the rewind list up one row at a
time, and opens every row that may be the prompt to read the prompt its
confirmation quotes. Text matches with case kept and whitespace ignored;
`occurrence` counts newer prompts with the same text, skipped the same way.
Claude quotes at most four lines of a prompt (a long line wrapped and cut), so
when a match rests on a cut quote the daemon checks the rest of the list and
refuses if another prompt also starts that way.
It picks the restore option by its label, waits for the restore to finish,
then clears the prompt Claude puts back in its input so a later `/v1/prompt`
isn't appended to it; `inputCleared` is false when that didn't work. On any
mismatch, or a request cancelled midway, it backs out of the picker. The
transcript forks when the next prompt is sent, not at the rewind.

`restore` is `conversation` or `code-and-conversation` (only offered for a
prompt whose turn edited files).

```jsonc
// request
{ "source": "claude", "sessionId": "agent-session-id",
  "prompt": "the prompt's full text", "occurrence": 0, "restore": "conversation" }

// response
{ "ok": true, "source": "claude", "sessionId": "agent-session-id", "inputCleared": true }
```

Errors: `400` invalid body or a non-Claude source; `409` Claude is working,
its input holds a draft (Claude's dim suggestion doesn't count under tmux
or herdr; zellij's capture can't tell them apart), the prompt isn't in the rewind list (a branch already
rewound past it), another prompt starts the same way (a cut quote can't
tell them apart), the prompt has no code changes to restore, the screen
didn't match, or the restore didn't finish in time (check the terminal); `404`/`422` as `/v1/keys`.

### `POST /v1/shells/stop`

Capability `transcripts.shells.stop` (not advertised on Windows). Stops one of
a Claude session's background shells (a `shells` entry's `taskId`), as the x in
Claude Code's own task list does. The task must be running in that session's
own transcript, which names its output file (a regular file, never through a
link). Claude runs each background command in a shell that leads its own
process group with stdout and stderr on that file, so the daemon finds this
user's processes writing that inode on fd 1 or 2 (`lsof`; `/proc` on Linux)
and sends `SIGTERM` to the group of each one leading its group (a writer that
doesn't is signalled alone; readers, the daemon and its own group never are),
then `SIGKILL` to whatever is still alive after 2 s. Claude then reports the
task finished, which the `shells` list picks up.

```jsonc
// request
{ "source": "claude", "sessionId": "agent-session-id", "taskId": "b3f29ybpk" }

// response
{ "ok": true }
```

Errors: `400` invalid body or a source without background shells; `404` the
session's transcript is not found, or `"code": "not-running"` when the task
isn't running in it or nothing writes its output file; `501` on Windows; `500`
when the writers couldn't be listed or signalled.

### `GET /v1/muxes`

Enumerates the loopback muxes a session-less client can pin: every herdr
session the CLI knows (running or not — a stopped session is still
selectable, the PTY attach `herdr --session <name>` starts it; on Windows one
that runs as administrator and refuses the daemon counts as running, though
its other routes answer `422`) plus tmux
when installed: the default server as `tmux`, and each other tmux server that
has sessions as `tmux:<server>`. `<server>` is the socket name for servers in
tmux's socket directory (what `tmux -L <name>` creates) or the socket path for
a `tmux_sockets` entry kept elsewhere; a server with no sessions is omitted.
A driver mux with a workspace tree is listed by its kind (`rex`, `hc`) while
its default server answers, and each other herdr-core core that answers
(`HC_SESSION=work hc …`) as `hc:<session>` with `session` set; `/v1/pty`
attaches one with `mux=hc:<session>` (or `mux=hc&muxSession=<session>`),
running `hc` with that `HC_SESSION`. `active` marks the option the default loopback resolution
currently picks; `id` is exactly what clients pass back as the `mux`
selection. Through the `/hosts/<name>/` bridge the list describes that
remote machine.

```jsonc
{
  "muxes": [
    { "id": "herdr:default", "kind": "herdr", "session": "default", "running": true, "active": true },
    { "id": "herdr:ztest", "kind": "herdr", "session": "ztest", "running": false },
    { "id": "tmux", "kind": "tmux", "running": true },  // running: the server has sessions
    { "id": "tmux:agents", "kind": "tmux", "server": "agents", "running": true },
    { "id": "hc", "kind": "hc", "running": true },
    { "id": "hc:work", "kind": "hc", "session": "work", "running": true }
  ]
}
```

### `GET /v1/workspaces[?<session lookup>]`

Enumerates the normalized two-level workspace tree of a multiplexer — the
data structure behind the apps' Jump To menu. Both herdr (workspace → tab)
and tmux (session → window) collapse onto one shape; herdr additionally
reports a live per-node agent status and per-tab agent kind.

With session-lookup params (`ssh-connection`, `mosh-port`[+`mosh-host`], `et-client-id`, or `osewa-session`) the tree describes the mux the caller's terminal runs inside,
and `focused` marks the caller's current branch. Without them — a loopback
desktop client has no terminal session — the mux resolves to herdr when its
server responds, or the default tmux server otherwise, and no group is marked
focused; `mux=herdr:<session>` / `mux=tmux` / `mux=tmux:<server>` pins
another local mux instead
(see `GET /v1/muxes`). The same optional `mux` param rides every loopback
`/v1/workspaces/*` call and, as a `mux` field, the `/events` watch frame.
`422` when the
terminal's mux is unsupported (zellij) or, for loopback, when no local mux
exists (or the pinned herdr session or tmux server is not running); `400` on a malformed
`mux` value.

```jsonc
{
  "kind": "herdr",                              // "herdr" | "tmux"
  "capabilities": { "paneList": true, "paneFocus": "exact" },  // "agent-only" on Herdr < 0.9.0
  "groups": [{
    "id": "wB", "label": "app-moshi", "focused": true, "agentStatus": "working",
    "worktree": { /* herdr repo membership, when known */ },
    "children": [{
      "id": "wB:t1", "label": "1", "focused": true,
      "agentStatus": "working",                  // working|blocked|done|idle|unknown
      "agent": "claude",
      "sessionId": "85d203b1-…",                 // live agent session in this tab
      "title": "Fix login redirect loop",        // conversation title (see below)
      "model": "fable-5",                        // display label; omitted when unknown
      "contextRemaining": 42,                     // 1..100; omitted when unknown
      "cwd": "/Users/me/projects/app-moshi",
      "statusChangedAt": 1787219601.2,           // when agentStatus began (Unix s)
      "paneCount": 1, "stateChangeOrder": 18
    }, {
      "id": "wB:t2", "label": "2", "focused": false,
      "cwd": "/Users/me/projects/app-moshi",
      "command": "node",                         // shell tab with a job in the foreground
      "paneCount": 1
    }]
  }]
}
```

Herdr children include `panes` in this response and in `/events` workspace
frames, using the same pane fields as `/v1/workspaces/panes`. An empty list
(`"panes": []`) means loaded and empty; an absent field means panes must be
fetched separately (tmux). Clients should use inline panes immediately and
must not replace them with an older cached pane list.

The Herdr tree uses `session.snapshot` for workspaces, tabs, panes, and agents
in one topology read (verified on Herdr 0.9.0, protocol 22); a failed or
incomplete snapshot fails the tree request. A server that predates the method
answers it with `invalid_request`, and the daemon then assembles the same
topology from `workspace.list`, per-workspace `tab.list`, `pane.list`, and
`agent.list`, so Herdr releases before 0.9.0 keep working; such trees advertise
`"paneFocus": "agent-only"`. Separate foreground-process verification remains
necessary because neither path contains process details.

`statusChangedAt` is when the node's current `agentStatus` began, in Unix
seconds with millisecond precision. Use it to show "working for 3m" or
"finished 5m ago", and to sort agents by recency; unlike `stateChangeOrder`
(herdr only, resets with the herdr server) it exists on both muxes, is
comparable across hosts, and survives restarts wherever hooks are installed.
It is present on agent panes, tabs/windows, groups, the `agentStatus` watch
frame, and `context.agent`. Neither mux exposes transition times, so the
daemon derives it:

- **Hook time** when the session's hook state explains the shown status: the
  prompt-submit stamp for `working`, the turn-stop stamp for `idle`/`done`,
  the permission/question stamp for `blocked`. Exact, and stable across
  daemon restarts.
- **Observed time** otherwise (agents without hooks, a status only the screen
  shows, a turn that resumed after a permission wait): when the daemon first
  saw the status, or — herdr — a new `stateChangeOrder`. Accurate to the
  sampling cadence (250 ms for a watched agent, 1–5 s for the tree).
- `statusChangedAtApprox: true` marks an observed time from the first sighting
  (typically after a daemon restart): the status began *at or before* it, so
  render it as "≥ 5m" rather than an exact age.

`turnEndedAt` and `seenAt` (agent tabs and panes with a session; Unix seconds)
are the session's last turn end and when any Moshi client last opened it
(`POST /v1/agents/seen`). With `capabilities.seen` a client shows an idle or
done agent as Done while `turnEndedAt` is later than `seenAt`. A tmux window
with several agents carries `panesChangedAt`, the newest of either among them:
when it moves, read its panes again.

`done` and `idle` share one clock (visiting a done tab does not reset it). A
tab/window takes the newest time among its agent panes that show the tab's
status; a group the newest among children showing its status, or among all
timed children when the mux reports no group status (tmux). Shell panes and
tabs without an agent carry no time. A suggested sort is attention first
(`blocked`, then `done`), then `statusChangedAt` descending.

`depth` (herdr-core only) nests a sub-agent pane: the terminals an agent
started have no place in the window's layout, so the pane list puts each one
right after the agent that started it with `depth` one more than its parent's
(`1` under a layout pane, `2` under a sub-agent). Layout panes omit it (0).
Clients can indent by it while they keep the list's order.

`command` marks a terminal that has something running: the base name of the
foreground process of a shell (non-agent) tab or pane — `node`, `vim`, `go` —
omitted when the pane is sitting at its prompt, when the tab hosts an agent
(its `agentStatus` says what it is doing), or when nothing can be resolved.
Shells, login wrappers, and nested multiplexers (`tmux`, `zellij`, `screen`,
`herdr`) count as idle. tmux reads it from `#{pane_current_command}`; herdr
from `pane.process_info` (the first non-shell process of the foreground job).
On a multi-pane shell tab the focused pane's job wins, else the first busy
pane's. It is sampled on the tree tick (~1s), so sub-second commands never
show; long-lived but idle programs (an editor, a dev server) do — the field
answers "is something running here", not "is it busy".

`title` is the session's conversation title, filled for session-bearing nodes
(tabs and inline panes here, panes on `/v1/workspaces/panes`, and the `agentStatus` watch
frame). It is read from the agent's own records where one exists — Claude's
`custom-title` (user rename, wins) and `ai-title` rows in the session JSONL;
Codex's `thread_name` in `<CODEX_HOME>/session_index.jsonl`; Grok's
`generated_title`/`session_summary` in the session dir's summary.json; Kimi's
`title` in the session dir's state.json; OpenCode's live-server session title
(`GET /session/:id`); OMP's leading `{"type":"title"}` slot row — with a short
derivation from the first real user prompt as the fallback (Pi, Cursor,
Hermes have only the derived form; harness-injected turns are skipped).
Scans are cached and incremental, so tree ticks stay cheap.

### `GET /v1/workspaces/panes?groupId=<id>&childId=<id>[&<session lookup>]`

An explicit refresh of panes for one tree child, also used for the lazy tmux
third level. It echoes the requested target so
a late response can be matched to its row. Same session-lookup rules and
loopback fallback as `/v1/workspaces`.

### `GET /v1/workspaces/layout?<session lookup>`

Capability `workspaces.layout`. The panes of the window the session's terminal
shows now, for the apps' pane minimap after a pane switch. Kept cheap (no agent
or process detail) so clients can read it after every switch. Requires the
session lookup (no loopback form).

```json
{"kind":"tmux","units":"cells","panes":[
  {"id":"%1","focused":false,"rect":{"x":0,"y":0,"width":80,"height":48}},
  {"id":"%2","focused":true,"rect":{"x":81,"y":0,"width":79,"height":48}}]}
```

`units` says what `rect` measures: `cells` (tmux, herdr, and Rex once a pane's
grid size scales its layout tree's fractions) or `fraction` of the window (Rex
when no pane answers a size). herdr-core reports no geometry, so its panes
carry no `rect` (and the layout no `units`): they come in the mux's order and
clients lay them out evenly. Zellij answers 422.

### `POST /v1/workspaces/layout/focus?<session lookup>`

Capability `workspaces.layout.focus`. Focuses one pane of the window the
session's terminal shows, by an `id` from its layout (the minimap's tap):
tmux `select-pane`, herdr `pane.focus`, and the driver's focus for Rex and
herdr-core (only the asking terminal's view follows). Answers the layout after
the move. A pane outside the shown window is 404; zellij is 422.

```json
{"paneId":"%2"}
```

```json
{"ok":true,"layout":{"kind":"tmux","units":"cells","panes":[…]}}
```

### `POST /v1/workspaces/cycle?<session lookup>`

Capability `workspaces.cycle`. Moves the session's terminal to the next or
previous pane, tab or workspace of a driver mux (Rex, herdr-core, …), which
have no prefix keys a client could send. Body
`{"level":"pane"|"tab"|"workspace","direction":"next"|"previous"}`; the order
is the tree's and wraps at the ends. The reply carries the shown window's
layout (same shape as `/v1/workspaces/layout`) so a minimap needs no second
read: `{"ok":true,"moved":true,"layout":{…}}`. `moved` is false for a lone
pane, tab or workspace. tmux, herdr and zellij answer 422: clients send those
muxes the user's own key bindings.

### `POST /v1/workspaces/focus[?<session lookup>]`

Focuses a workspace/tab/pane (herdr) or session/window (tmux) in the caller's
mux. Requires the session lookup: tmux focus switches the caller's own
attached client, which a loopback caller does not have. Herdr pane targets use
`pane.focus` for both agents and shells, so attached terminals follow the
selection even after client-local navigation (Herdr 0.9.0 and newer). When the
server rejects `pane.focus` as unsupported, the daemon falls back to the older
contract: `agent.focus` for agent panes, and a bounded neighbor-by-neighbor
focus walk toward shell panes; a walk that cannot reach the pane reports the
`not-an-agent-pane` fallback reason.

### `GET /v1/transcripts?session=<id>[&source=claude|codex|cursor|grok|opencode|hermes|pi|omp|omo|kimi|antigravity|qoder|devin|copilot|amp|droid|jcode|goose][&limit=<n>][&cursor=<opaque>][&subagents=1][&agent=<agentId>]`

Opens a local WebSocket stream for a live agent transcript. New clients should pass `source`; when omitted for backward compatibility, the gateway tries Claude first, then Codex. Claude transcripts prefer the exact per-session path captured from hook events (including `CLAUDE_CONFIG_DIR` profiles), then fall back to `~/.claude/projects` for older session state. Codex transcripts prefer the exact rollout path captured from hook events, then search `<CODEX_HOME>/sessions` for the session's own Codex home (recorded by its hook, so sessions run under a different `CODEX_HOME` than the daemon's still resolve), the daemon's `$CODEX_HOME` or `~/.codex`, and any other home a Codex hook has reported. Cursor resolves its native `~/.cursor/chats/<workspace>/<conversation-id>/store.db` and streams role-bearing message blobs in insertion order, polling the live SQLite store for appended messages. Grok streams the authoritative ACP `updates.jsonl` reported by its hooks, with a `$GROK_HOME/sessions/<encoded-cwd>/<session-id>/` scan as a fallback for older sessions. Completed Grok `image_gen` results are exposed as lazy ACP image blocks backed by the generated file, so Chat View can render them without terminal graphics support. Pi and OMP transcripts use the exact JSONL path reported by the installed extension, so profiles and custom session locations work without a directory scan. OMP validation understands its v3 fixed-width title slot before the session header. Kimi transcripts resolve through its profile-aware `session_index.jsonl` and stream the main agent's live `wire.jsonl`. Qoder writes Claude-format JSONL, so it reuses the Claude reader: the exact path from its hooks wins, with `$QODER_CONFIG_DIR/projects` or `~/.qoder/projects` as the fallback search root. Devin CLI keeps each session as one ATIF JSON document under `$XDG_DATA_HOME/devin/cli/transcripts/<id>.json` (default `~/.local/share/devin/cli/transcripts`); the gateway reloads it on each poll and converts its steps into Claude-shaped `user`/`assistant` rows (tool calls become `tool_use`, observations `tool_result`), so clients reuse their Claude reducer. GitHub Copilot CLI appends session events to `$COPILOT_HOME/session-state/<id>/events.jsonl` (default `~/.copilot`); the gateway keeps `user.message`, `assistant.message` and `tool.execution_complete` rows and rewrites them into Claude-shaped rows (built-in tools renamed to Read/Edit/Write/Bash/Grep). Amp keeps threads on its servers: the gateway runs `amp threads export <id>` while a stream is open and converts the messages into Claude-shaped rows. The Moshi Amp plugin touches `<state>/amp-activity/<thread>` on each turn and tool result; the poll only stats that marker and re-exports when it moved (or every 30s), sharing one cached export across viewers. Factory Droid transcripts resolve from the exact path its hooks report (fallback `~/.factory/sessions/*/<id>.jsonl`); the filter unwraps its Claude-compatible `message` rows and drops TUI-only rows (`visibility: "user_only"`) and `context-*` system reminders. OpenCode is proxied through the live local server recorded by its plugin. Transcript bytes stay on the host and are streamed only over the local forwarded gateway. If Codex resume creates a newer rollout for the same session id, reconnect to resolve the newest file.

Server messages are JSON objects with `type` (`backlog`, `older`, `append`, `resumed`, `reset`, `subagents`, or `error`), `source`, physical `line` numbers, and raw JSONL rows for client-side rendering. Clients can request older rows with `{"type":"older","beforeLine":123,"limit":50}`.

**Subagents** (capability `transcripts.subagents`; Claude and Qoder, which share Claude's on-disk layout, and Codex, OmO, OpenCode, Pi with pi-subagents and Antigravity, below). Claude Code writes each subagent's rows to `<session>/subagents/agent-<id>.jsonl` beside the parent JSONL, never into it. A parent stream opened with `subagents=1` sends one `subagents` message right after the opening `backlog` (or `resumed` on reconnect), then another whenever the list or any status changes:

```json
{"source":"claude","type":"subagents","subagents":[
  {"agentId":"a050b064e698baa29","toolUseId":"toolu_01Qz…","name":"tiles-composer",
   "description":"Comments, images, voice tiles","agentType":"fork","status":"running",
   "startedAt":"2026-10-08T06:08:50.936Z","updatedAt":"2026-10-08T06:15:34.991Z"}]}
```

Each message is the full list and replaces the previous one; an absent `subagents` field means none. It is independent of row framing: it carries no cursor, may arrive before the `append` that caused it, and `reset`/`backlog` do not clear it. `toolUseId` matches the parent's `Agent`/`Task` `tool_use` block, so Chat View can attach the subagent to that card. `teammate` marks in-process team members. `status` is `running`, `idle` (a teammate whose last turn ended, read from its transcript tail, or quiet for a minute when the tail can't tell; teammates wait on a mailbox and never report completion), or the parent's last `<task-notification>` / tool-result outcome: `completed`, `failed`, `killed`, or `stopped`. A finished agent that writes again (resumed by `SendMessage`) goes back to `running` until a new outcome arrives or its transcript ends on a final reply; an agent whose transcript ends on a final reply counts as `completed` (an interrupt as `stopped`, an API error as `failed`) even if the parent never reported it. `hidden: true` mirrors Claude Code's own agent list, which drops an agent 30 s after it goes idle or finishes: leave it out of the tab strip but keep it reachable (an already-open tab, a switcher). It is omitted while false, so older daemons show everything. The daemon derives all of this from the whole parent file plus `subagents/*.meta.json`, so it covers agents spawned before the loaded page. The layout is internal to Claude Code: when it is missing, the list is empty, never an error. Without `subagents=1` the stream is unchanged.

Every source may add, each omitted when unknown: `model` (the model the agent runs on, as the agent names it), `account` (the subscription account serving it, by its name in the agent's own account list), `durationMs` (how long a finished agent ran; a running one's time is now minus `startedAt`), and `result` (the head of a finished agent's final answer, at most 2000 bytes plus `…`; the whole answer is in its transcript). Claude does not fill them yet.

**OmO** (omo-ai 5.1+) runs each `task` child as its own session and keeps one record per task in the project's task store, `<agentDir>/projects/<project>/senpi-task/tasks/<task-id>.json`, beside the agent dir holding the parent transcript (and OmO's configured dir: `OMO_CODING_AGENT_DIR`, `SENPI_CODING_AGENT_DIR`, else `~/.omo/agent`). The list is every task whose parent or root session is this one, so nested children are included, in spawn order. `agentId` is the task id (`st_…`); `name` is the task's name or summary, `description` its summary, `agentType` its agent or category, `model` its live effective model, and `result` its final answer (or error). `status` maps OmO's task status: `pending`/`running` → `running`, `paused` → `idle` (resumable with `task_send`), `completed`, `error`/`lost` → `failed`, `cancelled` → `killed`, `interrupted` → `stopped`. `account` is set only for a Claude-subscription child bound to a named account (`accountName` in its Claude SDK binding); OmO records no account for other providers. `hidden` turns true 30 s after a task ends. `toolUseId` is not set. `agent=st_…` opens the child's own session JSONL (Pi format, Pi row filter), and only for a task of this session's tree; any other id is `404`.

**OpenCode** (1.x) runs each `task` tool call as a child session on the same server, and the parent's `task` tool part names it (`state.metadata.sessionId`) from the moment it starts. The list is read from the parent's own messages, so it needs no extra OpenCode endpoint and works through the plugin's relay: `agentId` is the child session id (`ses_…`), `toolUseId` the part's `callID` (the `task` card's id), `name` the task's description, `agentType` its `subagent_type`, `model` `providerID/modelID`, `durationMs` and `result` (the `<task_result>` text, or the error) once it ends. `status` maps the part: `pending`/`running` → `running`, `completed`, `error` → `failed`, or `stopped` when the user interrupted it (`Tool execution aborted`, `Task cancelled`). A child resumed with `task_id` keeps its latest call. `hidden` turns true 30 s after a task ends. Only direct children are listed (OpenCode's default depth). `agent=ses_…` streams the child session's messages through the same server, with the same protocol as the parent, and only for a child the parent's messages name; any other id gets an `error` message after the upgrade rather than `404`, since checking needs the live server. OpenCode 2.x is not covered yet: its relay serves only the sessions it owns, which excludes children.

**Codex** uses the parent rollout's `SubAgentActivity` events. The child thread UUID is `agentId`, the spawn call ID is `toolUseId`, and the last component of the task path is `name`. The list includes the model when available. Finished agents become hidden after 30 seconds. Opening `agent=<uuid>` streams the child's own Codex rows after any inherited parent history. Child streams also list their own agents (opt in with `subagents=1` on v1, automatic on v2). To open a descendant, keep the original `session` and set `agent` to the descendant UUID. The gateway verifies the entire chain within the same Codex profile. Older review threads with a parent ID can be opened by UUID. Rollouts without activity events yield an empty list.

**Pi** with `@tintinweb/pi-subagents` (0.26+): each agent is its own Pi session whose header's `parentSession` is the parent's file. The list merges what the Moshi extension last reported from the extension's `subagents:*` events (running agents, with their session file once Pi has created it) with the parent's `subagents:record` entries (finished agents; what survives a reload or restart). Only the session's own top-level agents are listed, not ones another agent or a workflow owns. `agentId` is pi-subagents' agent id, `toolUseId` the parent's `Agent` tool call (from its result's `details.agentId`), `name` the agent's description, `agentType` its type, `model` the model it runs on, and `durationMs` and `result` (its answer, or the error) once it ends. `status` maps pi-subagents' status: `queued`/`running`/`steered` → `running`, `completed`, `error` → `failed`, `aborted` → `killed`, `stopped`. `hidden` turns true 30 s after an agent ends. `agent=<id>` streams the child's session JSONL (Pi format), and only when that file's header names this parent; any other id is `404`. An agent kept in memory only (`persist_session: false`) is listed but cannot be opened.

**Antigravity**: each `invoke_subagent` call runs as its own conversation, which the call's result names. `agentId` is that conversation id, `toolUseId` the call (an `Agent` card), `name` its role, `agentType` its type name, and `durationMs` and `result` (its last reply) once it ends. `status` is `killed` when Antigravity's own descriptor says so, `completed` when the conversation ends on a reply without tool calls, `stopped` when it has been quiet for 30 minutes without one, else `running`. `hidden` turns true 30 s after it ends. `agent=<id>` streams the child conversation, and only for one the parent's descriptors list; any other id is `404`.

**Background shells** (capability `transcripts.shells`; Claude and Qoder). The same `subagents` message also carries `shells` (`subagents` is then absent when there are none), the session's background tasks: a `Bash` call run with `run_in_background` (or moved to the background while it ran) and a `Monitor`. They are read from the parent transcript alone (the call, its `tool_result`'s `backgroundTaskId`/`taskId`, the `<task-notification>` and any `TaskStop`/`KillShell`), so the list covers the whole session. A change to `shells` alone sends the message too. An absent field means none; older daemons never send it.

```json
{"source":"claude","type":"subagents","shells":[
 {"taskId":"b00zb7xvn","toolUseId":"toolu_01…","kind":"bash","command":"go test ./...","description":"Run tests",
  "status":"failed","startedAt":"2026-12-01T09:00:00Z","durationMs":42000,"exitCode":2,"outputTail":"FAIL …"}]}
```

`kind` is `bash` or `monitor`; `toolUseId` is the call that started it (its tool card). `status` is `running`, `completed`, `failed` or `killed` (a `TaskStop`/`KillShell` whose result succeeded, or a `stopped`/`killed` notification). `exitCode` is the code a finished bash task's notification reported. `command` and `description` are cut to 500 bytes, ellipsis included. `hidden: true` once the task finished 30 s ago, as for subagents. `outputTail` is the end of Claude's output file for the task (whole lines, at most 2000 bytes, or the end of a longer last line; the daemon only reads regular files, not symlinks, at `…/tasks/<taskId>.output` paths the transcript names, whose `tasks` directory and its parent are real directories; it clears when the file goes away), for tasks not hidden. A task Claude Code dropped without a notification (it quit) stays `running`.

`agent=<agentId>` opens that subagent's own transcript instead of the parent's, with the same protocol (`limit`, `cursor`, `older`, Claude row filter). Its rows carry `isSidechain: true`; forks begin with a `fork-context-ref` row pointing at the parent context. Cursors are bound to the agent, so a parent cursor falls back to a full `backlog`. An invalid id, or `agent` on a source without subagents, is `400`; an unknown agent is `404`. `/v1/transcripts/blob` accepts the same `agent` parameter for images in subagent rows.

The optional `limit` query parameter shrinks the opening `backlog` page, which matters on long-haul links where the default 200-row page costs several round trips of TCP slow start. It counts **kept source rows** — the physical rows the daemon streams — not rendered chat messages; several source rows routinely collapse into one message, so a client asking for 30 rows should expect noticeably fewer. Values that are missing, unparseable, non-positive, or above the 200-row default are ignored and produce exactly the default page, so older clients are unaffected. `startLine`, `totalLines`, and `hasMore` stay physical and correct, so paging back with `older` converges on the same history as an unlimited backlog. `limit` applies to every `backlog` message on the connection, including the one re-sent after a `reset`.

Oversized rows are redacted before streaming: long strings are truncated, and inline image payloads (Claude `source.data`, Grok/Pi/OMP `data`, Codex `image_url` data URLs, and OpenCode/Kimi `url` data URLs) are replaced with a stub carrying `truncated: true`, `media_type`, decoded `bytes`, and `width`/`height` when the format is recognized. Grok `image_gen`/`image_edit` file results and local source images passed to `image_edit` receive the same stub without embedding their bytes. Clients fetch the actual bytes via the blob endpoint below.

The optional `cursor` resumes a previously committed transcript checkpoint. Cursors are opaque, versioned, and bound to the source, session and storage backend. The gateway validates the complete prefix (including its physical row count and byte offset) using SHA-256. An unchanged prefix produces only suffix `append` transactions followed by `resumed`, including when the suffix is empty. Large initial suffixes are committed in transactions of at most 200 physical rows. A changed or truncated prefix produces an ordinary authoritative `backlog`; the client must rebuild its reducer. A file rewrite that does not change its size is detected on reconnect; the live file tailer's equal-size fast path does not detect it immediately.

A `cursor` on an `append` is the **commit marker for the entire burst**, including preceding cursorless fragments. Buffer those fragments and reduce them only after the commit marker arrives. On disconnect, discard uncommitted fragments and resume from the last committed cursor. Never use `totalLines` as a checkpoint: every fragment may report the final total before all rows have arrived. Persist the cursor and corresponding reducer inputs together. `resumed` completes catch-up without changing the oldest loaded boundary or older-page availability. `older` responses never advance the forward cursor. Materialized `backlog` responses carry a cursor; virtual pending rows do not. A cursorless backlog is still authoritative and requires a full refresh. Mutable OpenCode rows can invalidate an earlier prefix, so an active-turn reconnect may legitimately require a full refresh.

### `GET /v2/transcripts?session=<id>&source=<source>[&agent=<agentId>][&limit=<n>][&resume=1][&prompts=1]`

WebSocket stream of **reduced chat messages** (capability `transcripts.v2`; design in `docs/internal/transcripts-v2.md`, wire types `gatewayapi.TranscriptV2ServerMessage` / `TranscriptV2ClientMessage`). The daemon runs the transcript reducer (`transcript/`, the Go port of app-ios `lib/transcript`) and streams its output, so clients render messages instead of reducing raw rows. `session`, `source` and `agent` mean the same as for `/v1/transcripts`, and errors before the upgrade are identical (`400` bad session/source/agent, `404` not found, `429` too many streams, `500`; an OpenCode `agent` that isn't a child of the session fails after the upgrade, as on v1). `limit` is the first snapshot's size in **messages** (default 200, max 2000; reconnecting clients ask for what they had loaded). `cursor`, `subagents` and the v1 row `limit` do not apply: Claude, Qoder, Codex, OmO, OpenCode, Pi and Antigravity parent streams always carry the subagents list. Claude and Qoder parent streams carry `shells` the same way.

All viewers of one `(source, session, agent)` share one reducer, fed by a single v1 stream the daemon opens to itself in process. It starts with the first viewer and lingers 60 s after the last one leaves, so a reopen is instant. The v1 stream limit (8) counts these shared sessions, not viewers: admission reserves the new session's slot before the upgrade (evicting lingering sessions if needed, `429 too many transcript streams` otherwise), and the session keeps it, reconnects included, until it is released. v2 viewers have their own daemon-wide cap of 32 (`429 too many transcript viewers`).

Server frames all carry `rev`, the shared session's frame counter. It never decreases on a connection, but clients must rely on frame order, not `rev` (treat an equal `rev` as normal). Messages are the TS `TranscriptMessage` JSON (`transcript/transcripttypes.go` tags); `messages` is omitted when empty.

Every message the daemon sends comes with an **etag**: the first 16 characters of the unpadded base64url SHA-256 of that message's JSON bytes as sent. It is in `etags` (parallel to `messages`) on `snapshot` and `older`, and in `upsert[].etag` on `patch` and `resumed`. The marshal is deterministic, so unchanged content keeps its etag across daemon restarts; clients persist it with the message for `resume`.

```jsonc
// first frame, and again after any reset: the newest `limit` messages, oldest first
{"type":"snapshot","rev":41,"status":"live","messages":[…],"etags":["…"],"hasMore":true,
 "modelName":"opus","subagents":[…],"shells":[…],"taskCatalog":{…}}
// instead of the first snapshot, when a resume=1 client's window aligns (see below)
{"type":"resumed","rev":41,"remove":["id"],"upsert":[{"after":"id","message":{…},"etag":"…"}],
 "status":"live","hasMore":true,"modelName":"opus","subagents":[…],"shells":[…],"taskCatalog":{…}}
// at most one per 100 ms: apply `remove`, then each `upsert` in order
{"type":"patch","rev":42,"remove":["id"],"upsert":[{"after":"id-or-null","message":{…},"etag":"…"}],
 "modelName":"opus","subagents":[…],"shells":[…],"taskCatalog":{…},"status":"live","error":"…"}
// reply to a client `older`
{"type":"older","rev":43,"messages":[…],"etags":["…"],"hasMore":false}
// the shared stream failed; a patch with status "error" follows
{"type":"error","rev":44,"error":"…"}
```

- `snapshot` always carries `status`, `hasMore`, `subagents` and `shells` (`[]` for none), and `taskCatalog` for Claude-family sources; `modelName` is absent (read it as null) when there is none, `error` present while `status` is `error`. It replaces everything the client holds. The first one waits up to 1 s for the shared session's backlog, so it is normally `live` with history rather than an empty `connecting` frame.
- `patch` covers only the client's loaded window (its oldest loaded message to the end). Upserting a message the client holds replaces it, moving it right after `after` (`null` = first in the window); a new message is inserted there. `after` is always `null` or an id in the client's window once the preceding upserts of the same patch are applied; the daemon tracks each viewer's window and never anchors outside it. A `remove` id the client no longer has (it hid a rewound message optimistically) is ignored. `modelName`, `subagents`, `shells`, `taskCatalog` and `status` appear only when they changed; `modelName: ""` clears the name. A message is re-sent only when its JSON changed, so unchanged rows keep their identity.
- If the window loses every message (a rewind or rewrite removed them) the client gets a fresh `snapshot` instead of a patch. So does every client after the source resets (a rewritten file, a client `reset`, or the daemon following a new transcript file, below), and a client told `hasMore: false` once older history appears (for example a `connecting` snapshot sent before a slow backlog arrived): patches never carry `hasMore`.
- `older` is the page right before the client's oldest message, oldest first; prepend it. When the shared reducer holds too few messages, the daemon pages its v1 stream and answers once enough rows arrived. `hasMore` is whether anything remains before it. Send one `older` at a time: requests are answered in order as the socket drains, more than 4 pending closes the socket (policy violation), and a socket that stops reading for 15 s is closed.

- `taskCatalog` (Claude, Qoder and the other sources the Claude reducer renders) is the reducer's durable task list, app-ios `ClaudeTaskCatalog` with its Maps as arrays in insertion order: `{"revision":7,"entries":[{"id":"1","subject":"…","description":"…","status":"in_progress","creationLine":1,"createMessageId":"a1:1","statusEvents":[{"key":"a4:1","messageId":"a4:1","line":6,"status":"in_progress"}],"order":1}]}`. `creationLine`, `createMessageId` and `order` are `null` while the entry is known only from a `TaskUpdate` (its `TaskCreate` page is not loaded; TS `order` is then Infinity and sorts last). A patch carries the whole catalog whenever it changed, including a status change, which does not bump `revision`.

**Rewinds** (Claude-format sources) are the daemon's own state per `(source, session, agent)`: Claude writes the fork only with the next prompt, so until then the daemon hides the rewound prompt and everything after it for every viewer. It keeps the rewound rows in its state dir (at most 64 per transcript), so they survive linger expiry, resets and daemon restarts, and drops them when the session's transcript file changes. A `messageId` the daemon has not loaded (from a client's cache) is remembered by its row (the id up to its first `:`) and hidden once that row loads.

**Following the transcript.** Clients need no reset flow for `/clear`, a Codex resume or any other change of a session's transcript file: when a hook event's state names a different file for the session (for example Codex's exact rollout path), every shared session of that `(source, session)` re-resolves within about half a second (one hook burst, one check), and if the file moved it resets as if a client had sent `reset`: every viewer gets a new snapshot of the new file. An unchanged file causes nothing. Claude-format sources already follow relocations inside the stream, and sources without a transcript file have nothing to follow. A client `reset` keeps working.

**Resume.** A client that persisted its messages connects with `resume=1` and sends, as its first frame within 2 s, `{"type":"resume","window":[{"id":"…","etag":"…"},…]}`: its cached server messages, oldest first, local echoes excluded, at most 2000. The daemon aligns that window at its oldest id (paging the shared session back for up to 2 s when that id is not loaded yet) and answers `resumed`: a patch against the client's window (ids that are gone are removed, messages whose etag differs or is missing are re-sent, new ones are inserted, `after` anchors inside the window) plus every field a snapshot carries. After it the connection continues with ordinary patches. When the window cannot be aligned (its oldest id is unknown, paging cannot reach it, it is empty, too large or has duplicate ids) the answer is an ordinary `snapshot`; so it is when no resume frame arrives within 2 s, or the first frame is something else (which is then handled normally).

**Prompt outline** (`prompts=1`, capability `transcripts.v2.prompts`; design in `docs/internal/transcripts-v2.md#prompt-outline`). The whole transcript's prompts, for a minimap or table of contents that lists every prompt however little history the viewer has loaded. Once the daemon has read the history, `snapshot` and `resumed` carry `"prompts":[{"id":"p1","text":"first line","createdAt":1764547200000},…]` (oldest first), and a `patch` carries the whole list again whenever it changed (a new prompt, a rewind). `id` is the prompt's `user-text` message id in the stream; `text` is its first line (a shell prompt's command), cut to 160 runes; `createdAt` is the message's. Absent means not read yet: fall back to the loaded messages. After a reset (a new transcript file, a rewrite) the list is `[]` until the new history is read. A reopen after the shared session expired gets the transcript's last list in its first frame. Viewers without `prompts=1` never get the field. To jump to a prompt that is not loaded, send `older` with `until`: the page then reaches back to that message (at most 2000 messages; send it again if it fell short).

Client frames:

```jsonc
{"type":"resume","window":[{"id":"…","etag":"…"}]} // first frame of a resume=1 connection only
{"type":"ping"}                     // keepalive; ignored
{"type":"older","limit":75}         // limit 0 = 75; max 2000
{"type":"older","until":"p1"}       // transcripts.v2.prompts: back to message p1 (limit if it never loads)
{"type":"rewind","messageId":"…"}   // Claude /rewind: hide this prompt and after, for every viewer;
                                    // durable (survives reconnects and daemon restarts); an id not loaded
                                    // yet is hidden when its page loads; a no-op for engines that cannot rewind
{"type":"reset"}                    // rebuild the shared session (re-resolving the source file, e.g. the newest
                                    // Codex rollout after /clear); every viewer, the sender included,
                                    // gets a snapshot after it (drop anything earlier)
```

Client frames are at most 256 KB. Frames of an unknown type, with a `messageId` over 512 bytes, or a `resume` that is not a resume=1 connection's first frame are ignored; `window` is read only from that first frame, and one longer than 2000 entries makes it a plain connect. Local echo (the optimistic prompt bubble) stays on the client: drop it when an upserted `user-text` with the same text arrives. On disconnect, reconnect with backoff; the new `snapshot` replaces the window, or `resume=1` patches the cached one (the daemon keeps the v1 cursor, so there is no client cursor).

### `GET /v1/transcripts/blob?session=<id>&line=<n>[&block=<i>][&source=claude|codex|cursor|grok|opencode|hermes|pi|omp|omo|kimi|antigravity|qoder|devin|copilot|amp|droid|jcode|goose][&agent=<agentId>]`

Serves the raw image bytes of one content block of one transcript line, re-read from disk or re-fetched from OpenCode on demand (so redaction never loses data). `line` is the physical transcript line index reported by the stream; `block` (default 0) indexes `message.content[i]` for Claude/Pi/OMP, including a Claude `tool_result` whose content contains an image; ACP `update.content[i]` for Grok; `event.result.output[i]` for Kimi; `payload.content[i]` / `payload.output[i]` for Codex; or the flattened OpenCode image attachments. Grok's synthetic Imagine blocks map back to `rawInput.image[i]` or `rawOutput.path`; OMP `blob:sha256:` references resolve through the profile/XDG-aware `blobs/` directory beside its managed `sessions/` tree; Kimi `blobref:<mime>;<sha256>` references resolve through the `blobs/` directory beside its main-agent `wire.jsonl`. For Codex `view_image` function calls the endpoint resolves the call's absolute file `path` on the host and serves the file when it sniffs as an image (capped at 32 MB). Responds with the image `Content-Type` and cache headers; returns 404 when the addressed block is not an image.

### `GET /v1/transcripts/file?path=<absolute path>`

Serves a file an agent's reply refers to by absolute host path (`![shot](/tmp/shot.png)`), which the client cannot reach itself. An image is served when it sniffs as one (capped at 32 MB). With capability `transcripts.file.video`, a `.mp4`, `.m4v`, `.mov` or `.webm` path streams as `video/mp4`, `video/x-m4v`, `video/quicktime` or `video/webm` with no size cap, answering `Range` and `If-Modified-Since` (`http.ServeContent`), so a player can read the header, poster a frame and seek without fetching the whole file. Anything else, a relative path, a directory or a missing file is `404`.

### `POST /v1/servers/kill`

Terminates a discovered local HTTP server. The daemon re-runs server discovery and only signals a process whose current PID and port match the request; arbitrary PIDs are rejected. By default callers should send `force: true`, which sends `SIGTERM` first and falls back to `SIGKILL` if the process does not exit within the grace period.

```jsonc
// request
{ "host": "127.0.0.1", "port": 5173, "pid": 27753, "force": true }

// response
{ "killed": true, "forced": false, "pid": 27753, "port": 5173, "server": { /* discovered server */ } }
```

### `POST /v1/paste[?<session lookup>]`

Injects an image into the caller's multiplexer pane: the tmux pane, the focused herdr pane, or the zellij pane (falling back to the session's focused pane when the context carries no pane id, since zellij focused-pane actions silently no-op without an attached client). Takes the same session-lookup query params as `/events` (`ssh-connection`, `mosh-port`[+`mosh-host`], `et-client-id`, or `osewa-session`); the pane is resolved live on the host, so the app never passes (possibly stale) pane ids. Loopback callers may omit the lookup and pass `source` + `sessionId` in the body instead; the pane then comes from the recorded agent state (tmux and herdr). Bodies are capped at 64 MB.

```jsonc
// request (with session lookup)
{ "data": "<base64 image bytes>", "mimeType": "image/png" }

// request (loopback, no session lookup)
{ "data": "<base64 image bytes>", "mimeType": "image/png", "source": "claude", "sessionId": "agent-session-id" }

// response
{ "ok": true, "mode": "clipboard", "verified": true, "path": "/tmp/moshi-paste-123.png" }
```

The daemon writes the image to `$TMPDIR/moshi-paste-*` (stale files are swept after 24h) and picks a mode:

- `clipboard` — when the pane runs an agent and a clipboard is reachable (macOS GUI session via `osascript`, Wayland via `wl-copy`, X11 via `xclip`; display env is read from the tmux session/global environment since the daemon itself has none — zellij and herdr have no queryable session env, so those targets use the daemon's env), seed the OS clipboard and send Ctrl+V so the agent picks up the image inline. The key grammar differs per multiplexer: `C-v` (tmux send-keys), `ctrl+v` (`herdr pane send-keys`), `"Ctrl v"` (`zellij action send-keys`) — each rejects the others' tokens.
- `path` — otherwise (headless hosts, plain shell panes), type the temp-file path literally into the pane (`tmux send-keys -l` / `herdr pane send-text` / `zellij action write-chars`).

The hook checks supported image signatures before writing the temporary file, correcting stale client MIME declarations such as JPEG bytes labeled `image/png`. Pane content is read with tmux `capture-pane` + cursor, `herdr pane read`, or `zellij action dump-screen`, polled up to 1.5s.

Clipboard mode is confirmed by a **new image placeholder** in the pane (`[Image #N]`, as Grok and Claude Code render it), not by a pane diff. A diff is not evidence: agent panes redraw on their own (spinners, token counters, clocks), so a diff-based check reports success within ~150ms of the keystroke whatever happened — which silently masked agent builds that ignore an injected Ctrl+V, reporting `verified` while delivering nothing. When no placeholder appears, the request falls through to path injection, so those panes still get the image. A false negative (an agent whose placeholder we don't recognize) costs a duplicate rather than a loss.

Once a mode is settled the seed is cleared from the OS clipboard (`osascript` / `wl-copy --clear` / empty `xclip` selection) — after confirmed ingestion, or after ruling it out. The seed is a one-image handoff: TUI agents re-read the clipboard on *any* paste event, so a client that pastes prompt text after the image makes the agent attach it twice, and on macOS a seeded pasteboard is broadcast to the user's other devices over Universal Clipboard. Callers should not assume the image is still on the clipboard after the response.

Moshi disables tmux pane capture before execution on affected Enterprise Linux 10 RPMs. There the baseline read fails, so clipboard mode returns `verified: false` and keeps the seed — nothing can be confirmed, and both path injection and a clear would risk making it worse. Errors: `404` when no live session matches the lookup, `422` when the session is a bare shell or the pane/session can't be identified (callers should fall back to their SSH paste path).

---

## 5. CLI JSON (SSH preflight)

Moshi clients use SSH exec/preflight for host inspection commands. These commands print JSON to stdout and do not require host pairing or a bearer token. There is no separate capabilities manifest; clients should run the specific command they need and handle command failure as unsupported/unavailable.

### `moshi-hook servers [--ssh-connection "..."] [--mosh-port <p> [--mosh-host <ip>]] [--et-client-id <id>|--et] [--osewa-session <id>]`

Discovers listening loopback HTTP services and returns each origin as the host sees it.

```json
{
  "servers": [{
    "id": "server_1",
    "name": "Vite",
    "host": "127.0.0.1",
    "port": 5173,
    "origin": "http://127.0.0.1:5173",
    "process": "node",
    "pid": 27753,
    "isCurrentContext": false
  }]
}
```

Filtering: only responses whose `Content-Type` is `text/html` (or `application/xhtml+xml`) are surfaced. AirTunes, proxy admin UIs, and JSON-only APIs are dropped — they're not openable in a WebView.

Container servers: ports published from Docker/OrbStack containers are discovered via `docker inspect` and surfaced with `source: "docker"`, `process: "docker:<container>"`, and no `pid` (the host-side listener is a forwarding proxy, not the dev server; `cwd`/`git` are resolved from the container's bind-mounted working dir). Servers without a `pid` are not killable — `POST /v1/servers/kill` requires a PID — so clients should hide the kill affordance when `pid` is absent and can use `source` to badge the entry as a container.

`isCurrentContext` is always `false` for the context-less global server list. When a session lookup is supplied, the CLI mirrors the `/events` WebSocket decoration: `true` means Moshi could attribute the listener to the current shell context or the current tmux session.

Transport: **same-port forwarding only.** Clients are expected to open an SSH local forward `phone:<port> → host:<port>` for each origin and load `http://localhost:<port>` in the WebView, matching the host URL exactly. The gateway does not implement a path-prefix reverse proxy (`/proxy/http/...`) and will not — path-prefix proxying breaks HMR (absolute WebSocket paths), OAuth (`Origin` / redirect URI), and `SameSite` cookies. If the phone hits a local port collision, surface an error to the user; do not rewrite URLs.

### `moshi-hook servers kill --pid <pid> --port <port> [--host <host>] [--force=false]`

Terminates a discovered server after re-validating that the PID and port still belong to a surfaced HTTP server. The JSON response matches `POST /v1/servers/kill`.

### `moshi-hook context [--ssh-connection "..."] [--mosh-port <p> [--mosh-host <ip>]] [--et-client-id <id>|--et] [--osewa-session <id>]`

Returns the current terminal state for an iOS-owned SSH, Mosh, Eternal Terminal, or osewa session: tmux pane (if the user has tmux attached on the session's TTY), zellij pane when detected from the shell environment, or bare shell. Tmux detection is live — attaching or detaching tmux changes the next response immediately.

Remote-session flags (set exactly one identifier; `--mosh-host` only applies with `--mosh-port`):

| param | value |
|---|---|
| `ssh-connection` | Verbatim `$SSH_CONNECTION` from inside the session (`"<client_ip> <client_port> <server_ip> <server_port>"`). iOS captures this once via ssh-exec right after the session opens. |
| `mosh-port` | Server-side UDP port that `mosh-server` is listening on for the session. iOS already knows it from the `MOSH CONNECT <port> <key>` handshake. |
| `mosh-host` | Optional disambiguation hint for the server-side bind address. It is only needed when two mosh-servers share the same port on different interfaces (e.g. one over Tailscale, one over LAN). If the hint does not match but the port has only one local binding, the daemon uses that binding. Without a matching hint, ambiguous lookups fail explicitly rather than returning a guessed session. |
| `et-client-id` | Eternal Terminal's 16-character client id from the ET handshake. ET uses a shared `etserver`, so the daemon resolves the per-session `etterminal` process by client id. |
| `et` | Eternal Terminal fallback for manual smoke tests. Only succeeds when exactly one `etterminal` process is visible; otherwise use `et-client-id`. |
| `osewa-session` | The osewa session id, as the app persists it from osewa's `{"type":"session","id":"<hex>"}` event (exactly 32 lowercase hex digits, as osewa validates it). Each osewa session runs in its own `osewa holder --id <id> … -- <argv>` process, whose child is the session's shell. Gateway query params take it as `session=osewa&osewaSession=<id>` (aliases `osewaSessionId`, `osewa-session`) or `session=osewa:<id>`. |

Tmux response:

```json
{
  "kind": "tmux",
  "tmux": {
    "session": "work",
    "window": "2",
    "pane": "%7",
    "copyMode": true,
    "scrollPosition": 42,
    "historySize": 900
  },
  "cwd": "/Users/me/projects/foo",
  "git": { "repo": "/Users/me/projects/foo", "branch": "main", "dirty": true }
}
```

Zellij response:

```json
{
  "kind": "zellij",
  "zellij": { "session": "work", "pane": "terminal_7" },
  "cwd": "/Users/me/projects/foo",
  "git": { "repo": "/Users/me/projects/foo", "branch": "main", "dirty": true }
}
```

Mux-driver response (tern, TUIOS, and any multiplexer added through `internal/mux`; see [mux-drivers.md](internal/mux-drivers.md)). Every driver kind uses the same `mux` block; `session` is omitted where the multiplexer has no session names (tern), and `agent` comes from the hook-recorded binding of that pane:

```json
{
  "kind": "tern",
  "mux": { "window": "2", "pane": "3", "title": "claude: fix the build" },
  "agent": { "name": "claude", "source": "claude", "session": "live-1", "pane": "3" },
  "cwd": "/Users/me/projects/foo",
  "git": { "repo": "/Users/me/projects/foo", "branch": "main", "dirty": true }
}
```

Herdr response (scroll fields mirror tmux; `copyMode` is true while the pane is scrolled back):

```json
{
  "kind": "herdr",
  "herdr": {
    "session": "work/api",
    "rawSession": "work",
    "paneId": "w-api-2",
    "workspaceId": "w-api",
    "tabId": "w-api:2",
    "tab": "codex",
    "copyMode": true,
    "scrollPosition": 42,
    "historySize": 900
  },
  "cwd": "/Users/me/projects/foo"
}
```

Shell response (no multiplexer detected):

```json
{
  "kind": "shell",
  "cwd": "/Users/me/projects/foo",
  "git": { "repo": "/Users/me/projects/foo", "branch": "main", "dirty": true }
}
```

Resolution: the daemon finds the session's login shell (env-walk for SSH, UDP-port-owner for Mosh, `etterminal` child shell for ET, the child of the session's `osewa holder` for osewa), reads its controlling TTY, and asks `tmux list-clients` whether anything is attached. If yes, returns that session's active pane via `tmux display-message`. If no, reads the shell's cwd directly (`/proc/<pid>/cwd` on Linux, `lsof -d cwd` on macOS) and resolves Git state.

### `moshi-hook cwd-list --json`

`moshi-hook cwd-list --json` prints a deduped, recency-ranked list of recent project working directories scraped from local agent state. The Moshi iOS app calls this during connection preflight so the picker can offer one-tap "open recent project" entries when no tmux/zellij session exists. See [usage.md](usage.md#cwd-list--recent-project-directories) for the human-readable default output and the list of agents scanned.

```jsonc
[
  {
    "cwd": "/Users/jyo/projects/ai/moshi/app-ios",
    "sources": ["claude", "codex"],     // ordered by per-source mtime desc
    "lastUsed": 1778645115              // max across sources, unix seconds
  },
  // …
]
```

Always a JSON array — empty (`[]`) when nothing is found. `sources` lists every agent that touched this cwd, with the most recently active source first; clients can render a primary icon + "+N more" treatment from that order. `lastUsed` is the freshest mtime across all sightings, used for the top-level recency sort. Non-existent paths are filtered out before output, so consumers don't need to re-`stat` each entry.

Flags:

| Flag | Default | Notes |
|---|---|---|
| `--json` | off | Emit JSON instead of the default tabular text. |
| `--limit N` | 10 | Maximum entries returned after dedup. |

Read-only and side-effect-free. Errors from individual sources are swallowed so a single unreadable agent dir can't blank the list.
