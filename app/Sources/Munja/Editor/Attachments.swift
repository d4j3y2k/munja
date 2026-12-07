import AppKit
import ImageIO
import UniformTypeIdentifiers

/// Screenshots and files in the draft.
///
/// In the editor an attachment is one character (U+FFFC) carrying a
/// `ChipAttachment`, drawn as a small capsule: a thumbnail or file icon and a
/// name. Wherever text leaves the editor (send, draft.md, a note, copy)
/// the chip is written out as its file's absolute path, escaped the way a
/// terminal escapes a file dropped on it, so Claude Code and Codex read it as a
/// file reference.
///
/// Pasted or dropped image data is saved under
/// ~/Library/Application Support/Munja/attachments/. Files from Finder are
/// referenced where they are, unless they sit in a temporary folder that may
/// vanish (a screenshot thumbnail, a promised file), in which case they are
/// copied there first.
final class AttachmentItem {
    enum Kind { case image, file, folder }

    let kind: Kind
    private(set) var url: URL?
    private(set) var label: String
    /// Pixel size, for images.
    private(set) var pixelSize: CGSize?
    private(set) var thumbnail: NSImage?
    /// Main thread: the file, name or thumbnail arrived (the chip redraws).
    var onChange: (() -> Void)?

    init(kind: Kind, url: URL?, label: String) {
        self.kind = kind
        self.url = url
        self.label = label
    }

    /// The text that stands for this chip outside the editor.
    var sentText: String { url.map { Attachments.escapedPath($0.path) } ?? "" }
    /// Waiting for a promised file. A failed one is not pending: it sends as nothing.
    var isPending: Bool { url == nil && !failed }
    private(set) var failed = false
    var detail: String? { pixelSize.map { "\(Int($0.width))×\(Int($0.height))" } }

    fileprivate func arrived(url: URL? = nil, label: String? = nil, pixelSize: CGSize? = nil, thumbnail: NSImage? = nil,
                             failed: Bool = false) {
        if failed { self.failed = true }
        if let url { self.url = url }
        if let label { self.label = label }
        if let pixelSize { self.pixelSize = pixelSize }
        if let thumbnail { self.thumbnail = thumbnail }
        cachedWidth = nil
        onChange?()
    }

    fileprivate var cachedWidth: CGFloat?

    // MARK: Making items

    /// A file that exists on disk (Finder copy or drag, or a path restored on launch).
    static func forFile(_ url: URL) -> AttachmentItem {
        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
        let own = AttachmentStore.shared.owns(url)
        let isImage = !isDir.boolValue && (UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) ?? false)
        let kind: Kind = isDir.boolValue ? .folder : (isImage ? .image : .file)
        let label = own && isImage ? imageLabel(url) : url.lastPathComponent
        let item = AttachmentItem(kind: kind, url: url, label: label)
        if !isImage { item.thumbnail = NSWorkspace.shared.icon(forFile: url.path) }
        if isImage { AttachmentStore.shared.loadThumbnail(for: item, from: .url(url)) }
        return item
    }

    /// Image bytes from the clipboard or a drag: saved as a file of Munja's.
    static func forImageData(_ data: Data, type: NSPasteboard.PasteboardType) -> AttachmentItem {
        let url = AttachmentStore.shared.saveImage(data, type: type)
        let item = AttachmentItem(kind: .image, url: url, label: "Image")
        AttachmentStore.shared.loadThumbnail(for: item, from: .data(data))
        return item
    }

    /// A file still to be written by the drag's source (Photos, Mail, browsers).
    static func forPromise(_ receiver: NSFilePromiseReceiver) -> AttachmentItem {
        let isImage = receiver.fileTypes.contains { UTType($0)?.conforms(to: .image) ?? false }
        let item = AttachmentItem(kind: isImage ? .image : .file, url: nil, label: isImage ? "Image" : "File")
        AttachmentStore.shared.receive(receiver, into: item)
        return item
    }

    /// "Screenshot" for macOS screenshots, "Image" for anything else Munja saved.
    static func imageLabel(_ url: URL) -> String {
        url.lastPathComponent.hasPrefix("Screenshot") ? "Screenshot" : "Image"
    }

    /// A file in a temporary folder: copy it into Munja's attachments first.
    static func forTemporaryFile(_ url: URL) -> AttachmentItem {
        let dest = AttachmentStore.shared.copyIn(url)
        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
        let isImage = !isDir.boolValue && (UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) ?? false)
        let item = AttachmentItem(kind: isDir.boolValue ? .folder : (isImage ? .image : .file), url: dest,
                                  label: isImage ? imageLabel(url) : url.lastPathComponent)
        if isImage {
            AttachmentStore.shared.loadThumbnail(for: item, from: .url(url))
        } else {
            item.thumbnail = NSWorkspace.shared.icon(forFile: url.path)
        }
        return item
    }
}

