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
        observation = session.$phase.combineLatest(session.$waitingForModel, session.$notice)
            // @Published emits before the value is stored; read the session after it settles.
            .receive(on: RunLoop.main)
            .map { Presentation.resolve(phase: $0, waiting: $1, notice: $2 != nil) }
            .removeDuplicates()
            .sink { [weak self, weak session] presentation in
                guard let self, let session else { return }
                self.update(presentation: presentation, session: session)
            }
    }

    func refreshForTutorial() {
        let session = DictationSession.shared
        update(presentation: .resolve(phase: session.phase, waiting: session.waitingForModel, notice: session.notice != nil), session: session)
    }

    private func update(presentation: Presentation, session: DictationSession) {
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
        let size = Self.size(notice: presentation == .notice ? session.notice : nil)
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
        sound?.stop()
        guard presentation == .recording || presentation == .transcribing else { return }
        sound = NSSound(named: NSSound.Name(presentation == .recording ? "Tink" : "Pop"))
        sound?.volume = 0.18
        sound?.play()
    }

    /// Fixed pill (96 + 4 pt margin each side), or icon, gap, and text with 14 pt insets.
    static func size(notice: String?) -> NSSize {
        guard let notice else { return NSSize(width: 104, height: 40) }
        let text = (notice as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 13, weight: .medium)])
        return NSSize(width: ceil(4 + 14 + 15 + 8 + text.width + 14 + 4), height: 40)
    }

    func shutdown() {
        observation?.cancel(); observation = nil
        sound?.stop(); sound = nil
        panel?.orderOut(nil); panel = nil
        visibleFrame = nil
    }
}
