import SwiftUI

struct RobotView: View {
    @Environment(RobotStore.self) private var robot
    @State private var confirmShutdown = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    HealthCard()
                    SettingsCard()
                    FaceLightCard()
                    HeadIMUCard()
                    DetailsCard()
                    VStack(spacing: 10) {
                        Button { robot.disconnect() } label: {
                            Label("Disconnect", systemImage: "wifi.slash").frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(.bordered)
                        Button(role: .destructive) { confirmShutdown = true } label: {
                            Label("Shut down robot", systemImage: "power").frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(Theme.bad)
                    }
                }
                .padding()
            }
            .navigationTitle("Robot")
            .refreshable {
                await robot.refreshFaceLight()
                await robot.refreshVolume()
                await robot.refreshDriveMode()
            }
            .confirmationDialog("Shut down the robot?", isPresented: $confirmShutdown, titleVisibility: .visible) {
                Button("Shut down", role: .destructive) { Task { await robot.shutdown() } }
            } message: {
                Text("The robot relaxes its motors and powers off its computer. Hold it or lay it down first.")
            }
        }
    }
}

struct HealthCard: View {
    @Environment(RobotStore.self) private var robot

    var body: some View {
        let s = robot.status
        let missing = s.online == false ? "Offline" : s.servoSampleFresh == false ? "Waiting" : "—"
        Card("Health", symbol: "heart.text.square.fill",
             trailing: AnyView(Pill(text: robot.statusLive ? (s.online == false ? "Offline" : "Live") : "Reconnecting",
                                    color: robot.statusLive && s.online != false ? Theme.good : Theme.warn))) {
            Grid(horizontalSpacing: 10, verticalSpacing: 10) {
                GridRow {
                    StatTile(title: "Battery", value: s.batteryVolts.map { Format.quantity($0, "V") } ?? missing,
                          fraction: s.batteryFraction, symbol: "battery.75")
                    StatTile(title: "CPU", value: Format.quantity(s.cpuTemp, "°C"), fraction: s.cpuTemp.map { ($0 - 30) / 55 },
                          symbol: "thermometer.medium", invert: true)
                }
                GridRow {
                    StatTile(title: "Servos", value: s.servoOnline.map { "\($0)/\(s.servoTotal ?? $0) online" } ?? missing,
                          fraction: s.servoOnline.flatMap { on in s.servoTotal.map { Double(on) / Double(max($0, 1)) } },
                          symbol: "gearshape.2.fill")
                    StatTile(title: "Hottest servo", value: Format.quantity(s.hottestServo, "°C"),
                          fraction: s.hottestServo.map { ($0 - 25) / 45 }, symbol: "flame.fill", invert: true)
                }
            }
            if s.online == false, let message = s.message {
                Text(message).font(.caption).foregroundStyle(Theme.warn)
            }
        }
    }
}

struct StatTile: View {
    var title: String
    var value: String
    var fraction: Double?
    var symbol: String
    var invert = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: symbol).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title3.weight(.semibold).monospacedDigit()).lineLimit(1).minimumScaleFactor(0.6)
            if let f = fraction.map({ min(max($0, 0), 1) }) {
                let level = invert ? 1 - f : f
                ProgressView(value: f)
                    .tint(level < 0.2 ? Theme.bad : level < 0.4 ? Theme.warn : Theme.good)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.cardRaised, in: .rect(cornerRadius: 14))
    }
}

struct SettingsCard: View {
    @Environment(RobotStore.self) private var robot
    @State private var volume: Double?

