import AppKit

/// The input: text set directly on the bar, with the thumbnails of attached images in a row above it (as in
/// ChatGPT's own composer) and, at the right, the switch between ChatGPT, Claude and Gemini. No box of its own.
final class ComposerView: NSView, NSTextViewDelegate {
    enum Mode { case chat, search, key }

    var mode: Mode = .chat {
        willSet { if newValue != mode { modeWillChange() } }
        didSet { modeChanged(from: oldValue) }
    }
    var onSubmit: (() -> Void)?
    var onChange: (() -> Void)?
    /// The text being composed with an input method changed: only the height may need to follow.
    var onComposing: (() -> Void)?
    /// Return true if handled (arrow keys in history, ↑ to edit the last question…).
    var onKey: ((NSEvent) -> Bool)?

    /// Who the next question goes to, shown on the switch.
    var provider: Provider = .openai { didSet { pill.provider = provider } }
    var onProviderToggle: (() -> Void)?
    /// Whose key the key field asks for.
    var keyProvider: Provider = .openai {
        didSet {
            keyField.placeholderString = "Paste your \(keyProvider == .openai ? "OpenAI" : keyProvider.name) API key"
            // What was typed for one service is never kept for another.
            if keyProvider != oldValue { keyField.stringValue = "" }
        }
    }

