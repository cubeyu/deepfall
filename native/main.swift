import AppKit
import AVFoundation
import Carbon
import EventKit
import SoundAnalysis

// The login item's host parent, before any other top-level code or NSApplication (see Host.swift).
if CommandLine.arguments.count > 1, CommandLine.arguments[1] == "--host" { Host.run(Array(CommandLine.arguments.dropFirst(2))) }
Lang.settle()

// Keep the host app in front unless the user is editing, selecting text or recording a shortcut.
final class Panel: NSPanel {
    var editing = false, recording = false
    var reading = false
    var contextMenu: (() -> NSMenu)?
    var closeText: (() -> Void)?
    override var canBecomeKey: Bool { editing || recording || reading }
    override func sendEvent(_ event: NSEvent) {
        if reading, event.type == .keyDown, event.keyCode == kVK_Escape,
           !(firstResponder is Entry) { closeText?(); return }
        // Keep the text views' own cut/copy/paste menus.
        if event.type == .rightMouseDown, let view = contentView,
           !(view.hitTest(event.locationInWindow) is NSTextView), let menu = contextMenu?() {
            NSMenu.popUpContextMenu(menu, with: event, for: view)
            return
        }
        super.sendEvent(event)
    }
    override var canBecomeMain: Bool { false }
}

final class Entry: NSTextView {
    var submit: () -> Void = {}
    var cancel: () -> Void = {}
    var changed: () -> Void = {}
    var placeholder = "" { didSet { if placeholder != oldValue { needsDisplay = true } } }
    // The bar's size (#618), for the notice drawn in the empty box.
    var zoom: CGFloat = 1
    // This session's sent lines, in memory only and newest last. ↑ on the first line starts
    // walking them, keeping an unsent draft; ↓ back past the newest returns that draft.
    var history = [String](), walk: Int?, draft = ""
    func remember(_ text: String) {
        history.removeAll { $0 == text }
        history = Array((history + [text]).suffix(30))
        walk = nil
    }
    func recall(_ step: Int) -> Bool {
        let text = string as NSString, at = selectedRange().location
        // Off the first or last visual line, wrapped lines included, the arrow keys move the caret as usual.
        let line = { (i: Int) in self.firstRect(forCharacterRange: NSRange(location: i, length: 0), actualRange: nil).midY }
        let edge = abs(line(at) - line(step < 0 ? 0 : text.length)) < 1
        // Edited after a recall: no longer walking, so the arrows move the caret again.
        if let w = walk, history[w] != string { walk = nil }
        guard edge, !history.isEmpty, walk != nil || step < 0 else { return false }
        if walk == nil { draft = string }
        let to = min(max((walk ?? history.count) + step, 0), history.count)
        walk = to < history.count ? to : nil
        string = walk.map { history[$0] } ?? draft
        setSelectedRange(NSRange(location: (string as NSString).length, length: 0))
        didChangeText()
        return true
    }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if string.isEmpty && !hasMarkedText() {
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byTruncatingTail
            let line = NSRect(x: 11 * zoom, y: 0, width: max(0, bounds.width - 16 * zoom), height: bounds.height)
            (placeholder as NSString).draw(in: line, withAttributes: [
                .foregroundColor: ink(0.75), .paragraphStyle: style, .font: font ?? NSFont.systemFont(ofSize: 13 * zoom)])
        }
    }
    override func didChangeText() { super.didChangeText(); needsDisplay = true; changed() }
    override func keyDown(with e: NSEvent) {
        if !hasMarkedText() {
            switch Int(e.keyCode) {
            case kVK_Return, kVK_ANSI_KeypadEnter:
                if e.modifierFlags.contains(.shift) { insertNewlineIgnoringFieldEditor(nil) }
                else { submit() }
                return
            case kVK_Escape: cancel(); return
            case kVK_UpArrow, kVK_DownArrow:
                // ⇧, ⌥, ⌘ and ⌃ with an arrow keep their text meaning.
                if e.modifierFlags.isDisjoint(with: [.shift, .option, .command, .control]), recall(Int(e.keyCode) == kVK_UpArrow ? -1 : 1) { return }
            default: break
            }
        }
        super.keyDown(with: e)
    }
    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        if e.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command {
            switch e.charactersIgnoringModifiers {
            case "v": pasteAsPlainText(nil)
            case "c": copy(nil)
            case "x": cut(nil)
            case "a": selectAll(nil)
            case "z": undoManager?.undo()
            default: return super.performKeyEquivalent(with: e)
            }
            return true
        }
        return super.performKeyEquivalent(with: e)
    }
}

// NSButton's tracking loop would keep the audio and the ready cue waiting until mouse-up.
final class MicButton: NSButton {
    var listening: () -> Bool = { false }
    var hold: () -> Void = {}, releaseHold: (Bool) -> Void = { _ in }
    private var timer: Timer?, down = 0.0, holding = false
    var pressing: Bool { timer != nil }
    private var origin = NSPoint.zero
    func reset() {
        timer?.invalidate()
        timer = nil
        holding = false
    }
    override func mouseDown(with event: NSEvent) {
        reset()
        if listening() { sendAction(action, to: target); return }
        down = event.timestamp
        origin = NSEvent.mouseLocation
        timer = Timer.scheduledTimer(timeInterval: 0.35, target: self, selector: #selector(checkPress), userInfo: nil, repeats: true)
    }
    @objc private func checkPress(_ timer: Timer) {
        // A release lost to another window must never become a click or finish a draft.
        if NSEvent.pressedMouseButtons & 1 == 0 {
            reset()
            releaseHold(false)
        } else if !holding {
            holding = true
            hold()
        }
    }
    override func mouseUp(with event: NSEvent) {
        guard timer != nil else { return }
        let held = holding, at = NSEvent.mouseLocation
        // The capsule can resize as a task finishes under the pointer.
        let inside = bounds.contains(convert(event.locationInWindow, from: nil)) || hypot(at.x - origin.x, at.y - origin.y) < 12
        reset()
        if held { releaseHold(inside) }
        else if inside && event.timestamp - down < 0.35 && !listening() { sendAction(action, to: target) }
    }
}

// One recording held in memory as 16 kHz mono 16-bit PCM, the canonical WAV
// DSH's speech service accepts; written to a 0600 temp file only when sent.
final class Voice {
    static let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!
    static let limit = 115 * 32000
    private(set) var engine = AVAudioEngine()
    let gate = SpeechGate()
    let draft: Bool
    private var whole = Data(), end: DispatchTime?
    init(draft: Bool) { self.draft = draft }
    // Ready once real audio arrives after each start or rebuild; none for 3 s rebuilds the engine once.
    let watch = AudioWatch()
    private var active = false, failures = 0, observer: NSObjectProtocol?, retry: DispatchWorkItem?

    // The converter keeps its resampler state from one buffer to the next.
    static func convert(_ buffer: AVAudioPCMBuffer, _ converter: AVAudioConverter) -> Data {
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * 16000 / buffer.format.sampleRate) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return Data() }
        var fed = false
        _ = converter.convert(to: out, error: nil) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        return out.int16ChannelData.map { Data(bytes: $0[0], count: Int(out.frameLength) * 2) } ?? Data()
    }
    func start() throws {
        if !draft { try gate.prepare() }
        active = true
        watch.silent = { [weak self] in self?.restart(after: 0) }
        // Still nothing 3 s after the one rebuild: close the microphone and say so, as on Windows.
        watch.gone = { [weak self] in self?.stop(); self?.gate.failure(.silent) }
        do { try run() } catch { stop(); throw error }
    }
    private func run() throws {
        let engine = self.engine, input = engine.inputNode, source = input.outputFormat(forBus: 0)
        guard AVCaptureDevice.default(for: .audio) != nil, source.sampleRate > 0, source.channelCount > 0,
              let converter = AVAudioConverter(from: source, to: Voice.format) else { throw CocoaError(.featureUnsupported) }
        converter.downmix = true
        input.installTap(onBus: 0, bufferSize: 4096, format: source) { [weak self] buffer, _ in
            let arrived = DispatchTime.now()
            let data = Voice.convert(buffer, converter)
            DispatchQueue.main.async {
                guard let self, self.engine === engine, engine.isRunning else { return }
                if !self.watch.ready, AudioWatch.real(data) { self.watch.heard() }
                if !self.draft { self.gate.feed(data); return }
                guard self.watch.ready else { return }
                self.whole.append(data)
                if self.whole.count > Voice.limit { self.gate.failure(.limit); return }
                guard let end = self.end, arrived >= end else { return }
                self.stop()
                // Reject silence and isolated clicks, without cutting or gating quiet words.
                let sound = self.whole.withUnsafeBytes { $0.bindMemory(to: Int16.self).reduce(0) { $0 + ($1.magnitude > 16 ? 1 : 0) } }
                guard sound >= 1600 else { self.gate.failure(.empty); return }
                self.gate.utterance(self.whole)
                self.whole = Data()
            }
        }
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            if let self, self.draft && self.watch.ready { self.gate.failure(.device); return }
            self?.watch.lost()
            self?.restart(after: 0.2)
        }
        engine.prepare()
        try engine.start()
        watch.arm()
    }
    // Opening the mic switches AirPods to the call profile, so the system stops the engine and
    // posts a burst of changes: once it settles, rebuild on a fresh engine with the new format.
    private func restart(after delay: Double) {
        retry?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.active else { return }
            if self.draft && self.watch.ready { self.gate.failure(.device); return }
            self.stop(); self.active = true
            self.engine = AVAudioEngine()
            do { try self.run(); self.failures = 0 } catch {
                self.failures += 1
                if self.failures < 3 { self.restart(after: 0.5) } else { self.stop(); self.gate.failure(.device) }
            }
        }
        retry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
    // Wait for the tap containing the release, including the converter's small delay.
    // A device that stops delivering buffers must not send a truncated recording.
    func finishDraft() {
        guard active, watch.ready else { gate.failure(.empty); return }
        end = .now() + .milliseconds(60)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            if let self, self.active { self.gate.failure(.device) }
        }
    }
    func stop() {
        guard active else { return }
        active = false
        retry?.cancel()
        watch.stop()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }
    static func write(_ pcm: Data) -> String? {
        var wav = Data()
        func put<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { wav.append(contentsOf: $0) } }
        wav.append(contentsOf: Array("RIFF".utf8)); put(UInt32(36 + pcm.count)); wav.append(contentsOf: Array("WAVEfmt ".utf8))
        put(UInt32(16)); put(UInt16(1)); put(UInt16(1)); put(UInt32(16000)); put(UInt32(32000)); put(UInt16(2)); put(UInt16(16))
        wav.append(contentsOf: Array("data".utf8)); put(UInt32(pcm.count))
        let path = NSTemporaryDirectory() + "deepfall-voice-\(UUID().uuidString).wav"
        return FileManager.default.createFile(atPath: path, contents: wav + pcm, attributes: [.posixPermissions: 0o600]) ? path : nil
    }
}

// SoundAnalysis classifies speech locally. Keep only a short lead-in while
// waiting, and hand complete utterances to the host's transcriber.
final class SpeechGate: NSObject, SNResultsObserving {
    private let analyzer = SNAudioStreamAnalyzer(format: Voice.format)
    private let work = DispatchQueue(label: "app.deepfall.speech")
    private var pcm = Data()
    private var frames: Int64 = 0, lastSpeech: Int64 = 0, lastCandidate: Int64 = -16000
    // A failed analysis, the microphone gone for good (an unplugged headset with no other input), or only silence after a rebuild.
    enum Failure { case analysis, device, silent, empty, limit }
    private(set) var speaking = false { didSet { if speaking != oldValue { speakingChanged(speaking) } } }
    var utterance: (Data) -> Void = { _ in }
    var failure: (Failure) -> Void = { _ in }
    var speakingChanged: (Bool) -> Void = { _ in }

    func prepare() throws {
        let request = try SNClassifySoundRequest(classifierIdentifier: .version1)
        request.windowDuration = CMTime(value: 1, timescale: 2)
        request.overlapFactor = 0.75
        try analyzer.add(request, withObserver: self)
    }
    func feed(_ data: Data) {
        let count = data.count / 2
        guard count > 0, let buffer = AVAudioPCMBuffer(pcmFormat: Voice.format, frameCapacity: AVAudioFrameCount(count)),
              let samples = buffer.int16ChannelData else { return }
        buffer.frameLength = buffer.frameCapacity
        data.copyBytes(to: UnsafeMutableRawBufferPointer(start: samples[0], count: data.count))
        let start = frames
        frames += Int64(count)
        pcm.append(data)
        // 115 s in one go: what was said so far goes to the transcriber instead of being dropped.
        if pcm.count > Voice.limit {
            let segment = pcm
            pcm = Data()
            speaking = false
            utterance(segment)
        }
        work.async { [weak self] in self?.analyzer.analyze(buffer, atAudioFramePosition: start) }
    }
    func request(_ request: SNRequest, didProduce result: SNResult) {
        guard let result = result as? SNClassificationResult else { return }
        let end = Int64((result.timeRange.end.seconds * 16000).rounded())
        let confidence = result.classifications.first(where: { $0.identifier == "speech" })?.confidence ?? 0
        DispatchQueue.main.async { [weak self] in self?.observe(end, confidence) }
    }
    func request(_ request: SNRequest, didFailWithError error: Error) {
        DispatchQueue.main.async { [weak self] in self?.failure(.analysis) }
    }
    private func observe(_ end: Int64, _ score: Double) {
        // Overlapping windows of quiet background noise can score above 0.35.
        // Require clearer speech to start than to keep a soft ending.
        if score >= (speaking ? 0.50 : 0.60) {
            if end - lastCandidate <= 6000 { speaking = true }
            lastCandidate = end
            lastSpeech = end
        }
        if speaking && end - lastSpeech >= 24000 {
            let cut = pcm.count - Int(max(0, frames - lastSpeech - 4000)) * 2
            guard cut > 0 else { return }
            let segment = Data(pcm.prefix(cut))
            pcm.removeFirst(cut)
            speaking = false
            utterance(segment)
        }
        if !speaking {
            let keep = Int(max(0, frames - end) + 20000) * 2
            if pcm.count > keep { pcm.removeFirst(pcm.count - keep) }
        }
    }
}

// Whether audio has really arrived since the engine last (re)started: a Bluetooth headset switching to its
// call profile delivers nothing for a second or two. No audio within `wait` seconds asks for one rebuild,
// and one more only after audio came through again; none `wait` seconds after the rebuild either gives up.
final class AudioWatch {
    var changed: (Bool) -> Void = { _ in }
    var silent: () -> Void = {}, gone: () -> Void = {}
    private(set) var ready = false
    private var timer: DispatchWorkItem?, rebuilt = false
    let wait: Double
    init(wait: Double = 3) { self.wait = wait }
    func arm() {
        lost()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.ready else { return }
            if self.rebuilt { return self.gone() }
            self.rebuilt = true
            self.silent()
        }
        timer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
    }
    func lost() {
        timer?.cancel()
        timer = nil
        if ready { ready = false; changed(false) }
    }
    func heard() {
        guard !ready else { return }
        timer?.cancel()
        timer = nil
        ready = true
        rebuilt = false
        changed(true)
    }
    func stop() { timer?.cancel(); timer = nil }
    // Digital silence is what a stopped or switching device delivers; a live microphone never is all zero.
    static func real(_ data: Data) -> Bool { data.contains { $0 != 0 } }
}

