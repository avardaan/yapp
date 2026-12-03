import AppKit
import AVFoundation
import SwiftUI
import Combine

/// Locate only the icon itself, never a neighboring app's menu-bar space.
struct MenuBarIconAnchor: NSViewRepresentable {
    static func iconFrame(in rect: NSRect) -> NSRect {
        NSRect(x: rect.midX - 9, y: rect.midY - 9, width: 18, height: 18)
    }
    func makeNSView(context: Context) -> AnchorView { AnchorView() }
    func updateNSView(_ view: AnchorView, context: Context) { view.report() }
    final class AnchorView: NSView {
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); report() }
        override func layout() { super.layout(); report() }
        func report() {
            guard let window, bounds.width > 0, bounds.height > 0 else { return }
            let rect = MenuBarIconAnchor.iconFrame(in: window.convertToScreen(convert(bounds, to: nil)))
            DispatchQueue.main.async { FirstLaunchGuide.shared.menuBarIcon = rect }
        }
    }
}

@MainActor
final class FirstLaunchGuide {
    static let shared = FirstLaunchGuide()
    var menuBarIcon: NSRect?
    private(set) var tutorialScreen: NSScreen?
    let practice = TutorialPractice()
    var practiceID: UUID? { practice.id }
    private var panels: [NSPanel] = []
    private var timer: Timer?
    private var waitingReason: String?
    private var globalEscape: Any?
    private var localEscape: Any?
    private let defaults: UserDefaults
    private var manuallyRequested = false
    var isPending: Bool { timer != nil }

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }
    private let completionKey = "completedFirstLaunchGuide"

    func start() {
        guard !CommandLine.arguments.contains("--smoke-audio"),
              !CommandLine.arguments.contains("--about"),
              (!defaults.bool(forKey: completionKey) || CommandLine.arguments.contains("--show-guide")) else { return }
        manuallyRequested = false
        schedulePresentation()
    }

    /// Replay without clearing preferences or permission grants.
    func replay() {
        shutdown()
        manuallyRequested = true
        schedulePresentation()
    }

    private func schedulePresentation() {
        timer?.invalidate()
        // Let the menu close before presenting the guide.
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.showIfReady() }
        }
    }

    private func showIfReady() {
        let reason: String?
        let phase = DictationSession.shared.phase
        if phase == .recording || phase == .transcribing || phase == .requestingPermission { reason = "dictation_busy" }
        else if !manuallyRequested && phase == .failed { reason = "model_failed" }
        else if !manuallyRequested && AVCaptureDevice.authorizationStatus(for: .audio) != .authorized { reason = "microphone_permission" }
        else if !manuallyRequested && !TextInsertion.allowed { reason = "accessibility_permission" }
        else { reason = nil }
        if let reason { waiting(reason); return }
        let icon = menuBarIcon ?? NSApp.windows.first(where: {
            $0.className.contains("StatusBar") && $0.frame.width > 0 && $0.frame.height <= 50
        }).map { MenuBarIconAnchor.iconFrame(in: $0.frame) }
        let iconScreen = icon.flatMap { rect in NSScreen.screens.first { $0.frame.intersects(rect) } }
        guard let targetScreen = iconScreen ?? NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main else { return }
        tutorialScreen = targetScreen
        waitingReason = nil
        Diagnostics.shared.record("onboarding.shown", category: "Onboarding")
        timer?.invalidate(); timer = nil
        practice.begin(prepared: phase == .ready)
        ActivityIndicator.shared.refreshForTutorial()
        for screen in NSScreen.screens {
            let panel = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.ignoresMouseEvents = false
            panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            panel.isReleasedWhenClosed = false
            let canvas = GuideCanvas(frame: NSRect(origin: .zero, size: screen.frame.size),
                                     screenOrigin: screen.frame.origin, isPrimary: screen == targetScreen,
                                     shortcut: FnShortcut.shared.selected.title, practice: practice, menuBarIcon: icon)
            panel.contentView = canvas
            panel.orderFrontRegardless()
            panels.append(panel)
        }
        globalEscape = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53 else { return }
            MainActor.assumeIsolated { self?.dismiss() }
        }
        localEscape = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 {
                MainActor.assumeIsolated { self?.dismiss() }
                return nil
            }
            return event
        }
    }

    private func waiting(_ reason: String) {
        guard waitingReason != reason else { return }
        waitingReason = reason
        Diagnostics.shared.record("onboarding.waiting", category: "Onboarding", fields: ["reason": reason])
    }

    @discardableResult
    func receivePracticeText(_ text: String, for id: UUID) -> Bool {
        practice.receive(text, for: id)
    }

    func dismiss() {
        guard !panels.isEmpty else { return }
        Diagnostics.shared.record("onboarding.completed", category: "Onboarding")
        defaults.set(true, forKey: completionKey)
        shutdown()
    }

    func shutdown() {
        timer?.invalidate(); timer = nil
        if let id = practiceID { DictationSession.shared.cancelTutorial(id: id) }
        practice.end()
        tutorialScreen = nil
        panels.forEach { $0.close() }; panels.removeAll()
        if let globalEscape { NSEvent.removeMonitor(globalEscape) }
        if let localEscape { NSEvent.removeMonitor(localEscape) }
        globalEscape = nil; localEscape = nil
    }
}

