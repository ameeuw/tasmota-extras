# Agent remote (`agent_remote.tapp`)

A 480x480 Tasmota touch display (built and tested on an ESP32S3-4848S040, ST7701 + GT911, LVGL 9.6)
becomes a remote for Claude Code: permission requests, questions and info cards from your sessions
appear on the screen with large buttons, and the tapped choice goes back to the session. From the idle
screen you can ask a session something ("Decisions for me?", "Status?", ...) and read its answer on a
card; cards are kept in a small inbox. A small bridge on the computer (`bridge/`, Python standard library
only) turns Claude Code hook events into requests for the device and returns the answer as the hook's
output; `bridge/ar.py` lets any script or agent put a card (or a question with choices) on the display.

```
Claude Code --http hook--> bridge (127.0.0.1:8765) --POST /ar--> Tasmota app --LVGL--> screen
            <--hook JSON--                         <--POST /answer (callback) or poll--   tap
ar.py say/ask ---------->  /say
asyncRewake hook (ar.py wait-inquiry) <-- long-poll /inquiry/wait <-- inquiry tapped on the display
```

The bridge never decides on its own: if the device cannot be reached, nobody taps within the wait
time (120 s by default), the request cannot be shown (more than 6 options, multi-select), or the hook
connection closes (you answered in the terminal or pressed Esc), the hook returns `{}` (no decision)
and Claude Code shows its normal terminal prompt.

## Install

1. **Firmware**: the display needs Tasmota with LVGL and touch on an ESP32-S3 with OPI PSRAM; for the
   ESP32-S3-4848S040 build it with the environment in [firmware/](firmware/README.md) (build steps, OTA update
   versus first flash over USB, autoconf).
2. **App**: `apps/pack.sh agent_remote`, upload `apps/dist/agent_remote.tapp` to the file system root
   (Tools > Manage File System), restart. The idle screen then says "Not paired".