// The reply bubble's time on screen: it stands still while the pointer rests on the panel and starts
// over when the pointer leaves.
final class HoldTimer {
    let seconds: Double
    var fire: () -> Void = {}
    private var timer: Timer?, inside = false
    private(set) var armed = false
    init(_ seconds: Double) { self.seconds = seconds }
    func start() { armed = true; schedule() }
    func cancel() { armed = false; schedule() }
    func hover(_ on: Bool) { inside = on; schedule() }
    private func schedule() {
        timer?.invalidate()
        timer = nil
        guard armed, !inside else { return }
        timer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            self?.armed = false
            self?.fire()
        }
    }
}

// The screen under the pointer, by display number; the panel wakes there and stays there while shown.
func displayNumber(_ screen: NSScreen) -> UInt32? { (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value }
func pointerDisplay(_ point: NSPoint = NSEvent.mouseLocation, in screens: [NSScreen] = NSScreen.screens) -> UInt32? {
    screens.first { NSMouseInRect(point, $0.frame, false) }.flatMap(displayNumber)
}

// Let the dismiss button straddle the corner without clipping it or
// losing hover when the pointer crosses the rounded edge of the glass.
final class CloseButton: NSButton {
    override func draw(_ dirtyRect: NSRect) {
        let c = NSPoint(x: bounds.midX, y: bounds.midY)
        let circle = NSBezierPath(ovalIn: bounds.insetBy(dx: 3, dy: 3))
        tone(NSColor(white: isHighlighted ? 0.17 : 0.29, alpha: 1), NSColor(white: isHighlighted ? 0.84 : 0.96, alpha: 1)).setFill()
        circle.fill()
        tone(NSColor(white: 1, alpha: 0.36), NSColor(white: 0, alpha: 0.22)).setStroke()
        circle.lineWidth = 0.75
        circle.stroke()
        let cross = NSBezierPath()
        for d in [-2.6, 2.6] {
            cross.move(to: NSPoint(x: c.x - 2.6, y: c.y - d))
            cross.line(to: NSPoint(x: c.x + 2.6, y: c.y + d))
        }
        ink(0.92).setStroke()
        cross.lineCapStyle = .round
        cross.lineWidth = 1.4
        cross.stroke()
    }
}

class Surface: NSView {
    var hover: (Bool) -> Void = { _ in }
    private var tracking: NSTrackingArea?
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
        if let window { hover(bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil))) }
    }
    override func mouseEntered(with event: NSEvent) { hover(true) }
    override func mouseExited(with event: NSEvent) { hover(false) }
}

final class Deepfall: NSObject, NSApplicationDelegate {
    let panel = Panel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    let surface = Surface(), glass = NSVisualEffectView(), shade = NSView()
    let tray = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    let blue = brand
    let title = NSButton(), closeButton = CloseButton(), stop = NSButton()
    let send = NSButton(), mic = MicButton()
    let expand = NSButton(), resumeTask = NSButton()
    static var idlePrompt: String { tr("想让我帮你做什么？") }
    var preview = ""
    var expanded: String? {
        didSet { panel.reading = expanded != nil }
    }
    let input = Entry(), caption = NSTextView()
    // No fill of its own: the text sits straight on the bar's glass.
    let box = NSScrollView(), transcript = NSScrollView()
    // The live drawer under the bar: the code Flash is writing and each step, off until the user opens it.
    // It is its own child window so that, while a task runs, it lets every click through to the app below.
    let drawer = NSScrollView(), log = NSTextView(), peek = NSButton(), strip = NSView()
    var logStep = false
    let drawerWin = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    var beat = "", drawerWas = false
    // While a task runs: its step and start, and a once-a-second redraw of the time beside the title; none when idle.
    var steps = 0, started: Date?, ticker: Timer?
    var traceOn = UserDefaults.standard.bool(forKey: "trace.open") { didSet { settings.changed() } }
    var phase = "ready", detail = "", reply = ""
    // Kept and saved with 空格 and 键 in it; shown with their English in the other language.
    var keys = "" { didSet { onboarding.setup.hotkey = shortcut } }
    var shortcut: String { keyName(keys) }
    func keyName(_ label: String) -> String { ["空格": tr("空格"), "键": tr("键")].reduce(label) { $0.replacingOccurrences(of: $1.key, with: $1.value) } }
    var blocked = [[String: String]]() { didSet { settings.changed() } }
    // Waking from collapsed picks the screen under the pointer; the panel stays on it while shown.
    var hidden = true { didSet { if oldValue && !hidden { home = pointerDisplay() } } }
    var home: UInt32?
    var showReply = false, error = false, finished = false
    var animations: Bool? { didSet { settings.changed() } }
    var mouse: Bool? { didSet { settings.changed() } }
    var flash: Timer?
    let bubble = HoldTimer(24)
    private let borrowHint = HoldTimer(2)
    // The length of the recording being transcribed, in bytes of 16 kHz 16-bit audio.
    var pendingBytes = 0
    var previous: NSRunningApplication?
    var front: NSRunningApplication?
    var hotkey: EventHotKeyRef?
    var handler: EventHandlerRef?
    var combo: (key: UInt32, mods: UInt32)?
    var recorder: Any?, recordFrom: NSRunningApplication?
    // `told` counts the lines said, so what takes one down knows it is still that line without reading it.
    var notice = "", hint: Timer?, told = 0, heard: Int?
    var speech = false, keyHeld = false
    private var permission: UUID?
    var awaitingPermission: Bool { permission != nil }
    var voice: Voice?
    var queue = [Data](), pending: String?
    lazy var onboarding = Onboarding(setup: Setup(bridged: true))
    lazy var settings = Settings(app: self)
    #if DEEPFALL_SPARKLE
    lazy var updates: AutoUpdate? = AutoUpdate.eligible ? AutoUpdate(app: self) : nil
    #endif
    // From the updater (AutoUpdate.swift): a found version offered in the tray menu, and an
    // accepted update waiting for the work below to settle, which holds new tasks back.
    var newVersion: String?
    var submitted = false { didSet { if submitted != oldValue { syncMascot() } } }
    // Accepted: the update starts at the next quiet moment; a frame on screen does not hold it back and goes now,
    // as does a skin import not yet in place.
    var holding = false { didSet { if holding { asks += 1; guide.clear(); Mascot.importing = nil }; syncMascot() } }
    // Work an update must not cut: a task running, stopping or not confirmed stopped, a task
    // handed back to the user, a line being typed or sent with no answer yet (a redirect or a
    // continuation until it runs), or speech still being transcribed.
    var working: Bool { ["active", "stopping", "blocked"].contains(phase) || yieldId != nil }
    // Also a card or form under the bar, a notebook save awaiting its receipt and unsaved settings.
    var busy: Bool { working || submitted || panel.editing && !input.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || voice?.draft == true || pending != nil || !queue.isEmpty || card != nil || memoSaving != nil || settings.unsaved }
    var free: Bool { !working && !submitted && (phase == "ready" || phase == "off") }
    // An accepted update holds back new tasks: a line or speech begun while nothing is working.
    // What was already typed, recorded or redirecting goes through, as do stopping and redirecting.
    func held() -> Bool {
        guard holding, !working else { return false }
        say(tr("马上就升级了，升级好再跟我说"), seconds: 5)
        return true
    }
    var clipSaved: [[NSPasteboard.PasteboardType: Data]]?, clipOwned = 0, clipTimer: Timer?
    // 只教我: each line goes as a lesson until switched off, or ten minutes after the last one; the frame it draws.
    var teach = false, teachAt = 0.0, asks = 0
    var record: String?
    let guide = Guide(), unmark = NSButton()
    // The wake shortcut presets; the first that registers is the default.
    let presets: [(key: UInt32, mods: UInt32, label: String)] = [
        (UInt32(kVK_Space), UInt32(optionKey), "⌥ 空格"), (UInt32(kVK_Space), UInt32(optionKey | controlKey), "⌃⌥ 空格"),
        (UInt32(kVK_Space), UInt32(cmdKey | shiftKey), "⌘⇧ 空格"), (UInt32(kVK_Space), UInt32(controlKey | cmdKey), "⌃⌘ 空格"),
        (UInt32(kVK_ANSI_D), UInt32(optionKey), "⌥ D")]

    func emit(_ action: String, text: String? = nil, id: String? = nil, only: Bool = false, keep: String? = nil) {
        var message: [String: Any] = ["action": action]
        // Typed, spoken and tried lines alike go into this session's history.
        if action == "submit" {
            expanded = nil
            record = nil
            lockPaused = false
            submitted = true
            if let text { input.remember(keep ?? text) }
        }
        // Another company or a restart: what is being said or recognized was for the one before.
        if ["model", "restart", "leave"].contains(action) || voice?.draft == true && ["submit", "thinking", "disable"].contains(action) { cancelVoice(); render() }
        let now = ProcessInfo.processInfo.systemUptime
        if action == "shown", teach, now - teachAt > 600 { teach = false }
        if teach, ["submit", "shown", "voice"].contains(action) { message["mode"] = "teach"; teachAt = now }
        // A new line, a stop or the end of the session takes the frame down; a frame for an earlier line never comes back.
        if ["submit", "stop", "pause", "disable"].contains(action) { asks += 1; message["n"] = asks; guide.clear() }
        message["text"] = text
        message["id"] = id
        if only { message["only"] = true }
        guard var data = try? JSONSerialization.data(withJSONObject: message) else { return }
        data.append(10)
        try? FileHandle.standardOutput.write(contentsOf: data)
    }