enum Attachments {
    /// Image flavours, best first. PNG is what macOS screenshots put on the clipboard.
    static let imageTypes: [NSPasteboard.PasteboardType] = [
        .png, NSPasteboard.PasteboardType("public.jpeg"), NSPasteboard.PasteboardType("public.heic"), .tiff,
    ]
    static var promiseTypes: [NSPasteboard.PasteboardType] {
        NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }
    }
    static var dragTypes: [NSPasteboard.PasteboardType] { [.fileURL] + promiseTypes + imageTypes }

    /// Escape a path the way Terminal does for a dropped file: a backslash before
    /// spaces and shell characters, so it stays one word in an agent's prompt.
    static func escapedPath(_ path: String) -> String {
        let special: Set<Character> = [" ", "\t", "\\", "'", "\"", "(", ")", "[", "]", "{", "}",
                                        "&", ";", "|", "<", ">", "$", "`", "!", "*", "?"]
        var out = ""
        out.reserveCapacity(path.count + 8)
        for ch in path {
            if special.contains(ch) { out.append("\\") }
            out.append(ch)
        }
        return out
    }

    /// The chips to show again in a note opened with ⌘P: absolute paths written
    /// the way a chip is written out (escaped as above, one word), to pictures
    /// of yours (under your home folder) or Munja's own attachments, that exist.
    /// A note about code keeps its other paths as text you can edit.
    /// Checks the disk: call off the main thread.
    static func paths(in text: String) -> [String] {
        guard text.contains("/") else { return [] }
        let s = Array(text.unicodeScalars)
        let before: Set<Unicode.Scalar> = [" ", "\t", "\n", "\r", "(", "[", "<", "\"", "'", "`"]
        let stops: Set<Unicode.Scalar> = [" ", "\t", "\n", "\r", "\\", "'", "\"", "(", ")", "[", "]", "{", "}",
                                           "&", ";", "|", "<", ">", "$", "`", "!", "*", "?"]
        let home = NoteLibrary.home + "/"
        let own = AttachmentStore.shared.dir.standardizedFileURL.path + "/"
        let fm = FileManager.default
        var out: [String] = [], seen = Set<String>()
        var i = 0
        while i < s.count {
            guard s[i] == "/", i == 0 || before.contains(s[i - 1]) else { i += 1; continue }
            var path = String.UnicodeScalarView()
            var j = i
            while j < s.count {
                let c = s[j]
                if c == "\\", j + 1 < s.count { path.append(s[j + 1]); j += 2; continue }
                if stops.contains(c) { break }
                path.append(c)
                j += 1
            }
            var p = String(path)
            while let last = p.last, ".,;:".contains(last) { p.removeLast() }     // the sentence's, not the path's
            i = max(j, i + 1)
            guard p.hasPrefix(home), seen.insert(p).inserted else { continue }
            if !p.hasPrefix(own),
               !(UTType(filenameExtension: (p as NSString).pathExtension)?.conforms(to: .image) ?? false) { continue }
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: p, isDirectory: &isDir), !isDir.boolValue { out.append(p) }
        }
        return out
    }

    /// Whether the pasteboard holds files or an image to attach (rather than text).
    static func canRead(_ pb: NSPasteboard) -> Bool {
        if pb.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) { return true }
        if pb.availableType(from: promiseTypes) != nil { return true }
        if pb.availableType(from: imageTypes) != nil { return !hasRealText(pb) }
        return false
    }

    /// Items for whatever files or image the pasteboard holds, or nil for text.
    static func items(from pb: NSPasteboard) -> [AttachmentItem]? {
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            return urls.map { isTemporary($0) ? AttachmentItem.forTemporaryFile($0) : AttachmentItem.forFile($0) }
        }
        if pb.availableType(from: promiseTypes) != nil,
           let receivers = pb.readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver],
           !receivers.isEmpty {
            return receivers.map { AttachmentItem.forPromise($0) }
        }
        if let type = pb.availableType(from: imageTypes), !hasRealText(pb), let data = pb.data(forType: type) {
            return [AttachmentItem.forImageData(data, type: type)]
        }
        return nil
    }

    /// Text that is more than a lone link (a copied web image often carries its
    /// URL as text; copied rich text with an image in it should paste as text).
    private static func hasRealText(_ pb: NSPasteboard) -> Bool {
        guard let s = pb.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return false }
        if !s.contains(where: \.isWhitespace), let u = URL(string: s), u.scheme != nil { return false }
        return true
    }

    /// Folders the system may empty: a file there is copied in, not referenced.
    /// (resolvingSymlinksInPath turns /private/tmp into /tmp, so check both.)
    private static func isTemporary(_ url: URL) -> Bool {
        let p = url.standardizedFileURL.path
        let roots = ["/tmp/", "/private/tmp/", "/var/folders/", "/private/var/folders/"]
        return roots.contains { p.hasPrefix($0) } || p.contains("/TemporaryItems/")
    }
}

