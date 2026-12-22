import SwiftUI

/// Combines both sticks and the long-quack trigger into one gamepad frame.
@MainActor @Observable
final class DriveInput {
    var left = CGPoint.zero
    var right = CGPoint.zero
    var longQuack = false

    func push(to pad: Gamepad, headMode: Bool) {
        let l = Self.clamped(left)
        let r = Self.clamped(headMode ? right : CGPoint(x: right.x, y: 0))
        var axes = Gamepad.Axes()
        axes.lx = l.x
        axes.ly = l.y
        axes.rx = r.x
        axes.ry = r.y
        axes.lt = longQuack ? 1 : 0
        pad.setAxes(axes)
    }

    /// The robot refuses stick values outside the unit circle, so shrink rounding overshoot
    /// and round toward zero to three decimals.
    static func clamped(_ p: CGPoint) -> CGPoint {
        let length = hypot(p.x, p.y)
        let scale = length > 1 ? 1 / length : 1
        func r(_ v: CGFloat) -> Double { (Double(v * scale) * 1000).rounded(.towardZero) / 1000 }
        return CGPoint(x: r(p.x), y: r(p.y))
    }
}

struct DriveView: View {
    @Environment(RobotStore.self) private var robot
    @State private var input = DriveInput()
    @State private var fullscreen = false
    @AppStorage("cameraRotation") private var rotation = 0

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    StatusStrip()
                    CameraPanel(rotation: $rotation, fullscreen: $fullscreen)
                    PerformingBanner()
                    PadButtons(input: input)
                    Sticks(input: input, size: 156)
                        .padding(.top, 6)
                        .padding(.bottom, 34)
                    if let error = robot.gamepad.lastError {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote).foregroundStyle(Theme.warn)
                            .onTapGesture { robot.gamepad.clearError() }
                    }
                }
                .padding(.horizontal)
            }
            .scrollDisabled(true)
            .navigationTitle(robot.hostname ?? "Microduck")
            .navigationBarTitleDisplayMode(.inline)
        }
        .fullScreenCover(isPresented: $fullscreen) {
            FullscreenDrive(input: input, rotation: $rotation)
        }
    }
}

/// Connection, battery, gait and stick mode at a glance.
struct StatusStrip: View {
    @Environment(RobotStore.self) private var robot

    var body: some View {
        let s = robot.status
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                if !robot.statusLive {
                    Pill(text: "Reconnecting", symbol: "wifi.exclamationmark", color: Theme.warn)
                } else if s.online == false {
                    Pill(text: "Robot service offline", symbol: "exclamationmark.triangle", color: Theme.bad)
                }
                if let v = s.batteryVolts, let f = s.batteryFraction {
                    Pill(text: "\(Int(f * 100))% · \(Format.quantity(v, "V"))", symbol: batterySymbol(f),
                         color: f < 0.2 ? Theme.bad : f < 0.4 ? Theme.warn : Theme.good)
                }
                Pill(text: s.motion.homed == true ? (s.motion.policyEnabled == true ? "Walking" : "Holding") : "Not homed",
                     symbol: s.motion.homed == true ? "figure.stand" : "house", color: s.readyToAct ? Theme.good : .secondary)
                Pill(text: robot.driveMode == "roller" ? "Roller" : "Walk",
                     symbol: robot.driveMode == "roller" ? "figure.skating" : "figure.walk", color: Theme.duck)
                Pill(text: robot.inputMode == "head" ? "Sticks: Head" : "Sticks: Drive",
                     symbol: robot.inputMode == "head" ? "face.smiling" : "arrow.up.and.down.and.arrow.left.and.right", color: .cyan)
                if s.physicalGamepad == true { Pill(text: "Gamepad attached", symbol: "gamecontroller", color: Theme.warn) }
                if let active = s.motion.active, active != "none" {
                    Pill(text: active.capitalized, symbol: "sparkles", color: .purple)
                }
            }
        }
    }

    private func batterySymbol(_ f: Double) -> String {
        f > 0.75 ? "battery.100" : f > 0.5 ? "battery.75" : f > 0.25 ? "battery.50" : f > 0.1 ? "battery.25" : "battery.0"
    }
}