    private(set) var images: [ImageRef] = []
    /// Where attached images are kept (tests give a folder of their own).
    var store: Store = .shared
    let textView: ComposerTextView
    private let scroll = NSScrollView()
    private let keyField = NSSecureTextField()
    private let strip = ThumbStrip()
    private let pill = ProviderPill()
    private var thumbs: [ThumbView] = []
    /// Something could not be written to disk (the question being written, a chat): a mark in the bar's left margin,
    /// beside the first line, until it has been. The page says what, under the last answer; with a new chat the
    /// bar is all there is of the window.
    var unsaved = false {
        didSet {
            guard unsaved != oldValue else { return }
            unsavedMark.isHidden = !unsaved
            needsLayout = true
        }
    }
    private let unsavedMark = NSImageView()
    /// The colour the page gives what went wrong.
    private static let errorColor = NSColor(name: nil) { a in
        a.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 1, green: 0x7b / 255, blue: 0x72 / 255, alpha: 1)
            : NSColor(srgbRed: 0xc4 / 255, green: 0x35 / 255, blue: 0x2b / 255, alpha: 1)
    }

    static let font = NSFont.systemFont(ofSize: 15)
    private let hPad: CGFloat = 20
    /// The line box sits a point above the middle: its ink (capitals, and Chinese characters alike) hangs low in it,
    /// so equal margins look bottom-heavy. Measured on screen, this puts the ink within a quarter point of centre.
    private let topPad: CGFloat = 18
    private let bottomPad: CGFloat = 20
    private let thumbSize: CGFloat = 56
    private let thumbGap: CGFloat = 8
    /// Space above the row of thumbnails, and between it and the text.
    private let stripTop: CGFloat = 12
    private let stripBottom: CGFloat = 8
    private let maxLines: CGFloat = 9
    /// The switch sits as far from the bar's right edge as from its top and bottom in a one-line bar; the text
    /// always leaves its column free, so switching never rewraps what is typed.
    private let pillEdge: CGFloat = 16
    private let pillGap: CGFloat = 10

    var placeholder: String {
        get { textView.placeholder }
        set {
            textView.placeholder = newValue
            // The placeholder is drawn by hand, so a screen reader is told what the empty box is for ("Search").
            textView.setAccessibilityPlaceholderValue(newValue)
            textView.needsDisplay = true
        }
    }

    var text: String {
        get { mode == .key ? keyField.stringValue : textView.string }
        set {
            if mode == .key { keyField.stringValue = newValue } else {
                textView.breakUndoCoalescing()
                textView.string = newValue
                textView.setSelectedRange(NSRange(location: (newValue as NSString).length, length: 0))
                textView.needsDisplay = true
                // Text put in the box from outside is other writing than what was typed there: nothing typed before
                // is undone into it. The one exception is the question coming back, unchanged, from behind a search
                // or a request for a key, which keeps its own history.
                if mode == .search {
                    searchUndo.removeAllActions()
                } else {
                    if questionBehind != newValue { chatUndo.removeAllActions() }
                    questionBehind = nil
                }
            }
            onChange?()
        }
    }

    // MARK: Undo

    /// What ⌘Z takes back belongs to the writing it was typed in. One text view shows the question being written
    /// and, in the history, the search; with one undo history between them, ⌘Z after a search took as many
    /// characters off the start of the question as the search had had (and ⇧⌘Z put the search words in front of
    /// it). Each has its own, and a search starts with none.
    private let chatUndo = UndoManager()
    private let searchUndo = UndoManager()
    /// The question as the text view held it when the box was lent to something else: its undo history is good
    /// for exactly this text. Nil when there is no such history to keep (or a word was still being composed).
    private var questionBehind: String?

    func undoManager(for view: NSTextView) -> UndoManager? { mode == .search ? searchUndo : chatUndo }

    /// The box is about to hold something else: the run of typing in progress ends with the writing it belongs to,
    /// and a word still being composed with an input method is given up (the caller has taken the text without it).
    private func modeWillChange() {
        textView.breakUndoCoalescing()
        let composing = textView.hasMarkedText()
        if composing {
            textView.inputContext?.discardMarkedText()
            textView.unmarkText()
        }
        switch mode {
        case .chat: questionBehind = composing ? nil : textView.string
        case .search: searchUndo.removeAllActions()
        case .key: break
        }
    }

    /// The text without an input method's word still being composed (pinyin not yet turned into characters).
    var committedText: String {
        guard mode != .key, textView.hasMarkedText() else { return text }
        let s = textView.string as NSString
        let r = textView.markedRange()
        guard r.location != NSNotFound, NSMaxRange(r) <= s.length else { return textView.string }
        return s.replacingCharacters(in: r, with: "")
    }

    override init(frame: NSRect) {
        textView = ComposerTextView(usingTextLayoutManager: false)
        super.init(frame: frame)

        textView.composer = self
        textView.delegate = self
        textView.font = Self.font
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.drawsBackground = false
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.typingAttributes = [.font: Self.font, .foregroundColor: NSColor.labelColor]
        textView.insertionPointColor = .labelColor
        textView.registerForDraggedTypes([.fileURL, .png, .tiff])

        scroll.documentView = textView
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.borderType = .noBorder
        scroll.verticalScrollElasticity = .automatic
        addSubview(scroll)

        keyField.isBordered = false
        keyField.drawsBackground = false
        keyField.focusRingType = .none
        keyField.font = Self.font
        keyField.placeholderString = "Paste your OpenAI API key"
        keyField.target = self
        keyField.action = #selector(keySubmitted)
        keyField.isHidden = true
        addSubview(keyField)

        addSubview(strip)
        pill.onClick = { [weak self] in self?.onProviderToggle?() }
        addSubview(pill)
        unsavedMark.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "Not saved yet")
        unsavedMark.symbolConfiguration = .init(pointSize: 10, weight: .semibold)
        unsavedMark.contentTintColor = Self.errorColor
        unsavedMark.imageScaling = .scaleNone
        unsavedMark.toolTip = "Not saved yet"
        unsavedMark.setAccessibilityLabel("Not saved yet")
        unsavedMark.isHidden = true
        addSubview(unsavedMark)
        textView.setAccessibilityPlaceholderValue(textView.placeholder)
        updateColors()
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    // MARK: Appearance

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            textView.placeholderColor = dark ? NSColor(white: 1, alpha: 0.45) : NSColor(white: 0, alpha: 0.45)
            textView.needsDisplay = true
        }
    }

    // MARK: Layout

    private var lineHeight: CGFloat {
        ceil(textView.layoutManager?.defaultLineHeight(for: Self.font) ?? 17)
    }

    private var showsStrip: Bool { mode == .chat && !images.isEmpty }

    /// Where the text starts: under the thumbnails, or at the usual distance from the top. The distance from the
    /// text to the bottom edge is the same either way, so attaching an image only adds room above.
    private var textY: CGFloat { showsStrip ? stripTop + thumbSize + stripBottom : topPad }

    private var showsPill: Bool { mode != .search }

    /// Width of the column the text (or the key field) has.
    private func textWidth(in width: CGFloat) -> CGFloat {
        showsPill ? width - hPad - pillEdge - ProviderPill.size.width - pillGap : width - hPad * 2
    }

    private func textHeight() -> CGFloat {
        guard mode != .key, let lm = textView.layoutManager, let tc = textView.textContainer else { return lineHeight }
        lm.ensureLayout(for: tc)
        let used = lm.usedRect(for: tc).height
        return min(max(lineHeight, ceil(used)), lineHeight * maxLines)
    }

    /// Height the composer wants at its current width.
    func preferredHeight() -> CGFloat {
        let width = bounds.width > 0 ? bounds.width : 440
        textView.textContainer?.containerSize = NSSize(width: textWidth(in: width), height: .greatestFiniteMagnitude)
        return textY + textHeight() + bottomPad
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let th = textHeight()
        // The row reaches a little past the thumbnails above and to the right, where a remove button overhangs.
        let over = ThumbView.overhang
        let stripW = w - hPad * 2
        strip.isHidden = !showsStrip
        strip.frame = NSRect(x: hPad, y: stripTop - over, width: stripW + over, height: thumbSize + over)
        // More images than fit in a row close up and overlap rather than run off the edge.
        let n = CGFloat(thumbs.count)
        let step = n > 1 ? min(thumbSize + thumbGap, (stripW - thumbSize) / (n - 1)) : 0
        for (i, t) in thumbs.enumerated() {
            t.frame = NSRect(x: CGFloat(i) * step, y: 0, width: thumbSize, height: thumbSize)
        }
        let tw = textWidth(in: w)
        scroll.frame = NSRect(x: hPad, y: textY, width: tw, height: th)
        textView.minSize = NSSize(width: 0, height: th)
        textView.maxSize = NSSize(width: tw, height: .greatestFiniteMagnitude)
        if textView.frame.width != tw { textView.frame.size.width = tw }
        // While the text fits, its first line stays in view. The text view scrolls to the caret before the bar has
        // grown for a new line (a word being composed with an input method does this too), so undo that here.
        let used = textView.layoutManager.flatMap { lm in textView.textContainer.map { lm.usedRect(for: $0).height } } ?? 0
        if ceil(used) <= th, scroll.contentView.bounds.origin.y != 0 {
            scroll.contentView.scroll(to: .zero)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        keyField.frame = NSRect(x: hPad, y: topPad - 1, width: tw, height: lineHeight + 2)
        // In the middle of the left margin, level with the first line.
        let markSide: CGFloat = 14
        unsavedMark.frame = NSRect(x: round((hPad - markSide) / 2), y: (mode == .key ? topPad : textY) + round((lineHeight - markSide) / 2),
                                   width: markSide, height: markSide)
        // In the middle of the text's part of the bar (below any thumbnails), however many lines it has.
        let ps = ProviderPill.size
        let middle = (textY - topPad + bounds.height) / 2
        pill.frame = NSRect(x: w - pillEdge - ps.width, y: round(middle - ps.height / 2), width: ps.width, height: ps.height)
    }

    /// For tests: where the text and its lines sit.
    func debugGeometry() -> [String: Any] {
        var lines: [[String: Any]] = []
        if let lm = textView.layoutManager {
            var i = 0
            while i < lm.numberOfGlyphs {
                var range = NSRange()
                let rect = lm.lineFragmentRect(forGlyphAt: i, effectiveRange: &range)
                let used = lm.lineFragmentUsedRect(forGlyphAt: i, effectiveRange: nil)
                let base = lm.typesetter.baselineOffset(in: lm, glyphIndex: i)
                lines.append(["rect": NSStringFromRect(rect), "used": NSStringFromRect(used), "baseline": base, "glyphs": range.length])
                i = NSMaxRange(range)
            }
        }
        return [
            "bounds": NSStringFromRect(bounds),
            "scroll": NSStringFromRect(scroll.frame),
            "clipOrigin": NSStringFromPoint(scroll.contentView.bounds.origin),
            "textFrame": NSStringFromRect(textView.frame),
            "lineHeight": lineHeight,
            "marked": textView.hasMarkedText(),
            "lines": lines,
            "pill": NSStringFromRect(pill.frame),
            "unsavedMark": unsavedMark.isHidden ? "" : NSStringFromRect(unsavedMark.frame),
            "preferred": preferredHeight(),
        ]
    }

    func debugThumbPoint(_ p: NSPoint) -> [String: Any] {
        strip.point(at: p)
        // As a click finds its view: from the top of the window, in window coordinates.
        let inWindow = strip.convert(p, to: nil)
        let hit = window?.contentView?.hitTest(inWindow)
        let front = thumbs.firstIndex { $0 === strip.hovered }
        return ["front": front ?? -1, "removeButton": hit is NSButton, "of": thumbs.firstIndex { $0 === hit?.superview } ?? -1,
                "frames": thumbs.map { NSStringFromRect($0.frame) },
                "buttons": thumbs.map { t in NSStringFromRect(t.subviews.first { $0 is NSButton }.map { t.convert($0.frame, to: strip) } ?? .zero) },
                "strip": NSStringFromRect(strip.bounds)]
    }

    // MARK: Modes

    private func modeChanged(from old: Mode) {
        let key = mode == .key
        keyField.isHidden = !key
        scroll.isHidden = key
        // Without images the row is not there at all: left in place it lies over the text and takes its clicks.
        strip.isHidden = !showsStrip
        pill.isHidden = !showsPill
        if key { keyField.stringValue = "" }
        needsLayout = true
        onChange?()
    }

    func focus() {
        guard let w = window else { return }
        if mode == .key { w.makeFirstResponder(keyField) } else { w.makeFirstResponder(textView) }
    }

    /// The bar's own margins, around the text: a press there gives the text the keyboard, as a press on the text
    /// does, and held and moved it moves the window. A plain click also puts the caret at the nearest place.
    override var mouseDownCanMoveWindow: Bool { false }
    override func mouseDown(with event: NSEvent) {
        focus()
        guard let window else { return }
        let from = window.frame.origin
        window.performDrag(with: event)
        guard window.frame.origin == from, mode != .key, !textView.hasMarkedText() else { return }
        let i = textView.characterIndexForInsertion(at: textView.convert(event.locationInWindow, from: nil))
        textView.setSelectedRange(NSRange(location: i, length: 0))
    }

    @objc private func keySubmitted() {
        onSubmit?()
    }

    // MARK: Text

    /// An input method's word in progress is in the text but sends no textDidChange, so the bar would not grow for
    /// it until the word is chosen; the line before it scrolled out of view meanwhile.
    func composingChanged() {
        textView.needsDisplay = true
        needsLayout = true
        onComposing?()
    }

    func textDidChange(_ notification: Notification) {
        textView.needsDisplay = true
        needsLayout = true
        onChange?()
    }

    func handleKey(_ event: NSEvent) -> Bool {
        if onKey?(event) == true { return true }
        let mods = event.modifierFlags.intersection([.shift, .option, .command, .control])
        switch event.keyCode {
        case 36, 76: // Return, keypad Enter
            if mods.contains(.shift) || mods.contains(.option) || mods.contains(.control) {
                textView.insertText("\n", replacementRange: textView.selectedRange())
            } else {
                onSubmit?()
            }
            return true
        case 51: // Delete: at the very start removes the last image
            if textView.selectedRange() == NSRange(location: 0, length: 0), !images.isEmpty, mods.isEmpty {
                removeImage(images[images.count - 1])
                return true
            }
            return false
        default:
            return false
        }
    }

    // MARK: Images

    func setImages(_ refs: [ImageRef]) {
        images = refs
        rebuildThumbs()
    }

    /// Attaches what was pasted or dropped. If none of it can be read, nothing is attached and the sound says so.
    /// If some of it can't, each of those keeps its place among the others as a picture that can't be read (there
    /// is no file behind it), again with the sound: the thumbnails show which one failed, and the question waits,
    /// as it does for any attachment that can't be read, until that one is taken off or the right file is brought.
    func addImages(from datas: [Data]) {
        let read: [ImageRef?] = datas.map { d in
            guard let r = ImageProcessing.process(d),
                  let ref = store.saveImage(r.data, mime: r.mime, width: r.width, height: r.height) else { return nil }
            return ref
        }
        guard read.contains(where: { $0 != nil }) else {
            if !datas.isEmpty { Feedback.beep() }
            return
        }
        images += read.map { $0 ?? ImageRef(id: UUID().uuidString + ".png", mime: "image/png", width: 0, height: 0) }
        if read.contains(where: { $0 == nil }) { Feedback.beep() }
        rebuildThumbs()
        onChange?()
    }

    func removeImage(_ ref: ImageRef) {
        images.removeAll { $0 == ref }
        rebuildThumbs()
        onChange?()
    }

    /// Attachments that can't be sent just now: the file is gone, or does not hold a picture. A question is not
    /// sent while there is one.
    var missingImages: [String] { images.filter { !store.imageReadable($0) }.map(\.id) }

    /// Draws the thumbnails again from their files (one that has gone missing since shows as that).
    func refreshThumbs() { rebuildThumbs() }

    private func rebuildThumbs() {
        strip.hovered = nil
        thumbs.forEach { $0.removeFromSuperview() }
        thumbs = images.map { ref in
            let t = ThumbView(ref: ref, url: store.imageURL(ref.id), readable: store.imageReadable(ref))
            t.onRemove = { [weak self] in self?.removeImage(ref) }
            strip.addSubview(t)
            return t
        }
        strip.isHidden = !showsStrip
        needsLayout = true
    }

    /// ⌘V: images on the pasteboard become attachments; otherwise plain text is pasted.
    func pasteImages(from pb: NSPasteboard = .general) -> Bool {
        guard mode == .chat else { return false }
        guard ImageProcessing.pasteboardHasImages(pb) else { return false }
        let datas = ImageProcessing.images(from: pb)
        guard !datas.isEmpty else { return false }
        addImages(from: datas)
        return true
    }

    func acceptDrop(_ pb: NSPasteboard) -> Bool {
        guard mode == .chat else { return false }
        let datas = ImageProcessing.images(from: pb)
        guard !datas.isEmpty else { return false }
        addImages(from: datas)
        return true
    }
}