/// A transient destination: closing or replaying invalidates any in-flight result.
@MainActor
final class TutorialPractice: ObservableObject {
    @Published private(set) var id: UUID?
    @Published private(set) var text = ""
    @Published private(set) var isPrepared = false
    func begin(prepared: Bool = false) { text = ""; isPrepared = prepared; id = UUID() }
    func markPrepared() {
        guard id != nil, !isPrepared else { return }
        isPrepared = true
    }
    func end() { id = nil; text = ""; isPrepared = false }
    @discardableResult
    func receive(_ text: String, for id: UUID) -> Bool {
        guard self.id == id else { return false }
        self.text = text
        return true
    }
}

enum TutorialStage: Equatable {
    case prompt, preparing, listening, processing, result
    static func resolve(phase: DictationSession.Phase, hasText: Bool, hasPrepared: Bool = false) -> Self {
        switch phase {
        case .recording: return .listening
        case .transcribing: return .processing
        case .loading: return hasPrepared ? (hasText ? .result : .prompt) : .preparing
        case .ready, .failed, .requestingPermission: return hasText ? .result : .prompt
        }
    }
}

/// Dim the desktop, with practice content on the same screen as the real activity pill.
final class GuideCanvas: NSView {
    private let screenOrigin: NSPoint
    private let isPrimary: Bool
    private let practice: TutorialPractice
    private var observations = Set<AnyCancellable>()
    private var phase = DictationSession.Phase.ready
    private var displayedText = ""
    private var floatyFrame: NSRect?
    private let menuBarIcon: NSRect?
    private let output = NSTextView()
    private let outputScroll = NSScrollView()
    private let closeHint = NSTextField(labelWithString: "Esc to close")
    private let instruction: NSHostingView<TutorialInstruction>
    private let gold = NSColor(srgbRed: 244/255, green: 178/255, blue: 65/255, alpha: 1)