/// Where attachments live, and the slow work for them, off the main thread.
final class AttachmentStore {
    static let shared = AttachmentStore()

    let dir: URL
    private let queue = DispatchQueue(label: "com.davidkim.munja.attachments", qos: .userInitiated)
    private let pending = DispatchGroup()
    private let promiseQueue: OperationQueue = {
        let q = OperationQueue()
        q.qualityOfService = .userInitiated
        q.maxConcurrentOperationCount = 1
        return q
    }()

    private init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        dir = base.appendingPathComponent("Munja/attachments", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    func owns(_ url: URL) -> Bool {
        url.standardizedFileURL.path.hasPrefix(dir.standardizedFileURL.path + "/")
    }

    /// Wait (briefly) for files still being written. True when none is left.
    @discardableResult
    func waitForPending(timeout: Double) -> Bool {
        pending.wait(timeout: .now() + timeout) == .success
    }

    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd-HHmmss"
        return f
    }()

    /// A fresh, never-used name in the attachments folder.
    private func uniqueURL(base: String, ext: String) -> URL {
        let fm = FileManager.default
        let dot = ext.isEmpty ? "" : "." + ext
        var url = dir.appendingPathComponent(base + dot)
        var n = 2
        while fm.fileExists(atPath: url.path) || reserved.contains(url.path) {
            url = dir.appendingPathComponent("\(base)-\(n)\(dot)")
            n += 1
        }
        reserved.insert(url.path)
        return url
    }
    private var reserved = Set<String>()

    /// Picks the file name now (so the chip has its path at once) and writes on
    /// the queue. PNG and JPEG bytes are written as they are; TIFF and HEIC
    /// become PNG, which every agent can read.
    func saveImage(_ data: Data, type: NSPasteboard.PasteboardType) -> URL {
        let keep = type == .png || type.rawValue == "public.jpeg"
        let ext = type.rawValue == "public.jpeg" ? "jpg" : "png"
        let url = uniqueURL(base: "image-" + AttachmentStore.stamp.string(from: Date()), ext: ext)
        pending.enter()
        queue.async {
            defer { self.pending.leave() }
            var out = data
            if !keep, let rep = NSBitmapImageRep(data: data), let png = rep.representation(using: .png, properties: [:]) {
                out = png
            }
            try? out.write(to: url, options: .atomic)
        }
        return url
    }

