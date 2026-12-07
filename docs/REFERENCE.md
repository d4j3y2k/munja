# Munja reference

Everything Munja does, key by key, and how it does it. For what Munja is and how to install it, read the [README](../README.md).

A floating Markdown writing panel for macOS. Swift + AppKit, TextKit 2 editor, no dependencies. Munja itself talks only to Rex servers: the one on this Mac over its socket, and the ones in your Rex host list over your tailnet. ⌘U runs Claude Code, Codex and Antigravity, which ask their own services.

## Run it from source

```sh
app/run.sh          # build (release), bundle, sign, relaunch
app/run.sh --dev    # same, plus the debug control socket used by app/munjactl
```

It also builds the `munja` command into `app/build/bin/munja` (see [Agents](#agents-the-munja-command)). The app lands in `app/build/Munja.app`, signed with the Apple Development identity in the login keychain (or the one named in `MUNJA_SIGN_IDENTITY`) and the fixed bundle ID `com.davidkim.munja`, so the Accessibility permission survives rebuilds. With no such identity it is signed ad hoc, and macOS asks for Accessibility again after each rebuild. It runs as an accessory app: no Dock icon. To stop it: `pkill -x Munja`.

`scripts/package.sh` builds the release zip instead: no control socket, nothing relaunched (see [RELEASING.md](RELEASING.md)). Paths below are from the repository's top folder.

## Where your data is

`~/Library/Application Support/Munja/`

| File | What |
|---|---|
| `draft.md` | the current draft, exactly as typed |
| `state.json` | caret/selection, scroll anchor, window frame, visibility, HUD and font settings, the note the draft is, the notes you've saved or opened (so ⌘P finds those kept outside the Munja folder), and the Rex threads you went to lately (for ⌘J's Recent; the last 50) |

Munja keeps nothing else on its own: not the prompts you send (your terminal and the chat apps keep that history), not drafts you clear, not the usage limits ⌘U reads (those stay in memory). What you want to keep, you save as a note (⌘S). Handoffs agents leave for your next session sit in the Munja folder's hidden `.handoffs/` for a day (see [Handoffs](#handoffs)). Notes you save are plain `.md` files wherever you put them: `~/Documents/Munja/` (and its subfolders) by default, or any folder on your Mac. To use another Munja folder: `defaults write com.davidkim.munja NotesFolder ~/Notes`, then relaunch.

Saves are coalesced (written ~1 s after you stop typing, never mid-burst), written atomically on a background queue, and flushed on hide and quit.

## Shortcuts

| Key | |
|---|---|
| ⇧⌘Space | show and focus / focus / hide |
| ⌘↵ | send: paste the draft where your cursor was (in Rex: into the thread Rex shows), without pressing Return |
| ⌘J, from any app | go to an agent running in Rex, on this Mac or another of yours: Rex switches to it, and ⌘↵ goes there. With Munja hidden, ⌘J brings it up straight into the list (esc puts it away again). ⇥ switches Rex to a thread and keeps the list up, ⇥ again goes on to the next one, as ⌘⇥ goes through apps. ⌥↵ marks threads, and ⌘↵ sends the draft to all of them at once (see [Sending to an agent in Rex](#sending-to-an-agent-in-rex-j)) |
| ⌘S | save the draft as a note (the save sheet); once it is a note, save now |
| ⇧⌘S | rename, move or retag the note |
| ⌘P | find what you saved, by name, folder or #tag: ↵ opens a note, ⇧↵ puts a copy in the draft, ⌘⌫ moves it to the Trash (see [Finding things](#finding-things-p)) |
| ⌘N | new draft (a note keeps its text; anything else, ⌘Z brings back) |
| ⌘U | where your Claude, Codex and Antigravity subscription limits stand: percent left and when each resets. ⌘R refreshes, esc or ⌘U goes back to the draft (see [Usage limits](#usage-limits-u)) |
| ⇧⌘↵ | send and submit: the same, then Return, so it goes straight into the chat |
| ⌘Z right after a send | bring the sent draft back |
| ⌘V with a screenshot, an image or Finder files on the clipboard | attach them (each shows as a chip) |
| drop files or an image on Munja | attach them where you drop |
| click a chip | preview, with Show in Finder |
| select text | the format bar appears over it (after the mouse comes up, or once a keyboard selection settles; not for ⌘A) |
| ⌘B, ⌘I, ⇧⌘X, ⌘E | `**bold**`, `*italic*`, `~~strike~~`, `` `code` `` around the selection (again to unwrap); ⌘E on several lines makes a code block. With nothing selected, ⌘B starts bold; at the end of the bold text ⌘B again steps out past the closing `**` (typing `**` there does the same), taking any space you typed just before it along, so `**what **` becomes `**what** `; elsewhere inside bold it unbolds that span |
| ⌘K | link: `[text](url)` with the URL from the clipboard if it holds one, else the caret waits in `()`; on a selected URL, `[](url)`; on a link's text, unlink |
| ⌘1, ⌘2, ⌘3 | heading 1–3 on the line(s), again to remove |
| ⇧⌘8, ⇧⌘7, ⇧⌘9 | bulleted list, numbered list, checklist on the selected lines, again to remove |
| ⇧⌘. | quote the selected lines (`> `), again to unquote |
| ⇧⌘E | fence the selected lines as a code block; inside one, take the fences away |
| Enter in a list | next item (`-`, `1.`, `- [ ]`, `>`); Enter on an empty item ends the list |
| Tab, ⇧Tab | indent, outdent the line(s) by two spaces |
| ⌘⌥M | all-monospace on/off |
| ⌘⌥T | next look (Classic, Glass, Card) |
| ⌘⌥⇧S | load the 5,000-line stress document (⌘Z puts your draft back) |
| Esc, ⌘W | hide. Esc hides Munja whenever it's on screen, even after you've clicked into another app, so that Esc never reaches a terminal and interrupts an agent. With Munja hidden, Esc goes through as usual |
| ⌘⌥L | latency HUD |
| drag the top edge or the footer (the pointer is an open hand there), or ⌘-drag anywhere | move |
| any edge or corner | resize (min 260 × 160) |

To use a different summon key: `defaults write com.davidkim.munja Hotkey "ctrl+opt+p"` (modifiers `ctrl`, `opt`, `shift`, `cmd`; a letter, `space`, `` ` `` or `return`), then relaunch Munja.

⌘J works from any app, so while Munja runs no other app gets ⌘J (Finder's View Options, "Jump to Selection" in Safari and Xcode). To use another key for it: `defaults write com.davidkim.munja SessionsHotkey "ctrl+opt+j"`, written the same way; to turn it off: `defaults write com.davidkim.munja SessionsHotkey off`. Then relaunch Munja. Either way ⌘J still opens the list while you're in Munja. `defaults delete com.davidkim.munja SessionsHotkey` goes back to ⌘J.

## Notes (⌘S)

⌘S opens the save sheet over the draft: no system dialog.

- **Name**: taken from the first line with words in it, Markdown markers dropped. If that name is taken in the folder, the sheet says so and saves as `Name 2`.
- **Folder**: type to search. It looks through every folder in the Munja folder, your project folders (two levels under `~/Developer`, `~/Projects`, `~/Code` and the like) and the places you saved to recently. Matches are real ones: a folder's name, a prefix, a substring, initials (`kcb` for `kite-club-backend`) or two pieces that each start a word (`devmun` for `~/Developer/munja`). What you type that isn't there yet is offered as **New folder** in the Munja folder (`ideas/later` makes `later` inside `ideas`); it is created when you save. A path starting with `~/` or `/` goes anywhere on disk and completes like a shell: ⇥ completes into the folder, ⇥ again moves on.
- **Tags**: words with spaces between, saved as Finder tags. A tag with a space in it goes in quotes: `ideas "To Read" later` is three tags. ⇥ completes a tag you've used before and adds the quotes when it needs them, so `"to r` ⇥ gives `"To Read"`. (Commas separate tags too; a leading `#` is dropped.) Tags are stored by macOS beside the file, never in its text, so ⌘↵ sends exactly what you wrote and files in other projects don't change. Finder's sidebar lists every note with a tag, wherever it is.
- ↵ saves from any field, ⇥ and ⇧⇥ move between fields, ↑↓ move through suggestions, esc backs out (in the folder field, the first esc only drops what you typed). A short panel grows while the sheet is open and goes back afterwards.

From then on **the draft is that note**: the footer names it (`ideas › Save feature ideas`) and every edit is saved into the file too, written the same way as the draft (a second after you stop typing, on hide and on quit), through a replacement file so its tags and creation date stay. ⌘S saves at once; ⇧⌘S renames, moves or retags it (moving keeps the file, it doesn't copy it).

The draft stops being the note, and the note keeps what it had, when you:

- send it (⌘↵, ⇧⌘↵): the editor clears for the next prompt,
- open something else with ⌘P (the note's last edits are written into it first),
- start over: ⌘N, or select everything and type, paste or delete over it,
- or another app changed the file while you had edits here: Munja keeps both (the file has theirs, the draft has yours, and ⌘S saves yours as a new note).

If another app changed the note while Munja was hidden and there's nothing new in Munja, its new text loads when you summon Munja. If the note was moved or renamed in Finder, Munja follows it. The first save asks for access to your Documents folder (macOS asks once).

## Finding things (⌘P)

⌘P opens a search over the draft, in the style of Spotlight: type, ↑↓, ↵. It finds only what you saved:

- **Notes**: every `.md` file in the Munja folder and its subfolders, plus notes you've saved or opened anywhere else. A row shows the note's name, its folder (`Munja › prompts`), the agent that made it if one did (`· codex`) and its tags, quietly.
- **Handoffs** agents left in the last day (below).
- **Folders and tags**, to narrow things down.
- **Actions**: New draft, Save as note (or rename, and show in Finder, once the draft is a note), open the Munja folder, next look, monospace, the latency HUD, the stress document.

With nothing typed it shows Handoffs (the newest three, if there are any), Recent (the notes you saved, opened or changed last), Folders and the actions.

What you can type:

| Type | |
|---|---|
| a few letters | names and folders, matched the way the save sheet matches folders (prefix, word starts, initials); words in a note's opening lines match too, ranked lower. Every word must match |
| `#` | every tag, most used first |
| `#to` | tags starting `to`, to complete with ⇥ or ↵; notes with such a tag below |
| `#prompt review` | notes tagged `prompt` that match `review`. Several tags: notes with all of them. A tag with a space: `#"To Read"` |
| `ideas/` or ⇥ on a folder | go into the folder: its folders, then its notes, newest first. Typing searches inside it, all the way down. ⌫ on an empty field, or esc, goes back up |
| `~/` or `/` | a path anywhere on disk, completing like a shell (folders, `.md`, `.markdown` and `.txt` files) |

On a note:

- **↵ opens it**: the draft becomes that note, linked exactly as after a save, so edits save into it and the footer names it. The caret starts at the top. If the draft was another note, its last edits are written into it first. If the draft had unsaved text, opening is one undo step: ⌘Z lets go of the note (it keeps what it had) and brings that text back.
- **⇧↵ (or ⇧-click) uses a copy**: the note's text goes into the draft at the caret, and the note stays as it was. This is for prompts you reuse: tag them (`prompt`, say), find them with `#prompt`, ⇧↵, adjust, ⌘↵. ⌘Z takes the copy back out.
- **⌘⌫ deletes it**: the note (or handoff) goes to the Trash, its row goes at once and the one below takes the highlight. ⌘Z puts it back where it was, the last one first, while ⌘P is open; after that, Finder's Trash still has it. If it was the draft's note, its last edits go in first and the draft keeps its text; ⌘Z makes the draft that note again (unless the draft has been replaced since). Folders aren't deleted here: use Finder.
- Pictures in the note (and files in Munja's `attachments/`) come back as chips.

On a folder ↵ goes in; on a tag it takes the tag. ⌘↵ is the same as ↵ (⇧⌘↵ as ⇧↵), ⇥ completes, esc backs out one step at a time (clear the field, leave the folder, close), ⌘P closes. ⌘N and ⌘S work from the picker too. A short panel grows while it's open and goes back afterwards.

The index is built off the main thread (when Munja starts and again on every ⌘P; files whose dates haven't changed aren't read again), so ⌘P opens at once and the list fills in place. A search runs over one flat table of bytes: with 2,000 notes in 374 folders, a keystroke's search and redraw takes 1.2 ms at the median and 2.9 ms at worst, and shows on the next refresh or the one after (measured on the Mac Munja was written on; `⌘P search` and `⌘P key → frame` in the HUD).

## Handoffs

A handoff is what an agent writes to pass its work to your next session: where things stand, what's decided, what's next. It isn't a note. When you ask an agent for one, it runs `munja handoff` (the skill tells it to), and the handoff lands in the Munja folder's hidden `.handoffs/`, out of your folders and notes.

- **Tagged for you**: every handoff has the Finder tags `handoff` and its project's name (the git folder the agent was in), so `#handoff` in ⌘P lists them all, newest first, and `#munja` finds that project's. A row says which agent left it and how long ago.
- **⇧↵ puts a copy in the draft**, to send to a new session. ↵ opens it like a note (edits save into it).
- **A day long**: a handoff more than a day old goes to the Trash the next time ⌘P looks (not while it's the draft). ⌘⌫ on its row sends it there sooner.
- **Keep one** (a handoff prompt you'll reuse): open it and press ⌘S. The sheet moves it into a folder of yours as a regular note, without the `handoff` tag.
- An agent can also pick one up itself: "pick up the Munja handoff" runs `munja handoffs --latest`, the newest one for its project.

## Agents: the `munja` command

Agents (Claude Code, Codex, Antigravity) save notes into Munja and find the ones there with the `munja` command, so a note an agent saves is exactly like one saved with ⌘S. The app and the command share one copy of the rules: where notes live, names, Finder tags and safe writes (`app/Sources/MunjaCore`).

`munja setup` (run it once by its full path: `/Applications/Munja.app/Contents/Helpers/munja setup` for the packaged app, `app/build/bin/munja setup` for a source build) links it into `~/.local/bin` and installs a skill stub for each agent that's installed (`~/.claude/skills/munja`, `~/.codex/skills/munja`, `~/.gemini/config/skills/munja`). Each stub just runs `munja guide`, which prints the rules, the commands, and the folders and tags that exist now, so the agents follow the installed version and see your current folders and tags. `munja setup --remove` takes it all out again.

| Command | |
|---|---|
| `munja save --name N [--folder F] [--tag T]... [--from AGENT] [FILE]` | a new note, text from FILE or stdin; prints where it went |
| `munja list [--folder F] [--tag T]... [--json]` | every note, newest first: path, folder, tags, modified, who made it |
| `munja read <name or path>` | print a note |
| `munja folders`, `munja tags` | what exists, with counts |
| `munja draft [--json]` | your current Munja draft, read only (`draft.md`, up to a second behind) |
| `munja handoff --name N [--from AGENT] [--project P] [FILE]` | a handoff, tagged `handoff` and the project (`--project`, or the git folder it's run in) |
| `munja handoffs [--latest] [--project P] [--json]` | the last day's handoffs, newest first; `--latest` prints the newest one's text for this project |
| `munja setup [--remove]` | link the command into `~/.local/bin` and install the agents' skill stubs, or take them out |
| `munja version` | the version, the same as the app's |

The rules, in the command as well as the guide:

- **Only when you ask.** The guide tells agents to save (or write a handoff) only when you ask in that conversation, never on their own.
- **New notes only, only in the Munja folder.** `munja` never edits, moves or deletes a note, and never writes Munja's own files. A taken name becomes `Name 2`. Two agents saving the same name at once get two notes: the file is written beside the folder first and renamed in exclusively, with its tags already on it. The same text saved again under the same name returns the existing note.
- **Your folders and tags.** A folder or tag that doesn't exist yet is refused (with the list of ones that do) unless the agent passes `--new-folder` or `--new-tag`, which the guide allows only when you named it. Case doesn't matter: `--tag PROMPT` uses your `prompt`.
- **A name is required**: it's the file name and what ⌘P matches first.
- **Who made it** (`--from codex`; Claude Code is detected) is kept in an extended attribute beside the file, `com.davidkim.munja.source`, like its tags: not in the text, not a tag. Munja keeps it when it saves the note. `munja list` and ⌘P show it.
- **Permission denied** (a sandbox, or macOS asking about Documents) is reported with what to do, and the note isn't saved anywhere else. Codex's `workspace-write` sandbox needs the Munja folder as a writable root in `~/.codex/config.toml`:

  ```toml
  [sandbox_workspace_write]
  writable_roots = ["/Users/you/Documents/Munja"]
  ```

`MUNJA_NOTES_FOLDER` and `MUNJA_DATA_FOLDER` point the command at another notes folder and data folder (tests).

## Usage limits (⌘U)

⌘U shows, over the draft, where your subscriptions stand: one column each for **Claude**, **Codex** and **Antigravity** (the columns stack when the panel is narrow). It's the information [Spleen](https://github.com/d4j3y2k/spleen)'s ⌘U shows, read the same way, drawn in Munja's look.

- **Each window is a row**: the 5-hour limit, the weekly limit, and the ones for a model (`Weekly limit · Sonnet`). Antigravity's are grouped under its model groups (Gemini models, Claude and GPT models). A row says the percent **left**, shows it as a bar, and says when the window resets: the date and time, and how long that is from now (`Tue, Dec 8 at 10:00 PM`, `in 2 d 3 h`; with room, `resets Tue, Dec 8 …`; in a narrow column, whichever is nearer to hand: `resets in 2 h 58 min` or the date).
- **Nearly used up** (20% left or less) is the one thing in the accent color: the number and the bar.
- **It opens at once** on what it read last time, and asks each client again in the background; each column changes when its answer comes (as measured: Codex about 1 s, Claude 2 to 5 s, Antigravity 2 to 3 s; more when the Mac is busy with agents). Under each name: `checked 6:02 PM`, and `checking…` while it's being asked. A first check shows faint rows where the real ones will be.
- **⌘R** asks again (a provider already being asked isn't asked twice). **Esc** or **⌘U** goes back to the draft, exactly as it was. ⌘U works from ⌘J and ⌘P too, and ⌘J and ⌘P from it. The keyboard never leaves Munja. A short panel grows while it's open and goes back afterwards.
- **Problems are a couple of words** where the rows would be: `Not installed`, `Signed out`, `No subscription limits` (an API key, say), `Couldn’t reach`, `Too slow` (no answer in 20 s), `Needs an update`. If a refresh fails, the last reading stays, with its time and the problem: `checked 5:53 PM · couldn’t reach`. A window whose reset has passed with nothing newer read is dimmed: `was 12% left`.

How it reads, all of it taken from Spleen (`app/Sources/Munja/Usage`, each file says which Spleen commit):

- **Claude**: a headless Claude Code (`claude -p` with stream-json) that loads no settings, hooks, MCP servers or tools and saves no session, asked for `get_usage` and nothing else. Without `skip_behaviors` that request would scan your local transcripts, so it is only sent to a Claude Code that says it honours the flag (the `get_usage_detached_v1` capability, or a version that was inspected); any other version shows `Needs an update`.
- **Codex**: `codex app-server` (the Codex app's own, else the `codex` command), `account/read` and `account/rateLimits/read` on one short connection.
- **Antigravity**: `agy --print /usage`.
- **No model calls**: none of these sends a prompt or uses any of the limits it reads.
- **Bounded**: each helper gets 20 seconds (Spleen gives 8; a Mac busy with agents needs more) and 1 MB of output, runs in an empty folder of Munja's own (`~/Library/Caches/com.davidkim.munja/usage-helper`), in its own process group, with no login shell, and is stopped and reaped when its answer is in, when you close the view, and when Munja quits. One at a time per provider.
- **Only while it's open**: nothing is read at launch, on a timer, or while the view is closed. While it's open, a timer only moves the countdowns.
- **Nothing kept**: the readings live in memory until Munja quits; nothing is written to disk. Who is signed in is never shown, logged or stored (it's compared, as a hash in memory, only to drop a reading when the account changes).

`swift test` (in `app/`) runs the readers' tests, ported from Spleen with invented values, and draws the view offscreen in every look (and `RexTests`: the ⌘J sends, its names and its Recent, against a stand-in Rex server): `MUNJA_USAGE_RENDERS=/some/folder swift test --filter UsageRenderTests` writes the PNGs. `MUNJA_USAGE_LIVE=1 swift test --filter UsageLiveTests` reads the real clients once and prints the windows and how long each took.

## Markdown

Styling is light and live: headings get weight (sizes stay close to body text), `**bold**`, `*italic*`, `` `code` ``, links, lists, tasks, quotes, `~~strike~~` and fenced code blocks (monospace on a quiet background). The Markdown characters stay visible, dimmed, because the text goes to terminals as plain text: only attributes change, never the characters.

Formatting only ever types or removes Markdown characters, through the same path as typing, so each command is one ⌘Z and the text you send is still plain Markdown. Line formats keep the caret on the same words; across several lines, blank lines are left alone and numbering restarts at 1 for each indent level.

It is incremental: an edit restyles only the paragraphs it touched, then keeps going only while the code-fence state handed to the next paragraph differs from before (opening a fence restyles what follows, once). Styling runs in the text storage's edit cycle, before layout, so a keystroke is laid out once.

## Screenshots and files

Paste a screenshot (⌃⇧⌘4 puts one on the clipboard), an image copied from anywhere, or files copied in Finder, or drop files and images on the panel. Each becomes a chip in the text: a thumbnail or file icon and a name (images show their pixel size). Click a chip for a preview. Backspace deletes it, ⌘Z brings it back, and Tab, ⌘B and list continuation carry it along like any character.

When the draft leaves Munja (send, `draft.md`, a note, copy), each chip is written out as its file's absolute path, escaped the way a terminal escapes a dropped file (`Application\ Support`), so Claude Code and Codex read it as a file to open:

```
Why is this off-centre? /Users/you/Library/Application\ Support/Munja/attachments/image-2026-12-04-115547.png
```

- Pasted or dropped image data is saved in `~/Library/Application Support/Munja/attachments/` (PNG and JPEG as they are; TIFF and HEIC become PNG). The file name is chosen at once and written off the main thread; a send waits up to 1.5 s for writes still in progress.
- Files are referenced where they are, except those in temporary folders (a screenshot thumbnail, files promised by Photos or a browser), which are copied into `attachments/` first.
- Copied text with an image inside it, or a link with an image, still pastes as text.
- While Munja is open, clicking into Finder doesn't retarget ⌘↵ (you went there to fetch a file). After a drop from another app, the target goes back to the app you were writing for, and Munja takes the keyboard again.
- `state.json` lists the chips' files, so the chips come back after a relaunch. A note opened with ⌘P gets its pictures back as chips from the paths in its text.

## Send (⌘↵)

The footer shows the target: the app you were in when you summoned Munja (click into another app while Munja is open and it follows). ⌘↵:

1. takes a copy of your clipboard (every item and type; it was already captured in the background when you summoned Munja),
2. puts the draft on the clipboard as a lazy item marked `org.nspasteboard.TransientType` (clipboard managers skip it) and current-host-only (it stays off Universal Clipboard),
3. hides Munja, so keyboard focus goes back to the target, and posts ⌘V through the system event stream (the HID tap), as if typed,
4. waits for the target to read the draft. The read calls back into Munja, so this is measured, not a guessed delay. Apps may read more than once per ⌘V and only the first read is visible, so Munja then makes one Accessibility request to the target; the target answers only once it has finished handling ⌘V,
5. puts your clipboard back (unless you copied something new in the meantime) and clears the editor as one undoable step.

⌘↵ never posts Return: the text lands in the prompt unsubmitted. Terminals that use bracketed paste (Claude Code, Codex, zsh) take multi-line text as one paste.

## Send and submit (⇧⌘↵)

The same send, then Return. Three guards keep the Return from going wrong:

- **No leftover modifiers.** ⇧ (or ⌥, ⌃) still held from the shortcut would turn the paste into ⇧⌘V, so ⌘V waits until they are up. Return must go out with no modifier held, because ⇧Return is a newline in Claude Code, not a submit. Munja reads the keys just before posting ⌘V: once it has posted ⌘V, macOS reports ⌘ as held until your next real key event (measured), so that later reading can't be trusted. If nothing was held then, Return follows the paste directly; if ⌘ was still down, Munja waits for its release (up to 2 s, then it pastes without submitting).
- **After the paste, not during it.** Return follows the measured end of the paste (step 4 above), plus a 60 ms pause (`SubmitDelayMs`) for programs that tell pastes from typing by timing.
- **Same app.** If another app has come to the front by then, Return is not pressed.

If Return was skipped, the footer says why the next time you open Munja.

`app/Tests/submit-target.swift` is a stand-in target for checking it without touching a real app: a background process with no windows that logs the keys it is sent. `app/munjactl 'submitprobe <pid> <text>'` (dev builds) sends and submits to it directly by pid.

If the target never reads the draft (Munja asks whether the target is idle after 2 s, and gives up after 8 s), the draft stays in Munja, your clipboard is put back, and the footer says so the next time you open it.

Sending needs the Accessibility permission (System Settings › Privacy & Security › Accessibility › Munja), granted once. The first ⌘↵ without it opens the system prompt and keeps the draft.

`app/Tests/send-e2e.sh` checks it end to end: it opens a new Rex window on a scratch session running `app/Tests/paste-echo.py` (a bracketed-paste byte logger), sends a multi-line draft and compares the bytes.

## Sending to an agent in Rex (⌘J)

**⌘↵ goes where your cursor is.** When that's Rex, it goes into the thread Rex shows now: Munja asks the Rex app for its current session (an Apple event, as Spleen does; macOS asks you once to let Munja control Rex), then takes that session's active tab and the pane focused in it. It asks again whenever Munja takes the keyboard (the footer names the thread and says what its agent is doing: `→ Release notes · working · notes-calm-ridge`) and again right before each send, so moving to another thread in Rex, by hand or with ⌘J, moves ⌘↵ with you. Asking takes about 25 ms. The thread can be on another Mac (see [Your other Macs](#your-other-macs)). If Rex says it shows a session on a server Munja doesn't follow, ⌘↵ pastes into Rex as into any app. If Rex doesn't say which thread it's on (the app can't be asked or doesn't answer within a second, or its server doesn't answer in 2 s or gives an error), nothing is sent or pasted: the footer says `Couldn't send: Rex didn't say which thread it's on. Your text is still here`. A paste there would go wherever the keyboard is by then (⌘V is posted as if typed, to the frontmost app, not to Rex by name).

⌘J lists the agents running in Rex, on this Mac and on your other Macs: every Claude Code, Codex and Antigravity. Each row has the thread's name, the agent and its project, and what it's doing: working, done (finished, not looked at yet), ready, or waiting on you (asks permission, has a question).

**⌘J works from any app.** It's a system-wide key (a second one beside the summon key; [how to change it or turn it off](#shortcuts)):

- **Munja hidden**: it comes up as for the summon key (⌘↵'s target is the app you were in) and opens straight into the list, the keyboard in its field. **Esc there puts Munja away again**, back where you were (with something typed, the first esc clears it, as always). ↵, ⌘↵, ⇧⌘↵, ⇥ and ⌘1–⌘5 do what they do in the list anyway; after ↵ Munja stays, on the draft, for the message. After ⇥, esc puts Munja away and leaves Rex on the thread you went to.
- **Munja on screen**: ⌘J opens the list, or closes it if it's open, as it always did in the panel (and esc then closes only the list). If another app had the keyboard, Munja takes it and the list is open.

**The names are the ones Rex's sidebar shows.** A tab you renamed in Rex (Rename Tab) is called that, whatever the agent in it calls its conversation: `storefront orches`, not `Checkout page orchestrator`. Any other tab has the agent's own title for the conversation (Claude Code names it as it goes; Codex's `task | folder` without the folder), else the pane's label if it has one, else the project. Where a tab you renamed holds several agents, each is `tab › its own name`. Rex's rule, read from its sidebar: a tab's own name if it has one, else the title of what runs in it (a tab nobody named has a label made from its ID, `Window 1a2b3c4d`, which Rex doesn't show and Munja doesn't either). A rename in Rex changes the row and the footer as you make it. Typing in ⌘J matches the tab's name and the agent's title both, so the old name still finds it.

**The list is live.** Munja keeps one connection to the Rex server for as long as it runs, on a thread of its own. It reads everything once (8 sessions and 47 panes in about 100 ms, as measured), then follows the server's events, so ⌘J opens on what's there now with nothing to wait for, and a row changes in place while it's open: a status shows within 10 ms of the agent reporting it (3 to 8 ms, measured from Rex's own timestamp for the report). The footer's status for the thread ⌘↵ goes to changes the same way, in the accent color when the agent wants you (done, asks permission, has a question).

- What it follows: an agent's status (`program_status_changed`, `program_status_removed`), its title (`title_changed`: Claude Code renames the conversation as it goes), an agent starting or quitting (`process_changed`, `child_exited`), tabs and panes opening, closing or being renamed, and a session's active tab or focused pane changing (`session_view_changed`, then that session's view is read again; `block_closed`), and sessions appearing, closing, moving or being renamed (`session_created`, `session_destroyed`, `session_moved`, `session_label_changed`). Panes' own events only come with `session.attach_all` and `event_scope: "all"`.
- A burst of events makes one new list, at most one about every 100 ms, and only when something in it changed. Events that can't change it are passed over without being parsed: other clients coming and going (each `rex` command an agent runs is one), and a working agent's title when only its spinner turned.
- The main thread only ever receives a finished list, so typing never waits on Rex, however slow Rex is.
- If Rex restarts or drops the connection, Munja connects again: at once, then after 0.5 s, doubling to 30 s (summoning Munja or opening ⌘J tries right away). With a server that won't send events, it asks for the whole list instead, as it used to, every 2 s while ⌘J is open.
- If the server says it dropped an event (`event_dropped`: one too large to send), Munja connects and reads everything again at once. The rows stay as they are until the new list is in: no error, no wait.
- Everything asked of a server has a time limit as a whole, not only on each read: 2 s for a send or a question to this Mac's server, 3 s on the connections Munja keeps and to another Mac (a call takes 3 to 40 ms; reading 46 panes took 1.1 s with this Mac very busy). So a server that keeps sending events but never answers is given up on in that time, like one that says nothing. ⌘↵ while a send is still on its way sends nothing more and says `Still sending to “Audit”`.
- The connection stays open while Munja is hidden, so the list and the footer are right the moment you summon it. Hidden, the thread reads what has arrived four times a second instead of waking for each event. Measured over 30 s with Munja hidden and Rex busy (8 sessions, 47 panes, the server sending 30 events a second): 0.08% of one core and 8 wakeups a second, against 0.02% and under 1 with no connection at all. Reading each event as it comes, as it does while the panel is on screen: 0.2% and 27.

- **Recent** comes first: the thread Rex shows (✓, where ⌘↵ goes now), then **the threads you went to**, the latest first, five rows in all. **⌘1–⌘5** pick them. A thread you never went to isn't there, whatever its agent reports (it's under its session): workers an orchestrator started fill the list of what's busy, and they aren't the ones you talk to. Recent is worked out once when ⌘J opens, so the rows and their numbers hold still while it's open. See [Which threads you went to](#which-threads-you-went-to).
- Below, every agent under its session, in Rex's sidebar order: this Mac's sessions, then each other Mac's (`atlas-quiet-fern · iMac`). **⌘↑ ⌘↓** jump to the previous or next session, as in Rex's Quickstep; ↑↓ go row by row. Typing filters by name, session, agent, project or Mac (`imac`), and the first five matches get ⌘1–⌘5. The order is how well the words match (the start of the thread's name best, then the start of any word, then inside a word, then initials), leaning toward the threads you go to: one you went to just now gets 15 points on top of its match (a match is 20 to 100 a word), one you keep going back to up to 30, one from yesterday 10, one from a week ago almost nothing. Visits add up and halve every day; coming back within a minute isn't another one. The thread Rex shows gets nothing extra, since you're in it already. The lean is worked out when ⌘J opens, and equally good matches stay in Rex's sidebar order, so nothing swaps rows, or their numbers, under your fingers.
- **↵ goes there**: the Rex app on this Mac switches to the agent's session and tab, with its pane focused, and the keyboard stays in the draft, so ⌘↵ goes there. It's Rex's own "Go to Session" action (`client.perform` → `session.select`, after `session.focus_block`), which Rex takes from outside only while **Remote Control** is on in its settings; it takes about 10 ms. Rex on your other Macs, connected to the same server, stays where it is. If Rex can't go there, the footer says why, and ⌘↵ keeps following what Rex shows. While Rex is on its way (a thread on another Mac can take a few seconds), the pick is what the footer names and where ⌘↵ goes, for exactly as long as that takes and half a second more; then Rex is asked what it shows, as after any move.
- **⇥ shows it in Rex and keeps ⌘J up**, so you can look at the thread in Rex and go on to another, as ⌘⇥ goes through apps. If Rex is there already (⌘J opens on the thread Rex shows), ⇥ goes to the next row's thread instead, so ⇥ ⇥ ⇥ goes down the list, round from the bottom to the top; **⇧⇥** goes up. ↑↓ or typing first picks where ⇥ goes. The rows hold still meanwhile: the thread Rex showed when ⌘J opened stays first in Recent, and the ✓ moves to where Rex is. Esc closes ⌘J and leaves Rex there; ↵ goes back to the draft, and ⌘↵ sends there. A thread you only pass with ⇥ isn't a visit; one Rex stays on for 2 s is (see [Which threads you went to](#which-threads-you-went-to)). The list floats over Rex: move it or make it smaller to see more of the thread.
- **⌘↵ on a row** goes there and sends the draft; **⇧⌘↵** also submits it.
- **Only the row you chose.** If the thread the highlight is on leaves the list (its agent quit, its Mac went quiet), the highlight moves to the row that took its place, and ↵, ⌘↵, ⇧⌘↵ and ⇥ do nothing with that row: `That thread just left the list`. Move the highlight (or click a row) and they work again; if the thread comes back, the highlight goes back to it.
- **⌥↵ or ⌘-click marks threads, and ⌘↵ then sends to all of them** (see [One message to several threads](#one-message-to-several-threads)).
- After a send to Rex the draft clears and Munja goes, as after a paste, so your next click in Rex lands. ⌘Z brings the draft back.

Munja talks to the Rex server directly over its socket (`rex.control.v1`, documented by the server at `/llms.txt`), with no `rex` command in between. The draft goes in as one bracketed paste: a line break is a new line in the prompt, never an early send, and control characters are dropped so nothing in the text can end the paste or press keys. Then, for ⇧⌘↵, a Return. No focus change, no clipboard, and the session can be in the background.

Guards:

- **Only into a program at its prompt**: the pane's program must have bracketed paste on (an agent at its prompt, or a shell). If the agent has quit and nothing there takes a paste, nothing is sent.
- **From ⌘J, only into a running agent.** A thread picked in ⌘J (a row, or the marked ones) isn't one you're looking at, and its agent may have quit since: its last status (`done`) stays on the pane, and the shell left there takes a paste too, and would run the draft as commands on Return. So a send chosen in ⌘J goes in only if the pane's foreground process is an agent: one Munja knows by name (Claude Code, Codex, Antigravity), or the very process that reported the pane's status (Rex records which; a Claude Code run under node, say). Otherwise: `its agent isn't running there any more`. The plain ⌘↵ into the thread Rex shows still goes into a shell: you can see that pane.
- **Not into an agent waiting on you**: a permission or a question (Claude Code's folder-trust question counts). A paste or a Return could answer it, so nothing is sent until you've answered it in Rex. Any of the pane's status records counts, not only the agent's own: an agent can sit at its prompt while something it started is asking.
- **Return into an agent only when it has told Rex where it is.** An agent that hasn't reported a status yet may be showing a prompt of its own, so ⇧⌘↵ pastes without Return and says why. A shell takes Return as typed. (Codex 0.172 opened with an update prompt that a Return accepted; Codex 0.174 reports from launch.)
- **What Rex doesn't say counts against sending.** If Rex gives no answer about what the pane's program is doing, nothing is sent (`Rex didn't say what it's doing`); if it gives none about what runs there, the draft is pasted and Return isn't pressed (from ⌘J, nothing is sent).
- **A send that may have arrived isn't offered again.** Once the paste has gone out, a failure (Rex's answer didn't come in time) doesn't mean it didn't arrive: the footer says `“Audit” may have it: Rex didn't say it arrived: look there before sending it again`, not that your text is only still here. The draft stays.
- If the pane or its session is gone, the footer says so and the draft stays.

### Which threads you went to

Going to a thread is one of:

- **Rex showing it for 2 seconds or more while Rex is the app you're in.** A thread you only passed on the way to another doesn't count, and neither does a tab an agent opened while you were in another app, until you're back in Rex with it still in front.
- **Picking it in ⌘J** (↵, ⌘1–⌘5), which takes Rex there. ⇥ counts only as the first case: the thread Rex stays on for 2 s, not the ones passed.
- **Sending to it** (⌘↵, ⇧⌘↵, or as one of the marked threads).

An agent working, finishing or asking something is not a visit. Threads on your other Macs count like this Mac's (a visit is kept by its Mac and its pane). `state.json` keeps the last 50.

How Munja knows where you are, without asking anything on a timer:

- **Which session Rex's window is on.** No Rex server knows that, and Rex sends nothing when it changes. But the title of Rex's window is `tab - session`, and macOS Accessibility (which Munja has, for ⌘↵) reports when a window's title changes, whether or not Rex is in front. Munja observes that (`app/Sources/Munja/Send/RexWatch.swift`, on a thread of its own, so a busy Rex never holds up typing), reads the title at most four times a second, and only when it's different but for an agent's spinner asks the Rex app which session it shows: the same Apple event ⌘↵ uses, about 25 ms.
- **Which pane in that session.** The session's active tab and the pane focused in it, which Munja already follows from the server's events. So going to another tab with the same name, or to another pane in a tab, is seen too, and nothing more is asked.
- Each time ⌘↵'s target is checked (Munja takes the keyboard, or you send), the answer is used here as well.
- With Munja on screen, the footer now follows you to another thread as you go, not only when Munja next takes the keyboard.

Nothing changes, nothing runs: no timer asks Rex anything, in front or not. Measured over 30 s with Munja hidden, Rex behind another app and this Mac's server sending about 40 events a second (four runs): 0.08 to 0.13% of a core and 8 wakeups a second, with not one title notification from Rex in that time. That's what the connection to the server alone cost before (it's read four times a second). With Rex in front it hasn't been measured over 30 s yet; two moves between threads there brought 11 title notifications, 9 readings of the title and 2 Apple events in all.

If Munja can't ask Rex (no Automation permission yet; this never brings up the system's question by itself) or has no Accessibility permission, Recent has what your picks and sends recorded.

### One message to several threads

In ⌘J, **⌥↵ marks the highlighted thread, or unmarks it; ⌘-click marks or unmarks a row** (on a ⌘J row ⌘-click doesn't move the panel). A marked row has a short bar in the accent color at its left edge (on its Recent row and under its session alike). While any thread is marked the footer says so, `3 marked   ⌘↵ send to all   ⇧⌘↵ submit to all`, and ⌘↵ means the marked threads, not the highlighted row.

- **⌘↵ sends the draft to every marked thread; ⇧⌘↵ also submits it in each.** Rex doesn't move, and neither does where a plain ⌘↵ goes afterwards.
- **Each thread gets it as a single send would**, with the same guards (below): a thread asking your permission or a question is refused, and Return is pressed only in an agent that has told Rex where it is.
- **The Macs are sent to at the same time**, each on a thread of its own, none of them the main thread. One Mac's threads go one after another (this Mac's over a connection each, another Mac's over the one already open), so each gets that server's whole time limit. A Mac that doesn't answer fails the rest of its threads at once, not after 3 s more for each. Measured with five threads on three Macs (three here, one on an iMac, one on a MacBook Air): all five had it, submitted, 40 to 60 ms after ⌘↵; a thread here takes 3 to 25 ms, one on another Mac 25 to 40 ms. With the iMac gone quiet, the thread here had it in 10 ms and the iMac's two were given up on after 3 s.
- **All arrived**: the draft clears and Munja goes, as after any send. The next summon says `Sent to 3: Audit, Release notes, Build (iMac) · ⌘Z brings it back`, and ⌘Z does.
- **Some didn't**: Munja, ⌘J and the draft stay, the threads that got it are unmarked, and the footer says which didn't and why: `Sent to 2 of 3 · Audit is asking your permission: answer it in Rex first`. Only the failed ones are still marked, so ⌘↵ again tries just those. A thread that may have it (the paste went out, and its server didn't say it arrived) isn't one of them: it's unmarked and named, `Sent to 2 of 3 · Audit may have it: Rex didn't say it arrived: look there before sending it again`, so a second ⌘↵ can't type it there twice. (With several failures each is named with its reason, without the advice; threads on a Mac that isn't answering are named together.) If none got it: `Couldn't send to any of the 3 · … · Your text is still here`. If ⇧⌘↵ couldn't press Return in one: `Sent to 3, submitted in 2 · Audit hasn't told Rex it's at its prompt yet, so press Return there`.
- **Marks last for one visit to ⌘J.** Closing ⌘J drops them, however it closes (esc, ↵ to go there, ⌘J, ⌘P, hiding Munja), and opening it always starts with none: a mark never becomes where ⌘↵ goes later. Typing to filter keeps them, so you can type, mark, type something else and mark more; the footer's count includes marked threads the filter hides. A marked thread whose agent quits, or whose Mac goes quiet, stays marked too (`3 marked (1 not listed now)`) and fails when sent to (`its agent isn't running there any more`: nothing goes into the shell it left), so what ⌘↵ means only ever changes when you change it.
- **⇧⌘A marks every thread the typed words show** (type `worker`, ⇧⌘A, ⌘↵); again, with all of them marked, it unmarks them. With nothing typed it marks nothing and says to type first: every agent on every Mac is too many for one key. ⌘A is still the field's own select-all.

### Your other Macs

⌘J also lists the agents on your other Macs, and ⌘↵, ⇧⌘↵ and the jump work on them as on this one.

- **Which Macs.** The servers in this Mac's Rex host list (`hosts.list`, what `rex hosts` prints), each at its first `https://` address; a host with only an ssh address is left out. The list is read at launch and again when ⌘J opens, at most once a minute. A server already followed (the same `host_id` at another address, or this Mac's own) is followed once.
- **One connection each.** Munja connects to `wss://HOST/api/control` (`rex.control.v1`, TLS, Network.framework), where being on your tailnet is the whole identity: no token. Each Mac gets a thread and a connection of its own, kept for as long as Munja runs and followed exactly as this Mac's server is, so its statuses, titles and tabs change in place too. Opening one takes 100 to 300 ms and reading its sessions about 100 ms, all off the main thread: ⌘J opens on what's known, and a slow or sleeping Mac never holds up the list or your typing.
- **What ⌘J shows.** A session's header names its Mac (`atlas-quiet-fern · iMac`), and so does a Recent row or a match (`atlas-quiet-fern · iMac · Claude Code`). The name is what that Mac's own Rex app calls itself there ("Alex’s iMac": `iMac`), else the host's label. A status shows about 5 to 25 ms after the agent reports it (measured to an iMac and a MacBook Air on the same tailnet).
- **A Mac that can't be reached adds nothing**: no rows and no error. Munja tries again after 0.5 s, doubling to 30 s, and at once when ⌘J opens or this Mac wakes. Opening ⌘J (and waking) also asks each connected Mac something small: one that doesn't answer in 2 s is taken as gone and its rows leave. A Mac that falls asleep is otherwise noticed within about 35 s (TCP keepalive).
- **⌘↵ follows a thread on another Mac.** The Rex app says which session it shows; if that session is one of another Mac's, that Mac's server is asked for its active tab and focused pane (one round trip, about 10 ms), again right before each send. The footer puts the Mac first: `→ iMac › Audit · working · atlas-quiet-fern`.
- **The send** goes over the connection that's already open, with the same guards: the three checks in one round trip, then the paste, then Return for ⇧⌘↵. Measured to an iMac and a MacBook Air: the send takes 15 to 40 ms after the 10 ms above, so the text lands some 30 to 50 ms after ⌘↵ (now and then 100 ms or more, with this Mac very busy during the test). If the Mac isn't answering, ⌘↵ fails within 3 s, says so (`iMac isn't answering`) and keeps the draft; the next ⌘↵ tries the connection again first. If it went quiet after the paste was already on its way, the message says to look there before sending again.
- **The jump** (↵ on a row) asks the pane's own server: `session.focus_block`, then `client.perform` → `session.select` on this Mac's Rex app, which is one of that server's clients. It's found there by its Tailscale device if the server knows it, else (the app connected over ssh) by the label it has on this Mac's own server. Not yet tried for real against another Mac: tests only log what would be asked.
- **Cost while hidden** (30 s, this Mac's server sending 40 events a second): 0.10% of a core and 9 wakeups a second with both other Macs connected and quiet, the same as with neither connected. An agent working on another Mac (8 title changes a second) adds about 0.2% and 10 wakeups a second: the network stack wakes for each packet, though Munja's own thread still reads only four times a second.

## How latency is measured

All timestamps are on the same clock (seconds since boot, `CACurrentMediaTime`).

- **key handler**: time inside `NSTextView.keyDown` (input method, edit, styling).
- **key → commit**: the key event's own timestamp (`NSEvent.timestamp`, set when the keypress entered the system) to the end of the run-loop turn that laid out, drew and committed the change. A run-loop observer ordered after Core Animation's commit observer stamps it.
- **key → frame**: event timestamp to the first display refresh at or after that commit, read from a `CADisplayLink` on the panel's screen. It assumes the window server shows a commit on the next refresh, so it's a lower bound; the 240 fps slow-mo test is the ground truth.
- **summon → frame**: the ⇧⌘Space hotkey event's timestamp (`GetEventTime`) to the first refresh after the panel is ordered in, key, and the editor is first responder.
- **hide → gone**: Esc/⇧⌘Space event timestamp to the first refresh after `orderOut`.
- **send → target**: the ⌘↵ event timestamp to the moment the target app reads the draft off the clipboard.
- **drag / resize frame**: app-side time for each run-loop turn that handled a move or live-resize step (event dispatch, relayout, draw, commit). The window server does the moving itself.
- **⌘P search**: one keystroke in the ⌘P field, from reading the query to the list laid out (search, rows, layout). The debug log has the split for each search.
- **⌘P key → frame**: that key event's timestamp to the first refresh after the list showed it.

The HUD shows last, p50, p95, max and n over the last 1,024 samples. Work that must fit a frame is green under 8.3 ms (one 120 Hz frame). The same intervals are `os_signpost`s (subsystem `com.davidkim.munja`, category `Latency`) for Instruments.