final class ComposerTextView: NSTextView {
    weak var composer: ComposerView?

    /// A press on the text is for the text (caret, selection), never for moving the window.
    override var mouseDownCanMoveWindow: Bool { false }
    var placeholder = "Ask anything"
    var placeholderColor = NSColor.placeholderTextColor

    override func keyDown(with event: NSEvent) {
        if hasMarkedText() { super.keyDown(with: event); return }
        if composer?.handleKey(event) == true { return }
        super.keyDown(with: event)
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        composer?.composingChanged()
    }

    override func unmarkText() {
        super.unmarkText()
        composer?.composingChanged()
    }

    override func paste(_ sender: Any?) {
        if composer?.pasteImages() == true { return }
        pasteAsPlainText(sender)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if string.isEmpty && !hasMarkedText() {
            let attrs: [NSAttributedString.Key: Any] = [.font: ComposerView.font, .foregroundColor: placeholderColor]
            (placeholder as NSString).draw(at: NSPoint(x: 0, y: 0), withAttributes: attrs)
        }
    }

    // Image drops land on the composer as attachments.
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        if ImageProcessing.pasteboardHasImages(sender.draggingPasteboard) { return .copy }
        return super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        if ImageProcessing.pasteboardHasImages(sender.draggingPasteboard) { return .copy }
        return super.draggingUpdated(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        if composer?.acceptDrop(sender.draggingPasteboard) == true { return true }
        return super.performDragOperation(sender)
    }
}