    /// Copy a file out of a temporary folder; the chip gets the destination now.
    /// The copy's name has no whitespace: macOS screenshot names hold a narrow
    /// no-break space before "PM", which an agent retyping the path would turn
    /// into a plain space and miss the file.
    func copyIn(_ src: URL) -> URL {
        let name = src.deletingPathExtension().lastPathComponent
            .components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: "-")
        let dest = uniqueURL(base: name.isEmpty ? "file" : name, ext: src.pathExtension)
        pending.enter()
        queue.async {
            defer { self.pending.leave() }
            try? FileManager.default.copyItem(at: src, to: dest)
        }
        return dest
    }

    func receive(_ receiver: NSFilePromiseReceiver, into item: AttachmentItem) {
        let folder = dir.appendingPathComponent("received-" + UUID().uuidString.prefix(8), isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Not counted in `pending`: a source may take long or never deliver, and
        // a send must not wait on it. The chip itself reports pending instead.
        var first = true
        receiver.receivePromisedFiles(atDestination: folder, options: [:], operationQueue: promiseQueue) { url, error in
            guard first else { return }          // serial queue: only the first file
            first = false
            DispatchQueue.main.async {
                guard error == nil else {
                    DebugLog.add("attach: promised file failed: \(String(describing: error))")
                    item.arrived(label: "Couldn't receive file", failed: true)
                    return
                }
                let isImage = UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) ?? false
                item.arrived(url: url, label: isImage ? "Image" : url.lastPathComponent,
                             thumbnail: isImage ? nil : NSWorkspace.shared.icon(forFile: url.path))
                if isImage { self.loadThumbnail(for: item, from: .url(url)) }
            }
        }
    }

    enum Source { case data(Data), url(URL) }

    /// A small thumbnail and the pixel size, decoded off the main thread.
    func loadThumbnail(for item: AttachmentItem, from source: Source) {
        queue.async {
            let src: CGImageSource?
            switch source {
            case .data(let d): src = CGImageSourceCreateWithData(d as CFData, nil)
            case .url(let u): src = CGImageSourceCreateWithURL(u as CFURL, nil)
            }
            guard let src else { return }
            var size: CGSize?
            if let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
               let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int {
                size = CGSize(width: w, height: h)
            }
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 96,
            ]
            let thumb = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
            DispatchQueue.main.async {
                item.arrived(pixelSize: size, thumbnail: thumb.map { NSImage(cgImage: $0, size: .zero) })
            }
        }
    }

    /// A preview-sized image (for the popover), decoded off the main thread.
    func loadPreview(_ url: URL, maxPixels: Int, done: @escaping (NSImage?) -> Void) {
        queue.async {
            var img: NSImage?
            if let src = CGImageSourceCreateWithURL(url as CFURL, nil) {
                let opts: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: maxPixels,
                ]
                if let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) {
                    img = NSImage(cgImage: cg, size: .zero)
                }
            }
            DispatchQueue.main.async { done(img) }
        }
    }
}

// MARK: The chip

/// One attachment in the text: a capsule. AppKit's text view draws attachments
/// through their cell (measured: neither image method is called, and attachment
/// view providers are never loaded), so `ChipCell` does the drawing.
final class ChipAttachment: NSTextAttachment {
    let item: AttachmentItem

    static let height: CGFloat = 20
    private static let labelFont = NSFont.systemFont(ofSize: 12, weight: .medium)
    private static let detailFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    private static let maxLabel = 28

    init(item: AttachmentItem) {
        self.item = item
        super.init(data: nil, ofType: nil)
        attachmentCell = ChipCell(chip: self)
    }

    required init?(coder: NSCoder) { fatalError() }

    private static func shortLabel(_ s: String) -> String {
        guard s.count > maxLabel else { return s }
        let head = s.prefix(maxLabel / 2 + 2), tail = s.suffix(maxLabel / 2 - 3)
        return head + "…" + tail
    }

    var width: CGFloat {
        if let w = item.cachedWidth { return w }
        var w: CGFloat = 4 + 14 + 6
        w += ceil((ChipAttachment.shortLabel(item.label) as NSString).size(withAttributes: [.font: ChipAttachment.labelFont]).width)
        if let d = item.detail {
            w += 6 + ceil((d as NSString).size(withAttributes: [.font: ChipAttachment.detailFont]).width)
        }
        w += 8
        item.cachedWidth = w
        return w
    }

    func chipBounds(for attributes: [NSAttributedString.Key: Any]) -> CGRect {
        let font = attributes[.font] as? NSFont ?? NSFont.systemFont(ofSize: 14.5)
        // Centre the capsule on the capitals of the surrounding text.
        let y = ((font.capHeight - ChipAttachment.height) / 2).rounded()
        return CGRect(x: 0, y: y, width: width, height: ChipAttachment.height)
    }