    init(frame: NSRect, screenOrigin: NSPoint, isPrimary: Bool, shortcut: String, practice: TutorialPractice,
         menuBarIcon: NSRect? = nil, session: DictationSession? = nil, activityFrames: AnyPublisher<NSRect?, Never>? = nil) {
        let session = session ?? DictationSession.shared
        self.screenOrigin = screenOrigin; self.isPrimary = isPrimary; self.practice = practice
        self.menuBarIcon = menuBarIcon?.offsetBy(dx: -screenOrigin.x, dy: -screenOrigin.y)
        instruction = NSHostingView(rootView: TutorialInstruction(session: session, practice: practice, shortcut: shortcut))
        super.init(frame: frame)
        guard isPrimary else { return }
        output.font = .systemFont(ofSize: 22)
        output.textColor = .white
        output.isEditable = false
        output.isSelectable = false
        output.drawsBackground = false
        output.isVerticallyResizable = true
        output.isHorizontallyResizable = false
        output.autoresizingMask = [.width]
        output.textContainerInset = .zero
        output.textContainer?.widthTracksTextView = true
        output.setAccessibilityLabel("Practice dictation")
        outputScroll.drawsBackground = false
        outputScroll.hasVerticalScroller = true
        outputScroll.scrollerStyle = .overlay
        outputScroll.documentView = output
        closeHint.font = .systemFont(ofSize: 13)
        closeHint.textColor = .white.withAlphaComponent(0.55)
        closeHint.alignment = .center
        closeHint.isHidden = true
        addSubview(outputScroll); addSubview(instruction); addSubview(closeHint)
        practice.$text.sink { [weak self] text in
            self?.displayedText = text
            self?.output.string = text
            self?.output.scrollToEndOfDocument(nil)
            self?.refresh()

        }.store(in: &observations)
        session.$phase.sink { [weak self] phase in
            self?.phase = phase
            if phase == .ready || phase == .recording || phase == .transcribing { self?.practice.markPrepared() }
            self?.refresh()
        }.store(in: &observations)
        (activityFrames ?? ActivityIndicator.shared.$visibleFrame.eraseToAnyPublisher()).sink { [weak self] frame in
            guard let self else { return }
            self.floatyFrame = frame?.offsetBy(dx: -self.screenOrigin.x, dy: -self.screenOrigin.y)
            self.needsDisplay = true
        }.store(in: &observations)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func refresh() {
        closeHint.isHidden = stage != .result
        outputScroll.isHidden = stage == .preparing
        needsLayout = true
        needsDisplay = true
    }

    static func practiceFrame(in bounds: NSRect) -> NSRect {
        let width = min(580.0, max(1, bounds.width - 64))
        let height = min(140.0, bounds.height * 0.25)
        return NSRect(x: bounds.midX - width / 2, y: bounds.midY - 35, width: width, height: height)
    }
    private var practiceBox: NSRect { Self.practiceFrame(in: bounds) }
    private var instructionFrame: NSRect {
        if stage == .preparing { return NSRect(x: practiceBox.minX, y: bounds.midY - 32, width: practiceBox.width, height: 64) }
        return NSRect(x: bounds.minX + 32, y: practiceBox.maxY + 34, width: bounds.width - 64, height: 64)
    }
    private var stage: TutorialStage { .resolve(phase: phase, hasText: !displayedText.isEmpty, hasPrepared: practice.isPrepared) }

    override func layout() {
        super.layout()
        guard isPrimary else { return }
        outputScroll.frame = practiceBox.insetBy(dx: 20, dy: 18)
        output.setFrameSize(NSSize(width: outputScroll.contentSize.width, height: outputScroll.contentSize.height))
        instruction.frame = instructionFrame
        closeHint.frame = NSRect(x: practiceBox.minX, y: practiceBox.maxY + 12, width: practiceBox.width, height: 18)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.90).setFill()
        bounds.fill()
        guard isPrimary, stage != .preparing else { return }
        if stage == .prompt, let icon = menuBarIcon, bounds.intersects(icon) {
            // Tight spotlight: clear just past the icon, then feather back to the dim so
            // neighbouring menu bar items stay covered.
            let spot = icon.insetBy(dx: -7, dy: -7)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current?.compositingOperation = .copy
            NSGradient(colors: [.clear, .clear, NSColor.black.withAlphaComponent(0.90)], atLocations: [0, 0.6, 1],
                       colorSpace: .sRGB)?.draw(in: NSBezierPath(ovalIn: spot), relativeCenterPosition: .zero)
            NSGraphicsContext.restoreGraphicsState()
            let label = NSRect(x: min(max(24, icon.midX - 205), bounds.maxX - 264),
                               y: icon.minY - 112, width: 240, height: 30)
            drawCallout("yapp lives up here.", rect: label)
            let start = NSPoint(x: label.midX + 25, y: label.maxY + 7)
            let tip = NSPoint(x: icon.midX, y: icon.minY - 9)
            drawArrow(from: start, to: tip,
                      control1: NSPoint(x: start.x + 45, y: start.y + 2),
                      control2: NSPoint(x: tip.x, y: tip.y - 38))
        }
        let box = NSBezierPath(roundedRect: practiceBox, xRadius: 14, yRadius: 14)
        NSColor(srgbRed: 0.08, green: 0.08, blue: 0.09, alpha: 0.95).setFill(); box.fill()
        (stage == .listening ? gold.withAlphaComponent(0.55) : NSColor.white.withAlphaComponent(0.18)).setStroke()
        box.lineWidth = 1; box.stroke()
        if displayedText.isEmpty {
            gold.setFill()
            NSRect(x: practiceBox.minX + 20, y: practiceBox.maxY - 44, width: 1.5, height: 25).fill()
        }

        if stage == .listening {
            // Instructions stay above the box; the caption sits below it and points down to the floaty.
            let caption = "yappman’s listening…"
            let width = (caption as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: Self.callout.size, weight: Self.callout.weight)]).width
            let label = NSRect(x: practiceBox.midX - width / 2 - 4, y: practiceBox.minY - 46, width: width + 8, height: 24)
            drawCallout(caption, rect: label)
            if let frame = floatyFrame, bounds.intersects(frame) {
                let start = NSPoint(x: label.minX - 8, y: label.midY)
                let side = max(label.minX - 140, bounds.minX + 24)
                let tip = NSPoint(x: frame.minX - 8, y: frame.midY + 6)
                drawArrow(from: start, to: tip,
                          control1: NSPoint(x: side, y: start.y),
                          control2: NSPoint(x: side, y: tip.y - 10))
            }
        } else if stage == .result {
            let text = "Your words appear wherever your cursor is."
            let labelWidth = min(240, ceil((text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: Self.callout.size, weight: Self.callout.weight)]).width) + 4)
            if practiceBox.minX >= labelWidth + 80 {
                // Put the explanation beside the first line, with a short connector.
                let tip = NSPoint(x: practiceBox.minX + 12, y: practiceBox.maxY - 33)
                let label = NSRect(x: practiceBox.minX - labelWidth - 55, y: tip.y - 27, width: labelWidth, height: 54)
                drawCallout(text, rect: label)
                let start = NSPoint(x: label.maxX + 10, y: label.midY)
                drawArrow(from: start, to: tip,
                          control1: NSPoint(x: start.x + 14, y: start.y - 8),
                          control2: NSPoint(x: tip.x - 18, y: tip.y - 8))
            } else {
                // Narrow screens use a compact upward arrow rather than an offscreen loop.
                let label = NSRect(x: practiceBox.midX - labelWidth / 2, y: practiceBox.minY - 94, width: labelWidth, height: 54)
                drawCallout(text, rect: label)
                let start = NSPoint(x: label.midX, y: label.maxY + 8)
                let tip = NSPoint(x: practiceBox.midX, y: practiceBox.minY - 8)
                drawArrow(from: start, to: tip,
                          control1: NSPoint(x: start.x + 12, y: start.y + 12),
                          control2: NSPoint(x: tip.x + 12, y: tip.y - 12))
            }
        }
    }

    private func drawArrow(from start: NSPoint, to tip: NSPoint, control1: NSPoint, control2: NSPoint) {
        let arrow = NSBezierPath()
        arrow.move(to: start); arrow.curve(to: tip, controlPoint1: control1, controlPoint2: control2)
        let angle = atan2(tip.y - control2.y, tip.x - control2.x)
        for offset in [-0.5, 0.5] {
            arrow.move(to: tip)
            arrow.line(to: NSPoint(x: tip.x - cos(angle + offset) * 10, y: tip.y - sin(angle + offset) * 10))
        }
        gold.withAlphaComponent(0.8).setStroke()
        arrow.lineWidth = 1.5; arrow.lineCapStyle = .round; arrow.lineJoinStyle = .round; arrow.stroke()
    }

    // Tutorial type scale: headline 20 medium (instructions), callout 17 medium at 80% (labels
    // that point at things), hint 13 at 55%.
    private static let callout = (size: CGFloat(17), weight: NSFont.Weight.medium, color: NSColor.white.withAlphaComponent(0.8))
    private func drawCallout(_ text: String, rect: NSRect) {
        drawText(text, rect: rect, size: Self.callout.size, weight: Self.callout.weight, color: Self.callout.color)
    }
    private func drawText(_ text: String, rect: NSRect, size: CGFloat,
                          weight: NSFont.Weight = .regular, color: NSColor = .white) {
        let paragraph = NSMutableParagraphStyle(); paragraph.alignment = .center
        (text as NSString).draw(in: rect, withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: weight),
                                                         .foregroundColor: color, .paragraphStyle: paragraph])
    }
}

