import SwiftUI

struct ActionsView: View {
    @Environment(RobotStore.self) private var robot
    @AppStorage("silentExpressions") private var silent = false

    private let columns = [GridItem(.adaptive(minimum: 104), spacing: 10)]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    ReadinessCard()
                    PerformingBanner()

                    Card("Tricks", symbol: "figure.gymnastics") {
                        if robot.catalog.tricks.isEmpty {
                            emptyCatalog
                        } else {
                            LazyVGrid(columns: columns, spacing: 10) {
                                ForEach(robot.catalog.tricks) { trick in
                                    ActionTile(title: trick.label, icon: .symbol(trick.symbol),
                                               detail: trick.duration.map { Format.quantity($0, "s") } ?? trick.requirement,
                                               busy: robot.pendingSkill == trick.name
                                                   || (trick.name == "play_dead" && robot.gamepad.playingDead)) {
                                        Task { await robot.perform(trick) }
                                    }
                                    .contextMenu {
                                        if let need = trick.requirement { Text("Needs: \(need)") }
                                        Text(trick.builtIn ? "Built-in move" : "Trained skill")
                                    }
                                }
                            }
                        }
                    }

                    Card("Expressions", symbol: "theatermasks.fill",
                         trailing: AnyView(Toggle(isOn: $silent) { Text("Silent").font(.subheadline) }.fixedSize())) {
                        if robot.catalog.expressions.isEmpty {
                            emptyCatalog
                        } else {
                            LazyVGrid(columns: columns, spacing: 10) {
                                ForEach(robot.catalog.expressions) { e in
                                    ActionTile(title: e.label, icon: .emoji(e.emoji),
                                               detail: e.seconds.map { Format.quantity($0, "s") },
                                               busy: robot.pendingSkill == e.skill || robot.pendingSkill == e.silentSkill) {
                                        Task { await robot.perform(e, silent: silent) }
                                    }
                                    .contextMenu {
                                        if e.staysSeated { Text("The robot sits down and stays seated.") }
                                    }
                                }
                            }
                            Text("Expressions need the robot homed, walking enabled, in walk mode and idle.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .padding()
            }
            .refreshable { await robot.refreshCatalog() }
            .navigationTitle("Actions")
        }
    }

    private var emptyCatalog: some View {
        VStack(spacing: 8) {
            Text(robot.catalogError ?? "Loading the robot's action list…").font(.footnote).foregroundStyle(.secondary)
            Button("Reload") { Task { await robot.refreshCatalog() } }.buttonStyle(.bordered)
        }
        .frame(maxWidth: .infinity)
    }
}

/// Tells the user what the robot needs before it can perform, with the fix one tap away.
struct ReadinessCard: View {
    @Environment(RobotStore.self) private var robot

    var body: some View {
        let m = robot.status.motion
        if robot.statusLive, !robot.status.readyToAct {
            HStack(spacing: 12) {
                Image(systemName: "info.circle.fill").font(.title2).foregroundStyle(Theme.duck)
                VStack(alignment: .leading, spacing: 2) {
                    Text(m.homed == true ? "Walking is off" : "Robot is not homed").font(.subheadline.bold())
                    Text(m.homed == true ? "Tap Walk to enable the walking policy before tricks and expressions."
                                         : "Tap HOME so the robot stands up first.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(m.homed == true ? "Walk" : "HOME") { Task { await robot.press(.start) } }
                    .buttonStyle(.borderedProminent).foregroundStyle(.black)
            }
            .padding(14)
            .background(Theme.duck.opacity(0.1), in: .rect(cornerRadius: 16))
        }
    }
}

struct ActionTile: View {
    enum Icon { case symbol(String), emoji(String) }

    var title: String
    var icon: Icon
    var detail: String?
    var busy: Bool
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                ZStack {
                    if busy {
                        ProgressView()
                    } else {
                        switch icon {
                        case .symbol(let s): Image(systemName: s).font(.title2).foregroundStyle(Theme.duck)
                        case .emoji(let e): Text(e).font(.title)
                        }
                    }
                }
                .frame(height: 34)
                Text(title).font(.footnote.weight(.semibold)).multilineTextAlignment(.center).lineLimit(2)
                    .minimumScaleFactor(0.8)
                if let detail { Text(detail).font(.caption2).foregroundStyle(.secondary).lineLimit(1) }
            }
            .frame(maxWidth: .infinity, minHeight: 104)
            .padding(.horizontal, 6)
            .background(Theme.cardRaised, in: .rect(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(busy ? Theme.duck : .clear, lineWidth: 1.5))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .sensoryFeedback(.impact(weight: .medium), trigger: busy) { _, new in new }
    }
}
