import SwiftUI
import UIKit
import WebRTC

// MARK: - Look

enum Theme {
    static let duck = Color(red: 1.0, green: 0.78, blue: 0.18)
    static let card = Color(white: 0.11)
    static let cardRaised = Color(white: 0.16)
    static let good = Color.green
    static let warn = Color.orange
    static let bad = Color.red
}

struct Card<Content: View>: View {
    var title: String?
    var symbol: String?
    var trailing: AnyView?
    @ViewBuilder var content: Content

    init(_ title: String? = nil, symbol: String? = nil, trailing: AnyView? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.symbol = symbol
        self.trailing = trailing
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let title {
                HStack {
                    Label(title, systemImage: symbol ?? "circle")
                        .labelStyle(.titleAndIcon)
                        .font(.headline)
                    Spacer()
                    trailing
                }
            }
            content
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.card, in: .rect(cornerRadius: 20))
    }
}

struct Pill: View {
    var text: String
    var symbol: String?
    var color: Color = .secondary

    var body: some View {
        HStack(spacing: 4) {
            if let symbol { Image(systemName: symbol) }
            Text(text)
        }
        .font(.caption.weight(.semibold))
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .foregroundStyle(color)
        .background(color.opacity(0.15), in: .capsule)
    }
}

struct InfoRow: View {
    var label: String
    var value: String
    var color: Color = .primary

    var body: some View {
        HStack {
            Text(label).foregroundStyle(.secondary)
            Spacer()
            Text(value).foregroundStyle(color).multilineTextAlignment(.trailing).textSelection(.enabled)
        }
        .font(.subheadline)
    }
}

/// A short banner for command results and refusals.
struct NoticeBanner: View {
    @Environment(RobotStore.self) private var robot

    var body: some View {
        if let notice = robot.notice {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: notice.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .foregroundStyle(notice.isError ? Theme.warn : Theme.good)
                Text(notice.text).font(.subheadline).frame(maxWidth: .infinity, alignment: .leading)
                Button { robot.notice = nil } label: { Image(systemName: "xmark").font(.caption.bold()) }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
            }
            .padding(12)
            .background(.ultraThinMaterial, in: .rect(cornerRadius: 14))
            .padding(.horizontal)
            .transition(.move(edge: .top).combined(with: .opacity))
            .task(id: notice.id) {
                try? await Task.sleep(for: .seconds(notice.isError ? 6 : 3))
                if robot.notice?.id == notice.id { withAnimation { robot.notice = nil } }
            }
            .sensoryFeedback(notice.isError ? .error : .success, trigger: notice.id)
        }
    }
}

// MARK: - Joystick

/// A touch joystick. Reports x (right +) and y (down +) in -1...1, clamped to the unit circle.
struct Joystick: View {
    var label: String
    var hint: String
    var horizontalOnly = false
    var size: CGFloat = 150
    var showsLabel = true
    var onChange: (CGPoint) -> Void

    @State private var offset: CGSize = .zero
    @State private var touching = false

    var body: some View {
        let radius = size / 2
        let knob = size * 0.42
        ZStack {
            Circle()
                .fill(.white.opacity(0.06))
                .overlay(Circle().strokeBorder(.white.opacity(touching ? 0.35 : 0.15), lineWidth: 1.5))
            if horizontalOnly {
                Capsule().fill(.white.opacity(0.06)).frame(width: size - 16, height: knob)
            }
            VStack {
                Image(systemName: "chevron.up").opacity(horizontalOnly ? 0 : 0.35)
                Spacer()
                Image(systemName: "chevron.down").opacity(horizontalOnly ? 0 : 0.35)
            }
            .padding(10)
            HStack {
                Image(systemName: "chevron.left").opacity(0.35)
                Spacer()
                Image(systemName: "chevron.right").opacity(0.35)
            }
            .padding(10)
            Circle()
                .fill(touching ? Theme.duck : Color(white: 0.35))
                .shadow(color: .black.opacity(0.4), radius: 6, y: 3)
                .frame(width: knob, height: knob)
                .offset(offset)
            if !touching, showsLabel {
                VStack(spacing: 2) {
                    Text(label).font(.caption.bold())
                    Text(hint).font(.caption2).foregroundStyle(.secondary)
                }
                .offset(y: radius + 18)
            }
        }
        .frame(width: size, height: size)
        .contentShape(Circle())
        .accessibilityElement(children: .ignore)
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    touching = true
                    let limit = radius - knob / 2
                    var dx = value.location.x - radius
                    var dy = horizontalOnly ? 0 : value.location.y - radius
                    let length = hypot(dx, dy)
                    if length > limit { dx *= limit / length; dy *= limit / length }
                    offset = CGSize(width: dx, height: dy)
                    onChange(CGPoint(x: dx / limit, y: dy / limit))
                }
                .onEnded { _ in
                    touching = false
                    withAnimation(.spring(duration: 0.2)) { offset = .zero }
                    onChange(.zero)
                }
        )
        .sensoryFeedback(.impact(weight: .light), trigger: touching)
        .accessibilityLabel(label)
    }
}

/// A button that reports press and release, for the long quack.
struct HoldButton: View {
    var title: String
    var symbol: String
    var onChange: (Bool) -> Void
    @State private var pressed = false

    var body: some View {
        VStack(spacing: 4) {
            Image(systemName: symbol).font(.title3)
            Text(title).font(.caption2.weight(.semibold))
        }
        .frame(maxWidth: .infinity, minHeight: 56)
        .background(pressed ? Theme.duck.opacity(0.35) : Theme.cardRaised, in: .rect(cornerRadius: 14))
        .foregroundStyle(pressed ? Theme.duck : .primary)
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in if !pressed { pressed = true; onChange(true) } }
                .onEnded { _ in pressed = false; onChange(false) }
        )
        .sensoryFeedback(.impact, trigger: pressed)
    }
}

struct PadButton: View {
    var title: String
    var symbol: String
    var tint: Color = .primary
    var busy = false
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                if busy { ProgressView().frame(height: 22) } else { Image(systemName: symbol).font(.title3) }
                Text(title).font(.caption2.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.7)
            }
            .frame(maxWidth: .infinity, minHeight: 56)
            .background(Theme.cardRaised, in: .rect(cornerRadius: 14))
            .foregroundStyle(tint)
        }
        .buttonStyle(.plain)
        .sensoryFeedback(.impact, trigger: busy)
    }
}

// MARK: - Video

/// Renders the robot's WebRTC video track.
struct VideoView: UIViewRepresentable {
    var track: RTCVideoTrack?

    func makeUIView(context: Context) -> RTCMTLVideoView {
        let view = RTCMTLVideoView()
        view.videoContentMode = .scaleAspectFit
        view.backgroundColor = .black
        return view
    }

    func updateUIView(_ view: RTCMTLVideoView, context: Context) {
        guard context.coordinator.track !== track else { return }
        context.coordinator.track?.remove(view)
        context.coordinator.track = track
        track?.add(view)
    }

    static func dismantleUIView(_ view: RTCMTLVideoView, coordinator: Coordinator) {
        coordinator.track?.remove(view)
        coordinator.track = nil
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        var track: RTCVideoTrack?
    }
}

// MARK: - Orientation

/// The app runs in portrait except for full-screen driving, which locks landscape.
enum OrientationLock {
    @MainActor static var mask: UIInterfaceOrientationMask = .portrait

    @MainActor static func set(_ mask: UIInterfaceOrientationMask) {
        self.mask = mask
        guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene else { return }
        scene.windows.first?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask))
    }
}
