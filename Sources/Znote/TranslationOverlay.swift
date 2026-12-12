import AppKit
import AVFoundation
import Foundation

/// Reads text aloud. The overlay's real one is the system's speech
/// synthesizer (on this Mac, nothing sent anywhere); the self-test puts a
/// recorder in its place — tests make no sound.
protocol SpeechOutput: AnyObject {
    /// Whether there is a voice for `language` at all.
    func canSpeak(_ language: String) -> Bool
    /// Start reading; `finished` is called on the main queue when it ends by itself.
    func speak(_ text: String, language: String, finished: @escaping () -> Void)
    func stop()
}

final class SystemSpeech: NSObject, SpeechOutput, AVSpeechSynthesizerDelegate {
    private let synthesizer = AVSpeechSynthesizer()
    private var finished: (() -> Void)?

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    /// The best installed voice for a language code as the translation
    /// service names it ("en", "ja", "zh-CN"): the highest quality one,
    /// preferring the usual regional variant.
    static func voice(for language: String) -> AVSpeechSynthesisVoice? {
        let preferred = ["en": "en-US", "zh": "zh-CN", "ja": "ja-JP", "ko": "ko-KR", "fr": "fr-FR",
                         "de": "de-DE", "es": "es-ES", "pt": "pt-BR", "ru": "ru-RU", "it": "it-IT"]
        let base = language.split(separator: "-").first.map(String.init) ?? language
        let candidates = AVSpeechSynthesisVoice.speechVoices().filter { $0.language.hasPrefix(base + "-") || $0.language == base }
        let wanted = language.contains("-") ? language : (preferred[base] ?? base)
        // An enhanced or premium voice if the user has downloaded one;
        // otherwise the system's own default for the language (Samantha for
        // en-US), not whichever compact voice happens to be listed first.
        let better = candidates.filter { $0.quality.rawValue > AVSpeechSynthesisVoiceQuality.default.rawValue }
        if let best = better.max(by: { a, b in
            if a.quality.rawValue != b.quality.rawValue { return a.quality.rawValue < b.quality.rawValue }
            return (a.language == wanted ? 1 : 0) < (b.language == wanted ? 1 : 0)
        }) { return best }
        return AVSpeechSynthesisVoice(language: wanted) ?? candidates.first
    }

    func canSpeak(_ language: String) -> Bool { SystemSpeech.voice(for: language) != nil }

    func speak(_ text: String, language: String, finished: @escaping () -> Void) {
        stop()
        guard let voice = SystemSpeech.voice(for: language) else { return finished() }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voice
        self.finished = finished
        synthesizer.speak(utterance)
        log("Speech: reading \(text.count) characters in \(voice.language) (\(voice.name))")
    }

    func stop() {
        finished = nil
        if synthesizer.isSpeaking { synthesizer.stopSpeaking(at: .immediate) }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        DispatchQueue.main.async {
            let done = self.finished
            self.finished = nil
            done?()
        }
    }
}

// MARK: - Translation Overlay

/// Floating overlay that shows a loading animation immediately, then translation results.
/// Dismiss with click-outside, Escape, or Right Option tap again.
class TranslationOverlay: NSObject {
    private var panel: NSPanel?
    private var loadingView: LoadingDotsView?
    private var globalClickMonitor: Any?
    private var globalKeyMonitor: Any?
    private var translatedText: String = ""
    private var dismissed = false
    private var savedTopCenter: NSPoint?  // Save position so result appears in same spot

    /// What reads the text aloud. Replaced by a recorder in the self-test.
    var speech: SpeechOutput = SystemSpeech()
    private var readings: [(button: IconButton, spoken: TranslationService.Spoken, label: String)] = []
    /// The button whose text is being read now, if any.
    private weak var speaking: IconButton?

    // Exposed for the self-test.
    private(set) var speakOriginalButton: IconButton?
    private(set) var speakTranslationButton: IconButton?
    private(set) var copyButton: IconButton?
    private(set) var correctionLabel: NSTextField?
    private(set) var correctButton: IconButton?
    private(set) var noteButton: IconButton?
    var window: NSWindow? { panel }

    var isShowing: Bool { panel != nil }

    // MARK: - Show Loading (call immediately on Right ⌥ tap)