    override func attachmentBounds(for attributes: [NSAttributedString.Key: Any], location: any NSTextLocation,
                                   textContainer: NSTextContainer?, proposedLineFragment: CGRect,
                                   position: CGPoint) -> CGRect {
        chipBounds(for: attributes)
    }

    /// Selected chips draw with the selection tint (set by the editor).
    var isSelected = false

    /// Draws with the current drawing appearance, so it follows the look.
    static func draw(_ item: AttachmentItem, in rect: NSRect, selected: Bool = false, flipped: Bool = false) {
        let box = rect.insetBy(dx: 0.5, dy: 0.5)
        let capsule = NSBezierPath(roundedRect: box, xRadius: 5.5, yRadius: 5.5)
        Palette.codeBackground.setFill()
        capsule.fill()
        if selected {
            Palette.selection.setFill()
            capsule.fill()
        }
        (selected ? Palette.accent : Palette.hairline).setStroke()
        capsule.lineWidth = 1
        capsule.stroke()

        let thumbRect = NSRect(x: rect.minX + 4, y: rect.midY - 7, width: 14, height: 14)
        if let t = item.thumbnail {
            NSGraphicsContext.saveGraphicsState()
            if item.kind == .image {
                NSBezierPath(roundedRect: thumbRect, xRadius: 3, yRadius: 3).addClip()
                // Aspect fill: the centred square of the image.
                let s = t.size
                let side = min(s.width, s.height)
                let from = NSRect(x: (s.width - side) / 2, y: (s.height - side) / 2, width: side, height: side)
                t.draw(in: thumbRect, from: from, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            } else {
                t.draw(in: thumbRect.insetBy(dx: -1, dy: -1), from: .zero, operation: .sourceOver, fraction: 1,
                       respectFlipped: true, hints: nil)
            }
            NSGraphicsContext.restoreGraphicsState()
        } else {
            let name = item.kind == .image ? "photo" : (item.kind == .folder ? "folder" : "doc")
            let color = Palette.mute.usingColorSpace(.sRGB) ?? .gray
            let cfg = NSImage.SymbolConfiguration(pointSize: 11, weight: .regular).applying(.init(paletteColors: [color]))
            if let sym = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(cfg) {
                let s = sym.size
                sym.draw(in: NSRect(x: thumbRect.midX - s.width / 2, y: thumbRect.midY - s.height / 2, width: s.width, height: s.height),
                         from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            }
        }

        var x = thumbRect.maxX + 6
        let label = NSAttributedString(string: shortLabel(item.label),
                                       attributes: [.font: labelFont, .foregroundColor: item.isPending ? Palette.mute : Palette.text])
        let ls = label.size()
        label.draw(at: NSPoint(x: x, y: (rect.midY - ls.height / 2).rounded() + (flipped ? -0.5 : 0.5)))
        x += ceil(ls.width) + 6
        if let d = item.detail {
            let detail = NSAttributedString(string: d, attributes: [.font: detailFont, .foregroundColor: Palette.mute])
            let ds = detail.size()
            detail.draw(at: NSPoint(x: x, y: (rect.midY - ds.height / 2).rounded() + (flipped ? -0.5 : 0.5)))
        }
    }
}

final class ChipCell: NSTextAttachmentCell {
    private weak var chip: ChipAttachment?

    init(chip: ChipAttachment) {
        self.chip = chip
        super.init(imageCell: nil)
    }

    required init(coder: NSCoder) { fatalError() }

    override func cellSize() -> NSSize {
        NSSize(width: chip?.width ?? 0, height: ChipAttachment.height)
    }

    override func cellBaselineOffset() -> NSPoint {
        NSPoint(x: 0, y: chip?.chipBounds(for: [:]).minY ?? 0)
    }

    override func cellFrame(for textContainer: NSTextContainer, proposedLineFragment lineFrag: NSRect,
                            glyphPosition position: NSPoint, characterIndex charIndex: Int) -> NSRect {
        NSRect(origin: cellBaselineOffset(), size: cellSize())
    }

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView?) {
        guard let chip else { return }
        ChipAttachment.draw(chip.item, in: cellFrame, selected: chip.isSelected, flipped: controlView?.isFlipped ?? true)
    }

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView?, characterIndex charIndex: Int) {
        draw(withFrame: cellFrame, in: controlView)
    }

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView?, characterIndex charIndex: Int,
                       layoutManager: NSLayoutManager) {
        draw(withFrame: cellFrame, in: controlView)
    }

    override func highlight(_ flag: Bool, withFrame cellFrame: NSRect, in controlView: NSView?) {}
    override func wantsToTrackMouse() -> Bool { false }
}

