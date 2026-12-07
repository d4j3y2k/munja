# Security

Munja is preview software. It has no account, no telemetry and no update check. Read [what it reads and runs](README.md#what-it-reads-and-runs) and [permissions](README.md#permissions) before you install it.

Report vulnerabilities privately through this repository’s **Security → Report a vulnerability** feature. Do not post drafts, notes, session or host names, live screenshots, or exploitable details in public issues. Use invented examples and redact machine paths and identifiers.

What to keep in mind about the design:

- **Sending types into a terminal.** ⌘↵ pastes your draft into the app you were in, through the clipboard and a posted ⌘V. Into Rex it writes to the pane directly, as one bracketed paste with control characters removed, so text in the draft cannot end the paste or press keys. ⇧⌘↵ also presses Return. The guards are listed in the [reference](docs/REFERENCE.md#sending-to-an-agent-in-rex-j).
- **Rex servers on other Macs.** Munja connects to the hosts in your own Rex host list over TLS and sends no token: the server accepts devices on your Tailscale network. Munja adds no authentication of its own to that, and trusts what those servers report.
- **The `munja` command** writes new notes into the Munja folder for any process that runs it, and prints your current draft to any process that asks (`munja draft`). It never edits, moves or deletes a note. Treat it like any command your agents can run.
- **Dev builds only:** `app/run.sh --dev` adds a control socket in `~/Library/Application Support/Munja/` that can type into Munja and trigger sends without key presses. It is compiled in only with `-DMUNJA_CONTROL`. A packaged build never has it, and `scripts/package.sh` refuses to package a binary that does.
- **Previews are not notarized.** An ad hoc signature shows that the app is unchanged since it was signed, not who signed it.

Before publishing, review the tree for secrets and personal context. Keep build outputs, real notes, real session and host names, and screenshots of real work out of source control; tests use invented names. The published history is one snapshot commit per release ([how releases are made](docs/RELEASING.md)), so working history is never pushed. A secret scan complements manual review; it cannot guarantee that nothing sensitive is left.