    /// - Parameter near: where to put it; the pointer's position by default.
    func showLoading(near point: NSPoint? = nil) {
        hide()
        dismissed = false

        let width: CGFloat = 120
        let height: CGFloat = 48

        // Loading dots animation
        let dots = LoadingDotsView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        self.loadingView = dots

        // Container
        let container = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor(white: 0.08, alpha: 0.94).cgColor
        container.layer?.cornerRadius = 14
        container.layer?.masksToBounds = true
        container.addSubview(dots)

        // Panel
        let p = makePanel(width: width, height: height)
        p.contentView = container

        // Position near mouse and save anchor point
        let mouse = point ?? NSEvent.mouseLocation
        positionPanel(p, nearMouse: mouse)
        savedTopCenter = NSPoint(
            x: p.frame.midX,
            y: p.frame.maxY
        )

        p.orderFront(nil)
        self.panel = p
        dots.startAnimating()

        setupMonitors()
        log("TranslationOverlay: loading shown")
    }

    // MARK: - Show Result (replaces loading with translation + copy button)

    /// - Parameters:
    ///   - speakOriginal, speakTranslation: what the two Speak buttons
    ///     read; nil (or a language with no voice on this Mac) leaves that
    ///     button out.
    ///   - correction: misspellings found in the original, shown as a line
    ///     of "wrong → right" above the translation.
    ///   - onCorrect: puts the corrected words into the document; with it
    ///     (and a correction) there is a Correct button.
    ///   - onNote: opens the note panel for the selection; with it there is
    ///     a Note button. Called after the overlay has closed.
    ///   - failed: `text` says the translation failed — dimmed, and not
    ///     something to copy.
    ///   - live: false for the self-test — the panel is built but not shown,
    ///     and nothing outside it is watched.
    func showResult(_ text: String, speakOriginal: TranslationService.Spoken? = nil,
                    speakTranslation: TranslationService.Spoken? = nil,
                    correction: TranslationService.Correction? = nil, onCorrect: (() -> Void)? = nil,
                    onNote: (() -> Void)? = nil, failed: Bool = false, live: Bool = true) {
        // If user dismissed while waiting, don't show result
        guard !dismissed || !live else {
            log("TranslationOverlay: dismissed before result arrived, ignoring")
            return
        }
        stopSpeaking()
        func readable(_ spoken: TranslationService.Spoken?) -> TranslationService.Spoken? {
            spoken.flatMap { speech.canSpeak($0.language) && !$0.text.isEmpty ? $0 : nil }
        }
        let original = readable(speakOriginal), translation = failed ? nil : readable(speakTranslation)
        readings = []

        loadingView?.stopAnimating()
        loadingView = nil
        self.translatedText = text

        let padding: CGFloat = 16
        let maxTextWidth: CGFloat = 360
        let btnHeight: CGFloat = IconButton.side
        let btnWidth: CGFloat = IconButton.side
        let btnGap: CGFloat = 4
        // Wide enough for every button there will be.
        let canCorrect = onCorrect != nil && correction?.changes.isEmpty == false
        // The bottom row: Note on the left, Speak and Copy on the right.
        let widths: [CGFloat] = (failed ? [] : [btnWidth]) + [original, translation].compactMap { $0.map { IconButton.width(badge: $0.tag) } }
            + (onNote == nil ? [] : [btnWidth])
        let minPanelWidth: CGFloat = max(140, padding * 2 + widths.reduce(0, +) + btnGap * CGFloat(max(widths.count - 1, 0)))

        // --- Translated text ---
        let textField = NSTextField(wrappingLabelWithString: text)
        textField.isEditable = false
        textField.isSelectable = false
        textField.isBordered = false
        textField.drawsBackground = false
        textField.textColor = failed ? NSColor(white: 0.6, alpha: 1) : .white
        textField.font = NSFont.systemFont(ofSize: 14, weight: .regular)
        textField.preferredMaxLayoutWidth = maxTextWidth
        textField.lineBreakMode = .byWordWrapping
        let textSize = textField.fittingSize

        // --- Misspellings in the original ---
        // The Correct button sits at the end of this line, not with the others:
        // it acts on these words.
        let correctReserve: CGFloat = canCorrect ? btnWidth + btnGap : 0
        var correctionField: NSTextField?
        var correctionSize = NSSize.zero
        if let correction, !correction.changes.isEmpty {
            let field = NSTextField(wrappingLabelWithString: "")
            field.attributedStringValue = TranslationOverlay.correctionLine(correction)
            field.isSelectable = false
            field.drawsBackground = false
            field.preferredMaxLayoutWidth = maxTextWidth - correctReserve
            correctionSize = field.fittingSize
            correctionField = field
        }
        correctionLabel = correctionField
        let correctionGap: CGFloat = correctionField == nil ? 0 : 6

        // --- Calculate panel size ---
        let contentWidth = max(textSize.width, correctionSize.width + correctReserve)
        let panelWidth = max(min(contentWidth + padding * 2 + 4, maxTextWidth + padding * 2), minPanelWidth)
        let panelHeight = textSize.height + correctionSize.height + correctionGap + btnHeight + padding * 2.1

        // --- Container ---
        let container = NSView(frame: NSRect(x: 0, y: 0, width: panelWidth, height: panelHeight))
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor(white: 0.08, alpha: 0.94).cgColor
        container.layer?.cornerRadius = 14
        container.layer?.masksToBounds = true

        // Layout (macOS: 0,0 = bottom-left)
        let btnY: CGFloat = padding * 0.6
        let textY = btnY + btnHeight + padding * 0.4
        textField.frame = NSRect(x: padding, y: textY, width: panelWidth - padding * 2, height: textSize.height)

        container.addSubview(textField)
        if let correctionField {
            correctionField.frame = NSRect(x: padding, y: textField.frame.maxY + correctionGap,
                                           width: panelWidth - padding * 2 - correctReserve, height: correctionSize.height)
            container.addSubview(correctionField)
        }

        // --- Buttons, each where what it acts on is ---
        // Icons only; what each does is its tooltip. A little past the
        // text's edges, so the glyphs line up with it rather than their frames.
        let overhang: CGFloat = 5

        // Bottom right: Speak the original, Speak the translation, Copy.
        var right = panelWidth - padding + overhang
        func place(_ button: IconButton) {
            button.frame = NSRect(x: right - button.frame.width, y: btnY, width: button.frame.width, height: btnHeight)
            right = button.frame.minX - btnGap
            container.addSubview(button)
        }
        copyButton = nil
        if !failed {
            let copyBtn = IconButton(symbol: "doc.on.doc", label: L("translation.copy"))
            copyBtn.onClick = { [weak self] in self?.doCopy(button: copyBtn) }
            place(copyBtn)
            copyButton = copyBtn
        }
        // Each says which language it reads; the translation's is nearer Copy.
        func speakButton(_ spoken: TranslationService.Spoken?, _ label: String) -> IconButton? {
            guard let spoken else { return nil }
            let button = IconButton(symbol: TranslationOverlay.speakSymbol, label: label, badge: spoken.tag)
            button.onClick = { [weak self, weak button] in button.map { self?.toggleSpeaking($0) } }
            place(button)
            readings.append((button, spoken, label))
            return button
        }
        speakTranslationButton = speakButton(translation, L("translation.speak_translation"))
        speakOriginalButton = speakButton(original, L("translation.speak_original"))

        // End of the misspellings line, level with its first row: Correct.
        correctButton = nil
        if canCorrect, let onCorrect, let correctionField {
            // The colour of the corrected words: this is what puts them in.
            let correctBtn = IconButton(symbol: "wand.and.stars", label: L("translation.correct"),
                                        tint: TranslationOverlay.correctionColor)
            correctBtn.onClick = { [weak self] in
                log("TranslationOverlay: correct")
                onCorrect()
                self?.hide()
            }
            correctBtn.frame = NSRect(x: panelWidth - padding + overhang - btnWidth,
                                      y: correctionField.frame.maxY - 8 - btnHeight / 2, width: btnWidth, height: btnHeight)
            container.addSubview(correctBtn)
            correctButton = correctBtn
        }

        // Bottom left, apart from the rest: Note — it leaves the translation.
        noteButton = nil
        if let onNote {
            let noteBtn = IconButton(symbol: "square.and.pencil", label: L("translation.note"))
            noteBtn.onClick = { [weak self] in
                log("TranslationOverlay: note")
                self?.hide()
                onNote()
            }
            noteBtn.frame = NSRect(x: padding - overhang, y: btnY, width: btnWidth, height: btnHeight)
            container.addSubview(noteBtn)
            noteButton = noteBtn
        }

        // Remove old panel, build new one
        removeMonitors()
        panel?.orderOut(nil)

        let p = makePanel(width: panelWidth, height: panelHeight)
        p.contentView = container

        // Position: keep top-center aligned with loading panel's position
        self.panel = p
        guard live else { return }

        if let anchor = savedTopCenter {
            let x = anchor.x - panelWidth / 2
            let y = anchor.y - panelHeight
            p.setFrameOrigin(NSPoint(x: x, y: y))
            clampToScreen(panel: p)
        } else {
            positionPanel(p, nearMouse: NSEvent.mouseLocation)
        }

        p.orderFront(nil)
        self.panel = p

        setupMonitors()
        log("TranslationOverlay: result shown")
    }