    // The buttons' own words, whether they show as a title, for a change of language.
    var words = [(button: NSButton, key: String, titled: Bool)]()
    func setLang(_ to: Lang.Choice) {
        let was = Lang.english
        Lang.choose(to)
        settings.changed()
        guard Lang.english != was else { return }
        tell()
        for w in words {
            w.button.toolTip = tr(w.key)
            w.button.setAccessibilityLabel(tr(w.key))
            if w.titled { w.button.title = tr(w.key) }
        }
        name()
        Setup.installMainMenu()
        settings.window.title = tr("Deepfall 设置")
        settings.forget()
        onboarding.objectWillChange.send()
        paint()
        render()
    }
    // What the host writes for the user comes in this language from here on.
    func tell() { emit("lang", text: Lang.english ? "en" : "zh") }
    // Everything else named once: the shortcut in the tray's tip and on the cards, the box and the pet.
    func name() {
        let setup = onboarding.setup
        setup.hotkey = shortcut
        setup.hotkeys = presets.map { keyName($0.label) }
        tray.button?.toolTip = yieldId == nil ? "Deepfall  " + shortcut : idleLabel
        input.setAccessibilityLabel(tr("输入电脑操作指令"))
        input.needsDisplay = true
        mascot?.name()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isReleasedWhenClosed = false
        panel.contentView = surface
        surface.addSubview(glass)
        NSApp.appearance = Theme.appearance()
        glass.state = .active
        glass.blendingMode = .behindWindow
        glass.wantsLayer = true
        glass.layer?.cornerCurve = .continuous
        glass.layer?.masksToBounds = true
        // Keep a readable base over light desktops and busy document windows.
        shade.frame = glass.bounds
        shade.wantsLayer = true
        shade.autoresizingMask = [.width, .height]
        glass.addSubview(shade)
        glass.layer?.borderWidth = 1

        func button(_ b: NSButton, _ icon: String?, _ key: String, _ action: Selector, _ tint: NSColor = ink()) {
            let label = tr(key)
            words.append((b, key, icon == nil))
            b.isBordered = false
            b.focusRingType = .none
            b.font = .systemFont(ofSize: 12, weight: .medium)
            b.contentTintColor = tint
            b.target = self
            b.action = action
            b.toolTip = label
            b.setAccessibilityLabel(label)
            if let icon {
                b.image = NSImage(systemSymbolName: icon, accessibilityDescription: label)
                b.imagePosition = .imageOnly
            } else {
                b.title = label
                b.wantsLayer = true
            }
            if b === closeButton { surface.addSubview(b) } else { glass.addSubview(b) }
        }
        panel.closeText = { [weak self] in self?.toggleText() }
        panel.contextMenu = { [weak self] in self?.trayMenu() ?? NSMenu() }
        button(title, nil, "输入指令", #selector(edit))
        button(expand, nil, "全文", #selector(toggleText), blue)
        button(resumeTask, nil, "继续", #selector(continueTask), blue)
        title.cell?.wraps = false
        title.cell?.usesSingleLineMode = true
        title.lineBreakMode = .byTruncatingTail
        title.alignment = .left
        button(stop, nil, "停止", #selector(stopNow), .systemRed)
        button(unmark, nil, "收起标注", #selector(unmarkNow), blue)
        guide.gone = { [weak self] in self?.render() }
        button(closeButton, "xmark.circle.fill", "收起并关麦", #selector(collapse))
        closeButton.isHidden = true
        surface.hover = { [weak self] inside in self?.closeButton.isHidden = !inside; self?.bubble.hover(inside) }
        bubble.fire = { [weak self] in self?.closeReply() }
        borrowHint.fire = { [weak self] in self?.render() }
        button(send, "arrow.up.circle.fill", "发送，换行用 ⇧ 回车", #selector(submit), blue)
        button(mic, "mic", "轻点连续听，长按转文字", #selector(toggleVoice), blue)
        mic.listening = { [weak self] in self?.voice != nil || self?.awaitingPermission == true }
        mic.hold = { [weak self] in self?.startVoice(draft: true) }
        mic.releaseHold = { [weak self] inside in
            guard let self, let voice, voice.draft else { return }
            if inside { voice.finishDraft() } else { cancelVoice(); render() }
        }
        for (scroll, text) in [(box, input as NSTextView), (transcript, caption), (drawer, log)] {
            scroll.drawsBackground = false
            scroll.hasVerticalScroller = true
            scroll.autohidesScrollers = true
            scroll.scrollerStyle = .overlay
            scroll.borderType = .noBorder
            text.isRichText = false
            text.isHorizontallyResizable = false
            text.isVerticallyResizable = true
            text.autoresizingMask = [.width]
            text.textContainer?.widthTracksTextView = true
            text.drawsBackground = false
            text.textColor = ink()
            scroll.documentView = text
            if scroll !== drawer { glass.addSubview(scroll) }
        }
        caption.isEditable = false
        caption.isSelectable = true
        log.isEditable = false
        for w in [drawerWin, cards.win] {
            w.level = panel.level
            w.collectionBehavior = panel.collectionBehavior
            w.backgroundColor = .clear
            w.isOpaque = false
            w.hasShadow = true
            w.hidesOnDeactivate = false
            w.becomesKeyOnlyIfNeeded = true
            w.isReleasedWhenClosed = false
        }
        strip.wantsLayer = true
        strip.layer?.cornerCurve = .continuous
        strip.layer?.borderWidth = 1
        strip.addSubview(drawer)
        drawerWin.contentView = strip
        button(peek, "chevron.down.circle", "实时查看操作与代码", #selector(toggleTrace))
        peek.contentTintColor = ink(0.7)
        input.isAutomaticQuoteSubstitutionEnabled = false
        input.isAutomaticDashSubstitutionEnabled = false
        input.isAutomaticTextReplacementEnabled = false
        input.isAutomaticSpellingCorrectionEnabled = false
        input.allowsUndo = true
        input.insertionPointColor = blue
        input.submit = { [weak self] in self?.submit() }
        // Esc (once the input method has its turn) takes a frame down first.
        input.cancel = { [weak self] in
            guard let self else { return }
            if mic.pressing || voice?.draft == true { cancelVoice(); render() }
            else if guide.shown { guide.clear() }
            else if expanded != nil { toggleText() }
            else { finishEditing(); render() }
        }
        input.changed = { [weak self] in
            if let self, mic.pressing || voice?.draft == true, !input.string.isEmpty || input.hasMarkedText() { cancelVoice() }
            self?.render()
        }
        // Sized and painted now, before the panel first shows; then the system's own switches (the theme, or the Mac's
        // look while following it) reach here; see `paint`.
        restyle()
        paint()
        looks = NSApp.observe(\.effectiveAppearance) { [weak self] _, _ in DispatchQueue.main.async { self?.paint() } }

        tray.button?.image = NSImage(systemSymbolName: "waveform.circle", accessibilityDescription: "Deepfall")
        tray.button?.target = self
        tray.button?.action = #selector(menu(_:))
        registerShortcut()
        name()
        Setup.installMainMenu()
        tell()
        let setup = onboarding.setup
        setup.emit = { [weak self] action, text in
            // As the menu's check does: the host's answer to a permission click must have a bar to show in.
            if action == "permissions" { self?.hidden = false; self?.render() }
            self?.emit(action, text: text)
        }
        setup.ask = { [weak self] action, text, id in self?.emit(action, text: text, id: id) }
        setup.restarting = { [weak self] in self?.cancelVoice(); self?.render() }
        setup.pickHotkey = { [weak self] i in
            guard let self else { return }
            self.useHotkey(self.presets[i].key, self.presets[i].mods, self.presets[i].label, save: true)
        }
        setup.tryPrompt = { [weak self] text in self?.tryPrompt(text) }
        onboarding.finished = { [weak self] in self?.say(tr("按 {快捷键} 就能叫我，随时开始", ["快捷键": self?.shortcut ?? ""])) }
        onboarding.restart = { [weak self] in self?.restart() }
        // This instance always runs on the host's pipe (see the end of this file).
        // An upgrade over a version without the onboarding has the login item and
        // no onboarding ever begun; it skips the onboarding only once the host
        // reports both system permissions granted, else the onboarding opens.
        if !OnboardingFlow.done, FileManager.default.fileExists(atPath: Settings.plist),
           UserDefaults.standard.object(forKey: "onboarding.card") == nil {
            upgrading = true
            emit("permissions-watch", text: "on")
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.settleUpgrade(false) }
        } else if !OnboardingFlow.done { onboarding.show() }
        // Back from an account change that restarted the host: the same pane again.
        if let pane = UserDefaults.standard.object(forKey: "settings.reopen") as? Int {
            UserDefaults.standard.removeObject(forKey: "settings.reopen")
            settings.show(Pane(rawValue: pane))
        }
        // A second open of Deepfall.app, from Finder or Spotlight, asks this panel for the input box.
        DistributedNotificationCenter.default().addObserver(forName: .init("app.deepfall.show"), object: nil, queue: .main) { [weak self] _ in self?.reopen() }
        NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: panel, queue: .main) { [weak self] _ in
            if self?.recorder != nil { self?.endRecording(nil) }
        }
        for event in [NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.willSleepNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(forName: event, object: nil, queue: .main) { [weak self] _ in self?.suspendForLock() }
        }
        DistributedNotificationCenter.default().addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in self?.suspendForLock() }
        // Back from a lock that paused a task: say so once, never continue by itself.
        let unlocked = { [weak self] (_: Notification) in if self?.lockPaused == true { self?.lockPaused = false; self?.say(tr("刚才锁屏我就停了，活还没干完"), seconds: 6) } }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main, using: unlocked)
        DistributedNotificationCenter.default().addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main, using: unlocked)
        dress()
        render()
        emit("ready")
        #if DEEPFALL_SPARKLE
        updates?.start()
        #endif
        // The user's own target: the last regular app in front that is neither
        // Deepfall nor an app whose process chain hosts Deepfall (terminal, IDE).
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                                          object: nil, queue: .main) { [weak self] note in
            guard let self, let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  self.eligible(app) else { return }
            self.front = app
            self.context()
        }
        if let app = NSWorkspace.shared.frontmostApplication, eligible(app) { front = app }
        context()
        // DSH discovers stopped applications by their unlocalized bundle name.
        // Translate names locally. Only DSH may resolve, approve or open a target.
        DispatchQueue.global(qos: .utility).async {
            let fm = FileManager.default
            var names = [String: String]()
            var catalog = [String: (name: String, aliases: Set<String>)]()
            for dir in fm.urls(for: .applicationDirectory, in: [.systemDomainMask, .localDomainMask, .userDomainMask]) {
                guard let entries = fm.enumerator(at: dir, includingPropertiesForKeys: nil,
                        options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
                for case let url as URL in entries where url.pathExtension.lowercased() == "app" {
                    entries.skipDescendants()
                    guard let bundle = Bundle(url: url), let id = bundle.bundleIdentifier else { continue }
                    var aliases: Set<String> = [url.deletingPathExtension().lastPathComponent]
                    for key in ["CFBundleDisplayName", "CFBundleName"] {
                        if let plain = bundle.object(forInfoDictionaryKey: key) as? String, !plain.isEmpty { aliases.insert(plain) }
                    }
                    var local = FileManager.default.displayName(atPath: url.path)
                    if local.lowercased().hasSuffix(".app") { local = String(local.dropLast(4)) }
                    aliases.insert(local)
                    for key in ["CFBundleDisplayName", "CFBundleName"] {
                        let name = bundle.localizedString(forKey:key, value:nil, table:"InfoPlist",
                            localizations:[Locale.Language(identifier:"zh-Hans")])
                        guard name != key, name.range(of:"[一-龥]", options:.regularExpression) != nil else { continue }
                        names[name] = (names[name] ?? id) == id ? id : ""
                        aliases.insert(name)
                        if !Lang.english { local = name }
                    }
                    if catalog[id] == nil { catalog[id] = (local, aliases) }
                }
            }
            let apps = catalog.map { ["id": $0.key, "name": $0.value.name, "aliases": Array($0.value.aliases)] as [String: Any] }
                .sorted { ($0["name"] as! String).localizedStandardCompare($1["name"] as! String) == .orderedAscending }
            let aliases = names.filter { !$0.value.isEmpty }
            DispatchQueue.main.async {
                if let data = try? JSONSerialization.data(withJSONObject: aliases) {
                    self.emit("names", text:String(decoding:data, as:UTF8.self))
                }
                if let data = try? JSONSerialization.data(withJSONObject: apps) {
                    self.emit("apps", text:String(decoding:data, as:UTF8.self))
                }
            }
        }
        // Not readLine(): it holds stdin's FILE lock while it waits, and Foundation's XPath, which
        // Sparkle runs on the main thread for the appcast, takes that lock and would wait forever.
        DispatchQueue.global(qos: .userInitiated).async {
            var pending = [UInt8](), chunk = [UInt8](repeating: 0, count: 4096)
            let deliver = { (bytes: ArraySlice<UInt8>) in
                let line = String(decoding: bytes.last == 13 ? bytes.dropLast() : bytes, as: UTF8.self)
                DispatchQueue.main.async { self.receive(line) }
            }
            while true {
                let n = Darwin.read(STDIN_FILENO, &chunk, chunk.count)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { break }
                pending += chunk[..<n]
                var start = 0
                while let i = pending[start...].firstIndex(of: 10) { deliver(pending[start..<i]); start = i + 1 }
                pending.removeFirst(start)
            }
            if !pending.isEmpty { deliver(pending[...]) }
            DispatchQueue.main.async { if !Settings.uninstalling { NSApp.terminate(nil) } }
        }
    }

    lazy var hosts: Set<pid_t> = {
        var pids = Set<pid_t>(), pid = getpid()
        while pid > 1, pids.insert(pid).inserted {
            var info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.stride
            var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
            guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { break }
            pid = info.kp_eproc.e_ppid
        }
        return pids
    }()
    func eligible(_ app: NSRunningApplication) -> Bool {
        app.activationPolicy == .regular && app.bundleIdentifier != nil && !hosts.contains(app.processIdentifier)
    }
    // Front-to-back regular windows need no screen recording permission for
    // owner fields. Sent ahead of a submit through the same ordered pipe.
    func context() {
        let describe = { (app: NSRunningApplication) -> [String: Any] in
            ["name": app.localizedName ?? app.bundleIdentifier ?? "", "id": app.bundleIdentifier ?? "", "pid": Int(app.processIdentifier)] }
        var order = [[String: Any]](), seen = Set<pid_t>()
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for w in windows where (w[kCGWindowLayer as String] as? Int) == 0 && order.count < 5 {
            guard let pid = w[kCGWindowOwnerPID as String] as? pid_t, seen.insert(pid).inserted,
                  let app = NSRunningApplication(processIdentifier: pid), eligible(app) else { continue }
            order.append(describe(app))
        }
        if let front, front.isTerminated { self.front = nil }
        send(["frontmost": front.map { describe($0) as Any } ?? NSNull(), "order": order] as [String: Any], as: "context")
    }

    func registerShortcut() {
        var events = [kEventHotKeyPressed, kEventHotKeyReleased].map { EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0)) }
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, data in
            guard let event, let data else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            guard id.signature == 0x44464C4C else { return OSStatus(eventNotHandledErr) }
            let controller = Unmanaged<Deepfall>.fromOpaque(data).takeUnretainedValue()
            let down = GetEventKind(event) == UInt32(kEventHotKeyPressed), wake = id.id == 1
            if wake { DispatchQueue.main.async { controller.hotkey(down) } }
            return noErr
        }, 2, &events, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard status == noErr else { return }
        // The user's own choice first; without one, ⌥ 空格 then ⌃⌥ 空格.
        let saved = UserDefaults.standard
        if let key = saved.object(forKey: "hotkey.keyCode") as? Int, let mods = saved.object(forKey: "hotkey.modifiers") as? Int,
           bind(UInt32(key), UInt32(mods), saved.string(forKey: "hotkey.label") ?? "") { return }
        for preset in presets.prefix(2) where bind(preset.key, preset.mods, preset.label) { break }
    }

    // Register the new combination before letting go of the old one, so a
    // combination another app holds leaves the current shortcut in place.
    func bind(_ key: UInt32, _ mods: UInt32, _ label: String) -> Bool {
        if let combo, combo.key == key, combo.mods == mods { return true }
        var ref: EventHotKeyRef?
        guard RegisterEventHotKey(key, mods, EventHotKeyID(signature: 0x44464C4C, id: 1),
                                  GetApplicationEventTarget(), 0, &ref) == noErr, let ref else { return false }
        if let hotkey { UnregisterEventHotKey(hotkey) }
        hotkey = ref
        combo = (key, mods)
        keys = label
        tray.button?.toolTip = "Deepfall  " + shortcut
        return true
    }

    func useHotkey(_ key: UInt32, _ mods: UInt32, _ label: String, save: Bool) {
        guard handler != nil else { return }
        if bind(key, mods, label) {
            let saved = UserDefaults.standard
            if save {
                saved.set(Int(key), forKey: "hotkey.keyCode")
                saved.set(Int(mods), forKey: "hotkey.modifiers")
                saved.set(label, forKey: "hotkey.label")
            } else { for k in ["hotkey.keyCode", "hotkey.modifiers", "hotkey.label"] { saved.removeObject(forKey: k) } }
            say(tr("好了，以后按 {快捷键} 叫我", ["快捷键": shortcut]))
        } else { say(tr("这个组合被别的应用占了，还用原来的")) }
    }

    // A short line in the bar in place of the status; 0 seconds keeps it until cleared.
    func say(_ text: String, seconds: Double = 5) {
        hint?.invalidate()
        notice = text
        told += 1
        hidden = false
        if seconds > 0 {
            hint = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in self?.notice = ""; self?.render() }
        }
        render()
    }

    @objc func resetHotkey() { useHotkey(presets[0].key, presets[0].mods, presets[0].label, save: false) }