/// A rounded thumbnail with a small remove control that appears on hover.
final class ThumbView: NSView {
    let ref: ImageRef
    var onRemove: (() -> Void)?
    private let imageLayer = CALayer()
    private let close = NSButton()
    /// Shown in place of a picture whose file can't be read.
    private var missingMark: NSImageView?

    /// `readable`: whether the file holds a picture that can be sent, where that has been looked at; a file that
    /// does not is shown as one that can't be read even if the system would draw something for it.
    init(ref: ImageRef, url: URL? = nil, readable: Bool = true) {
        self.ref = ref
        super.init(frame: .zero)
        wantsLayer = true
        // The picture is clipped to its rounded shape; the view is not, so the remove button can overhang.
        layer?.masksToBounds = false
        imageLayer.cornerRadius = 12
        imageLayer.cornerCurve = .continuous
        imageLayer.borderWidth = 0.5
        imageLayer.borderColor = NSColor(white: 0, alpha: 0.1).cgColor
        imageLayer.contentsGravity = .resizeAspectFill
        imageLayer.masksToBounds = true
        layer?.addSublayer(imageLayer)
        if readable, let img = NSImage(contentsOf: url ?? Store.shared.imageURL(ref.id)) {
            imageLayer.contents = img.layerContents(forContentsScale: 2)
        } else {
            // The file is gone or can't be read: the thumbnail says so, and the question waits until it is taken
            // off (the same button) or the picture is attached again.
            imageLayer.backgroundColor = NSColor(white: 0.5, alpha: 0.16).cgColor
            let mark = NSImageView()
            mark.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "Image can't be read")
            mark.symbolConfiguration = .init(pointSize: 17, weight: .medium)
            mark.contentTintColor = .systemRed
            mark.imageScaling = .scaleNone
            addSubview(mark)
            missingMark = mark
            toolTip = "This image can't be read"
            setAccessibilityLabel("Image can't be read")
        }