struct CameraPanel: View {
    @Environment(RobotStore.self) private var robot
    @Binding var rotation: Int
    @Binding var fullscreen: Bool

    var body: some View {
        ZStack {
            (robot.camera.phase == .live ? Color.black : Theme.card)
            CameraContent(rotation: rotation)
            VStack {
                HStack {
                    CameraBadge()
                    Spacer()
                    if robot.camera.isActive {
                        circleButton("rotate.right") { rotation = (rotation + 90) % 360 }
                    }
                    circleButton("arrow.up.left.and.arrow.down.right") { fullscreen = true }
                        .accessibilityLabel("Full-screen drive")
                }
                Spacer()
            }
            .padding(10)
        }
        .aspectRatio(16 / 10, contentMode: .fit)
        .clipShape(.rect(cornerRadius: 20))
    }

    private func circleButton(_ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.footnote.bold()).frame(width: 34, height: 34)
                .background(.ultraThinMaterial, in: .circle)
        }
        .buttonStyle(.plain)
    }
}

/// The video itself, or a prompt to start it.
struct CameraContent: View {
    @Environment(RobotStore.self) private var robot
    var rotation: Int

    var body: some View {
        switch robot.camera.phase {
        case .live:
            GeometryReader { geo in
                let sideways = rotation % 180 != 0
                VideoView(track: robot.camera.track)
                    .frame(width: sideways ? geo.size.height : geo.size.width, height: sideways ? geo.size.width : geo.size.height)
                    .rotationEffect(.degrees(Double(rotation)))
                    .position(x: geo.size.width / 2, y: geo.size.height / 2)
            }
            .overlay(alignment: .bottomTrailing) {
                Button { robot.camera.disconnect() } label: {
                    Image(systemName: "stop.fill").font(.footnote).frame(width: 34, height: 34)
                        .background(.ultraThinMaterial, in: .circle)
                }
                .buttonStyle(.plain)
                .padding(10)
            }
        case .connecting(let text):
            VStack(spacing: 10) {
                ProgressView()
                Text(text).font(.footnote).foregroundStyle(.secondary)
            }
        case .failed(let text):
            VStack(spacing: 10) {
                Image(systemName: "video.slash.fill").font(.title).foregroundStyle(Theme.warn)
                Text(text).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Button("Try again") { robot.toggleCamera() }.buttonStyle(.bordered)
            }
            .padding()
        case .idle:
            Button { robot.toggleCamera() } label: {
                VStack(spacing: 8) {
                    Image(systemName: "video.fill").font(.largeTitle)
                    Text("Start camera").font(.headline)
                    Text("Live view from the robot's head").font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Start camera")
        }
    }
}

struct CameraBadge: View {
    @Environment(RobotStore.self) private var robot

    var body: some View {
        if robot.camera.phase == .live {
            HStack(spacing: 6) {
                Circle().fill(.red).frame(width: 7, height: 7)
                Text("LIVE").font(.caption2.bold())
                if let fps = robot.camera.fps { Text("\(Int(fps.rounded())) fps").font(.caption2.monospacedDigit()) }
                if let mbps = robot.camera.megabitsPerSecond {
                    Text(mbps.formatted(.number.precision(.fractionLength(1))) + " Mb/s").font(.caption2.monospacedDigit())
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.ultraThinMaterial, in: .capsule)
        }
    }
}

/// The trick that is running, with a countdown.
struct PerformingBanner: View {
    @Environment(RobotStore.self) private var robot

    var body: some View {
        if let performing = robot.performing, performing.until > .now {
            TimelineView(.periodic(from: .now, by: 0.1)) { context in
                let left = performing.until.timeIntervalSince(context.date)
                if left > 0 {
                    HStack {
                        Image(systemName: "figure.dance").foregroundStyle(Theme.duck)
                        Text("Performing \(performing.name)").font(.subheadline.weight(.semibold))
                        Spacer()
                        Text(left.formatted(.number.precision(.fractionLength(1))) + " s")
                            .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    .padding(12)
                    .background(Theme.duck.opacity(0.12), in: .rect(cornerRadius: 14))
                }
            }
        }
    }
}

/// HOME/hold, relax, stick-mode switch and the two quacks.
struct PadButtons: View {
    @Environment(RobotStore.self) private var robot
    var input: DriveInput
    @State private var pressing: Gamepad.Button?

    var body: some View {
        let homed = robot.status.motion.homed == true
        HStack(spacing: 8) {
            PadButton(title: homed ? (robot.status.motion.policyEnabled == true ? "Hold" : "Walk") : "HOME",
                      symbol: homed ? "pause.circle.fill" : "house.fill", tint: Theme.duck, busy: pressing == .start) { press(.start) }
            PadButton(title: "Relax", symbol: "powersleep", busy: pressing == .select) { press(.select) }
            PadButton(title: robot.inputMode == "head" ? "Drive" : "Head",
                      symbol: robot.inputMode == "head" ? "figure.walk" : "face.smiling", tint: .cyan, busy: pressing == .y) { press(.y) }
            PadButton(title: "Quack", symbol: "speaker.wave.2.fill", busy: robot.gamepad.shortQuackPending) { robot.gamepad.quack() }
            HoldButton(title: "Hold quack", symbol: "waveform") { down in
                input.longQuack = down
                input.push(to: robot.gamepad, headMode: robot.inputMode == "head")
            }
        }
    }

    private func press(_ button: Gamepad.Button) {
        guard pressing == nil else { return }
        pressing = button
        Task {
            await robot.press(button)
            pressing = nil
        }
    }
}

struct Sticks: View {
    @Environment(RobotStore.self) private var robot
    var input: DriveInput
    var size: CGFloat
    var showsLabels = true

    var body: some View {
        let head = robot.inputMode == "head"
        let roller = robot.driveMode == "roller"
        HStack {
            Joystick(label: head ? "Look" : "Move",
                     hint: head ? "Pan and nod" : (roller ? "Push and brake" : "Walk and strafe"), size: size, showsLabel: showsLabels) { p in
                input.left = p
                input.push(to: robot.gamepad, headMode: head)
            }
            Spacer()
            Joystick(label: head ? "Tilt" : "Turn", hint: head ? "Roll and neck" : "Rotate in place",
                     horizontalOnly: !head, size: size, showsLabel: showsLabels) { p in
                input.right = p
                input.push(to: robot.gamepad, headMode: head)
            }
        }
    }
}

/// Landscape driving: full-screen video with the sticks on top.
struct FullscreenDrive: View {
    @Environment(RobotStore.self) private var robot
    @Environment(\.dismiss) private var dismiss
    var input: DriveInput
    @Binding var rotation: Int

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            CameraContent(rotation: rotation).ignoresSafeArea()
            VStack {
                HStack(alignment: .top) {
                    Button { dismiss() } label: {
                        Image(systemName: "xmark").font(.headline).frame(width: 40, height: 40)
                            .background(.ultraThinMaterial, in: .circle)
                    }
                    .buttonStyle(.plain)
                    CameraBadge()
                    Spacer()
                    StatusStrip().frame(maxWidth: 420)
                    Button { rotation = (rotation + 90) % 360 } label: {
                        Image(systemName: "rotate.right").font(.headline).frame(width: 40, height: 40)
                            .background(.ultraThinMaterial, in: .circle)
                    }
                    .buttonStyle(.plain)
                }
                PerformingBanner().frame(maxWidth: 360)
                Spacer()
                HStack(alignment: .bottom) {
                    Sticks(input: input, size: 150, showsLabels: false).frame(maxWidth: .infinity)
                }
                .overlay(alignment: .bottom) {
                    PadButtons(input: input).frame(maxWidth: 360).padding(.bottom, 4)
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 12)
        }
        .persistentSystemOverlays(.hidden)
        .statusBarHidden()
        .onAppear { OrientationLock.set(.landscape) }
        .onDisappear {
            OrientationLock.set(.portrait)
            input.left = .zero
            input.right = .zero
            input.longQuack = false
            input.push(to: robot.gamepad, headMode: robot.inputMode == "head")
        }
    }
}