private struct TutorialInstruction: View {
    @ObservedObject var session: DictationSession
    @ObservedObject var practice: TutorialPractice
    let shortcut: String
    private var stage: TutorialStage { .resolve(phase: session.phase, hasText: !practice.text.isEmpty, hasPrepared: practice.isPrepared) }

    var body: some View {
        Group {
            if stage == .preparing {
                HStack(spacing: 12) {
                    TutorialPreparationSpinner()
                    // "Preparing 42%" while the model downloads and loads; "Preparing" otherwise.
                    Text(session.preparingPercent.map { "Preparing \($0)%" } ?? "Preparing")
                        .font(.system(size: 20, weight: .medium))
                        .monospacedDigit()
                }
            } else if stage == .processing {
                Text("Transcribing…").font(.system(size: 20, weight: .medium))
            } else if stage == .listening {
                HStack(spacing: 12) {
                    Text("While holding")
                    TutorialKeyVisual(session: session, shortcut: shortcut, compact: true)
                    Text("start speaking, then release when you’re done.")
                }
                .font(.system(size: 20, weight: .medium))
                .fixedSize()
            } else {
                HStack(spacing: 12) {
                    Text(stage == .result ? "Hold" : "To use, press and hold")
                    TutorialKeyVisual(session: session, shortcut: shortcut)
                    if stage == .result { Text("to try again") }
                }
                .font(.system(size: 20, weight: .medium))
            }
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// An indeterminate amber ring; never suggests a fabricated loading percentage.
private struct TutorialPreparationSpinner: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let gold = Color(red: 244 / 255, green: 178 / 255, blue: 65 / 255)
    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion)) { timeline in
            // The spinning yappman, as in the activity pill while a model is prepared.
            PacmanMark(opening: 25).fill(gold)
                .frame(width: 20, height: 20)
                .rotationEffect(.degrees(reduceMotion ? 0 : (timeline.date.timeIntervalSinceReferenceDate * 240).truncatingRemainder(dividingBy: 360)))
        }
        .accessibilityHidden(true)
    }
}

