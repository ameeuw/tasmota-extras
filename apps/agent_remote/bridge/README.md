# Agent remote bridge

`agent_remote_bridge.py` connects Claude Code hooks to the `agent_remote` app on the display.
Python 3 standard library only; one process. `ar.py` is the small CLI next to it.

- `http://127.0.0.1:8765/hook`: every hook event is POSTed here (Claude Code `"type": "http"` hooks);
  the response body is the hook's JSON output. Only bound to localhost.
- `POST http://127.0.0.1:8765/say` (`ar.py say` / `ask`): an info card from any script or agent;
  `{title, body, source, ttl}` returns at once, with `options` (1-5 labels) and `wait` it waits for the tap.
- `POST http://127.0.0.1:8765/inquiry/wait` (`ar.py wait-inquiry`, the inquiry hook): long-poll for an
  inquiry addressed to one session. `POST /inquire {session, inquiry}`: as if tapped on the display.
  `GET /pending`: the "Pending?" text. `GET /health`: bridge state (sessions, armed inquiry hooks).
  `/say`, `/inquire` and `/inquiry/wait` want `Content-Type: application/json` (a web page cannot send
  that to localhost without a CORS preflight, which the bridge does not answer).
- `http://<LAN address>:8766/answer`: the device POSTs the tapped choice or an inquiry (header
  `X-Ar-Token`). Bound to the address that routes to the device (or `callback_host`), not to every interface.
  A `{"type": "probe"}` POST (the installer's check) is answered with 200 and otherwise ignored.

## Install

```
python3 agent_remote_bridge.py install --device <display IP, host name or URL> [--hooks user|project|print]
python3 agent_remote_bridge.py status
python3 agent_remote_bridge.py uninstall [--hooks user|project [--hooks-only]] [--purge]
```

(`install.py install ...` is the same; the bridge only hands these three commands over.) `install` steps:

1. **Config** `~/.config/agent-remote/config.json` (mode 600, directory 700): created with a new token if
   missing; an existing file keeps every key and its token (a token is only generated when it is missing,
   and the installer says so). `device_url` comes from `--device`; without it the existing value is kept,
   or asked for when stdin is a terminal, else the installer stops with a message. `--hook-port` /
   `--callback-port` store other ports.
2. **Display**: `GET /ar` (app, version, `caps`) and `Status 2` (firmware). Without the app it says how to
   upload the `.tapp`.
3. **Pairing**: if the display already accepts the token, nothing happens. Otherwise `POST /ar
   {"op": "pair", token, host, code}`: the display asks "Pair with <host>?" with a 4-digit code that the
   installer prints; tap Pair within 60 s (the installer waits 75 s, `--pair-timeout`). The token is never
   printed and only travels in the POST body. An app without pairing (version 1.1): the installer tells you
   to upload the new `.tapp` or to use `ArToken` by hand.
4. **Callback check**: the display POSTs a probe to `http://<this computer>:<callback_port>/answer` (the
   installer listens there itself, or the running bridge answers). If it cannot get through, taps still
   arrive by polling (about 1 s later) and inquiries with the next heartbeat (up to 20 s); check the firewall.
5. **Service**: macOS: `~/Library/LaunchAgents/local.agent-remote.bridge.plist` (RunAtLoad, KeepAlive,
   ThrottleInterval 10), loaded with `launchctl bootout` + `bootstrap gui/<uid>`; Linux:
   `~/.config/systemd/user/agent-remote-bridge.service`, `systemctl --user daemon-reload / enable / restart`.
   Both run `<python> agent_remote_bridge.py --config <config> --log-file <log>` with absolute paths (the
   Python that runs the installer; on macOS `/usr/bin/python3` instead of the Command Line Tools' internal
   path; `--python` to choose). Log: `~/Library/Logs/agent-remote-bridge.log` or
   `~/.local/state/agent-remote/bridge.log`, rotated at 1 MB with 3 old files; on macOS only crashes go to
   `agent-remote-bridge.stderr.log`. `--verbose-log` adds `-v`. `--no-service` skips this step.
6. **Hooks** (`--hooks`): `print` (default) prints the block with the real path of `ar.py`; `user` merges it
   into `~/.claude/settings.json`, `project` into `./.claude/settings.local.json` (`--settings FILE`: another
   file). The merge keeps every other key and every foreign hook, recognises our entries by the URL
   `http://127.0.0.1:<port>/hook` / the command `ar.py ... wait-inquiry` and updates them in place (new path
   or port), adds missing ones, removes ours from events no longer used; it refuses a file that does not
   parse, writes `<file>.bak-<timestamp>` first and prints a summary and a diff. Running it again changes
   nothing. `uninstall --hooks user|project` removes only our entries (`--hooks-only`: and leaves the service and config).
7. **Self-test**: with the service running it offers a test card (`--self-test`: without asking) and prints
   what to try next (`simulate.py permission`, `ar.py say`).

`status`: config (mode, device, token set or not, never the value), service file and state, bridge health,
the display's `GET /ar`, and how many of our hook entries each settings file has (user, project local,
project shared). `uninstall` stops and removes the service and keeps the config unless `--purge` (which also
removes the logs).