    static let correctionColor = NSColor(calibratedRed: 1.0, green: 0.78, blue: 0.35, alpha: 1)
    static let speakSymbol = "speaker.wave.2"

    /// "recieved → received   mesage → message": the word as written in
    /// grey, the word as it should be in amber. At most six, then "…".
    static func correctionLine(_ correction: TranslationService.Correction) -> NSAttributedString {
        let font = NSFont.systemFont(ofSize: 12, weight: .regular)
        let dim: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor(white: 0.55, alpha: 1)]
        let right: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium),
            .foregroundColor: correctionColor,
        ]
        let line = NSMutableAttributedString()
        let shown = correction.changes.prefix(6)
        for (index, change) in shown.enumerated() {
            if index > 0 { line.append(NSAttributedString(string: "   ", attributes: dim)) }
            // No-break spaces: a pair never wraps in the middle.
            line.append(NSAttributedString(string: change.from.replacingOccurrences(of: " ", with: "\u{00A0}") + "\u{00A0}→\u{00A0}", attributes: dim))
            line.append(NSAttributedString(string: change.to.replacingOccurrences(of: " ", with: "\u{00A0}"), attributes: right))
        }
        if correction.changes.count > shown.count { line.append(NSAttributedString(string: "   …", attributes: dim)) }
        return line
    }

    // MARK: - Hide

    func hide() {
        dismissed = true
        loadingView?.stopAnimating()
        loadingView = nil
        removeMonitors()
        stopSpeaking()
        guard panel != nil else { return }
        panel?.orderOut(nil)
        panel = nil
        log("TranslationOverlay: hidden")
    }

    /// Something was typed in the other app while the overlay was up: what
    /// was selected there may no longer be, and pasting over it would put
    /// the text somewhere else. No more Correct button.
    func selectionMayBeGone() {
        correctButton?.removeFromSuperview()
        correctButton = nil
    }

    // MARK: - Read aloud

    /// A Speak button: start reading its side, or stop if it is the one
    /// being read. Only one is read at a time.
    private func toggleSpeaking(_ button: IconButton) {
        let wasReading = speaking === button
        stopSpeaking()
        guard !wasReading, let reading = readings.first(where: { $0.button === button }) else { return }
        speaking = button
        button.update(symbol: "stop.fill", label: L("translation.stop"))
        speech.speak(reading.spoken.text, language: reading.spoken.language) { [weak self, weak button] in
            guard let self, let button, self.speaking === button else { return }
            self.speaking = nil
            button.update(symbol: TranslationOverlay.speakSymbol, label: reading.label)
        }
    }

    private func stopSpeaking() {
        guard let button = speaking else { return }
        speaking = nil
        speech.stop()
        if let reading = readings.first(where: { $0.button === button }) {
            button.update(symbol: TranslationOverlay.speakSymbol, label: reading.label)
        }
    }

    // MARK: - Copy

    private func doCopy(button: IconButton) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(translatedText, forType: .string)
        log("TranslationOverlay: copied to clipboard")

        button.update(symbol: "checkmark", label: L("history.copied"))

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            self?.hide()
        }
    }

    // MARK: - Panel Factory

    private func makePanel(width: CGFloat, height: CGFloat) -> NSPanel {
        let p = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.level = .floating
        p.hasShadow = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.isMovableByWindowBackground = true
        return p
    }

    // MARK: - Positioning

    private func positionPanel(_ panel: NSPanel, nearMouse mouse: NSPoint) {
        let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) ?? NSScreen.main
        guard let sf = screen?.visibleFrame else { return }

        var x = mouse.x + 12
        var y = mouse.y - panel.frame.height - 12

        x = min(x, sf.maxX - panel.frame.width - 8)
        x = max(x, sf.minX + 8)
        y = max(y, sf.minY + 8)
        y = min(y, sf.maxY - panel.frame.height - 8)

        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }

    private func clampToScreen(panel: NSPanel) {
        let screen = NSScreen.screens.first(where: { $0.frame.intersects(panel.frame) }) ?? NSScreen.main
        guard let sf = screen?.visibleFrame else { return }

        var origin = panel.frame.origin
        origin.x = min(origin.x, sf.maxX - panel.frame.width - 8)
        origin.x = max(origin.x, sf.minX + 8)
        origin.y = max(origin.y, sf.minY + 8)
        origin.y = min(origin.y, sf.maxY - panel.frame.height - 8)

        panel.setFrameOrigin(origin)
    }

    // MARK: - Dismiss Monitors

    private func setupMonitors() {
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.hide()
        }
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 { self?.hide() } else { self?.selectionMayBeGone() }
        }
    }

    private func removeMonitors() {
        if let m = globalClickMonitor { NSEvent.removeMonitor(m); globalClickMonitor = nil }
        if let m = globalKeyMonitor { NSEvent.removeMonitor(m); globalKeyMonitor = nil }
    }
}