    // The next key press with at least one of ⌘ ⌃ ⌥ becomes the shortcut; Esc cancels.
    @objc func recordHotkey() {
        guard recorder == nil, handler != nil else { return }
        if panel.editing { finishEditing() }
        cancelVoice()
        recordFrom = NSWorkspace.shared.frontmostApplication
        say(tr("按下新快捷键（带 ⌘ ⌃ ⌥ 之一，Esc 取消）"), seconds: 0)
        panel.recording = true
        NSApp.activate()
        panel.makeKeyAndOrderFront(nil)
        recorder = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self else { return e }
            if Int(e.keyCode) == kVK_Escape { self.endRecording(nil); return nil }
            let flags = e.modifierFlags.intersection(.deviceIndependentFlagsMask)
            guard !flags.isDisjoint(with: [.command, .control, .option]) else { NSSound.beep(); return nil }
            var mods = 0, marks = ""
            for (flag, carbon, mark) in [(NSEvent.ModifierFlags.control, controlKey, "⌃"), (.option, optionKey, "⌥"),
                                         (.shift, shiftKey, "⇧"), (.command, cmdKey, "⌘")] where flags.contains(flag) {
                mods |= carbon
                marks += mark
            }
            let typed = (e.charactersIgnoringModifiers ?? "").uppercased()
            let key = Int(e.keyCode) == kVK_Space ? "空格"
                : !typed.isEmpty && typed.unicodeScalars.allSatisfy({ $0.value > 32 && !(0xF700...0xF8FF).contains($0.value) }) ? typed
                : "键 \(e.keyCode)"
            self.endRecording((UInt32(e.keyCode), UInt32(mods), marks + " " + key))
            return nil
        }
    }
    func endRecording(_ picked: (key: UInt32, mods: UInt32, label: String)?) {
        guard let recorder else { return }
        NSEvent.removeMonitor(recorder)
        self.recorder = nil
        panel.recording = false
        if NSApp.isActive, let recordFrom, recordFrom.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            recordFrom.activate(options: [])
        }
        recordFrom = nil
        if let picked { useHotkey(picked.key, picked.mods, picked.label, save: true) }
        else { say(tr("没改，还是 {快捷键}", ["快捷键": shortcut])) }
    }

    // Hardware idle times carry no key values. Ignore the input that started
    // the task, movement inside the bar and sub-threshold pointer jitter.
    // Only a key or a press while the app this task operates is in front hands
    // control back; input in any other app lets the background task go on.
    private var activityTimer: Timer?
    private var sampleTime = 0.0, lastActivity = 0.0, pointerTime = 0.0, touched = -1.0
    // Input up to oldUntil is old; seen: the latest occurrence counted per event type.
    private var oldUntil = 0.0, seen: [UInt32: Double] = [:]
    // This step's target app as the host selected it: a pid, bundle id or path, or name.
    var target: String?
    private var pointer = NSPoint.zero
    private var waitingForHost = false
    private var yieldId: String?
    // Back-to-back handoffs with no dispatched input between: wait 3, 6, 12 s, then for a click.
    private var yields = 0
    private var quiet: Double { 3 * Double(1 << max(0, min(yields, 3) - 1)) }
    var idleLabel: String { tr(yields >= 4 ? "等你忙完点继续" : "你先忙，停手 {秒} 秒我接着弄", ["秒": Int(quiet)]) }

    private func trackInput(_ id: String?) {
        let running = phase == "active"
        if !running && id == nil {
            trackInputOff()
            return
        }
        // Every host answer clears the wait, even one that ignored the signal;
        // an ignored idle then waits a full quiet period before asking again.
        waitingForHost = false
        if activityTimer != nil && id == yieldId { lastActivity = sampleTime; return }
        yieldId = id
        sampleTime = ProcessInfo.processInfo.systemUptime
        lastActivity = sampleTime
        pointerTime = sampleTime
        oldUntil = sampleTime
        seen = [:]
        pointer = NSEvent.mouseLocation
        if activityTimer == nil {
            let timer = Timer(timeInterval: 0.08, repeats: true) { [weak self] _ in self?.checkInput() }
            RunLoop.main.add(timer, forMode: .common)
            activityTimer = timer
        }
    }

    private var borrowing = false, sendingKey = false, globalPause = false
    private var mouseMonitors: [Any] = []
    private var borrowKeys: UInt32 = 0
    private var keyCount: UInt32 { CGEventSource.counterForEventType(.hidSystemState, eventType: .keyDown) }
    private func takeOver() {
        guard borrowing, !waitingForHost, phase == "active" else { return }
        globalPause = true
        waitingForHost = true
        emit("activity")
    }
    private func borrow(_ on: Bool, typing: Bool = false) {
        if borrowing && !sendingKey && borrowKeys != keyCount { takeOver() }
        borrowKeys = keyCount
        sendingKey = typing
        guard on != borrowing else { return }
        borrowing = on
        if on {
            borrowHint.start()
            hidden = false
            let mask: NSEvent.EventTypeMask = [.mouseMoved, .scrollWheel, .leftMouseDown, .rightMouseDown, .otherMouseDown,
                                                .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
            let observe: (NSEvent) -> Void = { [weak self] event in
                if let source = event.cgEvent?.getIntegerValueField(.eventSourceUnixProcessID),
                   let pid = pid_t(exactly: source), NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.deepseek.harness.computer-use" { return }
                self?.takeOver()
            }
            if let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: observe) { mouseMonitors.append(global) }
            if let local = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { observe($0); return $0 }) { mouseMonitors.append(local) }
        } else {
            mouseMonitors.forEach { NSEvent.removeMonitor($0) }
            mouseMonitors.removeAll()
            oldUntil = ProcessInfo.processInfo.systemUptime
            seen = [:]; touched = -1; pointer = NSEvent.mouseLocation
        }
    }

    private func checkInput() {
        if borrowing { if !sendingKey && borrowKeys != keyCount { takeOver() }; return }
        let now = ProcessInfo.processInfo.systemUptime
        sampleTime = now
        // Input while the panel is busy or being typed into never counts later either.
        guard !waitingForHost, !panel.editing, recorder == nil else { lastActivity = now; seen = [:]; oldUntil = now; return }
        let point = NSEvent.mouseLocation
        let overBar = panel.isVisible && panel.frame.contains(point)
        // When each input type last occurred (sample time minus its age, as DSH's own input gap does): one
        // later than any seen before is new, however late the system shows it or this timer fires.
        var fresh: [UInt32: Bool] = [:]
        let changed = { (type: CGEventType) -> Bool in
            if let known = fresh[type.rawValue] { return known }
            let age = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: type)
            let at = now - age, new = age.isFinite && age >= 0 && at > (self.seen[type.rawValue] ?? self.oldUntil) + 0.01
            if new { self.seen[type.rawValue] = at }
            fresh[type.rawValue] = new
            return new
        }
        let moved = changed(.mouseMoved) && hypot(point.x - pointer.x, point.y - pointer.y) > 24
        if now - pointerTime >= 0.5 || moved || overBar { pointerTime = now; pointer = point }
        if changed(.keyDown) || (!overBar && (changed(.leftMouseDown) || changed(.rightMouseDown) || changed(.otherMouseDown)
            || changed(.leftMouseDragged) || changed(.rightMouseDragged))) { touched = now }
        // A click that brings the target forward lands before it is frontmost: keep it for 0.4 s.
        let front = NSWorkspace.shared.frontmostApplication
        let mine = target.map { t in [front.map { String($0.processIdentifier) }, front?.bundleIdentifier, front?.bundleURL?.path,
            front?.localizedName].contains { $0?.lowercased() == t.lowercased() } }
        // No target yet: typing elsewhere, such as a password, never stops the task.
        let hit = mine == true && now - touched < 0.4
        if let id = yieldId {
            if globalPause ? fresh.values.contains(true) || changed(.scrollWheel) || NSEvent.pressedMouseButtons != 0 :
                hit || (mine ?? true) && (moved || changed(.scrollWheel) || NSEvent.pressedMouseButtons != 0) { lastActivity = now }
            if yields < 4 && now - lastActivity >= quiet {
                waitingForHost = true
                emit("idle", id: id)
            }
        } else if hit && phase == "active" {
            waitingForHost = true
            emit("activity")
        }
    }

    private var lockPaused = false, awake: NSObjectProtocol?
    // Keep the display awake only while a task runs: synthetic input does not reset the idle timer.
    private func keepAwake(_ on: Bool) {
        if on, awake == nil { awake = ProcessInfo.processInfo.beginActivity(options: .idleDisplaySleepDisabled, reason: tr("Deepfall 任务执行中")) }
        else if !on, let awake { ProcessInfo.processInfo.endActivity(awake); self.awake = nil }
    }
    private func suspendForLock() {
        borrowHint.cancel()
        borrow(false)
        if phase == "active" || phase == "stopping" || yieldId != nil { emit("pause"); lockPaused = true }
        keepAwake(false)
        asks += 1; guide.clear()
        activityTimer?.invalidate()
        activityTimer = nil
        collapse()
    }
    private func trackInputOff() {
        borrow(false)
        activityTimer?.invalidate()
        activityTimer = nil
        waitingForHost = false
        yieldId = nil
    }
    // One keystroke, one toggle. Starting the host never opens the microphone.
    func hotkey(_ down: Bool) {
        if !down { keyHeld = false; return }
        guard !keyHeld, recorder == nil else { return }
        keyHeld = true
        // A frame on screen: the first press only takes it down.
        if guide.shown { return guide.clear() }
        // Shown but not listening (typing, or a reply on screen): the shortcut opens the microphone.
        if !hidden { if voice != nil || awaitingPermission { collapse() } else { toggleVoice() }; return }
        hidden = false
        showReply = false
        render()
        startVoice()
    }
    @objc func toggleVoice() {
        if voice != nil || awaitingPermission { cancelVoice(); render(); return }
        if panel.editing { finishEditing() }
        startVoice()
    }
    func startVoice(draft: Bool = false) {
        guard !hidden, recorder == nil, voice == nil, !awaitingPermission else { return }
        if draft && held() { return }
        if draft && (input.hasMarkedText() || !input.string.isEmpty) { focusInput(); return }
        // Nothing under way and no trial time left today: said now, not after a line spoken in vain.
        if free, let spent = onboarding.setup.spent { say(spent, seconds: 8); return }
        guard speech else { say(tr("语音还没准备好，等会儿再点麦克风")); return }
        // With no input device the engine still reports a phantom format and installTap raises an uncatchable format-mismatch exception; fall back to typing.
        guard AVCaptureDevice.default(for: .audio) != nil else {
            if !draft { edit() }
            if UserDefaults.standard.object(forKey: "hint.noMic") as? Bool ?? true { say(tr("没找到麦克风，直接打字跟我说吧"), seconds: 6) }
            return
        }
        let denied = tr("麦克风权限没开：去 系统设置 › 隐私与安全性 › 麦克风 打开 Deepfall，或者直接打字跟我说")
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: break
        case .notDetermined:
            let request = UUID()
            permission = request
            say(tr("等你点允许麦克风…"), seconds: 0)
            // A background accessory app's request can sit behind the front app: come forward first.
            NSApp.activate(ignoringOtherApps: true)
            AVCaptureDevice.requestAccess(for: .audio) { ok in
                DispatchQueue.main.async {
                    guard self.permission == request else { return }
                    self.permission = nil
                    if !ok { self.say(denied, seconds: 6) }
                    else if draft { self.say(tr("已允许，请再长按说话")) }
                    else { self.startVoice() }
                }
            }
            return
        default: say(denied, seconds: 6); return
        }
        let session = Voice(draft: draft)
        session.gate.utterance = { [weak self, weak session] audio in
            guard let self, let session, self.voice === session, !self.hidden, session.draft || !self.held() else { return }
            guard self.queue.count < 2 else {
                self.cancelVoice(); self.say(tr("说得太快我没跟上，先关麦了，后面几句没做")); return
            }
            self.queue.append(audio)
            self.transcribeNext()
        }
        session.gate.failure = { [weak self, weak session] reason in
            guard let self, let session, self.voice === session else { return }
            self.cancelVoice()
            if reason == .empty { self.say(tr("没听清，再说一次")); return }
            if reason == .limit { self.say(tr("录音太长，请分开说")); return }
            self.say(reason == .device ? tr("耳机或麦克风断开了，我先关麦，接好再按一次快捷键")
                : reason == .silent ? tr("麦克风没有声音，我先关麦了：看看耳机开没开，或在系统声音设置里换个默认麦克风，也可以直接打字。") : tr("声音断了，我先关麦，你再说一次"), seconds: reason == .silent ? 8 : 5)
        }
        // 准备中 until audio really arrives, 在听你说 while speech is heard.
        let changed: (Bool) -> Void = { [weak self, weak session] _ in
            guard let self, let session, self.voice === session else { return }
            self.render()
        }
        session.watch.changed = changed
        session.gate.speakingChanged = changed
        do { try session.start() } catch { say(tr("麦克风打不开，先打字跟我说吧")); return }
        voice = session
        notice = ""
        hint?.invalidate()
        if draft { focusInput() }
        else { emit("shown"); render() }
    }
    func transcribeNext() {
        guard voice != nil, !hidden, pending == nil, !queue.isEmpty else { return }
        let audio = queue.removeFirst()
        guard let path = Voice.write(audio) else {
            cancelVoice(); say(tr("录音没准备好，我先关麦了")); return
        }
        pendingBytes = audio.count
        let id = UUID().uuidString
        pending = id
        render()
        emit("voice", text: path, id: id)
    }
    func cancelVoice() {
        mic.reset()
        permission = nil
        voice?.stop()
        voice = nil
        queue.removeAll()
        if pending != nil { pending = nil; emit("voiceCancel") }
        notice = ""
    }

    func applicationWillTerminate(_ notification: Notification) {
        Mascot.importing = nil
        mascot = nil
        clipRestore()
        guide.clear()
        trackInputOff()
        cancelVoice()
        if let hotkey { UnregisterEventHotKey(hotkey) }
        if let handler { RemoveEventHandler(handler) }
        NSStatusBar.system.removeStatusItem(tray)
    }

    func applicationDidChangeScreenParameters(_ notification: Notification) {
        // The screen it woke on was unplugged: the one under the pointer now.
        if let home, !NSScreen.screens.contains(where: { displayNumber($0) == home }) { self.home = pointerDisplay() }
        mascot?.place()
        render()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        reopen()
        return false
    }
    // Until onboarding is finished, opening the app returns to it.
    func reopen() { if OnboardingFlow.done { edit() } else { onboarding.show() } }

    // The look: the pet 蓝铃 by default, the capsule, or an imported skin. The built-in skin ships once, in the
    // plugin package; the host names its folder in `state`.
    var mascot: Mascot? { didSet { if oldValue !== mascot { oldValue?.close() } } }
    var skinsDir: String?, wasEmpty = true, warned = Set<String>(), spot: CGRect?
    var look: String { UserDefaults.standard.string(forKey: "appearance") ?? "bluebell" }
    var motion: Bool {
        get { UserDefaults.standard.object(forKey: "mascot.motion") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "mascot.motion"); mascot?.refresh(); settings.changed() }
    }
    func setLook(_ to: String) { UserDefaults.standard.set(to, forKey: "appearance"); dress(); settings.changed() }
    // The sizes chosen in settings (#618), the same values as on Windows: the pet 小 / 标准 / 大 (蓝铃 96, 128 or 168 points)
    // and the bar 紧凑 / 标准 / 宽大; nothing chosen yet, or anything else, is 标准. Either takes effect at once.
    static let petSizes: [String: CGFloat] = ["small": 0.75, "standard": 1, "large": 1.3125]
    static let barSizes: [String: CGFloat] = ["compact": 0.88, "standard": 1, "large": 1.18]
    var petSize: String {
        get { UserDefaults.standard.string(forKey: "mascot.size").flatMap { Deepfall.petSizes[$0] == nil ? nil : $0 } ?? "standard" }
        set { UserDefaults.standard.set(newValue, forKey: "mascot.size"); mascot?.zoom = Deepfall.petSizes[newValue] ?? 1; settings.changed() }
    }
    var barSize: String {
        get { UserDefaults.standard.string(forKey: "bar.size").flatMap { Deepfall.barSizes[$0] == nil ? nil : $0 } ?? "standard" }
        set { UserDefaults.standard.set(newValue, forKey: "bar.size"); restyle(); render(); settings.changed() }
    }
    var zoom: CGFloat { Deepfall.barSizes[barSize] ?? 1 }
    // What the bar's size scales and render() does not set each time: type, icons, insets and corners.
    func restyle() {
        let z = zoom
        for b in [stop, unmark, expand, resumeTask] { b.font = .systemFont(ofSize: 12 * z, weight: .medium); b.layer?.cornerRadius = 12 * z }
        send.symbolConfiguration = .init(pointSize: 17 * z, weight: .medium)
        mic.symbolConfiguration = .init(pointSize: 14 * z, weight: .medium)
        (input.font, caption.font, input.zoom) = (.systemFont(ofSize: 13 * z), .systemFont(ofSize: 13 * z), z)
        caption.textContainerInset = NSSize(width: 5 * z, height: 4 * z)
        log.font = .monospacedSystemFont(ofSize: 11.5 * z, weight: .regular)
        // No vertical inset inside the scrolling log: a top inset lives only above the first
        // line, so once scrolled to the end it would expose half of the line above. The strip's
        // top and bottom padding sits on the drawer's frame instead.
        log.textContainerInset = NSSize(width: 6 * z, height: 0)
        // Same for the input once it scrolls past four lines: the visible area is whole lines.
        input.textContainerInset = NSSize(width: 5 * z, height: 0)
        strip.layer?.cornerRadius = 12 * z
        input.needsDisplay = true
    }
    // The theme (Theme, in Onboarding.swift); every change of the app's look, chosen or the Mac's own while following it, repaints the layers.
    var looks: NSKeyValueObservation?
    func setTheme(_ to: String) { UserDefaults.standard.set(to, forKey: "theme"); NSApp.appearance = Theme.appearance(to); settings.changed() }
    func paint() {
        let look = NSApp.effectiveAppearance
        look.performAsCurrentDrawingAppearance {
            glass.material = look.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .hudWindow : .popover
            shade.layer?.backgroundColor = base(0.71).cgColor
            strip.layer?.backgroundColor = base(0.9).cgColor
            for layer in [glass.layer, strip.layer] { layer?.borderColor = edge.cgColor }
            for b in [stop, unmark, resumeTask] { b.layer?.backgroundColor = b.contentTintColor?.withAlphaComponent(0.13).cgColor }
            guide.paint()
        }
    }
    func lookDir(_ look: String) -> URL? {
        if look == "bluebell" { return skinsDir.map { URL(fileURLWithPath: $0).appendingPathComponent("bluebell") } }
        let id = look.hasPrefix("skin:") ? String(look.dropFirst(5)) : ""
        return id.isEmpty || id.contains("/") || id.hasPrefix(".") ? nil : Mascot.shelf.appendingPathComponent(id)
    }
    // The capsule creates nothing and reads nothing. A skin that cannot show even its idle leaves the capsule, said once.
    func dress() {
        guard let dir = lookDir(look) else { mascot = nil; return render() }
        guard mascot?.dir != dir else { return }
        let pet = Mascot(dir, bluebell: look == "bluebell")
        pet.zoom = Deepfall.petSizes[petSize] ?? 1
        pet.clicked = { [weak self] in self?.poke() }
        pet.moved = { [weak self] in if self?.hidden == false { self?.render() } }
        pet.menu = { [weak self] e, v in if let menu = self?.trayMenu() { NSMenu.popUpContextMenu(menu, with: e, for: v) } }
        pet.broken = { [weak self, weak pet] in
            guard let self, let pet, self.mascot === pet else { return }
            self.mascot = nil
            if self.warned.insert(pet.dir.path).inserted { self.say(tr("这个桌宠形象读不了，先用极简胶囊"), seconds: 6) } else { self.render() }
        }
        mascot = pet
        wasEmpty = false
    }
    // Before the bar's early return, so a collapsed bar still moves the pet; frames never call back into render.
    func syncMascot() {
        guard let mascot else { return }
        let mood = Mascot.mood(phase: phase, yielding: yieldId != nil, speaking: voice?.gate.speaking == true, recognizing: pending != nil || !queue.isEmpty,
                               submitted: submitted, holding: holding, listening: voice != nil || awaitingPermission)
        // The window worked in (heartbeat targetBounds) or the one a teaching frame marks, in the plugin's top-left points.
        let over = (guide.window ?? spot).map { Guide.flip($0, NSScreen.screens.first?.frame.height ?? 0) }
        mascot.update(mood.act, urgent: mood.urgent, shy: working || guide.shown, over: over)
    }
    // A click on the pet opens the box as reopening the app does; an open microphone or card stays as it is.
    func poke() {
        guard voice == nil, card == nil, !awaitingPermission else {
            hidden = false
            render()
            if card?.form == true { cards.win.makeKeyAndOrderFront(nil) }
            return
        }
        reopen()
    }
    @objc func toggleLook() { setLook(look == "capsule" ? "bluebell" : "capsule") }
    func importSkin() {
        guard !holding else { settings.skinNote = tr("马上就升级了，升级好再导入"); return }
        let picker = NSOpenPanel()
        (picker.canChooseDirectories, picker.canChooseFiles, picker.prompt) = (true, false, tr("导入"))
        picker.message = tr("选一个皮肤文件夹：含 skin.json、社区 pet.json，或只有一张 PNG")
        NSApp.activate()
        guard picker.runModal() == .OK, let url = picker.url else { return }
        settings.skinNote = tr("正在导入…")
        Mascot.install(url) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let id): self.settings.skinNote = tr("已导入"); self.settings.refresh(); self.setLook("skin:" + id)
            case .failure(let e): self.settings.skinNote = tr("没导入：{原因}", ["原因": (e as? Refusal)?.why ?? e.localizedDescription])
            }
        }
    }
    // The skin in use: the capsule first, then its copy goes; the folder picked at import is never touched.
    func dropSkin() {
        guard let dir = lookDir(look), look.hasPrefix("skin:") else { return }
        setLook("capsule")
        try? FileManager.default.removeItem(at: dir)
        settings.refresh()
    }
    // The first permission report (or none within five seconds) decides an upgrade's onboarding.
    var upgrading = false, checkedFrame = false
    func settleUpgrade(_ granted: Bool) {
        guard upgrading else { return }
        upgrading = false
        emit("permissions-watch", text: "off")
        if granted { OnboardingFlow.done = true } else { onboarding.show() }
    }
    // The trial card's sentence goes the way a typed one does, aimed at the user's own front app.
    func tryPrompt(_ text: String) {
        guard !held() else { return }
        hidden = false
        showReply = false
        front?.activate(options: [])
        render()
        context()
        emit("submit", text: text, id: "prompt")
    }

    @objc func edit() {
        guard recorder == nil, panel.editing || !held() else { return }
        hidden = false
        if !panel.editing {
            if voice != nil || awaitingPermission { cancelVoice() }
            if phase == "active" || yieldId != nil { emit("pause") }
            // Lets the plugin warm its session while the user types.
            emit("shown")
        }
        focusInput()
    }

    // A voice draft only needs a caret. It must not pause a task or start a session.
    func focusInput() {
        if !panel.editing { previous = NSWorkspace.shared.frontmostApplication; panel.editing = true }
        render()
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(input)
    }

    func finishEditing() {
        guard panel.editing else { return }
        panel.makeFirstResponder(nil)
        panel.editing = false
        panel.orderOut(nil)
        if NSApp.isActive, let previous, previous.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            previous.activate(options: [])
        }
        previous = nil
    }

    @objc func submit() {
        guard !input.hasMarkedText() else { return }
        let text = input.string
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if divert(text, send: { self.input.string = text; self.plain() }) { return }
        plain()
    }
    func plain() {
        let text = input.string
        input.string = ""
        input.undoManager?.removeAllActions()
        expanded = nil
        showReply = false
        // Busy before the box closes and redraws, so a waiting update never takes this moment.
        submitted = true
        finishEditing()
        render()
        context()
        emit("submit", text: text)
    }

    @objc func stopNow() {
        cancelVoice()
        render()
        emit("stop")
    }
    @objc func unmarkNow() { guide.clear() }
    @objc func continueTask() { if let yieldId { emit("idle", id: yieldId) } }
    @objc func toggleText() {
        if expanded != nil {
            expanded = nil
            if panel.editing { panel.makeFirstResponder(input) }
            if showReply { bubble.start() }
        } else {
            guard !preview.isEmpty else { return }
            bubble.cancel()
            expanded = preview
        }
        render()
    }
    @objc func collapse() {
        expanded = nil
        hidden = true
        if recorder != nil { endRecording(nil); hidden = true }
        card = nil
        cancelVoice()
        finishEditing()
        showReply = false
        closeButton.isHidden = true
        render()
    }
    func closeReply() { showReply = false; render() }
    @objc func toggleTrace() {
        traceOn.toggle()
        UserDefaults.standard.set(traceOn, forKey: "trace.open")
        render()
        if traceOn { log.scrollToEndOfDocument(nil) }
    }
    // Only a direct send or final continuous transcript reaches divert. The menu uses the very same IDs.
    var choices: [[String: Any]] { settings.host["choices"] as? [[String: Any]] ?? [] }
    static let sizes = [
        ("pet.", "桌宠大小", [("small", "小"), ("standard", "标准"), ("large", "大")]),
        ("bar.", "悬浮条大小", [("compact", "紧凑"), ("standard", "标准"), ("large", "宽大")])]
    func choiceNotice(_ line: String) {
        // With a draft the placeholder is invisible. Use the existing full-text area without editing the draft.
        if !input.string.isEmpty || showReply && error { expanded = line }
        say(line)
    }
    func chooseQuick(_ key: String) {
        for (prefix, title, sizes) in Self.sizes where key.hasPrefix(prefix) {
            let pet = prefix == "pet.", current = pet ? petSize : barSize
            let pick = String(key.dropFirst(prefix.count))
            guard let i = sizes.firstIndex(where: { $0.0 == current }) else { return }
            let next = pick == "+" ? min(2, i + 1) : pick == "-" ? max(0, i - 1) : sizes.firstIndex(where: { $0.0 == pick })
            guard let next else { return }
            let (size, name) = sizes[next]
            if current != size { if pet { petSize = size } else { barSize = size } }
            return choiceNotice(tr(title) + " · " + tr(name))
        }
        guard !working, !submitted else { return choiceNotice(tr("请先等当前任务结束或停稳，再切换模型。")) }
        let setup = onboarding.setup
        guard setup.wanted == nil, setup.fresh.isEmpty, settings.restarting == nil,
              !setup.checks.values.contains(.checking) else { return choiceNotice(tr("请先在设置里完成模型连接。")) }
        cancelVoice()
        say(tr("正在核对模型…"))
        emit("quick", text: key)
    }
    @objc func pickQuick(_ item: NSMenuItem) {
        if let key = item.representedObject as? String { chooseQuick(key) }
    }
    func choiceMenu() -> NSMenu {
        let menu = NSMenu()
        func option(_ list: NSMenu, _ label: String, _ key: String, _ checked: Bool) {
            let row = list.addItem(withTitle: label, action: #selector(pickQuick(_:)), keyEquivalent: "")
            row.target = self
            row.representedObject = key
            row.state = checked ? .on : .off
        }
        for row in choices {
            if let label = row["label"] as? String, let key = row["key"] as? String { option(menu, label, key, row["checked"] as? Bool == true) }
        }
        if menu.items.isEmpty {
            let row = menu.addItem(withTitle: tr("连接模型…"), action: #selector(choose(_:)), keyEquivalent: "")
            row.target = self
            row.representedObject = "account"
        }
        menu.addItem(.separator())
        for (prefix, title, sizes) in Self.sizes {
            let list = NSMenu()
            for (key, name) in sizes { option(list, tr(name), prefix + key, key == (prefix == "pet." ? petSize : barSize)) }
            menu.addItem(withTitle: tr(title), action: nil, keyEquivalent: "").submenu = list
        }
        return menu
    }
    @objc func menu(_ sender: NSButton) { trayMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: sender.isFlipped ? sender.bounds.height + 5 : -5), in: sender) }
    // The same menu from the tray and from a right click on the pet: only what is used in the moment; every
    // setting, the permissions, updates and the look's details are in the settings window.
    func trayMenu() -> NSMenu {
        let menu = NSMenu()
        func item(_ label: String, _ action: String) -> NSMenuItem {
            let row = menu.addItem(withTitle: label, action: #selector(choose(_:)), keyEquivalent: "")
            row.representedObject = action
            row.target = self
            return row
        }
        _ = item((hidden ? tr("唤出小窗") : tr("收起小窗")) + "   " + shortcut, "toggle")
        if let record, !working && !submitted {
            let save = item(tr("这次没做好"), "record")
            save.identifier = NSUserInterfaceItemIdentifier(record)
        }
        if !reply.isEmpty && !working && !submitted { _ = item(tr("查看回复"), "reply") }
        if working || !log.string.isEmpty { item(tr("实时查看操作与代码"), "trace").state = traceOn ? .on : .off }
        if !actions.isEmpty {
            let saved = NSMenu()
            for a in actions {
                let row = saved.addItem(withTitle: String((a.run ? "▶︎ " + a.name : a.text.replacingOccurrences(of: "\n", with: " ")).prefix(40)),
                                        action: #selector(useFavorite(_:)), keyEquivalent: "")
                (row.representedObject, row.target) = (a.id, self)
            }
            menu.addItem(withTitle: tr("快捷动作"), action: nil, keyEquivalent: "").submenu = saved
        }
        item(tr("这次只教我：圈出来，你自己点"), "teach").state = teach ? .on : .off
        // Also while stopping or not confirmed stopped: a stop may be asked again.
        if working { _ = item(tr("停止当前任务"), "stop") }
        if phase == "paused" && yieldId == nil { _ = item(tr("继续会话"), "resume") }
        if yieldId != nil { _ = item(tr("继续任务"), "continue") }
        if let v = newVersion { _ = item(tr("立即升级到 {版本}", ["版本": v]), "update") }
        #if DEEPFALL_SPARKLE
        if updates?.waits == true { _ = item(tr("先不升级"), "update-cancel") }
        #endif
        menu.addItem(.separator())
        menu.addItem(withTitle: look == "capsule" ? tr("开启桌面宠物蓝铃") : tr("切换回极简胶囊"), action: #selector(toggleLook), keyEquivalent: "").target = self
        menu.addItem(withTitle: tr("模型与大小"), action: nil, keyEquivalent: "").submenu = choiceMenu()
        item(tr("设置…"), "settings").keyEquivalent = ","
        menu.addItem(.separator())
        _ = item(tr("重启后台"), "restart")
        _ = item(tr("退出 Deepfall"), "quit")
        return menu
    }

    // Up to twelve, saved only when the user asks. The first read copies the old favorites as plain lines and leaves them.
    var actionsRaw: [Any]? {
        get {
            let saved = UserDefaults.standard
            if saved.object(forKey: "actions") == nil { saved.set((saved.stringArray(forKey: "favorites") ?? []).map { Act(text: $0).dict }, forKey: "actions") }
            // One ready-made action (#586), offered once, on the first run or the first upgrade that has it, while there is room:
            // deleted or renamed, it stays that way. It is an ordinary line, so it costs nothing until it is tapped.
            if !saved.bool(forKey: "actions.look"), var raw = saved.array(forKey: "actions") {
                saved.set(true, forKey: "actions.look")
                var look = Act(text: tr("看看我最前面的窗口在忙什么，给我一两句实用建议，或者问我要不要顺手帮忙。"), run: true)
                look.name = tr("看看我在忙啥")
                if raw.count < 12, !raw.contains(where: { Act($0).map { Quick.norm($0.name) == Quick.norm(look.name) } ?? false }) { raw.append(look.dict); saved.set(raw, forKey: "actions") }
            }
            return saved.array(forKey: "actions")
        }
        set { UserDefaults.standard.set(newValue, forKey: "actions"); settings.changed() }
    }
    var actions: [Act] { (actionsRaw ?? []).compactMap { Act($0) } }
    @discardableResult func saveAct(_ a: Act) -> String? {
        guard var raw = actionsRaw else { return tr("快捷动作的数据读不了，先别改。") }
        if let i = raw.firstIndex(where: { Act($0)?.id == a.id }) { raw[i] = a.dict } else if raw.count < 12 { raw.append(a.dict) } else { return tr("最多存 12 条，先删几条。") }
        actionsRaw = raw
        return nil
    }
    func dropAct(_ id: String) { if let raw = actionsRaw { actionsRaw = raw.filter { Act($0)?.id != id } } }

    // One card at a time; closing it while typing returns the caret to the draft.
    var card: Slip? {
        didSet {
            guard card !== oldValue else { return }
            card?.done = { [weak self, weak card] in if let self, let card, self.card === card { self.card = nil; if self.panel.editing { self.edit() } } }
            if card != nil { hidden = false }
            render()
        }
    }
    let cards = SlipWindow()
    var memo = [String](), memoUndo: [String]?, memoSaving: (id: String, draft: String?)?
    func note(_ title: String, _ button: (String, () -> Void) = (tr("知道了"), {}), seconds: Double = 8) {
        let shown = Slip(title, [button])
        card = shown
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self, weak shown] in if let shown, self?.card === shown { self?.card = nil } }
    }
    // Before the box clears or history keeps it: a stop, one action's exact name, (idle, one line) "记住…" or "remember …", or as before.
    func divert(_ text: String, voice: Bool = false, send: @escaping () -> Void) -> Bool {
        if Quick.stopping(text) { return false }
        let command = text.trimmingCharacters(in: .whitespaces)
        if command.utf8.count <= 256, !command.contains(where: { $0.isNewline }),
           let row = choices.first(where: { row in
               guard let pattern = row["pattern"] as? String else { return false }
               return command.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
           }), let key = row["key"] as? String {
            if !voice { input.walk = nil; clearBox(true) }
            chooseQuick(key)
            return true
        }
        let name = Quick.norm(text), hits = actions.filter { $0.run && Quick.norm($0.name) == name }
        if hits.count == 1, let a = hits.first {
            if voice && !queue.isEmpty { card = Slip(tr("要执行「{动作}」吗", ["动作": a.name]), [(tr("执行"), { self.run(a) }), (tr("取消"), {})]) } else { run(a) }
            return true
        }
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let rest = Quick.noted(line), let item = Quick.lines(rest).first else { return false }
        // What looks like a password is neither kept nor sent, whatever is going on: while a task runs, the line would go to the model.
        let secret = Quick.secretLike(rest)
        guard secret || free && !line.contains("\n") else { return false }
        if secret || memo.contains(item) { clearBox(input.string == text); say(memo.contains(item) ? tr("已经记过了") : tr("这条像密码或密钥，我不记")); return true }
        card = Slip(tr("记到小本子：「{内容}」", ["内容": item]), [(tr("存进小本子"), { self.clearBox(self.input.string == text); self.saveMemo(self.memo + [item], undo: self.memo) }), (tr("当普通任务发送"), send), (tr("取消"), {})])
        return true
    }
    func clearBox(_ hit: Bool) {
        if hit { input.string = ""; input.undoManager?.removeAllActions() }
        finishEditing()
        render()
    }
    // Busy: not sent, draft and microphone stay; an accepted update waits. History keeps the name, never the filling.
    func run(_ a: Act) {
        if holding && !working { return say(tr("升级后再选"), seconds: 5) }
        guard free else { return note(tr("{动作} · 未发送", ["动作": a.name])) }
        let slots = Quick.slots(a.text), labels = slots.filter { !Quick.isClip($0) }
        if slots.isEmpty { return fire(a, a.text) }
        let form = Slip(a.name, [], labels: labels, clip: slots.contains(where: Quick.isClip))
        form.send = { [weak self] in self?.fire(a, Quick.fill(a.text, $0)) }
        card = form
    }
    func fire(_ a: Act, _ text: String) {
        showReply = false
        submitted = true
        clearBox(Quick.norm(input.string) == Quick.norm(a.name))
        context()
        emit("submit", text: text, only: true, keep: a.name)
    }
    // The plugin checks and stores; its receipt, or ten silent seconds, ends the wait.
    func saveMemo(_ items: [String], undo: [String]? = nil, draft: String? = nil) {
        if items.contains(where: { !memo.contains($0) && Quick.secretLike($0) }) { settings.memoNote = tr("这条像密码或密钥，我不记。"); return }
        if settings.stalePlugin != nil { settings.memoNote = tr("后台插件还没升级好，升级后再存。"); return say(settings.memoNote) }
        let wait = UUID().uuidString
        (memoSaving, memoUndo, settings.memoNote) = ((wait, draft), undo, tr("正在保存…"))
        send(items, as: "memo", id: wait)
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            guard let self, self.memoSaving?.id == wait else { return }
            (self.memoSaving, self.memoUndo, self.settings.memoNote) = (nil, nil, tr("后台没有回音，没存上，稍后再试。"))
            self.render()
        }
    }
    // A saved line goes into the box for the user's own return; while a task runs
    // it only waits there, so it never redirects the task by itself. An action runs.
    @objc func useFavorite(_ sender: NSMenuItem) {
        guard let a = actions.first(where: { $0.id == sender.representedObject as? String }) else { return }
        if a.run { return run(a) }
        let line = a.text
        input.string = line
        input.walk = nil
        input.didChangeText()
        if phase == "active" || yieldId != nil { say(tr("放进输入框了，等手上这件做完再发"), seconds: 5) } else { edit() }
    }

    // Regular apps the user can add to the block list; empty list means every app may be operated.
    func runningApps() -> [NSRunningApplication] {
        let own = ProcessInfo.processInfo.processIdentifier
        return NSWorkspace.shared.runningApplications.filter { app in app.activationPolicy == .regular && app.processIdentifier != own
            && app.bundleIdentifier != nil && !blocked.contains(where: { $0["id"] == app.bundleIdentifier }) }
            .sorted { ($0.localizedName ?? "").localizedStandardCompare($1.localizedName ?? "") == .orderedAscending }
    }
    func send(_ value: Any?, as action: String, id: String? = nil) {
        guard let value, let data = try? JSONSerialization.data(withJSONObject: value) else { return }
        emit(action, text: String(decoding: data, as: UTF8.self), id: id)
    }
    @objc func pickApp() {
        let picker = NSOpenPanel()
        picker.title = tr("选择要禁止 Deepfall 操作的应用")
        picker.prompt = tr("加入禁止名单")
        picker.allowedContentTypes = [.application]
        picker.allowsMultipleSelection = true
        picker.canChooseDirectories = false
        picker.directoryURL = URL(fileURLWithPath: "/Applications")
        NSApp.activate()
        guard picker.runModal() == .OK else { return }
        for url in picker.urls {
            guard let bundle = Bundle(url: url), let id = bundle.bundleIdentifier else { continue }
            var name = FileManager.default.displayName(atPath: url.path)
            if name.lowercased().hasSuffix(".app") { name = String(name.dropLast(4)) }
            send(["name": name, "id": id], as: "block")
        }
    }

    @objc func choose(_ sender: NSMenuItem) {
        guard let action = sender.representedObject as? String else { return }
        switch action {
        case "teach": cancelVoice(); teach.toggle(); teachAt = ProcessInfo.processInfo.systemUptime; guide.clear(); emit("shown"); say(teach ? tr("只教我：我只圈出来不动手，你自己点") : tr("回到替你操作"))
        case "account": settings.show(.account)
        case "settings": openSettings()
        case "toggle": if hidden { edit() } else { collapse() }
        case "stop": stopNow()
        #if DEEPFALL_SPARKLE
        case "update": updates?.checkNow()
        case "update-cancel": updates?.cancel()
        #endif
        case "continue": continueTask()
        case "trace": toggleTrace()
        case "record":
            if let record, record == sender.identifier?.rawValue, !working && !submitted { emit("record", id: record) }
        case "reply":
            guard !reply.isEmpty, !working && !submitted else { return }
            hidden = false
            showReply = true
            bubble.cancel()
            expanded = reply
            render()
        case "restart": restart()
        // The host sees its pipe close and exits with the panel.
        case "quit": NSApp.terminate(nil)
        default: emit(action)
        }
    }

    // As settings does, with the login item's account kept: the host ends its session and answers `restart`.
    // Said after it is sent: sending clears the line that was up.
    func restart() { onboarding.setup.keepAccount = true; emit("restart"); say(tr("正在重启后台…")) }

    @objc func openSettings() { settings.show() }

    func receive(_ line: String) {
        guard let data = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              var type = data["type"] as? String else { return }
        let text = data["text"] as? String ?? ""
        // A close, cancel or new session invalidates every late recognition.
        if type == "voice" {
            guard let id = data["id"] as? String, id == pending, voice != nil, !hidden else { return }
            pending = nil
            if data["error"] as? Bool == true {
                cancelVoice()
                type = "error"
            } else if voice?.draft == true {
                cancelVoice()
                guard input.string.isEmpty, !input.hasMarkedText() else { render(); return }
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { say(tr("没听清，再说一次")); return }
                input.walk = nil
                input.insertText(text, replacementRange: NSRange(location: 0, length: 0))
                return
            } else {
                if text.isEmpty {
                    // At least 0.8 s of speech came back empty: say so; a cough or a click stays quiet.
                    if pendingBytes >= 25600 { say(tr("没听清，再说一次"), seconds: 3) } else { render() }
                } else if !divert(text, voice: true, send: { self.context(); self.emit("submit", text: text, id: "voice") }) {
                    context()
                    emit("submit", text: text, id: "voice")
                    say(tr("已听清：{文字}", ["文字": text]))
                    heard = told
                }
                transcribeNext()
                return
            }
        }
        if voice?.draft == true, data["stopped"] as? Bool == true || phase != "off" && data["phase"] as? String == "off" { cancelVoice() }
        // The heard line must not sit on top of the answer to it.
        if type == "done" || (type == "reply" || type == "error") && !text.isEmpty, heard == told { hint?.invalidate(); notice = "" }
        // A session change reports stopping, paused, off and ready before the submitted line starts.
        if data["stopped"] as? Bool == true || type == "done" || (type == "reply" || type == "error") && !text.isEmpty { submitted = false }
        else if type == "status" { submitted = data["next"] as? Bool == true || (submitted && data["phase"] as? String != "active") }
        switch type {
        case "quick": choiceNotice(text); return
        case "mouse": mouse = data["on"] as? Bool; return
        case "borrow": borrow(phase == "active" && data["on"] as? Bool == true, typing: data["typing"] as? Bool == true)
        case "record":
            guard let id = data["id"] as? String, id == record else { return }
            if let dir = data["dir"] as? String { NSWorkspace.shared.open(URL(fileURLWithPath: dir, isDirectory: true)) }
            else if data["retry"] as? Bool != true { record = nil }
            say(text)
        case "status":
            if let id = data["record"] as? String { record = id }
            let wasYielding = yieldId != nil
            phase = data["phase"] as? String ?? phase
            if phase == "off" || phase == "active" { record = nil }
            if phase == "ready" || phase == "off" { globalPause = false }
            yields = data["yields"] as? Int ?? 0
            target = data["target"] as? String
            trackInput(data["yieldId"] as? String)
            keepAwake(phase == "active")
            if phase != "active" { ticker?.invalidate(); ticker = nil; started = nil }
            else if ticker == nil { started = started ?? Date(); ticker = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.render() } }
            if wasYielding != (yieldId != nil) {
                tray.length = yieldId == nil ? NSStatusItem.squareLength : NSStatusItem.variableLength
                tray.button?.imagePosition = .imageLeading
            }
            tray.button?.title = yieldId == nil ? "" : " " + (yields >= 4 ? tr("等你忙完点继续") : tr("歇会儿"))
            tray.button?.toolTip = yieldId == nil ? "Deepfall  " + shortcut : idleLabel
            if wasYielding && phase == "ready" && !hidden { say(tr("你停手了，我接着弄"), seconds: 3) }
            detail = data["detail"] as? String ?? ""
            if phase != "active" { beat = ""; borrowHint.cancel() }
            if phase != "ready" { finished = false }
        case "reply", "error":
            bubble.cancel()
            error = type == "error"
            // A failure, a stop that needs checking or a refusal opens a collapsed bar; a plain reply does not.
            if error && !text.isEmpty { hidden = false; mascot?.flash("wait") }
            // A task that ran and ended well cheers with its answer, as a bare done receipt does.
            if !error && !text.isEmpty && data["cheer"] as? Bool == true { mascot?.flash("done") }
            // Beside the pet any answer is the pet speaking: it opens a collapsed bar too.
            if mascot != nil && !text.isEmpty { hidden = false }
            // The model was never reached (src/panel.ts).
            if error && data["connecting"] as? Bool == true { phase = "off" }
            expanded = nil
            reply = text
            showReply = !reply.isEmpty
            finished = false
            if showReply { bubble.start() }
        case "done":
            // A plain operation whose result is in the window: no bubble, the bar says so for two seconds.
            bubble.cancel()
            flash?.invalidate()
            error = false
            expanded = nil
            reply = ""
            showReply = false
            finished = true
            if let mascot { mascot.flash("done"); hidden = false }
            flash = Timer.scheduledTimer(withTimeInterval: 2, repeats: false) { [weak self] _ in
                self?.finished = false
                self?.render()
            }
        case "trace":
            if data["reset"] as? Bool == true { log.string = ""; beat = ""; logStep = false; spot = nil; steps = 0; started = Date() }
            if let n = data["step"] as? Int { steps = n }
            if let next = data["beat"] as? String, phase == "active" { beat = next }
            // For the pet (#586): the step's kind, and the window being worked in while it is known.
            if let b = data["targetBounds"] as? [String: Double], let x = b["x"], let y = b["y"], let w = b["w"], let h = b["h"] { spot = CGRect(x: x, y: y, width: w, height: h) }
            if data["kind"] as? String == "step" || data["actionKind"] != nil { mascot?.step(data["actionKind"] as? String) }
            if let line = data["text"] as? String, let store = log.textStorage {
                let step = data["kind"] as? String == "step"
                // A step owns its line. The line break goes before the next text, never
                // after the last one, so the strip ends on text and not on an empty line.
                let head = (step || logStep) && !store.string.isEmpty && !store.string.hasSuffix("\n") ? "\n" : ""
                logStep = step
                store.append(NSAttributedString(string: head + line, attributes: [.font: log.font!,
                    .foregroundColor: step ? blue.withAlphaComponent(0.85) : ink(0.88)]))
                if store.length > 24000 { store.deleteCharacters(in: NSRange(location: 0, length: store.length - 16000)) }
                if !drawer.isHidden { log.scrollToEndOfDocument(nil) }
            }
        case "animations": animations = data["on"] as? Bool; return
        case "state":
            if onboarding.setup.host.isEmpty { settings.autoOffice() }
            onboarding.setup.host = data
            if OnboardingFlow.done, !checkedFrame, data["cua"] as? Bool == true, free, !busy {
                checkedFrame = true
                emit("permissions-once")
            }
            // Back from leaving the trial. The first answer can come before the host has its keys, so a moment later.
            if UserDefaults.standard.bool(forKey: "trial.left") {
                UserDefaults.standard.removeObject(forKey: "trial.left")
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [self] in
                    let setup = onboarding.setup
                    say(setup.model(setup.vendor).map { tr("已退出试用，现在用的是 {模型}。", ["模型": $0]) } ?? tr("已退出试用。选一家填好 Key，就能接着用。"), seconds: 8)
                }
            }
            // The plugin's own skins folder; the same one sent again changes nothing.
            if let dir = data["skinsDir"] as? String, dir != skinsDir { skinsDir = dir; dress() }
            // The upgraded host reports the plugin it really loaded: only a match is a finished upgrade.
            if let build = data["pluginBuild"] as? Int, build > 0, build == UserDefaults.standard.integer(forKey: "upgrade.to") {
                UserDefaults.standard.removeObject(forKey: "upgrade.to")
                // The upgrade window waits for this report before it leaves.
                DistributedNotificationCenter.default().postNotificationName(.init("app.deepfall.upgraded"), object: nil, userInfo: nil, deliverImmediately: true)
                say(tr("升级好了，现在是 Deepfall {版本}", ["版本": settings.version]), seconds: 5)
            }
            return
        case "tried": onboarding.setup.tried(data); return
        case "restart": settings.relaunch(); return
        case "permissions":
            onboarding.setup.accessibility = data["accessibility"] as? Bool ?? false
            onboarding.setup.screenRecording = data["screenRecording"] as? Bool ?? false
            let startup = data["startup"] as? Bool == true
            if !startup || (free && !busy) {
                onboarding.setup.probe(data["helper"] as? String, automatic: startup)
            }
            settleUpgrade(onboarding.setup.accessibility && onboarding.setup.screenRecording)
            return
        case "frame-start":
            // The capture can finish while the macOS question is still on screen.
            say(Setup.framePrompt, seconds: 12)
            return
        case "frame": onboarding.setup.framed(data["ok"] as? Bool ?? false); return
        case "speech":
            speech = data["on"] as? Bool ?? false
            if !speech { cancelVoice() }
            render()
            return
        case "blocklist":
            blocked = (data["apps"] as? [[String: Any]] ?? []).map { app in
                var row = ["name": app["name"] as? String ?? ""]
                row["id"] = app["id"] as? String
                return row
            }
            return
        case "quit": if !Settings.uninstalling { NSApp.terminate(nil) }; return
        // Only for the line just sent and only once it settled; the reply above it is its line.
        case "mark": if data["n"] as? Int == asks, phase == "ready" { guide.show(data, text: reply) }
        // Back in the box, unless something else is being typed there.
        case "unsent":
            submitted = false
            if input.string.isEmpty && !input.hasMarkedText() { input.string = text }
            else if data["combined"] as? Bool == true {
                input.remember(text)
                note(tr("未发送，按 ↑ 找回完整内容。"))
                return
            }
            note(tr("{动作} · 未发送", ["动作": input.history.last ?? tr("快捷动作")]))
            return
        case "memo": memo = data["items"] as? [String] ?? []; settings.changed(); return
        case "memoSaved", "memoError":
            guard let saving = memoSaving, data["id"] as? String == saving.id else { return }
            memoSaving = nil
            if type == "memoSaved" {
                memo = data["items"] as? [String] ?? memo
                if let draft = saving.draft, settings.memoText == draft { settings.memoText = nil }
            }
            settings.memoNote = type == "memoSaved" ? tr("已保存，下次新对话生效。") : text
            if type == "memoSaved", let undo = memoUndo { note(tr("记下了，下次新对话生效"), (tr("撤销"), { self.saveMemo(undo) }), seconds: 6) }
            else if memoUndo != nil { say(text) }
            memoUndo = nil
        case "clip": clip(data["path"] as? String ?? "", image: data["as"] as? String == "image", id: data["id"] as? String); return
        case "clipRestore": clipRestore(); return
        case "schedule":
            // The first write of each kind waits on the system's prompt: say so in the bar until it is answered.
            let event = data["kind"] as? String == "event"
            let asking = EKEventStore.authorizationStatus(for: event ? .event : .reminder) == .notDetermined
            if asking { say(tr(event ? "系统在问能不能用日历，你点下允许" : "系统在问能不能用提醒事项，你点下允许"), seconds: 60) }
            let ask = told
            Schedule.add(data) {
                if asking, self.told == ask { self.hint?.invalidate(); self.notice = ""; self.render() }
                self.send($0, as: "scheduleResult", id: data["id"] as? String)
            }
            return
        case "notice": say(text, seconds: data["seconds"] as? Double ?? 8); return
        case "wallpaper": wallpaper(data["path"] as? String ?? "") { self.send($0, as: "wallpaperResult", id: data["id"] as? String) }; return
        default: return
        }
        render()
    }

    // Temporary clipboard write for a file reference or a PNG-only bitmap (never TIFF as well), restored
    // only while the clipboard is still ours: semantics after Peekaboo ClipboardTemporaryWrite (MIT).
    func clip(_ path: String, image: Bool, id: String?) {
        clipRestore()
        let url = URL(fileURLWithPath: path)
        DispatchQueue.global(qos: .userInitiated).async {
            let png = image ? NSImage(contentsOf: url)?.tiffRepresentation.flatMap { NSBitmapImageRep(data: $0)?.representation(using: .png, properties: [:]) } : nil
            DispatchQueue.main.async {
                if image && png == nil { return self.emit("clipError", text: "读不到这张图片。", id: id) }
                let board = NSPasteboard.general
                let saved = (board.pasteboardItems ?? []).map { item in
                    Dictionary(item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }, uniquingKeysWith: { a, _ in a }) }
                if saved.reduce(0, { $0 + $1.values.reduce(0) { $0 + $1.count } }) > 32 << 20 { return self.emit("clipError", text: "剪贴板内容过大，未改动。", id: id) }
                let item = NSPasteboardItem()
                if let png { item.setData(png, forType: .png) }
                board.clearContents()
                // A folder this app may not read (Downloads, Desktop, Documents) fails the write, or reports
                // success yet leaves the board empty: either way put the old clipboard back.
                guard board.writeObjects([png == nil ? url as NSURL as NSPasteboardWriting : item]),
                      !(board.pasteboardItems ?? []).isEmpty else {
                    self.clipSaved = saved
                    self.clipOwned = board.changeCount
                    self.clipRestore()
                    return self.emit("clipError", text: "小窗未获系统授权读取该文件夹，无法通过剪贴板投送；请改用 dfDialog 通过应用打开面板插入。", id: id)
                }
                self.clipSaved = saved
                self.clipOwned = board.changeCount
                self.clipTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: false) { _ in self.clipRestore() }
                self.emit("clipResult", id: id)
            }
        }
    }

    func clipRestore() {
        clipTimer?.invalidate()
        clipTimer = nil
        guard let saved = clipSaved else { return }
        clipSaved = nil
        let board = NSPasteboard.general
        // Someone copied something newer meanwhile: keep theirs.
        guard board.changeCount == clipOwned else { return }
        board.clearContents()
        board.writeObjects(saved.map { types in
            let item = NSPasteboardItem()
            for (type, data) in types { item.setData(data, forType: type) }
            return item
        })
    }

    func render() {
        #if DEEPFALL_SPARKLE
        updates?.settled()
        #endif
        syncMascot()
        // With the pet on screen, a bar that has just run out of things to show goes away and the pet stays alone.
        let empty = !panel.editing && input.string.isEmpty && voice == nil && !awaitingPermission && pending == nil && queue.isEmpty && !working && !submitted
            && phase != "paused" && !showReply && expanded == nil && !finished && card == nil && !guide.shown && notice.isEmpty && recorder == nil && memoSaving == nil
        if mascot != nil, empty, !wasEmpty { hidden = true }
        wasEmpty = empty
        mascot?.hold(!hidden)
        let pet = mascot?.frame
        guard !hidden, let screen = pet.flatMap({ p in NSScreen.screens.first { $0.frame.contains(NSPoint(x: p.midX, y: p.midY)) } })
                ?? NSScreen.screens.first(where: { home != nil && displayNumber($0) == home }) ?? panel.screen ?? NSScreen.main
        else { showDrawer(nil); cards.show(nil, under: .zero, width: 0, parent: panel); panel.orderOut(nil); return }
        let editing = panel.editing
        let running = working
        let showText = expanded != nil
        let text = expanded ?? ""
        let tracing = traceOn && !editing && (running || (showReply || finished) && !log.string.isEmpty)
        let marking = guide.shown && !running
        let z = zoom
        func at(_ r: NSRect) -> NSRect { z == 1 ? r : NSRect(x: round(r.minX * z), y: round(r.minY * z), width: round(r.width * z), height: round(r.height * z)) }
        let fit = { (zh: CGFloat, en: CGFloat) in Lang.english ? en : zh }
        let listening = voice != nil
        let draft = editing && (!input.string.isEmpty || input.hasMarkedText())
        let aside = phase == "active" && (borrowing || borrowHint.armed) ? tr("借一下你的鼠标，你一动我就停") : yieldId != nil ? idleLabel : notice
        let broad = running || showReply || showText || !aside.isEmpty || marking || teach || phase == "paused"
        let width = broad ? fit(256, 312) : editing ? fit(208, 242) : fit(164, 194)
        let clock = started.map { date -> String in
            let t = Int(-date.timeIntervalSinceNow)
            let used = t < 60 ? tr("{秒} 秒", ["秒": t]) : tr("{分} 分 {秒} 秒", ["分": t / 60, "秒": String(format: "%02d", t % 60)])
            return tr(steps > 0 ? "第 {步} 步 · 已用 {用时}" : "已用 {用时}", ["步": steps, "用时": used])
        }
        let speechLine = pending != nil ? tr("识别中") : voice.map { !$0.watch.ready ? tr("准备中…") : $0.gate.speaking ? tr("在听你说…") : tr("正在听") }
        let progress = phase == "active" ? (!beat.isEmpty ? beat : detail.isEmpty ? tr("在忙") : detail) : detail
        let idle = teach ? tr("只教我：想学哪一步？我圈出来你自己点") : Self.idlePrompt
        let message: String
        if voice?.draft == true { message = pending != nil ? tr("识别中") : voice?.watch.ready == true ? tr("请说，松开转文字") : tr("准备中…") }
        else if showReply && error && yieldId == nil && !borrowing { message = reply }
        else if !aside.isEmpty { message = aside }
        else if showReply { message = reply }
        else if running || phase == "paused" { message = progress.isEmpty ? tr("歇会儿") : progress }
        else if finished { message = tr("已完成") }
        else { message = speechLine ?? idle }
        let font = NSFont.systemFont(ofSize: 13 * z)
        let rightEdge = width - (running ? 81 : 36)
        let action: CGFloat = yieldId != nil ? fit(46, 68) : marking ? 64 : 0
        let peeking = !editing && (running || tracing) && action == 0 && aside.isEmpty && !showReply
        let room = rightEdge - action - (peeking ? 24 : 0)
        let line = String(message.drop(while: { $0.isNewline }).prefix(while: { !$0.isNewline }))
        let long = line != message || (line as NSString).size(withAttributes: [.font: font]).width > (room - 25) * z
        let canRead = showText || (draft ? showReply || !aside.isEmpty || phase == "blocked" : long)
        preview = message
        let right = room - (canRead ? fit(40, 54) : 0)
        let inputWidth = right - 4
        let snippet = line + (line == message ? "" : "…")
        let readingThis = expanded == message
        let display = readingThis ? Self.idlePrompt : snippet
        let maxHeight: CGFloat = 104
        let textWidth = width - 40
        let changed = showText && caption.string != text
        var contentHeight: CGFloat = 0
        if showText, let layout = caption.layoutManager, let container = caption.textContainer {
            caption.minSize.width = 0
            caption.setFrameSize(NSSize(width: (textWidth + 20) * z, height: caption.frame.height))
            if changed { caption.string = text }
            caption.textColor = error && text == reply ? warm : ink()
            layout.ensureLayout(for: container)
            contentHeight = ceil(layout.usedRect(for: container).height / z) + 12
        }
        let captionHeight = showText ? max(30, min(maxHeight, contentHeight)) : 0
        let footer: CGFloat = 6
        let extra: CGFloat = showText ? captionHeight + footer : 0
        var drawerHeight: CGFloat = 0
        if tracing, let layout = log.layoutManager, let container = log.textContainer {
            log.setFrameSize(NSSize(width: (width - 12) * z, height: log.frame.height))
            layout.ensureLayout(for: container)
            // Up to three of the latest whole lines, kept scrolled to the end: a strip,
            // not a pane. The visible area is exactly whole lines; padding is outside the scroll view.
            let line = layout.defaultLineHeight(for: log.font!)
            let lines = min(3, max(1, (layout.usedRect(for: container).height / line).rounded()))
            drawerHeight = ceil(lines * line) / z
        }
        // The input grows downward with its text, one to four lines; beyond that it scrolls. Both in real points.
        var inputExtra: CGFloat = 0, inputLine: CGFloat = 16
        if editing, let layout = input.layoutManager, let container = input.textContainer {
            input.minSize.width = 0
            input.setFrameSize(NSSize(width: inputWidth * z, height: input.frame.height))
            layout.ensureLayout(for: container)
            let line = layout.defaultLineHeight(for: input.font!)
            inputLine = line
            inputExtra = (min(4, max(1, (layout.usedRect(for: container).height / line).rounded())) - 1) * line
        }
        let height = 34 + inputExtra / z + extra
        let safeTop = min(screen.frame.maxY - screen.safeAreaInsets.top, screen.visibleFrame.maxY)
        let face = at(NSRect(x: 7, y: 0, width: width, height: height))
        var frame = NSRect(origin: NSPoint(x: round(screen.frame.midX - face.width / 2) - face.minX, y: safeTop - 8 - face.height),
                           size: at(NSRect(x: 0, y: 0, width: width + 14, height: height + 7)).size)
        let padY: CGFloat = 8, band = at(NSRect(x: 7, y: 0, width: width, height: drawerHeight + 2 * padY)), cardWidth = max(face.width, 300)
        // Beside the pet instead: the bar with its strip and card, above or below it, whole on its screen and clear of it.
        if let pet {
            let stack = frame.height + (tracing ? 6 + band.height : 0) + (card.map { 6 + cards.height($0, width: cardWidth) } ?? 0)
            let top = Mascot.anchor(width: frame.width, stack: stack, pet: pet, in: screen.visibleFrame)
            frame.origin = NSPoint(x: round(top.x), y: round(top.y - frame.height))
        }
        let toggled = tracing != drawerWas
        drawerWas = tracing
        if frame != panel.frame { panel.setFrame(frame, display: toggled, animate: toggled) }
        glass.frame = face
        glass.layer?.cornerRadius = 17 * z
        let y = height - 31
        let full = [message, running ? clock : nil].compactMap { $0 }.joined(separator: " · ")
        title.setAccessibilityLabel(full)
        title.toolTip = full
        title.attributedTitle = NSAttributedString(string: display, attributes: [
            .font: font, .foregroundColor: error && showReply ? warm : ink(message == idle ? 0.65 : 1)])
        title.frame = at(NSRect(x: 14, y: y, width: right - 15, height: 28))
        title.isHidden = editing
        input.placeholder = editing ? display : ""
        input.toolTip = draft ? nil : full
        input.setAccessibilityHelp(full)
        closeButton.frame = at(NSRect(x: 1, y: height - 16, width: 22, height: 22))
        stop.isHidden = !running
        stop.frame = at(NSRect(x: width - 49, y: y + 2, width: 42, height: 24))
        resumeTask.isHidden = yieldId == nil
        unmark.isHidden = !marking
        let actionFrame = at(NSRect(x: rightEdge - action, y: y + 2, width: max(0, action - 4), height: 24))
        resumeTask.frame = actionFrame
        unmark.frame = actionFrame
        expand.isHidden = !canRead
        expand.title = showText ? tr("收起") : draft && showReply ? tr("新答") : tr("全文")
        expand.setAccessibilityLabel(expand.title)
        expand.toolTip = showText ? tr("收起") : message
        expand.frame = at(NSRect(x: right, y: y + 2, width: room - right, height: 24))
        box.isHidden = !editing
        send.isHidden = !draft
        mic.isHidden = draft
        let micLabel = listening || awaitingPermission ? tr("关闭麦克风") : tr("轻点连续听，长按转文字")
        mic.image = NSImage(systemSymbolName: listening ? "mic.fill" : "mic", accessibilityDescription: micLabel)
        mic.setAccessibilityLabel(micLabel)
        mic.toolTip = micLabel
        mic.contentTintColor = listening ? .systemRed : blue
        mic.frame = at(NSRect(x: rightEdge, y: y, width: 28, height: 28))
        peek.isHidden = !peeking
        peek.frame = at(NSRect(x: rightEdge - 24, y: y + 3, width: 22, height: 22))
        peek.image = NSImage(systemSymbolName: tracing ? "chevron.up.circle" : "chevron.down.circle", accessibilityDescription: tr("实时查看操作与代码"))
        drawer.isHidden = !tracing
        if editing {
            // The box shows exactly one to four whole lines, in real points; its top and bottom padding is outside it.
            let visible = ceil(inputLine + inputExtra), line = at(NSRect(x: 4, y: y + 23, width: inputWidth, height: 0))
            box.frame = NSRect(x: line.minX, y: line.minY - visible, width: line.width, height: visible)
            input.minSize = box.contentSize
            input.setFrameSize(NSSize(width: box.contentSize.width, height: max(input.frame.height, box.contentSize.height)))
            input.scrollRangeToVisible(input.selectedRange())
            send.frame = mic.frame
        }
        transcript.isHidden = !showText
        if showText {
            transcript.frame = at(NSRect(x: 10, y: footer, width: textWidth + 20, height: captionHeight))
            caption.minSize = transcript.contentSize
            caption.setFrameSize(NSSize(width: transcript.contentSize.width, height: max(contentHeight, captionHeight) * z))
            if changed {
                caption.scroll(.zero)
            }
        }
        if !panel.isVisible { panel.orderFrontRegardless() }
        // Synthetic clicks land on the app below while a task runs; otherwise the log scrolls and selects.
        drawerWin.ignoresMouseEvents = running
        showDrawer(tracing ? NSRect(x: frame.minX + band.minX, y: frame.minY - 6 - band.height, width: band.width, height: band.height) : nil)
        if tracing {
            drawer.frame = at(NSRect(x: 6, y: padY, width: width - 12, height: drawerHeight))
            log.minSize = drawer.contentSize
            if toggled || running { log.scrollToEndOfDocument(nil) }
        }
        // A card wider than the bar moves left rather than off the screen.
        cards.show(card, under: NSPoint(x: min(frame.minX + face.minX, screen.visibleFrame.maxX - Mascot.margin - cardWidth), y: (drawerWin.isVisible ? drawerWin.frame : panel.frame).minY), width: cardWidth, parent: panel)
    }
    func showDrawer(_ frame: NSRect?) {
        guard let frame else {
            if drawerWin.parent != nil { panel.removeChildWindow(drawerWin) }
            drawerWin.orderOut(nil)
            return
        }
        drawerWin.setFrame(frame, display: true)
        if drawerWin.parent == nil { panel.addChildWindow(drawerWin, ordered: .below) }
        if !drawerWin.isVisible { drawerWin.orderFrontRegardless() }
    }
}