    var body: some View {
        Card("Drive & sound", symbol: "slider.horizontal.3") {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Drive mode").font(.subheadline)
                    if robot.driveModeBusy { ProgressView().controlSize(.small) }
                }
                Picker("Drive mode", selection: Binding(get: { robot.driveMode ?? "walk" },
                                                        set: { m in Task { await robot.setDriveMode(m) } })) {
                    Label("Walk", systemImage: "figure.walk").tag("walk")
                    Label("Roller", systemImage: "figure.skating").tag("roller")
                }
                .pickerStyle(.segmented)
                .disabled(robot.driveModeBusy)
                Text(robot.driveModeBusy ? "Switching models; this can take up to 30 seconds."
                                         : "Roller mode rides on the skates; walk mode steps.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Speaker volume").font(.subheadline)
                    Spacer()
                    Text(volume.map { "\(Int($0))%" } ?? robot.volume.map { "\($0)%" } ?? "—")
                        .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                }
                HStack {
                    Image(systemName: "speaker.fill").foregroundStyle(.secondary)
                    Slider(value: Binding(get: { volume ?? Double(robot.volume ?? 50) }, set: { volume = $0 }), in: 0...100, step: 1) { editing in
                        if !editing, let v = volume {
                            Task {
                                await robot.setVolume(Int(v))
                                volume = nil
                            }
                        }
                    }
                    .disabled(robot.volume == nil || robot.volumeBusy)
                    Image(systemName: "speaker.wave.3.fill").foregroundStyle(.secondary)
                }
            }
        }
    }
}

struct FaceLightCard: View {
    @Environment(RobotStore.self) private var robot
    @State private var brightness: Double?

    private static let swatch: [String: Color] = [
        "white": .white, "red": .red, "green": .green, "yellow": .yellow, "blue": .blue, "magenta": .pink, "cyan": .cyan,
    ]

    var body: some View {
        let f = robot.faceLight
        Card("Face light", symbol: "lightbulb.fill",
             trailing: AnyView(Group { if robot.faceLightBusy { ProgressView().controlSize(.small) } })) {
            if f.available == false {
                Text(f.message ?? "The face controller is not available.").font(.caption).foregroundStyle(Theme.warn)
                Button("Restart face controller") { Task { await robot.restartFace() } }
                    .buttonStyle(.bordered)
                    .disabled(robot.faceLightBusy)
            } else {
                Toggle("Fill light", isOn: Binding(get: { f.on }, set: { on in Task { await robot.setFaceLight(on: on) } }))
                    .disabled(robot.faceLightBusy)
                HStack(spacing: 10) {
                    ForEach(FaceLightState.colors, id: \.self) { name in
                        Button { Task { await robot.setFaceLight(on: true, color: name) } } label: {
                            Circle()
                                .fill(Self.swatch[name] ?? .white)
                                .frame(width: 30, height: 30)
                                .overlay(Circle().strokeBorder(.white, lineWidth: f.on && f.color == name ? 3 : 0))
                                .padding(2)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(name.capitalized)
                    }
                }
                .disabled(robot.faceLightBusy)
                HStack {
                    Image(systemName: "sun.min").foregroundStyle(.secondary)
                    Slider(value: Binding(get: { brightness ?? Double(f.brightness) }, set: { brightness = $0 }), in: 1...100, step: 1) { editing in
                        if !editing, let b = brightness {
                            Task {
                                await robot.setFaceLight(on: true, brightness: Int(b))
                                brightness = nil
                            }
                        }
                    }
                    Image(systemName: "sun.max.fill").foregroundStyle(.secondary)
                }
                .disabled(robot.faceLightBusy)
                if !f.lights.isEmpty {
                    HStack(spacing: 8) {
                        ForEach(f.lights.keys.sorted(), id: \.self) { key in
                            let led = f.lights[key]!
                            VStack(spacing: 4) {
                                Circle()
                                    .fill(led.state == "off" ? Color.white.opacity(0.08) : (Self.swatch[led.color ?? ""] ?? .gray))
                                    .frame(width: 14, height: 14)
                                    .opacity(led.state == "blink" ? 0.5 : 1)
                                Text(key).font(.caption2.monospaced()).foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity)
                        }
                    }
                    .accessibilityLabel("Status lights")
                }
            }
        }
    }
}

struct HeadIMUCard: View {
    @Environment(RobotStore.self) private var robot

