import AppKit
import SwiftUI
import Combine

@MainActor
final class ActivityIndicator: ObservableObject {
    static let shared = ActivityIndicator()
    private var panel: NSPanel?
    @Published private(set) var visibleFrame: NSRect?
    private var observation: AnyCancellable?
    private var sound: NSSound?
    private var presentation: Presentation = .hidden
    private var size = NSSize.zero

    enum Presentation: Equatable {
        case hidden, preparing, recording, transcribing, notice
        static func resolve(phase: DictationSession.Phase, waiting: Bool, notice: Bool = false) -> Self {
            if phase == .recording { return .recording }
            if phase == .transcribing { return .transcribing }
            if waiting { return .preparing }
            if notice { return .notice }
            return .hidden
        }
    }

    func start(session: DictationSession) {
        guard !CommandLine.arguments.contains("--smoke-audio") else { return }
        // Any change that can alter what the pill shows or how wide it is.
        observation = Publishers.CombineLatest4(session.$phase, session.$waitingForModel, session.$notice, session.$modelActivity)
            .map { _ in () }
            .merge(with: session.$livePreview.map { _ in () })
            // @Published emits before the value is stored; read the session after it settles.
            .receive(on: RunLoop.main)
            .sink { [weak self, weak session] in
                guard let self, let session else { return }
                let presentation = Presentation.resolve(phase: session.phase, waiting: session.waitingForModel,
                                                        notice: Self.message(for: session) != nil)
                let size = Self.size(for: session)
                guard presentation != self.presentation || size != self.size else { return }
                self.update(presentation: presentation, session: session)
            }
    }

    func refreshForTutorial() {
        let session = DictationSession.shared
        update(presentation: .resolve(phase: session.phase, waiting: session.waitingForModel, notice: Self.message(for: session) != nil), session: session)
    }

    private func update(presentation: Presentation, session: DictationSession) {
        let changed = presentation != self.presentation
        self.presentation = presentation
        size = Self.size(for: session)
        let tutorialPreparing = FirstLaunchGuide.shared.practiceID != nil && !FirstLaunchGuide.shared.practice.isPrepared
        guard presentation != .hidden, !(presentation == .preparing && tutorialPreparing) else {
            panel?.orderOut(nil)
            visibleFrame = nil
            return
        }
        if panel == nil {
            let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 104, height: 38), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            panel.isFloatingPanel = true
            panel.becomesKeyOnlyIfNeeded = true
            panel.hidesOnDeactivate = false
            panel.level = .floating
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            panel.backgroundColor = .clear
            panel.isOpaque = false
            panel.hasShadow = false
            panel.ignoresMouseEvents = true
            panel.contentView = NSHostingView(rootView: ActivityIndicatorView(session: session).padding(4))
            self.panel = panel
        }
        // The pill widens for a notice; keep it centered on the same point.
        if panel?.isVisible != true, let screen = FirstLaunchGuide.shared.tutorialScreen ?? NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main {
            let visible = screen.visibleFrame
            panel?.setFrame(NSRect(x: visible.midX - size.width / 2, y: visible.minY + 14, width: size.width, height: size.height), display: false)
        } else if let frame = panel?.frame, frame.size != size {
            panel?.setFrame(NSRect(x: frame.midX - size.width / 2, y: frame.minY, width: size.width, height: size.height), display: true)
        }
        panel?.level = FirstLaunchGuide.shared.practiceID != nil
            ? NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 2) : .floating
        panel?.orderFrontRegardless()
        visibleFrame = panel?.frame
        guard changed else { return }
        sound?.stop()
        guard presentation == .recording || presentation == .transcribing else { return }
        sound = NSSound(named: NSSound.Name(presentation == .recording ? "Tink" : "Pop"))
        sound?.volume = 0.18
        sound?.play()
    }

    /// A notice or model download/load progress, shown when nothing else is.
    static func message(for session: DictationSession) -> String? {
        guard session.phase != .recording, session.phase != .transcribing, !session.waitingForModel else { return nil }
        return session.notice ?? session.modelActivity
    }

    /// Width of a message pill (without the 4 pt margins). A percentage is measured as "100%" in
    /// tabular digits, so the pill keeps one width and position while the number counts up.
    static func messageWidth(_ message: String) -> CGFloat {
        let parts = messageParts(message)
        let font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        let label = ceil((parts.label as NSString).size(withAttributes: [.font: font]).width)
        let percent = parts.percent == nil ? 0 : 5 + percentSlot
        return 12 + 14 + 7 + label + percent + 12
    }

    /// "Preparing dictation… 42%" → ("Preparing dictation…", "42%"); other messages have no percent.
    static func messageParts(_ message: String) -> (label: String, percent: String?) {
        guard let range = message.range(of: #" \d+%$"#, options: .regularExpression) else { return (message, nil) }
        return (String(message[..<range.lowerBound]), String(message[range].dropFirst()))
    }

    /// Room for "100%" in tabular digits, so the pill never changes width as the number climbs.
    static let percentSlot = ceil(("100%" as NSString).size(withAttributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium)]).width)

    /// Must match ActivityIndicatorView's layout, plus the 4 pt margin on each side.
    static func size(for session: DictationSession) -> NSSize {
        func width(_ text: String) -> CGFloat {
            (text as NSString).size(withAttributes: [.font: ActivityIndicatorView.textFont]).width
        }
        if let message = message(for: session) {
            // 8 pt side margins leave room for the bounce's grow; 4 pt above and below as elsewhere.
            return NSSize(width: ceil(8 + messageWidth(message) + 8), height: 40)
        }
        let preview = session.phase == .recording ? session.livePreview : ""
        guard !preview.isEmpty else { return NSSize(width: 104, height: 40) }
        // Icon 15, gap 10, bars 39, gap 10, text, inside 14 pt insets.
        let text = min(ceil(width(preview)) + 1, ActivityIndicatorView.previewMaxWidth)
        return NSSize(width: ceil(4 + 14 + 15 + 10 + 39 + 10 + text + 14 + 4), height: 40)
    }

    func shutdown() {
        observation?.cancel(); observation = nil
        sound?.stop(); sound = nil
        panel?.orderOut(nil); panel = nil
        visibleFrame = nil
    }
}