        close.bezelStyle = .circular
        close.isBordered = false
        close.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Remove")
        close.symbolConfiguration = .init(pointSize: 15, weight: .semibold)
            .applying(.init(paletteColors: [.white, NSColor(white: 0, alpha: 0.55)]))
        close.target = self
        close.action = #selector(remove)
        close.isHidden = true
        addSubview(close)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// How far the remove button reaches past the thumbnail's top and right edges.
    static let overhang: CGFloat = 3
    private static let closeSize: CGFloat = 22

    override func layout() {
        super.layout()
        imageLayer.frame = bounds
        missingMark?.frame = bounds
        // On the corner itself: the pointer brought to the image's top right is on the button, which covers the
        // rounded corner and a little beyond it.
        let s = Self.closeSize, o = Self.overhang
        close.frame = NSRect(x: bounds.width + o - s, y: bounds.height + o - s, width: s, height: s)
    }

    /// The part of the remove button that overhangs is outside the view, where a click would otherwise miss it.
    override func hitTest(_ point: NSPoint) -> NSView? {
        if showsClose, let sv = superview, close.frame.contains(convert(point, from: sv)) { return close }
        return super.hitTest(point)
    }

    /// The thumbnail with its button's overhang, in the row's coordinates.
    var hotFrame: NSRect { showsClose ? frame.union(convert(close.frame, to: superview)) : frame }