/// Mirrors the MacBook Globe/fn legends; the physical key remains the only action.
private struct TutorialKeyVisual: View {
    @ObservedObject var session: DictationSession
    let shortcut: String
    var compact = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let gold = Color(red: 244 / 255, green: 178 / 255, blue: 65 / 255)

    var body: some View {
        key.frame(width: 50, height: 45)
    }

    @ViewBuilder private var key: some View {
        let pressed = !compact && session.shortcutOwnsRecording
        ZStack {
            RoundedRectangle(cornerRadius: 9).fill(.black.opacity(0.7)).offset(y: 4)
            RoundedRectangle(cornerRadius: 9)
                .fill(pressed ? gold.opacity(0.15) : Color.white.opacity(0.1))
                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(pressed ? gold : Color.white.opacity(0.35), lineWidth: 1))
                .overlay {
                    if shortcut == "Fn" {
                        ZStack {
                            Image(systemName: "globe").font(.system(size: 13, weight: .regular))
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading).padding(7)
                            Text("fn").font(.system(size: 12, weight: .medium))
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing).padding(7)
                        }
                        .foregroundStyle(pressed ? gold : .white)
                    } else {
                        Text(shortcut).font(.system(size: 14, weight: .medium)).foregroundStyle(pressed ? gold : .white)
                    }
                }
                .offset(y: pressed ? 3 : 0)
        }
        .frame(width: 50, height: 45)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: pressed)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Hold \(shortcut) to try dictation")
        .accessibilityValue(pressed ? "Pressed" : "Not pressed")
        .allowsHitTesting(false)
    }
}
