import SwiftUI

struct ConnectView: View {
    @Environment(RobotStore.self) private var robot
    @FocusState private var focused: Bool
    @State private var finder = RobotFinder()

    var body: some View {
        @Bindable var robot = robot
        ScrollView {
            VStack(spacing: 28) {
                VStack(spacing: 10) {
                    Text("🦆").font(.system(size: 84))
                    Text("Microduck").font(.largeTitle.bold())
                    Text("Drive your robot, watch its camera and run every trick it knows.")
                        .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                .padding(.top, 60)

                Card("Robot address", symbol: "wifi") {
                    VStack(spacing: 12) {
                        HStack(spacing: 8) {
                            TextField("192.168.1.250", text: $robot.host)
                                .keyboardType(.decimalPad)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .focused($focused)
                                .font(.title3.monospacedDigit())
                                .padding(12)
                                .background(Theme.cardRaised, in: .rect(cornerRadius: 12))
                            Text(":").foregroundStyle(.secondary)
                            TextField("8091", value: $robot.port, format: .number.grouping(.never))
                                .keyboardType(.numberPad)
                                .focused($focused)
                                .font(.title3.monospacedDigit())
                                .frame(width: 76)
                                .padding(12)
                                .background(Theme.cardRaised, in: .rect(cornerRadius: 12))
                        }
                        Text("Use the robot's numeric IP address on your Wi-Fi. The robot's console refuses host names. Phone and robot must share the same network.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }

                Card("Find robot", symbol: "dot.radiowaves.left.and.right") {
                    VStack(alignment: .leading, spacing: 12) {
                        Button {
                            focused = false
                            finder.scanning ? finder.stop() : finder.scan()
                        } label: {
                            HStack {
                                if finder.scanning { ProgressView() }
                                Text(finder.scanning ? "Searching over Bluetooth…" : "Find robot over Bluetooth")
                            }
                            .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(.bordered)
                        ForEach(finder.robots) { found in
                            Button {
                                finder.stop()
                                robot.host = found.ip
                                Task { await robot.connect() }
                            } label: {
                                HStack {
                                    Text(found.name).lineLimit(1)
                                    Spacer()
                                    Text(found.ip).font(.body.monospacedDigit()).foregroundStyle(.secondary)
                                }
                                .padding(12)
                                .background(Theme.cardRaised, in: .rect(cornerRadius: 12))
                            }
                            .buttonStyle(.plain)
                        }
                        if let problem = finder.problem {
                            Text(problem).font(.footnote).foregroundStyle(Theme.warn)
                        } else if !finder.scanning && finder.robots.isEmpty {
                            Text("Reads the robot's IP address from its Bluetooth signal. Tap a result to connect.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }

                if case .failed(let message) = robot.connection {
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .font(.subheadline)
                        .foregroundStyle(Theme.warn)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                        .background(Theme.warn.opacity(0.12), in: .rect(cornerRadius: 14))
                }

                Button {
                    focused = false
                    Task { await robot.connect() }
                } label: {
                    HStack {
                        if robot.connection == .connecting { ProgressView().tint(.black) }
                        Text(robot.connection == .connecting ? "Connecting…" : "Connect")
                    }
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 54)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.roundedRectangle(radius: 16))
                .foregroundStyle(.black)
                .disabled(robot.connection == .connecting || robot.host.isEmpty)
            }
            .padding(20)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Color.black.ignoresSafeArea())
    }
}