// MARK: Preview

/// Click a chip: a popover with the image (or icon), its name and path.
final class ChipPreview: NSObject, NSPopoverDelegate {
    static let shared = ChipPreview()
    private var popover: NSPopover?

    func show(_ item: AttachmentItem, relativeTo rect: NSRect, of view: NSView) {
        popover?.close()
        guard let url = item.url else { return }
        let vc = NSViewController()
        let content = NSView()
        vc.view = content

        let maxW: CGFloat = 420, maxH: CGFloat = 300
        var imageSize = NSSize(width: 64, height: 64)
        if item.kind == .image, let px = item.pixelSize, px.width > 0, px.height > 0 {
            let scale = min(maxW / px.width, maxH / px.height, 0.5)   // pixels are 2× points on Retina
            imageSize = NSSize(width: max(80, (px.width * scale).rounded()), height: max(48, (px.height * scale).rounded()))
        }
        let pad: CGFloat = 12
        let width = max(imageSize.width, 260)

        let imageView = NSImageView()
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.wantsLayer = true
        imageView.layer?.cornerRadius = item.kind == .image ? 6 : 0
        imageView.layer?.masksToBounds = true
        imageView.image = item.kind == .image ? item.thumbnail : NSWorkspace.shared.icon(forFile: url.path)
        if item.kind == .image {
            AttachmentStore.shared.loadPreview(url, maxPixels: Int(max(imageSize.width, imageSize.height) * 2)) { [weak imageView] img in
                if let img { imageView?.image = img }
            }
        }

        let name = NSTextField(labelWithString: url.lastPathComponent)
        name.font = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
        name.lineBreakMode = .byTruncatingMiddle
        var sub = url.deletingLastPathComponent().path.replacingOccurrences(of: NSHomeDirectory(), with: "~")
        if let d = item.detail { sub = d + "  ·  " + sub }
        let path = NSTextField(labelWithString: sub)
        path.font = NSFont.systemFont(ofSize: 11)
        path.textColor = .secondaryLabelColor
        path.lineBreakMode = .byTruncatingMiddle

        let reveal = NSButton(title: "Show in Finder", target: self, action: #selector(revealClicked(_:)))
        reveal.bezelStyle = .accessoryBarAction
        reveal.controlSize = .small
        reveal.font = NSFont.systemFont(ofSize: 11)
        reveal.identifier = NSUserInterfaceItemIdentifier(url.path)

        let textH: CGFloat = 36
        let height = pad + imageSize.height + 10 + textH + pad
        content.frame = NSRect(x: 0, y: 0, width: width + 2 * pad, height: height)
        imageView.frame = NSRect(x: pad + (width - imageSize.width) / 2, y: height - pad - imageSize.height,
                                 width: imageSize.width, height: imageSize.height)
        let revealW = ceil(reveal.fittingSize.width)
        name.frame = NSRect(x: pad, y: pad + 18, width: width - revealW - 8, height: 17)
        path.frame = NSRect(x: pad, y: pad, width: width - revealW - 8, height: 15)
        reveal.frame = NSRect(x: pad + width - revealW, y: pad + 4, width: revealW, height: reveal.fittingSize.height)
        for v in [imageView, name, path, reveal] { content.addSubview(v) }

        let p = NSPopover()
        p.contentViewController = vc
        p.contentSize = content.frame.size
        p.behavior = .transient
        p.animates = false
        p.delegate = self
        popover = p
        p.show(relativeTo: rect, of: view, preferredEdge: .maxY)
    }

    @objc private func revealClicked(_ sender: NSButton) {
        guard let path = sender.identifier?.rawValue else { return }
        popover?.close()
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    func popoverDidClose(_ notification: Notification) { popover = nil }
}
