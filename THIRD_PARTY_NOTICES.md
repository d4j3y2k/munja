# Third-party notices

Munja's Swift package declares no third-party package dependencies, and the app bundles no fonts, images or other assets: it draws with system fonts and system symbols.

**Spleen.** The usage readers in `app/Sources/Munja/Usage` (`AntigravityUsage.swift`, `ClaudeUsage.swift`, `CodexUsage.swift`, `HelperProcess.swift`, `UsageLimits.swift`, `UsageModel.swift`) and their tests in `app/Tests/MunjaTests` (`AntigravityUsageTests.swift`, `HelperProcessTests.swift`, `UsageLimitsTests.swift`) are ported from [Spleen](https://github.com/d4j3y2k/spleen) at commit `b324f0c`. Spleen is by the same author and under the same MIT license: Copyright (c) 2026 David Kim. Each file names the Spleen file it came from and what was changed. `UsageText.swift` follows Spleen's wording and time formats.

**Product names.** Claude and Claude Code belong to Anthropic, Codex and ChatGPT to OpenAI, Antigravity and Gemini to Google, Rex to its makers, and Tailscale to Tailscale Inc. These names identify the applications Munja works with and are not offered under Munja's MIT license. Munja uses none of their logos.

Munja is an independent project and is not affiliated with or endorsed by any of them.
