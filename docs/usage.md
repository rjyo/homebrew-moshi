# `moshi-hook` Usage

```bash
moshi-hook pair --token <pairing-token>   # 1. pair the agent-hooks daemon
moshi-hook install                        # 2. write hook configs for installed agents
moshi-hook service install                # 3. run persistently (launchd on macOS, systemd on Linux, logon on Windows)
moshi-hook serve                          #    foreground fallback (Homebrew installs: `brew services start moshi-hook`)
```

Native Windows (**experimental**) bootstrap:

```powershell
powershell -ExecutionPolicy Bypass -c "irm https://getmoshi.app/install.ps1 | iex"
```

The PowerShell installer verifies the published ZIP checksum, installs without
elevation into versioned per-user directories, and puts a stable bin directory on
the user `PATH`. See [windows.md](windows.md) for the beta support boundary.

After step 2, supported agents route their hooks through `moshi-hook`: Claude Code, Codex, OpenCode, Gemini CLI, Antigravity, Cursor, Kimi, Qwen Code, Qoder CLI, Factory Droid, GitHub Copilot CLI, Amp, Devin CLI, Grok Build, OMP (Oh My Pi), Pi, and Hermes Agent. The daemon (`serve`) holds the WebSocket to Moshi and the local Unix socket that hooks talk to. Only one `serve` runs per user. A second one started from a terminal exits with "another moshi-hook serve is already running"; one started by launchd, systemd or Moshi Go (no terminal on stdin) waits instead and takes over when the running daemon exits, re-executing the binary it was started as with the lock held throughout, so a supervisor's KeepAlive/Restart never loops on the lock. Any serve without a terminal on stdin waits, supervised or not (`serve </dev/null &`, containers); pass `--exit-if-running` to get the error instead.

## Local web client

Run the embedded web client in the foreground with the `moshi` alias and no
arguments. It opens the default browser at `http://127.0.0.1:24544` after the
listener is ready:

```bash
moshi
```

Pass `moshi --no-open` to print the URL without opening a browser.

Pass `moshi --listen 0.0.0.0:24544` to bind the web client on all interfaces
so other devices on your network can reach it. The daemon gateway stays on
loopback; only the web listener is exposed, and anyone who can reach it has
full control of the daemon, so only do this on trusted networks.

The foreground web process serves static UI assets and proxies API and
WebSocket requests to the daemon on `127.0.0.1:24543`. If a persistent
`moshi serve` daemon is already running, the web client reuses it. Otherwise,
the web client starts a temporary daemon automatically and stops it when the
web client exits. API requests log at INFO, static assets at DEBUG (`moshi -v`),
and proxy/server failures at ERROR.

## Project tmux launcher

The installed package also exposes `moshi` as a convenience alias for `moshi-hook`. Passing one directory argument starts or attaches a tmux session for that project:

```bash
moshi .
moshi ~/a/b/name
```

The session name is the directory basename (`name` above). Moshi resolves the directory, then replaces itself with:

```bash
tmux new-session -A -s name -c /absolute/path/to/name
```

Because this uses `exec`, no Moshi wrapper process stays alive after tmux starts. tmux has no native
Windows build, so this launcher refuses to run there — see [windows.md](windows.md).

### Enterprise Linux 10 and tmux 3.3a

RHEL, AlmaLinux, Rocky Linux, and related Enterprise Linux 10 distributions ship a downstream tmux patch that can corrupt or abort the entire tmux server on the first `capture-pane` call. The affected patch was introduced in the `tmux-3.3a-12` RPM; `3.3a-13` is also affected. The CentOS Stream `3.3a-14` change protects the print path but leaves the non-print buffer path unsafe, so Moshi treats downstream EL10 `3.3a-12` through `3.3a-14` as unsafe.

Do not use `tmux -V` to identify this bug: the affected snapshot can report `next-3.4`. Inspect the installed RPM instead:

```bash
rpm -q tmux
```

Before its first pane capture, Moshi checks the installed tmux RPM. It disables every `capture-pane` feature on affected EL10 builds. Hook-, title-, and transcript-based status continues to work; screen-only prompt detection and pane-based verification are unavailable. Serialization, caching, timeouts, and retry backoff remain enabled for unrelated failures on safe builds.

Do not assume a normal package upgrade has removed the downstream patch. Until your distribution publishes a complete fix, the practical workaround is to remove the affected RPM and install an upstream tmux build (3.5a is known to work). Replacing the executable does not update an already-running tmux server: preserve or finish important work, then restart that server at a planned time.

## Moving to another multiplexer

`moshi-hook mux migrate` rebuilds a multiplexer's groups, tabs and panes in another, then moves its agents:

```sh
moshi-hook mux migrate --from tmux --to herdr --dry-run
moshi-hook mux migrate --from tmux --to herdr
moshi-hook mux migrate --from herdr:work --to rex --group api
```

A multiplexer is `tmux`, `tmux:<server>`, `herdr`, `herdr:<session>`, `hc`, `hc:<session>` or `rex`. `--group` limits the run to a group by label or id, and repeats.

The plan is printed first, then you pick which running programs to move and confirm before anything changes. `--yes` skips both, and is required without a terminal. An agent that is mid-turn or waiting for an answer is interrupted if you continue.

Each agent is stopped on the source and resumed in its new pane only once it has exited, so one conversation never runs twice. Labels you set, directories, split sizes and the launch flags that matter (model, permission mode) come across. herdr-core has no pane geometry, so panes to or from it get default sizes.

- The source layout stays in place; close it yourself when you are happy.
- Each other running program is listed with its exact command. Tick it to stop it and start it in the new pane; otherwise it keeps running on the source and the new pane is a shell in the same directory. Programs move last, and only once the old one has exited. `--yes` leaves them all on the source. Pipelines, other users' processes and the migrate command itself are not offered, and environment variables set on the command line are not carried.
- An agent whose session id is unknown, or that has no resume command, stays running on the source. An agent just moved can take a few seconds to report its session, so wait before moving it again.
- Launch flags are the ones the agent started with. A model changed inside the session, or one since retired, is not updated.

### Saving a layout for later

`moshi-hook mux dump` saves the same layout and agent sessions to a file without stopping anything, and `moshi-hook mux restore` rebuilds them later, for example after a reboot:

```sh
moshi-hook mux dump --from herdr ~/moshi-layout.json
moshi-hook mux restore --to herdr --dry-run ~/moshi-layout.json
moshi-hook mux restore --to rex ~/moshi-layout.json
```

Both take `--group`. `restore` also takes `--dry-run` and `--yes`, as `migrate` does, and the target can be any multiplexer, not only the one dumped.