    /// A press on a thumbnail is a press on the bar (ComposerView.mouseDown).
    override var mouseDownCanMoveWindow: Bool { false }

    /// The pointer is on it (the strip decides which thumbnail that is): its remove button shows.
    var showsClose = false { didSet { close.isHidden = !showsClose } }

    @objc private func remove() { onRemove?() }
}

/// The row of thumbnails. Many images close up and overlap; the one under the pointer comes to the front, with
/// its remove button, and stays there while the pointer is anywhere on it, so every image can be removed with a
/// click, the first of twelve too.
final class ThumbStrip: NSView {
    private var tracking: NSTrackingArea?

    var hovered: ThumbView? {
        didSet {
            guard hovered !== oldValue else { return }
            oldValue?.showsClose = false
            if let h = hovered {
                h.showsClose = true
                addSubview(h, positioned: .above, relativeTo: nil)
            } else {
                // Back in order: each image over the one before it.
                for v in subviews.compactMap({ $0 as? ThumbView }).sorted(by: { $0.frame.minX < $1.frame.minX }) {
                    addSubview(v, positioned: .above, relativeTo: nil)
                }
            }
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = tracking { removeTrackingArea(t) }
        let t = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(t)
        tracking = t
    }

    /// A press between thumbnails is a press on the bar (ComposerView.mouseDown).
    override var mouseDownCanMoveWindow: Bool { false }

    override func mouseEntered(with event: NSEvent) { point(at: convert(event.locationInWindow, from: nil)) }
    override func mouseMoved(with event: NSEvent) { point(at: convert(event.locationInWindow, from: nil)) }
    override func mouseExited(with event: NSEvent) { hovered = nil }

    /// The thumbnail at a point: the one in front stays while the point is on it; otherwise the topmost one there.
    func point(at p: NSPoint) {
        if let h = hovered, h.superview === self, h.hotFrame.contains(p) { return }
        hovered = subviews.reversed().compactMap { $0 as? ThumbView }.first { $0.frame.contains(p) }
    }
}

/// The switch between ChatGPT, Claude and Gemini: a small capsule naming who answers next. A click (or Tab) steps
/// it on to the next.
final class ProviderPill: NSView {
    static let size = NSSize(width: 74, height: 24)
    /// Each service in its own colour: ChatGPT's green, Claude's terracotta, Gemini's blue.
    static let chatGPTColor = NSColor(srgbRed: 0.06, green: 0.60, blue: 0.47, alpha: 1)
    static let chatGPTColorDark = NSColor(srgbRed: 0.36, green: 0.82, blue: 0.68, alpha: 1)
    static let claudeColor = NSColor(srgbRed: 0.80, green: 0.42, blue: 0.29, alpha: 1)
    static let claudeColorDark = NSColor(srgbRed: 0.93, green: 0.58, blue: 0.45, alpha: 1)
    static let geminiColor = NSColor(srgbRed: 0.22, green: 0.45, blue: 0.87, alpha: 1)
    static let geminiColorDark = NSColor(srgbRed: 0.54, green: 0.71, blue: 0.98, alpha: 1)
    /// The same face and weight as the text beside it, a little smaller.
    private static let font = NSFont.systemFont(ofSize: 13)

