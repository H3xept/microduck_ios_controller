import SwiftUI

struct BehaviorsView: View {
    @Environment(RobotStore.self) private var robot

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    BehaviorCard(name: "explore", title: "Explore", symbol: "map.fill",
                                 summary: "Wanders on its own and avoids obstacles with its distance sensor.")
                    BehaviorCard(name: "laser", title: "Chase the Laser", symbol: "scope",
                                 summary: "Follows a laser dot it sees on the floor with its camera.")
                    BehaviorCard(name: "person", title: "Follow a Person", symbol: "figure.walk.motion",
                                 summary: "Recognises a person or another duck and walks after them.")
                    if robot.behavior.active != nil, robot.behavior.active != "none" {
                        Button(role: .destructive) { Task { await robot.stopBehavior() } } label: {
                            HStack {
                                if robot.behaviorBusy == "stop" { ProgressView() }
                                Text("Stop behavior").font(.headline)
                            }
                            .frame(maxWidth: .infinity, minHeight: 50)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(Theme.bad)
                    }
                    PickupCard()
                }
                .padding()
            }
            .refreshable {
                await robot.refreshBehavior()
                await robot.refreshPickup()
            }
            .navigationTitle("Behaviors")
            .task { await robot.refreshBehavior() }
        }
    }
}

struct BehaviorCard: View {
    @Environment(RobotStore.self) private var robot
    var name: String
    var title: String
    var symbol: String
    var summary: String

    var body: some View {
        let option = robot.behavior.option(name)
        let active = robot.behavior.active == name
        let other = robot.behavior.active.map { $0 != "none" && $0 != name && $0 != "unknown" } ?? false
        Card {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: symbol)
                    .font(.title2)
                    .frame(width: 48, height: 48)
                    .background((active ? Theme.duck : Color.white.opacity(0.08)), in: .rect(cornerRadius: 14))
                    .foregroundStyle(active ? .black : Theme.duck)
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(title).font(.headline)
                        if active { Pill(text: "Running", symbol: "dot.radiowaves.left.and.right", color: Theme.good) }
                    }
                    Text(summary).font(.footnote).foregroundStyle(.secondary)
                    if let reason = option.reason {
                        Label(reason, systemImage: option.available ? "info.circle" : "exclamationmark.circle")
                            .font(.caption).foregroundStyle(option.available ? Color.secondary : Theme.warn)
                    }
                    if option.installing { Text("Installing the recognition model…").font(.caption).foregroundStyle(Theme.warn) }
                    if option.needsModel { Text("The recognition model is missing. Install it from the desktop console.").font(.caption).foregroundStyle(Theme.warn) }
                    if active { LiveTelemetry(name: name) }
                }
                Spacer(minLength: 0)
            }
            Button {
                Task { active ? await robot.stopBehavior() : await robot.startBehavior(name) }
            } label: {
                HStack {
                    if robot.behaviorBusy == name || (active && robot.behaviorBusy == "stop") { ProgressView() }
                    Text(active ? "Stop" : "Start")
                }
                .frame(maxWidth: .infinity, minHeight: 40)
            }
            .buttonStyle(.bordered)
            .tint(active ? Theme.bad : Theme.duck)
            .disabled(robot.behaviorBusy != nil || (!active && (!option.available || other)))
        }
    }
}

/// What the robot currently sees while chasing or following.
struct LiveTelemetry: View {
    @Environment(RobotStore.self) private var robot
    var name: String

    var body: some View {
        let m = robot.status.motion
        let sample = name == "laser" ? m.laser : name == "person" ? m.follow : .null
        if sample.exists {
            VStack(alignment: .leading, spacing: 2) {
                if let target = sample["target"].text { Text("Target: \(target)") }
                if let t = sample["target_m"].vector(2) {
                    Text("Target at \(Format.quantity(t[0], "m", digits: 2)) ahead, \(Format.quantity(t[1], "m", digits: 2)) side")
                } else if sample["dot"].exists || sample["seen"].exists {
                    Text("Looking…")
                } else {
                    Text("No target in view")
                }
                if let seen = sample["seen"].object, !seen.isEmpty {
                    Text("Seen: " + seen.sorted { $0.key < $1.key }.map { "\($0.key) ×\($0.value.int ?? 0)" }.joined(separator: ", "))
                }
                if let age = sample["age_ms"].double { Text("Updated \(Int(age)) ms ago") }
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            .padding(.top, 4)
        }
    }
}

struct PickupCard: View {
    @Environment(RobotStore.self) private var robot
    @State private var threshold: Double?

    var body: some View {
        let p = robot.pickup
        Card("Pickup detection", symbol: "hand.raised.fill") {
            Text("Pauses walking when someone lifts the robot off the ground.").font(.footnote).foregroundStyle(.secondary)
            if p.available == false {
                Text(p.message ?? "Not available on this robot.").font(.caption).foregroundStyle(Theme.warn)
            } else {
                Toggle(isOn: Binding(get: { p.enabled ?? false }, set: { v in Task { await robot.setPickup(enabled: v) } })) {
                    HStack {
                        Text("Enabled")
                        if robot.pickupBusy { ProgressView().controlSize(.small) }
                    }
                }
                .disabled(robot.pickupBusy || p.enabled == nil)
                HStack(spacing: 6) {
                    Pill(text: p.active ? "Detector running" : "Detector idle", color: p.active ? Theme.good : .secondary)
                    if p.enabled == true, !p.applied { Pill(text: "Applying…", color: Theme.warn) }
                }
                if p.thresholdsSupported, let pause = p.pauseThreshold {
                    VStack(alignment: .leading) {
                        HStack {
                            Text("Sensitivity")
                            Spacer()
                            Text((threshold ?? pause).formatted(.number.precision(.fractionLength(2)))).monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        .font(.subheadline)
                        Slider(value: Binding(get: { threshold ?? pause }, set: { threshold = $0 }), in: 0.80...0.99, step: 0.01) { editing in
                            if !editing, let t = threshold {
                                Task {
                                    await robot.setPickup(threshold: t)
                                    threshold = nil
                                }
                            }
                        }
                        Text("Higher pauses only on a clear lift; lower reacts sooner.").font(.caption).foregroundStyle(.secondary)
                    }
                } else if let message = p.message {
                    Text(message).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
}
