import SwiftUI
import UIKit

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        OrientationLock.mask
    }
}

@main
struct MicroduckApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var robot = RobotStore()
    @State private var ai = AIStore()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(robot)
                .environment(ai)
                .tint(Theme.duck)
                .preferredColorScheme(.dark)
                .onChange(of: scenePhase) { _, phase in
                    switch phase {
                    case .active:
                        robot.resume()
                    case .background:
                        robot.suspend()
                        ai.detach()
                    default:
                        break
                    }
                }
        }
    }
}

struct RootView: View {
    @Environment(RobotStore.self) private var robot
    @Environment(AIStore.self) private var ai

    var body: some View {
        Group {
            if robot.isConnected {
                MainTabs()
            } else {
                ConnectView()
            }
        }
        .animation(.default, value: robot.isConnected)
        .onChange(of: robot.client.map(ObjectIdentifier.init), initial: true) { _, _ in ai.attach(robot.client) }
    }
}

struct MainTabs: View {
    @Environment(RobotStore.self) private var robot
    @State private var tab = "drive"

    var body: some View {
        TabView(selection: $tab) {
            Tab("Drive", systemImage: "gamecontroller.fill", value: "drive") { DriveView() }
            Tab("Actions", systemImage: "figure.dance", value: "actions") { ActionsView() }
            Tab("Behaviors", systemImage: "sparkles", value: "behaviors") { BehaviorsView() }
            Tab("AI", systemImage: "waveform", value: "ai") { AIView() }
            Tab("Robot", systemImage: "cpu", value: "robot") { RobotView() }
        }
        .overlay(alignment: .top) { NoticeBanner().animation(.spring, value: robot.notice) }
    }
}