// `wav <audio file>` runs a file through the recorder's own conversion and WAV
// writer and prints the temp path: an offline check that needs no microphone.
if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "wav" {
    guard let file = try? AVAudioFile(forReading: URL(fileURLWithPath: CommandLine.arguments[2])),
          let converter = AVAudioConverter(from: file.processingFormat, to: Voice.format),
          let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4096) else { exit(2) }
    converter.downmix = true
    var pcm = Data()
    while (try? file.read(into: buffer)) != nil, buffer.frameLength > 0 { pcm.append(Voice.convert(buffer, converter)) }
    guard let path = Voice.write(pcm.prefix(Voice.limit)) else { exit(2) }
    print(path)
    exit(0)
}

// One reminder or calendar event through EventKit, in this signed app so the
// system asks once per kind on Deepfall's behalf. A refusal is reported, never asked again.
enum Schedule {
    static func add(_ d: [String: Any], reply: @escaping ([String: Any]) -> Void) {
        let event = d["kind"] as? String == "event", what = event ? "日历" : "提醒事项"
        let done = { (out: [String: Any]) in DispatchQueue.main.async { reply(out) } }
        if [.denied, .restricted].contains(EKEventStore.authorizationStatus(for: event ? .event : .reminder)) {
            return done(["ok": false, "denied": true, "reason": "系统设置里未允许 Deepfall 访问\(what)，未写入。"])
        }
        // Only a granted store writes. The first request just reports the answer: the host
        // asks again to write only while the task still waits, never after a stop or timeout.
        if EKEventStore.authorizationStatus(for: event ? .event : .reminder) == .fullAccess {
            do { return done(try save(d, event: event, store: EKEventStore())) }
            catch { return done(["ok": false, "reason": error.localizedDescription]) }
        }
        let store = EKEventStore()
        let granted = { (ok: Bool, _: Error?) in
            done(ok ? ["ok": false, "granted": true] : ["ok": false, "denied": true, "reason": "用户未允许 Deepfall 访问\(what)，未写入。"])
        }
        if event { store.requestFullAccessToEvents(completion: granted) } else { store.requestFullAccessToReminders(completion: granted) }
    }
    // ISO 8601 with an offset, or local wall time, either with milliseconds; a bare date is all-day.
    static func date(_ s: String?) -> (Date, Bool)?? {
        guard let s, !s.isEmpty else { return .some(nil) }
        let iso = ISO8601DateFormatter()
        if let d = iso.date(from: s) { return (d, false) }
        iso.formatOptions.insert(.withFractionalSeconds)
        if let d = iso.date(from: s) { return (d, false) }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        for p in ["yyyy-MM-dd'T'HH:mm:ss.SSS", "yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd HH:mm", "yyyy-MM-dd"] {
            f.dateFormat = p
            if let d = f.date(from: s) { return (d, p.count == 10) }
        }
        return nil
    }
    static func save(_ d: [String: Any], event: Bool, store: EKEventStore) throws -> [String: Any] {
        let title = d["title"] as? String ?? "", list = d["list"] as? String
        guard !title.isEmpty else { return ["ok": false, "reason": "缺少标题。"] }
        let iso = ISO8601DateFormatter()
        iso.timeZone = .current
        // The default only when none is named; a named list or calendar must match exactly one.
        let pick = { (all: [EKCalendar], fallback: EKCalendar?) -> (EKCalendar?, String?) in
            guard let list, !list.isEmpty else { return (fallback, nil) }
            let hits = all.filter { $0.title == list }
            if hits.count == 1 { return (hits[0], nil) }
            return (nil, "\(hits.isEmpty ? "没有" : "有多个")名为「\(list)」的\(event ? "日历" : "提醒事项列表")，未写入。可选：" + Set(all.map(\.title)).sorted().joined(separator: "、"))
        }
        if !event {
            guard let due = date(d["dueISO"] as? String) else { return ["ok": false, "reason": "到期时间格式无法识别。"] }
            let r = EKReminder(eventStore: store)
            r.title = title
            r.notes = d["notes"] as? String
            let (found, miss) = pick(store.calendars(for: .reminder), store.defaultCalendarForNewReminders())
            if let miss { return ["ok": false, "reason": miss] }
            guard let calendar = found else { return ["ok": false, "reason": "没有可用的提醒事项列表。"] }
            r.calendar = calendar
            if let (at, day) = due {
                // Gregorian in the local time zone; a timed one carries its zone and seconds like its alarm.
                var gregorian = Calendar(identifier: .gregorian)
                gregorian.timeZone = .current
                var parts = gregorian.dateComponents(day ? [.year, .month, .day] : [.year, .month, .day, .hour, .minute, .second], from: at)
                parts.calendar = gregorian
                if !day { parts.timeZone = .current; r.addAlarm(EKAlarm(absoluteDate: at)) }
                r.dueDateComponents = parts
            }
            try store.save(r, commit: true)
            return ["ok": true, "id": r.calendarItemIdentifier, "title": title, "list": calendar.title, "due": due.map { iso.string(from: $0.0) } ?? NSNull()]
        }
        guard let start = date(d["startISO"] as? String), let (from, day) = start, let end = date(d["endISO"] as? String) else {
            return ["ok": false, "reason": "开始或结束时间缺失或格式无法识别。"]
        }
        let e = EKEvent(eventStore: store)
        e.title = title
        e.notes = d["notes"] as? String
        e.location = d["location"] as? String
        e.isAllDay = day
        e.startDate = from
        e.endDate = end?.0 ?? (day ? from : from.addingTimeInterval(3600))
        let (found, miss) = pick(store.calendars(for: .event), store.defaultCalendarForNewEvents)
        if let miss { return ["ok": false, "reason": miss] }
        guard let calendar = found else { return ["ok": false, "reason": "没有可写入的日历。"] }
        e.calendar = calendar
        try store.save(e, span: .thisEvent, commit: true)
        return ["ok": true, "id": e.eventIdentifier ?? "", "title": title, "calendar": calendar.title,
                "start": iso.string(from: e.startDate), "end": iso.string(from: e.endDate), "allDay": day]
    }
}