// MARK: - Loading Dots Animation

/// Three dots that pulse in sequence — clean loading indicator.
class LoadingDotsView: NSView {
    private var animationTimer: Timer?
    private var phase: Int = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = .clear
    }

    required init?(coder: NSCoder) { fatalError() }

    func startAnimating() {
        phase = 0
        animationTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in
            self?.phase += 1
            self?.needsDisplay = true
        }
    }

    func stopAnimating() {
        animationTimer?.invalidate()
        animationTimer = nil
    }

    override func draw(_ dirtyRect: NSRect) {
        let dotSize: CGFloat = 7
        let spacing: CGFloat = 10
        let totalWidth = dotSize * 3 + spacing * 2
        let startX = (bounds.width - totalWidth) / 2
        let centerY = bounds.height / 2

        for i in 0..<3 {
            let x = startX + CGFloat(i) * (dotSize + spacing)
            let isActive = (i == phase % 3)
            let white: CGFloat = isActive ? 0.85 : 0.35
            let size = isActive ? dotSize + 1.5 : dotSize
            let offset = isActive ? -0.75 : 0.0

            let rect = NSRect(
                x: x + CGFloat(offset),
                y: centerY - size / 2,
                width: size,
                height: size
            )
            let path = NSBezierPath(ovalIn: rect)
            NSColor(white: white, alpha: 1.0).setFill()
            path.fill()
        }
    }
}