Trying it out or testing without touching the real setup: `--root DIR` stands in for the home directory
(config, settings, service and log paths), `--config`, `--settings`, `--service-dir`, `--log-file` move
single files, `--platform darwin|linux` picks the service type, `--dry-run` writes, starts and sends nothing
but read-only requests. A service file outside the system place (`--root`, `--service-dir`) is written but
never loaded.

## Manual setup

```
python3 agent_remote_bridge.py --init --device <display>   # config file, mode 600, new token
# put the token on the device once (Tasmota console): ArToken <token from the config file>
python3 agent_remote_bridge.py             # run (foreground; -v logs every hook; --log-file F: capped log file)
```

Then add the `hooks` block of [`hooks.example.json`](hooks.example.json) to a Claude Code settings file
(`~/.claude/settings.json` for every project, or a project's `.claude/settings.local.json`), merging it
with existing hooks, and replace `/ABSOLUTE/PATH/TO` with the path of this repository. When the bridge is
not running, the http hooks fail as non-blocking errors and Claude Code goes on as without them; the
inquiry hook keeps retrying quietly in the background.

A second instance for tests next to a running one: a copy of the config (mode 600) with other ports, and
`--config <copy> --no-heartbeat` (it then never replaces the session list on the device).

Try it without a session: `python3 simulate.py permission` (also `edit`, `question`, `questions2`,
`multiselect`, `stop`, `notify`, `notify-perm`, `start`, `prompt`, `end`; `--abort-after 3` closes the
connection as the terminal would when you answer there). The device's own layout gallery: `ArDemo`.

## ar.py

```
ar.py say  --title T [--body B | --body - | stdin] [--source S] [--ttl S]     exit 0 shown, 1 not shown
ar.py ask  --title T [--body B] --option A --option B [--wait 120]           prints the tapped option
                                     exit 0 tapped, 2 no tap in time, 3 dismissed, 1 not shown
ar.py pending                        the "Pending?" text
ar.py inquire --session <id prefix> --inquiry <id>
ar.py wait-inquiry                   the asyncRewake hook (reads the hook input on stdin)
```

`--url` or `$AR_URL` (default `http://127.0.0.1:8765`). `--source` defaults to the name of the current
directory (the project, when a session calls it). A body over 4000 bytes is cut ("..."); text is
reduced to ASCII for the display fonts.

## Config (`~/.config/agent-remote/config.json`)

| key | default | |
|---|---|---|
| `device_url` | (none, required) | the display, e.g. `http://192.0.2.10`; set by `install --device` |
| `token` | (generated) | shared secret, also on the device |
| `hook_port`, `callback_port`, `callback_host` | 8765, 8766, "" | "" = the local address that routes to the device |
| `wait_s` | 120 | permission / question: wait for a tap, then the terminal |
| `stop_enabled` | false | Stop: show the end of the last message as an info card with `stop_replies` |
| `stop_wait_s` | 120 | |
| `stop_replies` | Done / Continue / Run the tests / Commit | `{"label", "reply"}`; `reply: null` lets the session stop |
| `notice_ttl_s` | 30 | notices disappear by themselves |
| `notice_types` | idle_prompt, permission_prompt, elicitation_dialog, agent_needs_input | Notification types shown as a notice (a `permission_prompt` notice is skipped while a permission request is on the screen) |
| `idle_as_notice` | false | `idle_prompt` gives no notice but marks the session "waiting for you"; this wins over `idle_prompt` in `notice_types` unless set to true |
| `info_ttl_s` | 600 | an info card stays on the screen this long, then waits in the device's inbox |
| `ask_wait_s` | 120 | `ar.py ask` without `--wait` |
| `inquiries` | Decisions for me? / Status? / What's next? / Summarize | `{"id", "label", "prompt"}`, the first 4 appear in the menu |
| `inquiry_suffix` | plain text, at most about 600 characters, no tables ... | appended to every inquiry prompt |
| `inquiry_hold_s` | 1800 | an inquiry for a busy session waits this long, then a "Not asked" card |
| `inquiry_answer_s` | 1800 | the session's next Stop within this time is the answer |
| `arm_seen_s` | 60 | a session can be asked if its inquiry hook polled within this time |

Hook timeouts in `hooks.example.json` must be longer than the waits: PermissionRequest 150 s,
AskUserQuestion 600 s (one wait per question), Stop 150 s; the inquiry hook 86400 s (it ends itself
after 23 h, see below).

## Mapping

| hook event | on the device | hook output |
|---|---|---|
| `PermissionRequest` | PERMISSION: tool, command / file path / URL in the command box, description; Allow, "Always: <rule>" (when `permission_suggestions` has an `addRules`/allow entry), Deny | `hookSpecificOutput.decision.behavior` allow / deny (+ `updatedPermissions` = that suggestion for Always, `message` for Deny) |
| `PreToolUse` `AskUserQuestion` | QUESTION per question, one after the other; one button per option | `permissionDecision: "allow"` + `updatedInput` = original input + `answers` {question: label} |
| `Stop` after an inquiry was handed to the session | INFO "Answer: <inquiry>" with `last_assistant_message` (first 4000 bytes) | `{}` |
| `Stop` (only with `stop_enabled`) | INFO "Finished": end of `last_assistant_message`, canned replies | `decision: "block"` + `reason` (the reply), or `{}` for Done |
| `Notification` `idle_prompt` | no card: the session row shows "waiting for you" until the next prompt | `{}` at once |
| `Notification` (other `notice_types`) | NOTICE with OK, disappears after `notice_ttl_s` | `{}` at once |
| `SessionStart`, `UserPromptSubmit`, `SessionEnd` (and all of the above) | session list on the idle screen | `{}` |

`{}` (no decision, terminal prompt) whenever: the device is unreachable or refuses the request, no
tap within the wait, the hook connection closes first (the bridge then cancels the request on the
device), `PermissionRequest` for `AskUserQuestion` / `ExitPlanMode`, a question with more than 6
options or with `multiSelect`. Text is reduced to ASCII for the display fonts.

## Inquiries: how a tap on the display reaches a running session

Mechanism: a `command` hook with `"asyncRewake": true` on `SessionStart` and `Stop` runs
`ar.py wait-inquiry`. It reads the hook input (session id, cwd) on stdin and long-polls the bridge
(`/inquiry/wait`, 25 s rounds). When the owner taps an inquiry for that session, the bridge hands the
prompt to that hook, which prints it on stderr and exits 2: Claude Code wakes the session with the text
as a system reminder. The session answers; its `Stop` hook (http, already there) carries
`last_assistant_message`, which the bridge shows as "Answer: <inquiry>". The same `Stop` starts a new
`wait-inquiry`, so the session can be asked again. The prompt starts with `[agent-remote inquiry <id>]`,
says it comes from the display and asks for a short plain-text answer (`inquiry_suffix`).

- Idle session (finished its turn, waiting for input): the inquiry goes to its hook at once.
- Busy session (working, or waiting for an approval): the inquiry waits in the bridge (NOTICE "Queued
  for <name>") until the session's next `Stop`, then goes to the hook that `Stop` started. Dropped with a
  "Not asked" card after `inquiry_hold_s`. The bridge never interrupts a running turn.
- One hook per session: each new hook writes its start time to `$TMPDIR/agent-remote-<uid>/arm-<session>`
  and the bridge keeps only the newest one; older ones exit 0 without output. They also exit 0 on
  `SessionEnd`, after `--max-s` (82800 s, below the 86400 s hook timeout), and keep retrying every 15 s
  while the bridge is down. No flag is needed at session start; hooks added to a settings file are picked
  up by running sessions, which get armed at their next `Stop`.
- A session without a running hook (`arm_seen_s`) gets no inquiry; the display shows why.
- If the owner types a prompt while an inquiry is out (more than 5 s after the hand-over), the bridge
  stops waiting for the answer: the next `Stop` then answers the owner's prompt, not the inquiry.

What the Claude Code documentation says (code.claude.com/docs/en/hooks.md, checked 2026-12-22):
- documented: `asyncRewake` "runs in the background and wakes Claude on exit code 2. The hook's stderr,
  or stdout if stderr is empty, is shown to Claude as a system reminder"; "An asyncRewake hook that exits
  with code 2 wakes an idle session immediately"; Claude Code "still enforces timeout on a hook you run
  with asyncRewake" (default 600 s for command hooks); "Each execution creates a separate background
  process"; Stop input has `last_assistant_message` ("the text content of Claude's final response");
  hook edits in settings files "are normally picked up automatically by the file watcher".
- inferred, not stated in the docs: that a `timeout` as large as 86400 s is accepted (no maximum is
  documented); that a rewake turn ends with a normal `Stop` hook carrying the answer; how a rewake
  behaves if the session became busy in the moment between hand-over and exit (the bridge only hands
  inquiries to idle sessions, so this is a short race); whether the rewake turn fires `UserPromptSubmit`
  (handled either way); that background hooks end with the session.
- not used: cross-session messaging (`CLAUDE_CODE_MESSAGING_SOCKET`): the docs say scripts and hooks may
  post to it and document the auth line, but not the format of the message line; channels: research
  preview, needs a flag per session. Nothing undocumented on the wire is relied on.

## Tests

`python3 -m unittest` in this folder: `test_bridge.py` (mapping, waits, inquiries, `/say`, real HTTP handlers
with `ar.py` as a subprocess incl. a simulated asyncRewake hook, log rotation, probe) and `test_install.py`
(config creation and keeping, hooks merge, service file contents for macOS and Linux, display steps against a
fake device, whole `install` / `status` / `uninstall` runs under `--root`). No real device, nothing loaded
into launchd or systemd, no network beyond 127.0.0.1.