// The desktop picture, set here in the panel app outside the command-line sandbox. A copy stays in
// Application Support (the desktop survives a cleaned temp folder); read back. No permission.
func wallpaper(_ path: String, _ done: @escaping ([String: Any]) -> Void) {
    let source = URL(fileURLWithPath: path), files = FileManager.default
    guard path.hasPrefix("/"), NSImage(contentsOf: source)?.isValid == true else { return done(["ok": false, "reason": "不是可读取的图片。"]) }
    guard let screen = NSScreen.main ?? NSScreen.screens.first else { return done(["ok": false, "reason": "没有找到屏幕。"]) }
    let dir = files.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Deepfall/wallpapers")
    // A new name each time: the system keeps showing a cached picture for a reused path.
    let copy = dir.appendingPathComponent("current-\(Int(Date().timeIntervalSince1970 * 1000)).\(source.pathExtension.isEmpty ? "png" : source.pathExtension)")
    do {
        try files.createDirectory(at: dir, withIntermediateDirectories: true)
        try files.copyItem(at: source, to: copy)
    } catch { return done(["ok": false, "reason": error.localizedDescription]) }
    do { try NSWorkspace.shared.setDesktopImageURL(copy, for: screen, options: [:]) }
    catch { try? files.removeItem(at: copy); return done(["ok": false, "reason": error.localizedDescription]) }
    // The system applies the picture asynchronously (about 1.5 s): read back every 0.15 s for up to 3 s.
    func check(_ left: Int) {
        let now = NSWorkspace.shared.desktopImageURL(for: screen), ok = now?.lastPathComponent == copy.lastPathComponent
        if !ok && left > 0 { return DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { check(left - 1) } }
        // Once applied, earlier copies go, except one another screen still shows: the folder keeps no pile.
        if ok {
            let shown = Set(NSScreen.screens.compactMap { NSWorkspace.shared.desktopImageURL(for: $0)?.lastPathComponent })
            for old in (try? files.contentsOfDirectory(atPath: dir.path)) ?? [] where old.hasPrefix("current-") && !shown.contains(old) {
                try? files.removeItem(at: dir.appendingPathComponent(old))
            }
        }
        var result: [String: Any] = ["ok": ok, "screen": screen.localizedName, "path": now?.path ?? ""]
        if !ok { result["reason"] = "已提交更换，但 3 秒内系统读回的仍是原壁纸，未确认生效。" }
        done(result)
    }
    check(20)
}

// Started by the host, the panel's standard input is its pipe (a socket pair
// from Node, or a FIFO). Opened as Deepfall.app from Finder or Spotlight, it
// only wakes the running panel, or starts the host's login item, and leaves;
// with no host installed yet it opens the onboarding window, which installs it.
var standardInput = stat()
let app = NSApplication.shared
// An installed app newer than the plugin upgrades it before waking anything.
if fstat(0, &standardInput) != 0 || ![S_IFIFO, S_IFSOCK].contains(standardInput.st_mode & S_IFMT) {
    // Asked for by a host that stopped before the pipes were joined: nobody opened this app, so wake nothing.
    if CommandLine.arguments.contains("--deepfall-panel") { exit(0) }
    if Setup.upgradable {
        let delegate = Upgrade()
        app.setActivationPolicy(.accessory)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
        exit(0)
    }
    if Setup.wake() { Revive.run() } else { Bootstrap.run() }
}

signal(SIGPIPE, SIG_IGN)
app.setActivationPolicy(.accessory)
let controller = Deepfall()
app.delegate = controller
app.run()