    var body: some View {
        let imu = robot.status.headIMU
        Card("Head orientation", symbol: "gyroscope",
             trailing: AnyView(Pill(text: (imu?.status ?? "waiting").capitalized, color: imu?.status == "live" ? Theme.good : .secondary))) {
            if let imu, let e = imu.euler {
                HStack(spacing: 16) {
                    Horizon(roll: e.roll, pitch: e.pitch).frame(width: 110, height: 110)
                    VStack(alignment: .leading, spacing: 6) {
                        InfoRow(label: "Roll", value: Format.quantity(e.roll, "°"))
                        InfoRow(label: "Pitch", value: Format.quantity(e.pitch, "°"))
                        InfoRow(label: "Yaw", value: Format.quantity(e.yaw, "°"))
                        if let t = imu.temperature { InfoRow(label: "Sensor", value: Format.quantity(t, "°C")) }
                    }
                }
                if let g = imu.gyro, let a = imu.accel {
                    Text("Gyro \(vec(g)) rad/s\nAccel \(vec(a)) m/s²")
                        .font(.caption2.monospaced()).foregroundStyle(.secondary)
                }
            } else {
                Text(imu == nil ? "This firmware reports no head IMU." : "Waiting for head IMU readings…")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func vec(_ v: [Double]) -> String {
        v.map { $0.formatted(.number.precision(.fractionLength(2)).sign(strategy: .always())) }.joined(separator: " ")
    }
}

/// An artificial horizon for the head's roll and pitch.
struct Horizon: View {
    var roll: Double
    var pitch: Double

    var body: some View {
        GeometryReader { geo in
            let size = geo.size.width
            ZStack {
                Rectangle().fill(Color(red: 0.55, green: 0.38, blue: 0.2))
                Rectangle().fill(Color(red: 0.2, green: 0.5, blue: 0.85))
                    .frame(height: size * 2)
                    .offset(y: -size + CGFloat(max(-60, min(60, pitch))) / 60 * size / 2)
                    .rotationEffect(.degrees(-roll))
                Path { p in
                    p.move(to: CGPoint(x: size * 0.25, y: size / 2))
                    p.addLine(to: CGPoint(x: size * 0.42, y: size / 2))
                    p.addLine(to: CGPoint(x: size / 2, y: size * 0.56))
                    p.addLine(to: CGPoint(x: size * 0.58, y: size / 2))
                    p.addLine(to: CGPoint(x: size * 0.75, y: size / 2))
                }
                .stroke(Theme.duck, lineWidth: 3)
            }
            .frame(width: size, height: size)
            .clipShape(.circle)
            .overlay(Circle().strokeBorder(.white.opacity(0.3), lineWidth: 2))
        }
        .animation(.linear(duration: 0.1), value: roll)
    }
}

struct DetailsCard: View {
    @Environment(RobotStore.self) private var robot

    var body: some View {
        let s = robot.status
        Card("Details", symbol: "info.circle") {
            VStack(spacing: 8) {
                InfoRow(label: "Host name", value: s.hostname ?? robot.hostname ?? "—")
                InfoRow(label: "Address", value: "\(s.ip ?? robot.host):\(robot.port)")
                InfoRow(label: "Firmware", value: s.firmware ?? "—")
                InfoRow(label: "Mode", value: "\(Format.mode(s.mode)) · \(Format.mode(s.phase))")
                InfoRow(label: "Body IMU", value: s.imuReady.map { $0 ? "Ready" : "Not ready" } ?? "—")
                InfoRow(label: "Physical gamepad", value: s.physicalGamepad.map { $0 ? "Connected" : "Not connected" } ?? "—")
                InfoRow(label: "CPU load", value: Format.quantity(s.cpuPercent, "%"))
                InfoRow(label: "Uptime", value: Format.uptime(s.uptime))
                if let model = s.motion.walkModel {
                    InfoRow(label: "Walk model", value: (model as NSString).lastPathComponent)
                }
            }
        }
    }
}
