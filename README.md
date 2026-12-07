# Munja

A floating draft panel for macOS, for writing to coding agents.

Press **⇧⌘Space** and Munja appears over whatever you are doing, with the caret ready. Write the prompt in a real editor: Markdown, several paragraphs, pasted logs, screenshots. Press **⌘↵** and the text lands where your cursor was, usually the prompt of Claude Code, Codex or Antigravity in a terminal. It is pasted, not submitted: the prompt is still yours to read and send. **⇧⌘↵** pastes and presses Return.

It is also a small notes app. **⌘S** saves the draft as a plain `.md` file with Finder tags, and **⌘P** finds what you saved, so a prompt you reuse is two keys away.

With [Rex](#rex), the terminal the agents run in, Munja does more: **⌘J** lists every agent running in Rex, on this Mac and your other Macs, says what each is doing, takes you to one, and sends one draft to several at once.

> **Status: a preview.** Munja is built and used every day on one Mac running macOS 26. The packaged app is not notarized, and it has not been tried on earlier macOS versions or on other people's setups.

## What it does

- **Summon, write, send.** The panel is created once and kept, so summoning only shows it and your first keystroke lands in it. It floats over full-screen apps and does not take the app you were in out of the front, which is what makes the paste land. Esc hides it; the draft, caret and window are as you left them.
- **Markdown, lightly.** Headings, bold, italic, code, lists, quotes and fenced blocks are styled as you type. The Markdown characters stay visible, dimmed, because the text goes to a terminal as plain text. What you send is byte for byte what you typed.
- **Screenshots and files.** Paste or drop an image or a file and it becomes a chip in the text. When the draft is sent, each chip is written out as the file's path, the way a terminal writes a dropped file, so the agent opens it.
- **Notes.** ⌘S saves the draft into `~/Documents/Munja` (or any folder), named from its first line, with Finder tags. ⌘P searches names, folders and `#tags`; ↵ opens a note, ⇧↵ puts a copy in the draft. Munja keeps only what you save: no history of sent prompts.
- **Handoffs.** Ask an agent for a handoff and it writes one with the `munja` command. It shows in ⌘P for a day, ready to put in the next session's prompt, then goes to the Trash.
- **Agents in Rex.** ⌘J, from any app, lists the Claude Code, Codex and Antigravity sessions running in Rex with their live status: working, done, ready, or waiting on you. ↵ takes Rex there. ⇥ switches Rex to one and keeps the list up, to go on to the next, as ⌘⇥ goes through apps. ⌘↵ sends the draft there. ⌥↵ marks several, and ⌘↵ then sends to all of them.
- **Usage limits.** ⌘U shows how much of each Claude, Codex and Antigravity subscription window is left and when it resets.
- **Speed, measured.** ⌘⌥L shows a latency HUD: keystroke to frame, summon to frame, send to target. Nothing slow runs while you type.

## Main keys

| Key | |
|---|---|
| ⇧⌘Space | show Munja, focus it, or hide it |
| ⌘↵ | send: paste the draft where your cursor was, without pressing Return |
| ⇧⌘↵ | send and submit: the same, then Return |
| ⌘Z right after a send | bring the sent draft back |
| ⌘J, from any app | the agents running in Rex: go to one, or send to one or several |
| ⌘S, ⇧⌘S | save the draft as a note; rename, move or retag it |
| ⌘P | find a note, a folder, a tag or a handoff |
| ⌘N | new draft |
| ⌘U | subscription usage limits |
| ⌘B, ⌘I, ⌘E, ⌘K | bold, italic, code, link |
| Esc | hide |

Every key, and how each feature works, is in the [reference](docs/REFERENCE.md). To change the summon key: `defaults write com.davidkim.munja Hotkey "ctrl+opt+p"`, then relaunch. ⌘J is taken from every other app while Munja runs; the reference says [how to move it or turn it off](docs/REFERENCE.md#shortcuts).

## Requirements

- **macOS 14 or later.** That is the deployment target. Munja has only been run on macOS 26; earlier versions are untested. The Glass look uses Liquid Glass on macOS 26.
- **An Apple silicon Mac.** The preview zip is arm64 only. There is no Intel build, and none has been tried.
- **To build from source:** Xcode 26 or later with the macOS 26 SDK, selected as the active developer toolchain. Packaging also needs Python 3. There are no third-party package dependencies.
- **Rex is optional.** Without it, ⌘↵ pastes into whatever app you were in, and ⌘J has nothing to list.
- **The agents are optional.** ⌘U shows `Not installed` for a client that isn't there.

## Install

### Download the preview

The [Releases page](https://github.com/d4j3y2k/munja/releases) has `Munja-0.1.0-macos-arm64-preview.zip` and its `.sha256`. Expand the zip, move **Munja.app** into `/Applications` (or `~/Applications`) and open it. A packaged app needs no Xcode.

Files labeled **preview** are developer previews, not notarized downloads. **A notarized download is not available yet.** macOS may block a preview after download; the alternative is to build from source. Nothing in the zip removes quarantine or changes Gatekeeper.

For a preview you trust, Apple documents [per-app opening options](https://support.apple.com/en-us/102445).

To check the download against its sidecar, in the folder that holds both files: `shasum -a 256 -c Munja-0.1.0-macos-arm64-preview.zip.sha256`. A checksum detects changes relative to that sidecar; it is not publisher authentication.

Munja has no Dock icon and shows no window when it starts. Press ⇧⌘Space. To stop it: `pkill -x Munja`. To start it at login, add it yourself in System Settings › General › Login Items.

A preview is signed ad hoc, so its signature changes with every build: after you replace the app with a newer preview, macOS asks for its permissions again.

### Build from source

```sh
git clone https://github.com/d4j3y2k/munja.git
cd munja
app/run.sh
```

`run.sh` builds in release mode, wraps the result in `app/build/Munja.app`, signs it, quits a running Munja and starts the new one. It also builds the `munja` command into `app/build/bin/munja`.

It signs with the Apple Development identity in your login keychain if there is one, or the identity named in `MUNJA_SIGN_IDENTITY`. A stable identity keeps the Accessibility permission across rebuilds. With no identity it signs ad hoc, and macOS asks for Accessibility again after each rebuild. Signing is not notarization.

To run the tests: `cd app && swift test`. To build the release zip: `scripts/package.sh` (see [releasing](docs/RELEASING.md)).

## Permissions

Munja works as an editor and a notes app with no permissions. macOS asks for these when a feature first needs them:

| Permission | When it's asked | What Munja does with it |
|---|---|---|
| **Accessibility** | the first ⌘↵ | Posts ⌘V to the app you were in (and Return, for ⇧⌘↵), asks that app one question afterwards to learn that it took the paste, and watches for the title of Rex's window changing, so ⌘J's Recent knows which thread you went to. It reads nothing else from other apps. |
| **Automation: Rex** | the first time you summon Munja with Rex open | Asks the Rex app which session its window shows (one Apple event), so ⌘↵ goes into that thread. |
| **Documents folder** | the first ⌘S | Notes are saved in `~/Documents/Munja` by default. |

Without Accessibility, ⌘↵ keeps the draft and opens the system prompt. Without Automation, ⌘↵ into Rex says it can't tell which thread Rex shows and sends nothing; pasting into other apps still works.

## What it reads and runs

Munja has no account, no telemetry and no update check. It makes no network connection of its own except to the Rex servers named below.

- **Your clipboard.** A send goes through the clipboard: Munja takes a copy of what was on it when you summon Munja, puts the draft there for the paste (marked so clipboard managers and Universal Clipboard skip it), and puts your clipboard back afterwards.
- **The Rex server on this Mac**, over its socket, `~/Library/Application Support/rex/server.sock` (or the one `REX_SERVER` names). Munja keeps one connection open while it runs, reads the list of sessions, tabs and panes, and follows the server's events: agents' statuses and titles, which programs run in which pane. It reads no terminal output. A send to an agent in Rex is written to its pane through this connection as one bracketed paste.
- **Rex servers on your other Macs.** For each host in this Mac's Rex host list that has an `https://` address, Munja opens `wss://HOST/api/control` and follows it the same way. These are the addresses Rex already uses, on your Tailscale network; Munja sends no token, because the server accepts a device on your tailnet as you. With no other hosts in Rex, nothing is contacted.
- **The usage readers**, only while ⌘U is open. Each runs a client you have installed, with your existing sign-in, and asks it for your usage: `claude -p` in a mode that loads no settings, hooks, tools or MCP servers and saves no session; `codex app-server` for two account reads; `agy --print /usage`. None of them sends a prompt or makes a model call. Each gets 20 seconds and is stopped when the view closes. The readings stay in memory; who is signed in is never shown or stored.
- **The notes folder**, `~/Documents/Munja` and its subfolders, and any other folder you save a note into. ⌘P reads the `.md` files there and their Finder tags. The save sheet's folder search also lists the names of your project folders two levels under `~/Developer`, `~/Projects`, `~/Code` and the like.
- **Its own files**: the draft and window state in `~/Library/Application Support/Munja/`, pasted images in its `attachments/` folder, settings in the `com.davidkim.munja` defaults domain, and an empty working folder for the usage readers in `~/Library/Caches/com.davidkim.munja/`.

The [reference](docs/REFERENCE.md) says exactly what is asked of Rex and of each client, and what is measured.

## Rex

Rex is a terminal multiplexer whose sessions, tabs and panes live on a server, so the same sessions are reachable from several Macs. Munja reads that server to know which agents are running and what state each is in. Munja is an independent project and is not affiliated with Rex.

For ↵ in ⌘J to switch Rex to a thread, **Remote Control** must be on in Rex's settings. Sending needs nothing switched on. The guards on a send (never into an agent that is asking you a question, Return only into an agent that has reported where it is) are in [Sending to an agent in Rex](docs/REFERENCE.md#sending-to-an-agent-in-rex-j).

## The `munja` command and its skill

Coding agents save notes into Munja and find the ones there with the `munja` command, so a note an agent saves is exactly like one you saved with ⌘S. The command is inside the app; a source build also has it at `app/build/bin/munja`. Run its setup once:

```sh
/Applications/Munja.app/Contents/Helpers/munja setup
```

Setup links the command into `~/.local/bin/munja` and installs a small skill for each agent you have: `~/.claude/skills/munja`, `~/.codex/skills/munja` and `~/.gemini/config/skills/munja`. Each skill is a stub that tells the agent to run `munja guide`, which prints the rules, the commands, and your current folders and tags. If you move the app, run setup again.

```sh
munja save --name "Code review" --folder prompts --tag prompt < note.md
munja list --tag prompt
munja read "Code review"
munja draft                 # what you're writing in Munja now, read only
munja handoff --name "Release work" < handoff.md
munja handoffs --latest
munja version
```

The command only creates new notes, only inside the Munja folder. It never edits, moves or deletes one, and the guide tells agents to save only when you ask. [More in the reference](docs/REFERENCE.md#agents-the-munja-command).

## Uninstall

```sh
munja setup --remove        # the ~/.local/bin link and the agents' skills
pkill -x Munja
rm -rf /Applications/Munja.app
rm -rf ~/Library/Application\ Support/Munja ~/Library/Caches/com.davidkim.munja
defaults delete com.davidkim.munja
tccutil reset Accessibility com.davidkim.munja
tccutil reset AppleEvents com.davidkim.munja
```

Remove Munja from Login Items if you added it. Your notes in `~/Documents/Munja` are ordinary files and are left alone: keep them or delete them yourself.

## Project layout

- `app/Sources/Munja`: the app. AppKit and TextKit 2, no SwiftUI in the panel, no third-party code.
- `app/Sources/MunjaCore`: what the app and the command share: where notes live, names, tags and safe writes.
- `app/Sources/munja-cli`: the `munja` command.
- `app/Tests`: `swift test`, against a stand-in Rex server and invented usage data.
- `scripts/`: packaging.
- `docs/`: the [reference](docs/REFERENCE.md) and [how releases are made](docs/RELEASING.md). What changed in each version is in the [changelog](CHANGELOG.md).

If you fork this and change the bundle identifier (`com.davidkim.munja`: in `app/run.sh`, `scripts/package.sh`, `scripts/validate-package.py` and the Swift sources), expect to grant the permissions again: a grant belongs to the identifier and the signature together.

## License

[MIT](LICENSE). Product names identify the applications Munja works with and belong to their owners; see [third-party notices](THIRD_PARTY_NOTICES.md). Munja is an independent project.