// MARK: - Icon Button

/// A small symbol that is a button: no title, a faint plate under the
/// pointer, what it does as its tooltip. Works in a non-activating floating
/// panel, which a real NSButton does not reliably.
class IconButton: NSView {
    static let side: CGFloat = 26

    private(set) var symbol: String
    private(set) var label: String
    private let icon = NSImageView()
    private let badge: NSTextField?
    private static let badgeFont = NSFont.systemFont(ofSize: 9.5, weight: .semibold)

    /// The button's width with a few letters before the symbol.
    static func width(badge: String?) -> CGFloat {
        guard let badge else { return side }
        return side + ceil((badge as NSString).size(withAttributes: [.font: badgeFont]).width) + 4
    }
    private var hovered = false
    private var pressed = false
    var onClick: (() -> Void)?

    /// - Parameter badge: a few letters shown before the symbol ("EN").
    init(symbol: String, label: String, tint: NSColor = NSColor(white: 0.78, alpha: 1), badge: String? = nil) {
        self.symbol = symbol
        self.label = label
        self.badge = badge.map { NSTextField(labelWithString: $0) }
        super.init(frame: NSRect(x: 0, y: 0, width: IconButton.width(badge: badge), height: IconButton.side))
        wantsLayer = true
        layer?.cornerRadius = 6
        icon.contentTintColor = tint
        icon.imageScaling = .scaleNone
        icon.frame = NSRect(x: bounds.width - IconButton.side, y: 0, width: IconButton.side, height: IconButton.side)
        addSubview(icon)
        if let text = self.badge {
            text.font = IconButton.badgeFont
            text.textColor = tint.withAlphaComponent(0.75)
            text.sizeToFit()
            text.frame.origin = NSPoint(x: 5, y: (bounds.height - text.frame.height) / 2)
            addSubview(text)
        }
        update(symbol: symbol, label: label)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not implemented") }

    func update(symbol: String, label: String) {
        self.symbol = symbol
        self.label = label
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 13, weight: .medium))
        toolTip = label
        setAccessibilityLabel(label)
    }

    private func plate() {
        layer?.backgroundColor = NSColor(white: 1, alpha: pressed ? 0.24 : hovered ? 0.12 : 0).cgColor
    }

    // The image view is decoration: clicks are the button's.
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }

    override func mouseEntered(with event: NSEvent) { hovered = true; plate() }
    override func mouseExited(with event: NSEvent) { hovered = false; plate() }

    override func mouseDown(with event: NSEvent) { pressed = true; plate() }

    override func mouseUp(with event: NSEvent) {
        pressed = false
        plate()
        let loc = convert(event.locationInWindow, from: nil)
        if bounds.contains(loc) { onClick?() }
    }
}