    var provider: Provider = .openai { didSet { if provider != oldValue { redraw(fade: true) } } }
    var onClick: (() -> Void)?
    private var hovering = false { didSet { if hovering != oldValue { redraw(fade: true) } } }
    private var pressed = false { didSet { if pressed != oldValue { redraw(fade: false) } } }
    private var tracking: NSTrackingArea?

    init() {
        super.init(frame: NSRect(origin: .zero, size: Self.size))
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        setAccessibilityRole(.button)
        setAccessibilityLabel(provider.name)
    }

    required init?(coder: NSCoder) { fatalError() }

    private func redraw(fade: Bool) {
        if fade {
            let t = CATransition()
            t.type = .fade
            t.duration = 0.16
            layer?.add(t, forKey: "state")
        }
        needsDisplay = true
        setAccessibilityLabel(provider.name)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let lift: CGFloat = pressed ? 0.07 : hovering ? 0.035 : 0
        let light: NSColor, onDark: NSColor
        switch provider {
        case .openai: (light, onDark) = (Self.chatGPTColor, Self.chatGPTColorDark)
        case .claude: (light, onDark) = (Self.claudeColor, Self.claudeColorDark)
        case .gemini: (light, onDark) = (Self.geminiColor, Self.geminiColorDark)
        }
        let fill = (dark ? onDark : light).withAlphaComponent((dark ? 0.20 : 0.13) + lift)
        let text = dark ? onDark : light.blended(withFraction: 0.12, of: .black) ?? light
        fill.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill()

        // Centred by the capital letters, not the line box, which would sit too high for a name without descenders.
        // That puts them on one line with the capitals of the text beside it.
        let font = Self.font
        let name = NSAttributedString(string: provider.name, attributes: [.font: font, .foregroundColor: text])
        let scale = window?.backingScaleFactor ?? 2
        let baseline = (bounds.height - font.capHeight) / 2
        let x = (bounds.width - name.size().width) / 2
        name.draw(at: NSPoint(x: round(x * scale) / scale, y: round((baseline + font.descender) * scale) / scale))
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = tracking { removeTrackingArea(t) }
        let t = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(t)
        tracking = t
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseDown(with event: NSEvent) { pressed = true }
    override func mouseUp(with event: NSEvent) {
        guard pressed else { return }
        pressed = false
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }
}