- A session that is still running is skipped, so one conversation never runs twice. This is checked in the plan and again just before each resume. Stop it, then restore. If running processes can't be listed, every session is skipped.
- Saved programs are listed with their exact command and start only if you tick them. `--yes` starts none. Check a dump you didn't make yourself before ticking anything.
- Dumps are for the machine that made them: sessions live on that machine, and a directory that no longer exists leaves its agent unrestored.
- The file is readable only by you, because a program's command line can hold a token.
- Each restore builds a new copy of the layout, so restoring twice gives you two.

## Host Easy Pair

Easy Pair is the QR-based setup flow for SSH/Mosh host access and agent-hooks daemon pairing. Run it on the machine you want Moshi to connect to:

```bash
moshi-hook host setup
```

The command prints an Easy Pair QR. Scan it from Moshi onboarding or the iOS Camera. Moshi creates the saved host connection, generates the phone-side private key, and sends only the public key plus a host-scoped daemon secret to the setup session. The host adds the public key to `authorized_keys` and stores the daemon secret in the configured secret store.

Treat the QR like a temporary access token. Anyone who scans it before it expires can claim SSH access and pair Moshi services for this host. Do not share your screen, screenshot it, or paste the setup link.

Useful host commands:

| Command | What it does |
|---|---|
| `moshi [--no-open] [--listen <addr>]` (no path) | Run the embedded web client on `127.0.0.1:24544` (or `--listen`, e.g. `0.0.0.0:24544` for all interfaces) until Ctrl-C and open it in the default browser unless `--no-open` is set. Reuses a persistent daemon or starts a temporary one automatically, proxies API/WebSocket traffic to it, and prints request logs. |
| `host setup [--name <n>] [--host <h>] [--port <p>] [--user <u>] [--store keychain\|file] [--force] [--json]` | Start an Easy Pair setup session, print the QR, and pair this daemon after claim. |
| `host list` | List the Moshi SSH/Mosh keys Easy Pair added to `authorized_keys` on this host. |
| `host revoke <id>` | Remove a Moshi host public key from `authorized_keys`. Pass a host id to remove every phone paired to that host. |
| `host enable-ssh` | On macOS, open/enable Remote Login prerequisites where supported. |

`moshi-hook pair --token` is still available for manual daemon re-pairing. Easy Pair does not store the phone's user token on the host; it stores the host-scoped `hostSecret` used by inbox, Live Activity, Apple Watch events, usage sync, and approvals.

By default, `host setup` shows an address selector before generating the QR. Use up/down, `1..n`, or Enter to choose a detected address, or choose the final option to type a public IP/hostname for VPS and cloud hosts. Pass `--host <hostname-or-ip>` to skip the selector in scripts. Non-interactive and `--json` runs keep the old automatic first match: Tailscale MagicDNS/IPv4, then LAN IPv4 on Linux, then Bonjour/hostname fallback.

For scripts, `host setup --json` prints JSON lines instead of the QR. The first line has `"status":"pending"` and the `deepLink` to open on the phone. The command then keeps running until the app claims the link, installs the key, and prints a final line: `{"status":"ready","hostId":…,"displayName":…,"daemonPaired":true}` (with a `warning` field if the daemon pairing could not be saved), or `{"status":"error","error":…}` with a non-zero exit when the session expires (5 minutes) or the claim fails. Keep the process running until that final line; if it exits early the app still shows the host as paired but its key never reaches `authorized_keys`. Restart a running `serve` after the first pairing so it picks up the new host identity.

On macOS, `host setup` checks that it can save to the login Keychain before it shows the QR. When the Keychain is locked, as it usually is over SSH, it asks whether to save the host secret to the protected file store instead. `--json` and other non-interactive runs can't ask, so they stop with an error; pass `--store file` to choose the file store up front. It never switches stores on its own. Switching stores on a paired host pairs it again as a new host.

On macOS, `pair` stores secrets in Keychain by default. If you are pairing from SSH or another session where Keychain is locked or unavailable, either unlock the login keychain first:

```bash
security unlock-keychain ~/Library/Keychains/login.keychain-db
moshi-hook pair --token <pairing-token>
```

or deliberately use file-backed storage:

```bash
moshi-hook pair --token <pairing-token> --store file
```

File-backed storage writes secrets to `~/.config/moshi/secrets.json` with `0600` permissions. The selected store is remembered for future `serve`, `status`, `usage --sync`, and `pair` commands.

An SSH shell often cannot open the login Keychain even while the daemon, which runs in your logged-in GUI session, reads it fine. `doctor` tells these apart instead of reporting a network problem. If the host credential is missing, it says so and points at `moshi-hook host setup`. If the Keychain can't be read from this shell, it points at `security unlock-keychain` (or running `doctor` in the Mac's own Terminal). Either way it also asks the daemon to re-read its own push credential on the spot (bounded to a few seconds). If it can't, pushes fail. If it can, the credential is readable; doctor doesn't send a test push, so delivery itself isn't confirmed. A daemon too old to check is reported as push delivery unverified. Separately, doctor reports whether the daemon is connected to Moshi (remote access); pushes don't depend on that connection. If the Keychain can't be read but the old `~/.config/moshi/token` pairing file exists, pushes keep using it.

## Global flags

| Flag | Description | Default |
|---|---|---|
| `-v`, `--verbose` | Debug-level logging | off |
| `--base-url URL` | Override Moshi API base | `https://api.getmoshi.app/api/v1` |

## Environment variables

