import SwiftUI
import AppKit

/// Keeps the honk on the portrait, without moving the hand or changing layout.
struct HonkPortraitModifier: ViewModifier {
    let trigger: UUID?
    let avatarSize: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var startedAt: Date?

    func body(content: Content) -> some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60, paused: startedAt == nil)) { timeline in
            let elapsed = startedAt.map { max(0, timeline.date.timeIntervalSince($0)) } ?? .infinity
            HonkPortraitEffect(avatarSize: avatarSize, elapsed: elapsed, reduceMotion: reduceMotion) {
                content
            }
        }
        .onChange(of: trigger) { eventID in
            startedAt = eventID == nil ? nil : Date()
            if eventID != nil, let window = NSApp.keyWindow {
                NSAccessibility.post(element: window, notification: .announcementRequested, userInfo: [
                    .announcement: "Ah ouaille !",
                    .priority: NSAccessibilityPriorityLevel.medium.rawValue
                ])
            }
        }
        .task(id: startedAt) {
            guard let start = startedAt else { return }
            do {
                try await Task.sleep(nanoseconds: UInt64(HonkAnimationFrame.duration * 1_000_000_000))
            } catch {
                return
            }
            guard !Task.isCancelled, startedAt == start else { return }
            startedAt = nil
        }
        .onDisappear { startedAt = nil }
    }
}

/// A single, deterministic frame, also used for native rendering checks.
struct HonkPortraitEffect<Portrait: View>: View {
    let avatarSize: CGFloat
    let elapsed: TimeInterval
    let reduceMotion: Bool
    @ViewBuilder let portrait: () -> Portrait

    private var scale: CGFloat { avatarSize / 80 }
    private var frame: HonkAnimationFrame {
        HonkAnimationFrame(elapsed: elapsed, reduceMotion: reduceMotion)
    }
    private let ink = Color(red: 0.28, green: 0.19, blue: 0.04)

    var body: some View {
        portrait()
            .rotationEffect(.degrees(frame.rotation), anchor: UnitPoint(x: 0.5, y: 0.8))
            .background {
                if !reduceMotion && frame.isVisible {
                    ZStack {
                        ForEach(0..<2) { index in
                            let wave = frame.wave(index)
                            Circle()
                                .stroke(GameVisualStyle.warmAccent, lineWidth: max(1, 2 * scale))
                                .frame(width: avatarSize, height: avatarSize)
                                .scaleEffect(wave.scale)
                                .opacity(wave.opacity)
                        }
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
            .overlay(alignment: .topTrailing) {
                if frame.isVisible {
                    Image("horn")
                        .renderingMode(.template)
                        .resizable()
                        .scaledToFit()
                        .foregroundColor(ink)
                        .padding(7 * scale)
                        .frame(width: 34 * scale, height: 34 * scale)
                        .background(Circle().fill(GameVisualStyle.warmAccent))
                        .shadow(color: .black.opacity(0.22), radius: 5 * scale, y: 3 * scale)
                        .scaleEffect(frame.badgeScale)
                        .rotationEffect(.degrees(frame.badgeRotation))
                        .opacity(frame.opacity)
                        .offset(x: 10 * scale, y: -10 * scale)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .overlay(alignment: .topLeading) {
                if frame.isVisible {
                    Text("Ah ouaille !")
                        .font(.system(size: max(12, 15 * scale), weight: .semibold, design: .rounded))
                        .foregroundColor(ink)
                        .padding(.horizontal, 13 * scale)
                        .padding(.top, 8 * scale)
                        .padding(.bottom, 12 * scale)
                        .background(HonkSpeechBubble().fill(GameVisualStyle.warmAccent))
                        .shadow(color: .black.opacity(0.18), radius: 8 * scale, y: 4 * scale)
                        .fixedSize()
                        .opacity(frame.opacity)
                        .offset(x: avatarSize + 18 * scale, y: (-12 + frame.captionOffset) * scale)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true) // Announced once when the honk arrives.
                }
            }
    }
}

struct HonkAnimationFrame {
    static let duration: TimeInterval = 2
    let elapsed: TimeInterval
    let reduceMotion: Bool

    var isVisible: Bool { elapsed >= 0 && elapsed < Self.duration }

    private var reveal: Double { min(1, max(0, elapsed / 0.14)) }
    private var fade: Double { min(1, max(0, (Self.duration - elapsed) / 0.35)) }

    var opacity: Double {
        guard isVisible else { return 0 }
        return (reduceMotion ? 1 : easeOut(reveal)) * easeOut(fade)
    }

    var rotation: Double {
        let progress = (elapsed - 0.08) / 0.62
        guard !reduceMotion, progress > 0, progress < 1 else { return 0 }
        return -sin(progress * 4 * .pi) * 5 * pow(1 - progress, 1.5)
    }

    var badgeScale: Double {
        guard !reduceMotion, isVisible else { return 1 }
        let progress = min(1, elapsed / 0.28)
        let overshoot = 1 + 2.7 * pow(progress - 1, 3) + 1.7 * pow(progress - 1, 2)
        return 0.55 + 0.45 * overshoot
    }

    var badgeRotation: Double {
        reduceMotion ? 0 : -18 * (1 - reveal)
    }

    var captionOffset: Double {
        reduceMotion ? 0 : 7 * (1 - easeOut(reveal)) - 4 * (1 - fade)
    }

    func wave(_ index: Int) -> (scale: Double, opacity: Double) {
        let progress = (elapsed - 0.05 - Double(index) * 0.2) / 0.85
        guard !reduceMotion, progress >= 0, progress < 1 else { return (1, 0) }
        return (1 + 0.9 * easeOut(progress), 0.65 * pow(1 - progress, 2))
    }

    private func easeOut(_ value: Double) -> Double {
        1 - pow(1 - value, 3)
    }
}

private struct HonkSpeechBubble: Shape {
    func path(in rect: CGRect) -> Path {
        let tail = rect.height * 0.13
        let radius = rect.height * 0.28
        let bottom = rect.maxY - tail
        var path = Path()
        path.move(to: CGPoint(x: rect.minX + radius, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - radius, y: rect.minY))
        path.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY + radius),
                          control: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: bottom - radius))
        path.addQuadCurve(to: CGPoint(x: rect.maxX - radius, y: bottom),
                          control: CGPoint(x: rect.maxX, y: bottom))
        path.addLine(to: CGPoint(x: rect.minX + radius * 1.6, y: bottom))
        path.addLine(to: CGPoint(x: rect.minX + radius * 0.55, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX + radius * 0.65, y: bottom))
        path.addQuadCurve(to: CGPoint(x: rect.minX, y: bottom - radius),
                          control: CGPoint(x: rect.minX, y: bottom))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + radius))
        path.addQuadCurve(to: CGPoint(x: rect.minX + radius, y: rect.minY),
                          control: CGPoint(x: rect.minX, y: rect.minY))
        path.closeSubpath()
        return path
    }
}