3. **Computer**: run the installer (Python 3.9+, standard library only; macOS or Linux):
   ```
   python3 apps/agent_remote/bridge/agent_remote_bridge.py install --device <display IP or host name> --hooks user
   ```
   It creates the config with a token, checks the display, asks you to confirm the pairing **on the touch
   screen** ("Pair with <computer>?", the code must match the one in the terminal), checks that the display
   can reach the computer, installs the bridge as a background service (launchd / systemd user unit), merges
   the Claude Code hooks into `~/.claude/settings.json` (backup first; `--hooks print`, the default, only
   prints them) and offers a test card. Details, options, `status` and `uninstall`: [bridge/README.md](bridge/README.md#install).

## Files

| file | in .tapp | purpose |
|---|---|---|
| `autoexec.be` | yes | entry point; loads `agent_remote.be`, starts the screens 1 s later when LVGL runs |
| `agent_remote.be` | yes | queue, HTTP endpoint `/ar`, token, callback to the bridge, commands, `global.agent_remote` |
| `agent_remote_ui.be` | yes | LVGL screens (idle, request), buttons, backlight dimming |
| `manifest.json` | yes | name/version for Tasmota's Extension Manager |
| `bridge/agent_remote_bridge.py` | no | the bridge (see [bridge/README.md](bridge/README.md)); `install` / `status` / `uninstall` go to `install.py` |
| `bridge/install.py` | no | the installer: config, pairing, callback check, service, hooks |
| `bridge/ar.py` | no | CLI: `say` / `ask` (cards from scripts and agents), `pending`, `inquire`, `wait-inquiry` (the inquiry hook) |
| `bridge/simulate.py` | no | posts realistic hook inputs to the bridge (test without a live session) |
| `bridge/hooks.example.json` | no | the `hooks` block for Claude Code settings |
| `bridge/test_bridge.py` | no | unit tests of the bridge mapping and wait logic |
| `bridge/test_install.py` | no | unit tests of the installer (temporary directories, a fake device on 127.0.0.1) |
| `firmware/` | no | PlatformIO environment, partition table and notes for the ESP32-S3-4848S040 build |
| `test/` | no | host tests of the app (native Berry, mocks of tasmota, webserver, webclient, lv) |

## Manual setup

Without the installer (or on a device without a touch screen, where pairing cannot be confirmed):

1. Upload the app as in step 2 above.
2. On the computer: `python3 bridge/agent_remote_bridge.py --init --device <display>` creates
   `~/.config/agent-remote/config.json` (mode 600) with a new token.
3. Put the token on the device: in the console `ArToken <token>` (16..64 characters; a console command may
   appear in the device log at log level 4), or upload a file `/agent_remote.json` with `{"token": "<token>"}`
   and restart.
4. Run the bridge (`python3 bridge/agent_remote_bridge.py`, or your own launchd/systemd entry) and add the
   hooks block of `bridge/hooks.example.json` to a Claude Code settings file (see [bridge/README.md](bridge/README.md)).

Optional keys in `/agent_remote.json`: `dim_s` (seconds without touch before dimming, default 60,
0 = never), `dim` (dimmed level, default 10), `bright` (normal level, default 100).

### Pairing (what the installer does)

`POST /ar {"op": "pair", "token", "host", "code"}` needs no token. The display shows "Pair with this
computer?" (or "Replace the pairing?" when a token is set) with the computer's name and a short code that the
installer prints too, and the buttons Pair / Reject; it waits 60 s. Only a tap on Pair stores the token, so
nobody else on the LAN can pair or take over silently; a second pairing request while one waits is refused,
so the screen cannot be swapped under your finger. The token travels only in the POST body (like every
request of the bridge): it is not a Tasmota command, so it is not echoed to the console or web log or to
MQTT, and the app never logs or returns it. After a
replacement the old computer's waiting requests and answers are dropped. Plain HTTP on the LAN: anyone who
can read the traffic can read the token, as before.

## Screens

- **Idle**: title, clock, bridge state ("Bridge connected" when the bridge talked to the device
  within 60 s; the bridge sends the session list every 20 s), up to 6 session rows (project name and
  working / needs approval / done / **waiting for you**: a session whose `idle_prompt` notification came
  is highlighted amber until it gets a prompt), and two buttons: **Inbox** (unread counter, blue when
  there are new cards) and **Ask...**. Tapping a session row (or Ask..., which takes the newest
  session) opens the inquiry menu. The backlight dims after `dim_s` s without touch and comes back on a
  touch or a new request; the touch that wakes a dimmed screen opens nothing. If the display is off or
  below `bright` when something must be shown, the app sets `DisplayDimmer <bright>`.
- **Request**: coloured header (PERMISSION orange, QUESTION blue, INFO teal, NOTICE grey) with the
  session's project name, queue position ("1 of 3") and seconds left; a title; for a permission the
  command / file path / URL in a monospace box (unscii 16; longer than 250 characters: trimmed in the
  middle, the full text follows in the body); a scrollable body (permission, question, notice: 1500 bytes;
  info cards: 4000 bytes) scrolled by touch when the text is longer than the box; 1-6
  buttons (1 column up to 3 buttons, 2 side by side, otherwise 2 columns; heights 64/58/52 px; green
  allow, red deny, blue primary, grey neutral). A waiting permission or question is always shown before
  info cards and notices; otherwise oldest first. One that times out or is cancelled disappears. Taps
  within 0.7 s after a request appears are ignored. After a tap a short "Sent: <label>" note appears.
- **Info card**: kind `info`, title + up to 4000 bytes of text, optional choice buttons (up to 5) and
  a **Dismiss** button. When it is dismissed, answered or times out it goes to the inbox (unread if it
  timed out or was cancelled).
- **Inquiry menu**: header "ASK <session>", the canned inquiries the bridge sent (up to 4, e.g.
  Decisions for me?, Status?, What's next?, Summarize), **Pending?** (answered by the bridge from its own
  state: open requests, sessions waiting, queued inquiries, unread cards) and Back. A tap sends
  `{session, inquiry}` to the bridge ("Asked: Status?" note) and returns to the idle screen; the
  answer arrives as an INFO card titled "Answer: <inquiry>".
- **Pairing**: purple PAIRING header, "Pair with this computer?" / "Replace the pairing?", the computer's
  name and the installer's code in the monospace box, Pair (green) / Reject (red), seconds left; shown over
  everything else while it waits (60 s), taps within 0.7 s after it appears are ignored.
- **Inbox**: the last 10 cards (RAM only, newest first, unread marked with a dot), tap one to read it
  again (Back to inbox), Mark all read, Back. Menu, inbox and card view return to the idle screen after
  60 s without touch; a request arriving meanwhile is shown first and you come back where you were.

## HTTP (`/ar` on Tasmota's web server)

All POSTs are JSON (`Content-Type: application/json`, at most 12000 bytes) and must carry the token
**in the body** (`"token"`): Tasmota's web server only collects the `Referer` and `Host` request headers,
so a token header cannot be read on the device. Without a token on the device every POST is refused.

| op | fields | effect |
|---|---|---|
| `show` | `id`, `source`, `kind` (permission/question/info/notice/finished), `title`, `body`, `cmd` (permission: command, path or URL), `options` [{`id`,`label`,`style`}] (0-6; none = one OK button), `dismiss` (info: add Dismiss, default true), `quiet` (nobody waits: no answer kept), `ttl` s (default 120, max 3600), `cb` (`http://...`) | queue the request (same `id` again replaces it in place); at most 8 waiting |
| `cancel` | `id` | drop it (answered elsewhere) |
| `sessions` | `list` [{`id`,`name`,`state`}] (state working/waiting/done/input), optional `inquiries` [{`id`,`label`}], `cb` | session rows, inquiry menu, where inquiries go (missing fields keep the last values) |
| `clear` | | drop every request and unsent answer (not the inbox) |
| `state` | | `{queue, showing, answers, unread, inbox}`: answers not yet delivered (incl. inquiries) |
| `ack` | `ids` | the bridge got these answers |
| `probe` | `cb` (`http://...`) | POST `{id, type: "probe"}` to `cb` now (header `X-Ar-Token`), returns `{code}` (negative: no connection): the installer's callback check |
| `pair` | `token` (the new one), `host`, `code` | **no token needed**: asks on the touch screen (see Pairing). 202 waiting, 200 once this token is the device's token, 403 rejected / expired (for 30 s), 409 another pairing waits / no screen |

Answers: `{id, option, label}` POSTed to `cb` with header `X-Ar-Token` from a timer right after the tap
(blocking webclient, 1.5 s connect timeout, attempts at 0, 1 and 3 s); undelivered answers stay in
`state` for 10 min. An inquiry is sent the same way to the bridge's `cb` as
`{id, option: "inquiry", type: "inquiry", session, inquiry, unread}`.
`GET /ar` is public and returns only `{app, api, version, caps, token_set, pairing}` (`caps`: `pair`, `probe`).
Responses: 200 with the state, 400 bad JSON / unknown op, 403 token missing or wrong, 409 request refused
(reason in `err`).

## Commands

| command | |
|---|---|
| `ArStatus` | state, counters, memory, and what the screen shows, read back from the LVGL objects (`ui`: screen, texts, buttons / tap targets) |
| `ArToken [<value>]` | set the token by hand (16..64 chars, no confirmation; the installer's pairing is preferred); without a value: `set` / `not set` (never the value) |
| `ArDemo [<n>]` | layout gallery, no test mode needed: without a number the next step, `ArDemo 0` ends it. 1 permission + Always, 2 long command, 3-6 question with 2/3/4/6 options, 7 short card, 8 long card with choices, 9 notice, 10 queue of 3, 11-13 idle with 0/1/5 sessions (one waiting for you, 2 unread), 14 inquiry menu, 15 inbox. Demo items are answered nowhere, use their own sessions/inbox, end by themselves 30 s after the last `ArDemo`, and a real request ends the gallery at once (`ArDemo` is refused while one waits) |
| `ArInbox [clear]` | list the inbox (id, source, title, read, length); `clear` empties it |
| `ArTest` | shows a sample permission request (its answer goes nowhere) |
| `ArTestMode 0\|1` | allows `ArTap` (RAM only: off after every restart) |
| `ArTap <n>` | test mode only: sends a click event to tap target n of the screen (`ArStatus` `ui.buttons` / `ui.taps`: request buttons; idle rows, Inbox, Ask; menu entries; inbox rows, Back, Mark all read) |

API: `global.agent_remote` (`api` = 2): `status()`, `show(map)` -> nil or error, `cancel(id)`,
`answer(id, option)`, `current()`, `inquire(session_id, inquiry_id)`.

Memory (device, measured): the app with all screens built uses about 100 KB more PSRAM than version 1
(4986 vs 5084 KB free after start); a full inbox (10 cards of up to 4 KB) about 16 KB more. 20 cycles of
permission + 4000-character card + ask left heap (113 KB) and the Berry heap unchanged.

## Host tests

```
apps/agent_remote/test/run_berry_test.sh             # app + UI with mocks (needs a native berry, see below)
cd apps/agent_remote/bridge && python3 -m unittest   # bridge, ar.py and the installer (fake device, temp dirs)
```

`run_berry_test.sh` needs a native Berry interpreter; none is installed system-wide. It uses `$BERRY`,
else `berry` on PATH; if neither exists it prints how to build one (Tasmota's `lib/libesp32/berry` +
`berry_int64` copied to a directory and built with `make`) and exits 2.

## Updating the app on the device

Do not upload a new `agent_remote.tapp` over the one the device runs: during development such an upload
ended in a device restart with a 0-byte `.tapp` (the next upload worked). Upload it under another name,
swap it, restart (Tasmota console):
`Br import path path.remove("/agent_remote.tapp") path.rename("/agent_remote.new", "/agent_remote.tapp")`, then `Restart 1`.

## Try it: test cases

Before: the bridge runs with the current code, the hooks are in your settings (`install --hooks user`, or
the block of `bridge/hooks.example.json` with the real path of `ar.py`), and the session has finished at least one turn since (or
was started after) the hooks were added, so its inquiry hook runs. `AR=python3 <repo>/apps/agent_remote/bridge/ar.py`.
Each case takes about a minute; "terminal" is the Claude Code session.

1. **Permission, Allow.** Ask the session to run a command it has no rule for (e.g. "run `ls -la /tmp`").
   Display: orange PERMISSION card, title Bash, the command in the dark monospace box, the description
   below, Allow / (Always: ...) / Deny. Tap Allow: "Sent: Allow", idle screen; terminal: the command runs.
2. **Always.** Same with a command that offers a rule (e.g. `pio run ...`): tap "Always: ...". The rule
   appears in the project's `.claude/settings.local.json`; the next such command asks nobody.
3. **Deny.** Tap Deny: terminal shows the denial ("Denied by the user on the agent remote.") and Claude
   reacts to it.
4. **Long command.** Ask for a long one-liner (over 250 characters, e.g. a `find ... -exec ...` chain).
   The box shows start ... end; Up/Down appear; Down shows "Full text:" with the whole command.
5. **Answer in the terminal instead.** While a permission card is shown, answer in the terminal. The card
   disappears within about a second; nothing else happens.
6. **Let it time out.** Leave a permission card for 2 minutes. It disappears; the terminal prompt stays
   and still works.
7. **Question.** Ask: "Use AskUserQuestion to ask me which of 3 colours I want." Blue QUESTION card with
   3 buttons; tap one: the session goes on with that answer. With 2 questions they come one after the other.
   A multi-select question or one with more than 6 options stays in the terminal (nothing on the display).
8. **Two sessions at once.** Make two sessions ask for permission at the same time: header "1 of 2";
   answer the first, the second follows. A permission always comes before info cards waiting on the screen.
9. **Info card from a session.** Tell the session: "Put a 5-line summary of this session on the display
   with `$AR say --title Summary`" (body via stdin or `--body`). Teal INFO card, Dismiss; the session's
   Bash call returns at once. After Dismiss the card is in the Inbox.
10. **Decision from a session.** Tell it: "Ask me on the display whether to commit:
    `$AR ask --title 'Commit?' --body '<what>' --option Commit --option Wait --wait 120`". Tap Wait: the
    Bash call prints `Wait` (exit 0); Dismiss gives exit 3; no tap within `--wait` gives exit 2 and the
    card waits unread in the inbox.
11. **Long text.** In a shell: `seq 1 900 | $AR say --title "Long card"` (about 4000 characters). Scroll
    through it by touch; the last lines are there (text over 4000 bytes ends with "...").
12. **Inbox.** On the idle screen the Inbox button shows "(n new)" in blue. Open it: newest first, unread
    dot; tap a card to read it again, "Back to inbox", "Mark all read", Back. Left alone 60 s, menu and
    inbox go back to the idle screen by themselves.
13. **Inquiry, idle session.** With a session waiting for input, tap its row on the idle screen, then
    "Status?". Display: "Asked: Status?". Terminal: the session wakes by itself (no typing) and answers
    briefly; display: INFO card "Answer: Status?" with that answer (also in the Inbox). Repeat with
    "Decisions for me?": it works again (the hook re-arms at the end of every turn).
14. **Inquiry, busy session.** While the session works on something long (e.g. "run `sleep 90`"), ask it
    "What's next?". Display: NOTICE "Queued for <name>". When its turn ends it is asked; the answer card follows.
15. **Inquiry, you type first.** Ask "Status?" of a busy session (queued), then type a new prompt in the
    terminal before it is asked: the reply to your prompt does not become an "Answer" card (the bridge
    only takes the turn it started itself; the inquiry is asked after that turn).
16. **Pending?** Ask... > Pending?: a card from the bridge listing open requests, sessions waiting for
    you / needing approval / working, queued inquiries and unread cards ("Nothing pending" otherwise).
17. **Session without the hook.** In a session started with `claude --settings '{"disableAllHooks":true}'`
    or before the hooks were added: its inquiry gives a card "Not asked: ... its inquiry hook is not running".
18. **Waiting for you.** Let a session sit idle after a turn: after about 60 s (Claude Code's idle_prompt)
    its row turns amber "waiting for you", with no popup. Type a prompt: the row goes back to "working".
19. **Finished cards (optional).** Set `"stop_enabled": true`, restart the bridge. At the end of a turn
    a teal "Finished" card shows the end of the last message with Done / Continue / Run the tests / Commit.
    Continue: the session goes on with "Continue."; Done: nothing.
20. **Display unplugged.** Unplug the display and trigger a permission: the terminal prompt appears at
    once (bridge log: device unreachable). `$AR say` exits 1 with "device unreachable or refused".
21. **Bridge stopped.** Stop the bridge: hooks fail as non-blocking errors and the terminal asks as
    usual; `$AR say` exits 1 "bridge not reachable"; after 60 s the display says "Bridge: not seen for 1
    min". Start it again: the inquiry hooks reconnect within about 15 s, the next inquiry works.
22. **Gallery.** Tasmota console: `ArDemo` repeatedly steps through all 15 layouts (tap anything: nothing
    is sent); `ArDemo 0` or 30 s without `ArDemo` ends it; a real request ends it at once.
23. **Dimming.** Leave the idle screen 60 s: dims. Touch: full brightness; that first touch opens nothing.