| Variable | Description |
|---|---|
| `MOSHI_PAIRING_TOKEN` | Pairing token (alternative to `--token`). |
| `MOSHI_API_BASE` | API base URL (alternative to `--base-url`). |
| `MOSHI_SOCKET_PATH` | Override the Unix socket path. |
| `MOSHI_HERDR_PATH` | Absolute path to the `herdr` CLI when a service manager cannot discover it from `PATH`. |
| `MOSHI_HOOK_CDN` | CDN base URL for `update` downloads. |
| `MOSHI_HOOK_GATEWAY_LISTEN` | Override the host gateway listen address. |
| `MOSHI_STATE_DIR` / `MOSHI_CONFIG_DIR` | Override state/config dirs. On macOS either override also isolates the secret store: pairing secrets come from `secrets.json` inside that dir instead of the login Keychain, so a scratch or e2e daemon starts unpaired rather than inheriting the real host's identity. Run `pair --store keychain` in that dir to opt back in. |
| `MOSHI_HOOK_CONFIG_DIR` | Override the config dir for `config.toml` gateway settings. |
| `HTTP_PROXY` / `HTTPS_PROXY` / `NO_PROXY` | Proxy usage-provider HTTP requests. On macOS, when these are unset, usage polling falls back to the active system HTTP/HTTPS proxy reported by `scutil --proxy`, including for launchd/Homebrew services. |
| `CLAUDE_CONFIG_DIR` | Override the Claude Code profile used by hook install/status/uninstall; active hooked sessions also register this profile for Chat View, usage, and account labels. |
| `CODEX_HOME` | Override the Codex home used for hook install/status/uninstall, and the default home for usage collection. Session-log lifecycle monitoring and Chat View transcripts follow each Codex session's own `CODEX_HOME` (the hook reports it), so Codex sessions started under different homes all work. Keyring-backed Codex usage is read through Codex's local app-server; file-backed `auth.json` and OpenCode OAuth remain supported, as does Pi's "OpenAI Codex (ChatGPT Plus/Pro)" login (`$PI_CODING_AGENT_DIR/auth.json` or `~/.pi/agent/auth.json`); Pi's newer "Sign in with ChatGPT" login can't report quota, and neither can Codex API-key logins, which are skipped. The daemon's own `CODEX_HOME` is read at startup and is the fallback for sessions that have not reported a home yet. |
| `OPENCODE_CONFIG_DIR` | Override OpenCode global config/plugin dir for hook install/status/uninstall. |
| `ANTIGRAVITY_CONFIG_DIR` | Override Antigravity's global `config` directory for hook install/status/uninstall. |
| `OMP_PROFILE` / `PI_PROFILE` | Select the active named OMP profile (`OMP_PROFILE` takes precedence). |
| `PI_CODING_AGENT_DIR` / `PI_CONFIG_DIR` | Override Pi/OMP agent and config directories; Chat View follows the exact transcript path reported by their installed extensions. |
| `PI_CODING_AGENT_SESSION_DIR` | Override Pi's session storage directory. |
| `CURSOR_CONFIG_DIR` | Override Cursor config dir for hook install/status/uninstall. |
| `KIMI_CODE_HOME` | Override the current Kimi Code data/config directory for hooks, Chat View transcripts, account identity, and usage credentials. |
| `KIMI_SHARE_DIR` | Override the legacy kimi-cli config/share directory when `KIMI_CODE_HOME` is unset; Chat View and usage credentials read from this root too. |
| `GROK_HOME` | Override Grok Build config dir for hook install/status/uninstall, Chat View sessions, and SuperGrok usage credentials (`auth.json`). |
| `HERMES_HOME` | Override Hermes Agent's config, plugin, and state directory. |
| `XDG_STATE_HOME` / `XDG_CONFIG_HOME` / `XDG_RUNTIME_DIR` | Standard XDG dirs (Linux). |

Claude profiles seen in hook events are discovered automatically, including
their exact transcript paths, usage, and account identities. Codex homes work
the same way: every `CODEX_HOME` a Codex session ran under (for example a
per-profile `~/.codex-work`) gets its usage polled with that home's own
sign-in (`auth.json` or keyring), one card per account. An account signed in
under two homes shows once. Discovery persists across daemon restarts.

Agent usage collection is on by default: about once a minute the daemon calls each
signed-in agent's account API (Claude, Codex, Kimi, Grok, Antigravity, coding
plans) with that agent's own credentials, to show your rate limits in Moshi.
Credentials are re-read on every call and never copied; for Claude that means
the Keychain item (macOS) or `.credentials.json` of each profile whose config
dir still exists. Claude requests go to `https://api.anthropic.com/api/oauth/usage`
and `/api/oauth/profile`, identifying as the installed Claude Code version.
Turn it off with `moshi-hook set agent-usage-collection off` and restart the daemon.

Agent cost collection is on by default too: the daemon reads the Claude Code,
Codex, and Antigravity transcripts on this machine to add up tokens and an
estimated cost per account (no provider calls). It names accounts through agent
usage collection, so it does nothing while that is off. Turn it off on its own
with `moshi-hook set agent-cost-collection off` and restart the daemon; the cost
figures then drop out of the app. The figures stay on this machine: the Moshi
app reads them from the daemon over the end-to-end encrypted relay or SSH and
adds them up on the phone, and usage uploads to the Moshi server never carry
them.

Kimi Code usage reads the official CLI credential at
`$KIMI_CODE_HOME/credentials/kimi-code.json` (default
`~/.kimi-code/credentials/kimi-code.json`) and fetches the managed account's
5-hour and weekly quotas from `https://api.kimi.com/coding/v1/usages`. The
credential remains owned by Kimi Code: `moshi-hook` uses only a fresh access
token and never uses, refreshes, or rewrites the rotating refresh token.
Legacy `~/.kimi/credentials/kimi-code.json` is supported as a read-only
fallback.

Grok Build SuperGrok / X Premium usage reads `$GROK_HOME/auth.json` (default
`~/.grok/auth.json`) and fetches the weekly credit pool from
`https://cli-chat-proxy.grok.com/v1/billing?format=credits`. The credential
remains owned by Grok: `moshi-hook` uses only a fresh OIDC access token and
never uses, refreshes, or rewrites the refresh token.

Antigravity usage reads the CLI's sign-in (the macOS Keychain item, else
`~/.gemini/antigravity-cli/antigravity-oauth-token`) and asks Google's Code
Assist backend (`daily-cloudcode-pa` and `cloudcode-pa`) for the same quota
summary `agy /usage` shows. Each pool gets a five-hour and a weekly row, for
example `Claude+GPT 5h` and `Claude+GPT 7d` for the limit Claude and GPT
models share; models the summary doesn't cover, such as Gemini today, keep a
per-family five-hour row (`Gemini 5h`). The token is used only while fresh and
is never refreshed or rewritten.

API-key coding plans show up as their own usage cards, whichever harness
spends them (Pi, OpenCode, Claude Code, …):

| Plan | Card | Quota endpoint | Keys read from |
|---|---|---|---|
| Z.ai GLM Coding Plan | `zai` | `https://api.z.ai/api/monitor/usage/quota/limit` | `ZAI_API_KEY` / `Z_AI_API_KEY`, Pi `zai`, OpenCode `zai-coding-plan` / `zai` |
| BigModel (Zhipu) GLM Coding Plan | `zai` | `https://open.bigmodel.cn/api/monitor/usage/quota/limit` | `ZAI_CODING_CN_API_KEY` / `ZHIPU_API_KEY` / `BIGMODEL_API_KEY`, Pi `zai-coding-cn`, OpenCode `zhipuai-coding-plan` / `zhipuai` |
| MiniMax Coding Plan | `minimax` | `https://api.minimax.io/v1/token_plan/remains` | `MINIMAX_CODING_API_KEY` / `MINIMAX_API_KEY`, Pi `minimax`, OpenCode `minimax-coding-plan` / `minimax` |
| MiniMax Coding Plan (CN) | `minimax` | `https://api.minimaxi.com/v1/token_plan/remains` | `MINIMAX_CN_API_KEY`, Pi `minimax-cn`, OpenCode `minimax-cn-coding-plan` / `minimax-cn` |
| Kimi Code (API key) | `kimi` | `https://api.kimi.com/coding/v1/usages` | `KIMI_API_KEY` / `KIMI_CODE_API_KEY`, Pi `kimi-coding`, OpenCode `kimi-for-coding` |

