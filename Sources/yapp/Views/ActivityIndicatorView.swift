import SwiftUI

struct PacmanMark: Shape {
    var opening: Double = 28
    var animatableData: Double {
        get { opening }
        set { opening = newValue }
    }
    func path(in rect: CGRect) -> Path {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let radius = min(rect.width, rect.height) / 2
        var path = Path()
        path.move(to: center)
        path.addArc(center: center, radius: radius, startAngle: .degrees(opening), endAngle: .degrees(360 - opening), clockwise: false)
        path.closeSubpath()
        return path
    }
}

struct ActivityIndicatorView: View {
    @ObservedObject var session: DictationSession
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let gold = Color(red: 244 / 255, green: 178 / 255, blue: 65 / 255)
    static let previewMaxWidth: CGFloat = 320
    static let textFont = NSFont.systemFont(ofSize: 13, weight: .medium)

    var body: some View {
        TimelineView(.animation(minimumInterval: reduceMotion ? 1 : 1.0 / 60.0)) { timeline in
            let tick = timeline.date.timeIntervalSinceReferenceDate
            let processing = session.phase == .transcribing
            let preparing = session.waitingForModel && session.phase != .recording && !processing
            let opening = reduceMotion || preparing ? 25 : 12 + (sin(tick * 9) + 1) * 12
            if let message = ActivityIndicator.message(for: session) {
                let parts = ActivityIndicator.messageParts(message)
                HStack(spacing: 7) {
                    // Spins for the whole time a model is being prepared.
                    PacmanMark(opening: 25).fill(gold).frame(width: 14, height: 14)
                        .rotationEffect(.degrees(session.modelActivity != nil && session.notice == nil && !reduceMotion
                                                 ? (tick * 240).truncatingRemainder(dividingBy: 360) : 0))
                    Text(parts.label)
                        .foregroundStyle(.white.opacity(0.88))
                        .fixedSize()
                    if let percent = parts.percent {
                        // A fixed slot, right-aligned, so the pill keeps its width and padding.
                        Text(percent)
                            .foregroundStyle(.white.opacity(0.55))
                            .frame(width: ActivityIndicator.percentSlot, alignment: .trailing)
                            .padding(.leading, -2)
                    }
                }
                .font(Font(Self.textFont))
                .monospacedDigit()
                .padding(.horizontal, 12)
                .frame(width: ActivityIndicator.messageWidth(message), height: 32)
                .modifier(Shake(progress: CGFloat(reduceMotion ? 0 : session.nudges)))
                .animation(reduceMotion ? nil : .linear(duration: 0.55), value: session.nudges)
                .modifier(HeadShake(progress: CGFloat(reduceMotion ? 0 : session.refusals)))
                .animation(reduceMotion ? nil : .linear(duration: 0.45), value: session.refusals)
                .background(Color(red: 28 / 255, green: 28 / 255, blue: 30 / 255).opacity(0.99), in: Capsule())
                .overlay(Capsule().strokeBorder(.white.opacity(0.03), lineWidth: 0.5))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("yapp: \(message)")
            } else {
                let preview = session.phase == .recording ? session.livePreview : ""
                HStack(spacing: 10) {
                    PacmanMark(opening: opening)
                        .fill(gold).frame(width: 15, height: 15)
                    HStack(spacing: 3) {
                        ForEach(0..<7, id: \.self) { index in
                            if processing {
                                Circle().fill(gold.opacity(reduceMotion || Int(tick * 7) % 7 == index ? 0.8 : 0.22))
                                    .frame(width: 3, height: 3)
                                    .frame(width: 3, height: 14)
                            } else {
                                let weight = 1 - abs(Double(index - 3)) / 5
                                let preparationLevel = reduceMotion ? 0.35 : (sin(tick * 5 - Double(index) * 0.7) + 1) * 0.3
                                Capsule().fill(gold.opacity(preparing ? 0.55 : 0.78))
                                    .frame(width: 3, height: 3 + CGFloat((preparing ? preparationLevel : session.inputLevel) * weight) * 12)
                                    .frame(height: 15)
                            }
                        }
                    }
                    // Live Captions: the newest words, truncated at the start.
                    if !preview.isEmpty {
                        Text(preview)
                            .font(Font(Self.textFont))
                            .foregroundStyle(.white.opacity(0.85))
                            .lineLimit(1)
                            .truncationMode(.head)
                            .frame(maxWidth: Self.previewMaxWidth, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, preview.isEmpty ? 0 : 14)
                .frame(minWidth: 96, minHeight: 32, maxHeight: 32)
                .background(Color(red: 28 / 255, green: 28 / 255, blue: 30 / 255).opacity(0.99), in: Capsule())
                .overlay(Capsule().strokeBorder(.white.opacity(0.03), lineWidth: 0.5))
                .accessibilityElement(children: .ignore)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: preparing)
                .accessibilityLabel(preparing ? "yapp preparing dictation" : processing ? "yapp transcribing" : "yapp recording")
            }
        }
    }
}

/// "Not yet": a quick hop and pop that settles, played when the shortcut is pressed while a model
/// is still being prepared. Each press adds 1 to `progress`; the fractional part drives one bounce.
struct Shake: GeometryEffect {
    var progress: CGFloat
    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }
    func effectValue(size: CGSize) -> ProjectionTransform {
        let t = progress - progress.rounded(.down)
        let decay = (1 - t) * (1 - t)
        let hop = -3 * abs(sin(t * .pi * 2.5)) * decay          // up, down, smaller up, settle
        let pop = 1 + 0.05 * sin(t * .pi * 2.5) * decay          // slight grow and shrink
        let transform = CGAffineTransform(translationX: size.width / 2, y: size.height / 2)
            .scaledBy(x: pop, y: pop)
            .translatedBy(x: -size.width / 2, y: -size.height / 2 + hop)
        return ProjectionTransform(transform)
    }
}

/// "No": a quick side-to-side shake that settles, like a refused password, played when the shortcut
/// is pressed with no text field focused. Each refusal adds 1 to `progress`.
struct HeadShake: GeometryEffect {
    var progress: CGFloat
    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }
    func effectValue(size: CGSize) -> ProjectionTransform {
        let t = progress - progress.rounded(.down)
        return ProjectionTransform(CGAffineTransform(translationX: 6 * sin(t * .pi * 6) * (1 - t), y: 0))
    }
}
