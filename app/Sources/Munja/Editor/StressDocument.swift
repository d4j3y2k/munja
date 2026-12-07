import Foundation

/// About 5,000 lines of every kind of Markdown Munja styles, for measuring
/// typing, scrolling and resizing in a big document (⌘⌥⇧S).
enum StressDocument {
    static let text: String = {
        var out: [String] = []
        out.reserveCapacity(5_100)
        var section = 0
        while out.count < 5_000 {
            section += 1
            out.append("## Section \(section): notes on the **render loop** and `frame pacing`")
            out.append("")
            out.append("Typing should feel *instant* even here, \(section * 50) lines in. A link to [the spec](https://example.com/spec/\(section)) and ~~an old idea~~ sit next to `inline code` and __bold__ text.")
            out.append("")
            out.append("- first item with **bold** and *italic*")
            out.append("- second item")
            out.append("  - nested item \(section)")
            out.append("  - [ ] an open task")
            out.append("  - [x] a finished task")
            out.append("1. numbered")
            out.append("2. numbered again")
            out.append("")
            out.append("> A quote that runs long enough to wrap onto a second line in a narrow window, with `code` inside it.")
            out.append("")
            out.append("```swift")
            out.append("func frame(_ n: Int) -> Int {")
            out.append("    // not *styled*: this is code")
            out.append("    return n &* \(section)")
            out.append("}")
            out.append("```")
            out.append("")
            out.append("Plain prose follows. The quick brown fox jumps over the lazy dog, again and again, so that wrapping, measuring and layout all get exercised on a long paragraph without any Markdown in it at all.")
            out.append("")
            out.append("---")
            out.append("")
        }
        return out.prefix(5_000).joined(separator: "\n")
    }()
}