Pi keys come from `$PI_CODING_AGENT_DIR/auth.json` (default
`~/.pi/agent/auth.json`); a value naming an environment variable resolves to
it, and `!command` values are skipped rather than run. OpenCode keys come
from its `auth.json`. A Claude Code profile whose `settings.json` `env` points
`ANTHROPIC_BASE_URL` at one of the vendor hosts also contributes its
`ANTHROPIC_AUTH_TOKEN` (or `ANTHROPIC_API_KEY`). Environment variables are
only seen by the daemon if they are set in its own environment. Each distinct
key is one account, identified by a one-way fingerprint; the key never leaves
the host. Z.ai cards show the 5-hour (and, on newer plans, weekly) prompt
quota plus the monthly `MCP` tool-call quota. A pay-as-you-go key with no plan
gets no card.

## Subcommands

| Command | What it does |
|---|---|
| `pair --token <t> [--name <n>] [--store keychain\|file]` | Pair the agent-hooks daemon. Token comes from the Moshi mobile app. Re-running rotates the secret and can repair this host after a license/subscription change. macOS defaults to `keychain` until a store preference is saved; use `file` for headless sessions. |
| `unpair` | Remove the agent-hooks secret and server registration. |
| `host setup` | Start an Easy Pair SSH/Mosh setup session and print a QR for Moshi to scan. |
| `host list` | List the Moshi host SSH keys in `authorized_keys`. |
| `host revoke <id>` | Remove a Moshi host SSH key from `authorized_keys`. |
| `host enable-ssh` | Help enable SSH prerequisites on macOS. |
| `install` | Write Moshi entries into supported agent config files. By default, only installs targets whose config root already exists and reports missing agents as skipped. Use `--target claude,codex,opencode,gemini,antigravity,cursor,kimi,qwen,qoder,droid,copilot,amp,devin,grok,omp,pi,omo,jcode,goose,hermes` to force or limit the set. Non-destructive: leaves user-owned hooks alone. Installs are global by default; `--local` installs into the current project instead (Claude: `.claude/settings.local.json`; OpenCode: `.opencode/plugins`) and fails for other targets rather than falling back to global. Integrations and `doctor` only check global installs. When Codex 0.157+ is installed with its shared background server on, `install` asks whether to turn it off (non-interactive runs print a pointer to `doctor`). |
| `uninstall` | Remove Moshi-owned entries from those files. Pass `--local` (Claude, OpenCode) to remove a project install. |
| `service install` | macOS: write and load the `app.getmoshi.moshi-hook` LaunchAgent (`~/Library/LaunchAgents/`), which starts `serve` at login and keeps it running; stdout/stderr go to `<state>/service.log`. Re-running it reloads the agent on the current binary. Homebrew installs use `brew services start moshi-hook` instead, and `service install` refuses while the Homebrew service is installed so only one daemon runs. Linux: install and start a systemd user service. Windows groundwork: register current-user logon startup under `HKCU\...\Run` and start a detached daemon without elevation. |
| `service uninstall` | Unload and remove the macOS LaunchAgent, or disable/remove the Linux systemd service or Windows logon value and stop the daemon. |
| `service status` | Show the LaunchAgent (`launchctl print`, including a Homebrew service) on macOS, systemd status on Linux, or the Windows logon registration. |
| `service restart` | Restart the daemon service: `launchctl kickstart -k` on macOS (the `service install` agent, or the Homebrew one), `systemctl --user restart` on Linux, stop + start on Windows. |
| `serve [--gateway-listen 127.0.0.1:24543]` | Run the daemon and localhost API gateway in the foreground. Does not serve the general web UI. Single-instance via an OS file lock under the state directory. |
| `status [--json]` | Pairing state, paths, and best-effort server attachment status for the paired host. `--json` also carries hook install state and stays local (no server round-trip). For hooks, multiplexers, and Chat View readiness, run `doctor`. |
| `doctor [--yes] [--json]` | Check which Moshi features work on this host and what each one is missing: agent inbox and alerts, Chat View, Workspaces and Jump To, the session picker, the diff viewer, Browser/Simulator preview, and usage. It checks the daemon and its gateway (including a version mismatch with the installed CLI), pairing (confirmed with Moshi; a host credential that is missing or that this shell cannot read, such as a locked Keychain over SSH, is reported as such, not as a network failure, along with whether the daemon can still read its push credential and is connected), agent hooks, settings that turn a feature off, and tmux/herdr — including duplicate installs where the copy the app's session picker or the daemon would run differs from the one running your server, tmux older than 2.6 (Moshi needs `select-pane -T` and `send-keys -X`), the EL10 tmux 3.3a capture bug, and herdr older than 0.9 (slower fallback). Prints numbered fixes and a checklist of things only you can confirm (phone notifications, Live Activity, connecting from the app, starting agents in tmux/herdr, restarting agents after hook changes). It warns when a running Hermes gateway started before the Moshi plugin was installed or last changed, since Hermes loads plugins only at start. When Codex 0.157+ runs its shared background server, `doctor` offers to turn it off (`--yes` applies without asking); see [Codex background server](#codex-background-server). `--json` prints the same report as one object (feature verdicts, checks, numbered fixes) and never prompts; the running daemon also runs these checks at start, after hook installs, when the Moshi app connects to a report older than 30 minutes, and when the app's hooks sheet asks for a re-check (keeping pairing local), and pushes the report to the app over the gateway's `/events` socket. |
| `update [--version vX.Y.Z]` | Update a Linux or Windows manual install from `cdn.getmoshi.app` and refresh an unmodified OpenCode plugin if installed. Verifies the release checksum before replacing the current binary. Windows uses ZIP assets and can rotate the currently running `.exe`. Homebrew installs are left untouched; use `brew upgrade moshi-hook`. |
| `usage [--sync]` | Cached Codex, Claude, OpenCode, Kimi, Grok, Antigravity, and API-key coding plan (Z.ai / BigModel GLM, MiniMax, Kimi key) snapshots; refreshes missing Claude profiles and missing/stale Codex, Kimi, Grok, Antigravity, and coding plan API caches first (including OpenCode- or Pi-only Codex with no rollouts). `--sync` pushes them to the server and reports whether this host is attached to Moshi Pro. On-demand: works even when background collection is off (`set agent-usage-collection off` or `set agent-cost-collection off`). JSON output also carries a local `cost` rollup per account — tokens burned today and over the last 7 days, split by model, with an estimated cost at public API list rates (not what a plan charged). Scanning is incremental and capped per refresh, so a large history fills in over several background passes; unpriced models report tokens with `pricingComplete: false` and no dollar figure. `--sync` does not upload it. |
| `set [setting] [value]` | Show or change settings in `~/.config/moshi/config.toml`. `agent-usage-collection` (on by default; config files written before it was renamed keep working, and the next change renames their `usage_collection` line) calls the agents' account APIs about once a minute with your signed-in credentials to show rate limits in Moshi; it accepts `on`, `off`, or a polling interval such as `5m`; `on` restores the previously chosen interval (default `1m`); `off` also stops the daemon from calling agent account APIs, including Claude's account profile lookup, so it makes no provider calls unless you run `moshi-hook usage` yourself. `agent-cost-collection` (on by default) adds up tokens and estimated cost from local Claude Code, Codex, and Antigravity transcripts in the background; it needs `agent-usage-collection` on, and `off` stops the transcript scan and the cost figures in the app. `scan-ports 3000,5173` restricts Browser Preview HTTP probes to those ports and accepts inclusive ranges (`scan-ports 3000,8000-8010`), which is also how you keep other local services out; `scan-ports all` restores the default scan-all behavior and `scan-ports none` disables HTTP probing. Scan-port changes apply on the next discovery refresh; `transcript-cache 64` keeps that many big transcripts indexed in memory (16-512, default 16), so switching between many long sessions in Chat View doesn't read their files again, applying as transcripts are opened; `tmux-sockets ~/.tmux/agents.sock,/tmp/b.sock` adds tmux servers started with `-S` to the mux picker (servers started with `-L <name>` are found automatically; `none` clears the list), applying the next time the app reads the mux list; `files-exclude node_modules,.git,*.pyc` sets the names or globs the Files browser never lists (`default` restores .git, node_modules and common cache folders; `none` lists everything but .git; other gitignored files are always listed, muted), applying the next time a folder is opened; `files-roots /mnt/c/Users/me/proj` lets the Files browser open these folders outside home too, e.g. WSL projects on `/mnt/c` (comma-separated absolute folders; `/` is refused; `none` clears the list). The working folder of a live agent session is allowed without listing it, but only on macOS and Linux for sessions running in a multiplexer pane, where the hooks record the agent process and its start time (sessions started before this version need a restart of the agent); a symlink inside an extra folder may not lead outside it. It applies to the next Files request; `auto-update ask|auto|off` controls new releases: the daemon checks every 6 hours; `auto` (default) installs a new release (through `brew upgrade` for Homebrew installs), refreshes an unmodified OpenCode plugin if installed, and restarts the daemon in place once no approval is pending, `ask` only reports it — a silent push flags the host in the Moshi app, whose hooks sheet can then check again or update with one tap — and `off` skips the check. It applies at the next check without a restart; `proxy http://host:8080` sends the daemon's traffic to Moshi (events API, WebSocket bridge, release checks) through that proxy (`socks5://` and `socks5h://` work too; a bare `host:port` means HTTP). It survives `brew services restart` / `brew upgrade`, which rewrite the launchd plist and drop any `HTTPS_PROXY` added to it. `proxy system` uses the macOS system proxy, `proxy off` connects directly even when `HTTPS_PROXY` is set, and `proxy env` (default) uses only the daemon's `HTTP(S)_PROXY` / `NO_PROXY`. Loopback traffic never goes through a proxy. An explicit proxy URL or `off` also applies to usage polling, which otherwise keeps using `HTTPS_PROXY` and then the system proxy. Credentials in the URL are redacted in output, and the config file is made `0600`. Restart the daemon to move the open bridge connection onto the new route; `git-background-fetch on` (off by default) periodically fetches the upstream of repos shown in the app so behind counts stay fresh, which can trigger SSH-agent or credential prompts; it applies within five minutes without a restart; `suppress-push-without-mux` (on by default) publishes events with no multiplexer location silently, since the phone has no pane to open for them (approvals the phone can answer and `notify`/`ask` still alert), and applies to the next event without a restart. `suppress-chief-subagent-push` (on by default) drops routine lifecycle events (`session_started`, `task_complete`, `error`, `session_ended`) from agents with an open Chief task so they do not duplicate the Chief's updates or overwrite the Live Activity, while keeping `approval_required` (approvals, questions, plans) audible and sending its resolution silently so it clears on the phone; it applies to the next event without a restart. `mute-push on` (off by default) mutes every agent session on this host: completions and errors still reach the inbox, silently, while approvals and `notify`/`ask` alert as usual; it applies to the next event without a restart, and the Moshi app can also mute a single session from its row. `host-metrics` (on by default) lets the Moshi app's Servers tab stream this machine's CPU, memory, network and top programs. The daemon keeps the last 3 minutes of CPU, memory and network (a sub-millisecond read every 2 s) so the graphs open filled; the process walk for top programs runs only while the tab watches. `off` applies at once, ending a stream already running and the background reads. `inline-visuals` (on by default) installs the moshi-visuals skill for Claude Code and Codex (`<config dir>/skills/moshi-visuals/SKILL.md`), which teaches them to show charts, diagrams and other HTML visuals inline in Moshi chats; it applies at once — `on` writes the skill wherever their global hooks are installed, `off` removes it — and `install` / `uninstall` keep it in step (never for `--local`). A `moshi-visuals` folder that is not Moshi's is left alone. Restart the daemon after changing the other background settings: `always-on-discovery`, `agent-usage-collection`, `agent-cost-collection`, `suppress-nested-agent-push`, `suppress-push-while-unlocked`, or `mata` (macOS, on by default: runs the bundled mata so Moshi can stream and control simulators and emulators). `install.sh` runs `moshi-hook set --first-run` at the end (each row pre-ticked when it is on by default; opens `/dev/tty` under `curl\|sh`). Its last row, end-to-end encryption (ticked by default), works before pairing: the key is minted at once and bound to the host by the first `pair`; each phone fetches it over SSH, and `moshi-hook e2ee disable` turns it off later. Skip with `MOSHI_HOOK_SKIP_FIRST_RUN=1`. Homebrew does not run that step — defaults stay on until `host setup` / `serve` / `pair` / `install` (interactive) or an explicit `set --first-run`. Machine-readable commands (`status --json`, etc.) never auto-prompt. |
| `cwd-list [--json] [--limit N]` | Recent project working directories from local agent state (Claude, Codex, Cursor). Plain-text table by default; `--json` emits the shape the iOS preflight consumes. |
| `servers [--ssh-connection \"<value>\"] [--mosh-port <p> [--mosh-host <ip>]] [--et-client-id <id>\|--et]` | Probe local TCP listeners and print HTTP web servers for SSH preflight (filtered to `text/html` responses, tagged with owning process + PID, one-entry-per-PID). With a session lookup, decorates each row with `isCurrentContext`. |
| `servers kill --pid <pid> --port <port> [--host <host>] [--force=false]` | Terminate a discovered local HTTP server after re-validating that the PID and port still match the server list. |
| `context [--ssh-connection \"<value>\"] [--mosh-port <p> [--mosh-host <ip>]] [--et-client-id <id>\|--et]` | Print terminal context (kind=tmux or shell, cwd, git) for the caller or a remote SSH/Mosh/ET session. With no flags, auto-detects from `$TMUX_PANE` or falls back to the caller's cwd. With a remote-session identifier, looks up the iOS-owned session's login shell and reports whether the user is currently in tmux. Used by Moshi clients over SSH preflight. |
| `notify [message...]` | Send a notification to the Moshi inbox and your phone from a script. See [Scripts and internal tools](#scripts-and-internal-tools). |
| `ask question...` | Ask a yes/no question on your phone and exit with the answer (0 approve, 1 deny, 3 timeout, 4 unreachable). See [Scripts and internal tools](#scripts-and-internal-tools). |
| `job start\|update\|end` | Show a long-running job as a live row in the Moshi inbox. See [Scripts and internal tools](#scripts-and-internal-tools). |
| `logs [-f]` | Tail the daemon log. |
| `version` | Version, commit SHA, build date. |

Hidden subcommands (`claude-hook`, `codex-hook`, `opencode-event`, `opencode-permission`, `gemini-hook`, `antigravity-hook`, `cursor-hook`, `kimi-hook`, `qwen-hook`, `qoder-hook`, `droid-hook`, `copilot-hook`, `amp-hook`, `devin-hook`, `grok-hook`, `omp-hook`, `pi-hook`, `omo-hook`, `jcode-hook`, `goose-hook`, `hermes-hook`) are invoked by the agents themselves through the configs `install` writes — you won't run them by hand.

### `cwd-list` — recent project directories

Scans local agent state for the working directories you've used recently and prints them deduped + ranked by recency. Used by the Moshi iOS app at connection time to offer one-tap "jump into a recent project" entries when no tmux/zellij session exists on the host.

Sources covered:

| Source | Where it reads from | How cwd is recovered |
|---|---|---|
| `claude` | `~/.claude/projects/<encoded>/*.jsonl` | Authoritative `cwd` field inside the transcript (folder names are ambiguous on hyphenated paths). |
| `codex` | `$CODEX_HOME/sessions/YYYY/MM/DD/rollout-*.jsonl` (default `~/.codex`), plus any other Codex home a hook has reported | `session_meta.payload.cwd` on line 1. |
| `cursor` | `~/.cursor/projects/<encoded>/` | Prefix-DFS over the encoded folder name; at each `-` it tries both `/` and a literal hyphen, recursing only into directories that exist. Resolves real paths like `…/ghostty-android` correctly. |

Non-existent paths are filtered out, sources for the same cwd are merged (so a project you've touched in both Claude and Codex appears once with both sources listed), and the list is capped at `--limit` (default 10). The iOS preflight calls this with `--json`; pass it manually for a quick "what does Moshi think I've been working on" check.

```bash
$ moshi-hook cwd-list --limit 5
claude,codex   /Users/jyo/projects/ai/moshi/app-ios
claude         /Users/jyo/projects/ai/poc-me
codex,claude   /Users/jyo/projects/ai/moshi/app-hook
cursor         /Users/jyo/projects/ai/mbb-app
codex,claude   /Users/jyo/projects/ai/moshi/app-android
```

Read-only: no network, no writes. Best-effort by design — a missing agent dir is silently skipped so a single broken source can't blank the list.

### `context` — live terminal state for an SSH/Mosh/ET session

The iOS app uses this to ask "is the user currently in tmux/zellij on this session, and where is their cwd?" Tmux detection is live: when the user attaches/detaches tmux, the next call reflects it. Zellij detection uses the shell environment (`ZELLIJ`, `ZELLIJ_SESSION_NAME`, `ZELLIJ_PANE_ID`) when those variables are visible to the caller.

Identifiers (exactly one):

| Flag | Where iOS gets it |
|---|---|
| `--ssh-connection "<client_ip> <client_port> <server_ip> <server_port>"` | Captured once via ssh-exec right after the SSH session opens (`echo $SSH_CONNECTION`). |
| `--mosh-port <port>` | Already known from the `MOSH CONNECT <port> <key>` handshake. |
| `--mosh-host <ip>` | Optional disambiguation hint for the rare case where two mosh-servers share a port number on different interfaces (e.g. Tailscale + LAN at once). If the hint does not match but the port has only one local binding, the daemon uses that binding. Without a matching hint, ambiguous lookups error rather than guessing. |
| `--et-client-id <id>` | Eternal Terminal's 16-character client id from the ET handshake. |
| `--et` | Manual ET fallback. Only works when exactly one `etterminal` process is visible; otherwise pass `--et-client-id`. |

Resolution chain: identifier → login shell PID → controlling TTY → `tmux list-clients` match → zellij env probe. SSH uses `$SSH_CONNECTION`, Mosh uses the `mosh-server` UDP listener, and ET uses the per-session `etterminal` child shell. If tmux matches, returns the session's active pane via `tmux display-message`; if zellij env is present, returns `kind: "zellij"` with the zellij session/pane values; otherwise returns `kind: "shell"` with cwd from `/proc/<pid>/cwd` (Linux) or `lsof -d cwd` (macOS). The `tmux` or `zellij` block is omitted when not applicable.

```bash
# CLI auto-detect inside the caller's own shell
moshi-hook context

# iOS query for a remote SSH session
moshi-hook context --ssh-connection "192.168.68.55 60688 192.168.68.54 22"

# iOS query for a remote Mosh session with host disambiguator
moshi-hook context --mosh-port 60001 --mosh-host 192.168.68.54

# iOS query for a remote Eternal Terminal session
moshi-hook context --et-client-id abcdefghijklmnop
```

## Scripts and internal tools

`notify`, `ask` and `job` let scripts, CI jobs and internal tools use the
Moshi inbox and phone approvals. They need the daemon running and the host
paired, like agent hooks. Each takes `--source <id>` (default `script`;
lowercase letters, digits, `.`, `_`, `-`) and `--label <name>` (default:
from the id), which is the name shown on the card. Neither may be a built-in
agent's name ("Claude", "Claude Code", "Codex", …, compared ignoring case
and punctuation), so a script's card can't pass for an agent's; "Claude
review script" is fine.

### `notify`

```sh
make build && moshi-hook notify "Build passed" || moshi-hook notify --error "Build failed"
moshi-hook notify --source backup --title "Backup done" --silent "42 GB in 3m12s"
long-job 2>&1 | tail -1 | moshi-hook notify --title "long-job finished"   # message from stdin
moshi-hook notify --url http://localhost:19432/inbox/t/42 "Question waiting: pick a schema"
```

The title defaults to the message's first line. `--silent` updates the inbox
without a visible push. `notify` is best effort: when the notification can't
be delivered (daemon not running, not paired, push rate limit reached) it
prints the reason to stderr and still exits 0, so it never breaks the script
calling it. `--strict` waits until the Moshi server has accepted the
notification, through the daemon's retries (up to about 40 s), and exits 1
when it was dropped or not confirmed in time.

### Card links (`--url`)

`notify` and `job start` take `--url <http(s) link>`. Tapping the card in the
Moshi app opens the link in its browser preview. A `localhost` / `127.0.0.1`
link is forwarded over the host's connection, so a page served on the host
opens on the phone; any other address (tailnet, LAN, public) is loaded by the
phone directly, so the phone must be able to reach it. This needs a Moshi app
and server with link support (tracked in rjyo/moshi#884); until then the link
is sent but tapping opens the inbox as before. Only
absolute `http://` and `https://` links with a host are accepted, up to 2048
bytes, without a user name or password; anything else is a usage error
(exit 2) and nothing is sent. A job's link rides on its `update` and `end`
events too. The link travels like the card text: sealed with E2EE on,
otherwise readable by the Moshi server. Moshi apps that predate links ignore
it and open the inbox as before.

### `ask`

```sh
moshi-hook ask "Deploy api to prod?" && ./deploy.sh
moshi-hook ask --source deploy --label "Prod deploy" --timeout 30m --require-remote "Run the migration?"
choice=$(moshi-hook ask --options "Run,Dry run,Skip" "Migrate DB?") || exit 1
moshi-hook ask --option "Ship it" --option "Wait, I'll check" "Release v2?"   # a choice may contain commas
```

Blocks until you answer on your phone (default timeout 10 minutes, at most
24 hours).

With `--options` (comma-separated) or repeated `--option`, `ask` is a
multiple-choice question with 2–6 answers of up to 40 characters. The phone
shows one button per option plus Cancel, and the chosen option is printed to
stdout. A Moshi app too old to show options can only cancel the question.

| Exit | Meaning |
|---|---|
| 0 | Approved (or an option chosen; it is printed to stdout) |
| 1 | Denied (or cancelled) |
| 2 | Usage error |
| 3 | No answer before `--timeout` |
| 4 | Moshi unreachable: daemon not running, not paired, offline, or the push was dropped (for example by the rate limit) |

When Moshi can't be reached and stdin is a terminal, `ask` asks in the
terminal instead (`[y/N]`, or a numbered menu with `--options`), with the
same `--timeout`: no answer in time exits 3.
`--require-remote` turns that fallback off, so
only an answer from the phone can approve. Use it for gates you don't want a
stray Enter key to pass. Approvals from `ask` still push when
`suppress-push-while-unlocked` is on.

### `job`

```sh
id=$(moshi-hook job start --source train --url http://localhost:6006 "Training run #12")
moshi-hook job update "$id" --progress 45 --message "epoch 9/20"
moshi-hook job end "$id"                # or: moshi-hook job end "$id" --error --message "OOM"
```

`start` prints the job id and adds a silent live row; `update` moves it
(updates closer than 15 seconds apart are coalesced, keeping the latest);
`end` notifies with the outcome and duration. Job state lives under the state
directory, so `update` and `end` must run on the same machine as `start`.
All three are best effort and exit 0 when Moshi can't be reached.

Events from these commands share the host's push rate limit with agents
(10 a minute on the free plan), so don't call `notify` in a tight loop.

## Installed agent files

| Agent | Managed file |
|---|---|
| Claude Code | `$CLAUDE_CONFIG_DIR/settings.json` or `~/.claude/settings.json`, plus the `moshi-plugin/` folder beside it, listed in that file's `env.CLAUDE_CODE_PLUGIN_DIRS`; `.claude/settings.local.json` with `--local` (no plugin) |
| Codex | `$CODEX_HOME/hooks.json` plus `$CODEX_HOME/config.toml` feature flag, or `~/.codex/...` |
| OpenCode | `$OPENCODE_CONFIG_DIR/plugins/moshi-hooks.ts`, `$XDG_CONFIG_HOME/opencode/plugins/moshi-hooks.ts`, or `~/.config/opencode/plugins/moshi-hooks.ts`; `.opencode/plugins/moshi-hooks.ts` with `--local` |
| Gemini CLI | `~/.gemini/settings.json` |
| Antigravity | `$ANTIGRAVITY_CONFIG_DIR/hooks.json` or `~/.gemini/config/hooks.json` |
| Cursor | `$CURSOR_CONFIG_DIR/hooks.json` or `~/.cursor/hooks.json` |
| Kimi | `$KIMI_CODE_HOME/config.toml` or `~/.kimi-code/config.toml` (`KIMI_SHARE_DIR` remains supported for legacy kimi-cli) |
| Qwen Code | `~/.qwen/settings.json` |
| Qoder CLI | `~/.qoder/settings.json` (or `$QODER_CONFIG_DIR/settings.json`) |
| Factory Droid | `~/.factory/hooks.json` (the legacy `~/.factory/hooks/hooks.json` while only it exists) |
| GitHub Copilot CLI | `~/.copilot/hooks/moshi-hooks.json` (or `$COPILOT_HOME/hooks/`) |
| Amp | `~/.config/amp/plugins/moshi-hooks.ts` (or `$XDG_CONFIG_HOME/amp/plugins/`) |
| Devin CLI | `~/.config/devin/config.json` (`hooks` key) |
| Grok Build | `$GROK_HOME/hooks/moshi-hooks.json` or `~/.grok/hooks/moshi-hooks.json` |
| OMP (Oh My Pi) | `$OMP_CODING_AGENT_DIR/extensions/moshi-hooks.ts`, `$OMP_PROCESSING_AGENT_DIR/extensions/moshi-hooks.ts`, `$PI_CODING_AGENT_DIR/extensions/moshi-hooks.ts`, `$PI_CONFIG_DIR/agent/extensions/moshi-hooks.ts`, `~/.omp/profiles/$OMP_PROFILE/agent/extensions/moshi-hooks.ts`, or `~/.omp/agent/extensions/moshi-hooks.ts` |
| Pi | `$PI_CODING_AGENT_DIR/extensions/moshi-hooks.ts`, `$PI_CONFIG_DIR/agent/extensions/moshi-hooks.ts`, or `~/.pi/agent/extensions/moshi-hooks.ts` |
| OmO | `$OMO_CODING_AGENT_DIR/extensions/moshi-hooks.ts`, `$SENPI_CODING_AGENT_DIR/extensions/moshi-hooks.ts`, or `~/.omo/agent/extensions/moshi-hooks.ts` |
| jcode | `$JCODE_HOME/config.toml` or `~/.jcode/config.toml` (managed block inside `[hooks]`; your own hook commands are kept) |
| Goose | `$GOOSE_PATH_ROOT/.agents/plugins/moshi-hooks/` or `~/.agents/plugins/moshi-hooks/` (`plugin.json`, `hooks/hooks.json`), plus `GOOSE_STATUS_HOOK` in Goose's `config.yaml` when you have not set your own |
| Hermes Agent | `$HERMES_HOME/plugins/moshi-hooks/{plugin.yaml,__init__.py}` or `~/.hermes/plugins/moshi-hooks/...`; installer also enables `moshi-hooks` in the matching `config.yaml` |

Default `install` skips a managed file when the agent's config root is missing, for example `~/.cursor` or `~/.gemini`. Passing `--target` preserves the old create-if-missing behavior for that target.

### Codex background server

Codex 0.157 and later start interactive sessions inside one shared background server (`codex app-server --managed-daemon`, controlled by `features.daemon_auto_start`, on by default). That server runs the hooks and holds every session's transcript, and it keeps the environment of whichever terminal started it. Moshi then attributes every Codex session to that first terminal, so Chat View, replies, and approvals follow the wrong pane.

`moshi-hook install` and `moshi-hook doctor` detect this and, after asking, set `daemon_auto_start = false` under `[features]` in `$CODEX_HOME/config.toml` and stop the running server along with its updater. Codex sessions that were attached to it disconnect; restart them. Turning the feature off alone is not enough while a server is still running, because new Codex sessions keep attaching to it. `moshi-hook uninstall` leaves the setting in place.

To do the same by hand:

```sh
codex features disable daemon_auto_start
codex app-server daemon stop
pkill -f 'app-server daemon pid-update-loop'   # `daemon stop` leaves the updater running
```

### Repairing the OpenCode integration

If Integrations says the OpenCode plugin is missing or outdated (older daemons
say "plugin differs from current installer output"), run
`moshi-hook install --target opencode` **on that host**, then restart OpenCode.
For a project-local installation, run the command in that project with `--local`.
The check compares the entire generated file, including the helper binary path.
A Moshi upgrade, manual edits, or installing/checking with different binary paths
can therefore trigger it. Reinstallation replaces the generated plugin; keep
custom plugins in separate files. The existing Integrations install action also
rewrites the host's global plugin.

The generated plugin has separate V1 `server` and V2 `setup` entrypoints, so
OpenCode 2.x does not need a manually edited plugin. OpenCode 2.x runs sessions
in one shared background service (`opencode serve --service`) that carries the
environment of whichever terminal started it, so the install also writes a TUI
plugin beside it (`plugins/moshi-hooks-tui/tui.js`). It runs inside each
OpenCode TUI and tells Moshi which session that pane is showing; the default
shared service and `opencode --standalone` both work with Chat View and Stop.
The pane follows the TUI that opened a session most recently; a TUI on its
home screen (after `/new`) holds no session until its first prompt. After upgrading moshi-hook, auto-update and `moshi-hook update` refresh an
unmodified OpenCode plugin automatically (customized plugins and manual
`brew upgrade` installs still need `moshi-hook install --target opencode`),
and running OpenCode instances still need a restart (including
`opencode service restart`) so both halves reload. The V2 transcript relay
reads OpenCode's public `session.context` API; history removed from that
context by compaction is not available through this API.

Hermes Agent keeps its conversation history in `$HERMES_HOME/state.db` rather than in per-session transcript files. Chat View reads that database through Moshi's bundled read-only SQLite driver; no separate `sqlite3` command is required.

Kimi's managed install targets the current Kimi Code lifecycle, including native `PermissionRequest` / `PermissionResult`, interruption, failure, and session-end callbacks. Approval hooks are observation-only: Kimi's terminal prompt remains authoritative while Moshi mirrors and can drive that verified prompt.

## Tool-event hooks (opt-in)

`install` does **not** wire `PreToolUse` / `PostToolUse` for Claude or Codex. They fire on every tool call (10–20 per turn) but the inbox row only renders one event at a time, so most users prefer the quieter default of just session start, prompts, approvals, and turn end.

If you want a "Running Bash …" row to appear mid-turn, add the entry by hand. Re-running `moshi-hook install` won't touch user-added entries.

**Claude** — append to `~/.claude/settings.json` under `hooks`:

```json
"PreToolUse": [
  { "hooks": [{ "type": "command", "command": "/opt/homebrew/bin/moshi-hook claude-hook", "async": true }] }
],
"PostToolUse": [
  { "hooks": [{ "type": "command", "command": "/opt/homebrew/bin/moshi-hook claude-hook", "async": true }] }
]
```

**Codex** — append to `~/.codex/hooks.json` under `hooks`:

```json
"PreToolUse": [
  { "hooks": [{ "type": "command", "command": "/opt/homebrew/bin/moshi-hook codex-hook" }] }
],
"PostToolUse": [
  { "hooks": [{ "type": "command", "command": "/opt/homebrew/bin/moshi-hook codex-hook" }] }
]
```

Replace `/opt/homebrew/bin/moshi-hook` with `which moshi-hook` if installed elsewhere. The dispatcher already throttles tool events to one push per 5 s per session.

## Paths

| What | macOS | Linux | Windows groundwork |
|---|---|---|---|
| State + log | `~/Library/Application Support/Moshi/` | `$XDG_STATE_HOME/moshi/` | `%LOCALAPPDATA%\Moshi\` |
| Local IPC | `<state>/moshi-hook.sock` | `$XDG_RUNTIME_DIR/moshi-hook.sock`, or `/tmp/moshi-hook.sock` when the daemon has no `XDG_RUNTIME_DIR`. Hooks and the CLI try their own `$XDG_RUNTIME_DIR`, then `/run/user/<uid>`, then `/tmp`. | `\\.\pipe\moshi-hook` |
| Secrets | Keychain (`app.getmoshi.hook`) by default; `~/.config/moshi/secrets.json` with `--store file` | `<state>/secrets.json` (0600) | `<state>\secrets.json` |

When run via `brew services`, stdout/stderr land at `$(brew --prefix)/var/log/moshi-hook.log`; under the `service install` LaunchAgent they go to `<state>/service.log`. The structured log is always `<state>/hook.log`.

Native Windows is experimental: unsigned preview binaries, a narrower agent matrix, and no graceful
process stop. WSL2 remains the stable layout — run `moshi-hook` and your agents inside the same
distribution. See [windows.md](windows.md) for both layouts and their constraints.
