# Changelog

## 0.1.0

The first public preview: source, and an unnotarized zip for Apple silicon.

- **The panel.** ⇧⌘Space shows a floating Markdown editor over any app, including full-screen ones, without taking that app out of the front. Esc hides it. The draft, caret, scroll position and window frame come back as you left them, across relaunches too.
- **Send.** ⌘↵ pastes the draft where your cursor was and puts your clipboard back; ⇧⌘↵ also presses Return. ⌘Z right after brings the draft back. The paste is confirmed by the target app, not by a guessed delay.
- **Markdown.** Live, light styling with the Markdown characters left visible. A format bar over the selection, list continuation, and keys for bold, italic, code, links, headings, lists, quotes and code blocks.
- **Screenshots and files.** Pasted or dropped images and files become chips, sent as file paths an agent can open.
- **Notes.** ⌘S saves the draft as a plain `.md` file with Finder tags, in `~/Documents/Munja` or any folder. ⌘P finds notes by name, folder or `#tag`; ⇧↵ puts a copy of one in the draft. Munja keeps only what you save.
- **The `munja` command.** Coding agents save notes and find them under the same rules as ⌘S. `munja setup` installs the command and a skill for Claude Code, Codex and Antigravity.
- **Handoffs.** An agent writes one with `munja handoff`; it shows in ⌘P for a day, then goes to the Trash unless you keep it with ⌘S.
- **Agents in Rex.** ⌘J, from any app, lists the agents running in Rex with live status, on this Mac and on the other Macs in your Rex host list. ↵ goes to one, ⇥ switches Rex from one to the next with the list kept up, ⌘↵ sends to it, ⌥↵ marks several and ⌘↵ sends to all of them. Recent is the threads you went to, and typing leans toward the ones you go to often. A send goes only into a running agent, never into one that is asking you something, and is never reported as failed when it may have arrived.
- **Usage limits.** ⌘U shows what is left of each Claude, Codex and Antigravity subscription window and when it resets, read from the installed clients without a model call.
- **Looks.** Classic, Glass (Liquid Glass on macOS 26) and Card, switched with ⌘⌥T; all-monospace with ⌘⌥M.
- **Latency HUD.** ⌘⌥L shows keystroke, summon and send timings; the same intervals are signposts for Instruments.

Known limits: not notarized; run only on macOS 26 on Apple silicon; no settings window (the summon key and notes folder are set with `defaults`); no launch-at-login switch; jumping to a thread on another Mac from ⌘J has only been exercised by tests.
