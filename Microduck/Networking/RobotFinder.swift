import CoreBluetooth
import Foundation
import Network
import Observation

/// Finds robots over Bluetooth. A robot advertises its Wi-Fi IPv4 address in its
/// advertised name ("kissqy 172.20.10.8") and in its manufacturer data.
@Observable
final class RobotFinder: NSObject {
    nonisolated struct Robot: Identifiable, Equatable {
        let id: UUID
        let name: String
        let ip: String
    }

    private(set) var robots: [Robot] = []
    private(set) var scanning = false
    private(set) var problem: String?

    /// The robot's console service. Only robots advertise it.
    private static let service = CBUUID(string: "6f5d2a10-3b47-4c8e-9a1f-2d7e8c4b6019")

    private var central: CBCentralManager?
    private var timeout: Task<Void, Never>?

    func scan(seconds: Double = 10) {
        robots = []
        problem = nil
        scanning = true
        if let central { startIfReady(central) } else { central = CBCentralManager(delegate: self, queue: .main) }
        timeout?.cancel()
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { self?.stop() }
        }
    }

    func stop() {
        timeout?.cancel()
        if central?.state == .poweredOn { central?.stopScan() }
        scanning = false
    }

    private func startIfReady(_ central: CBCentralManager) {
        guard scanning else { return }
        switch central.state {
        case .poweredOn:
            central.scanForPeripherals(withServices: [Self.service],
                                       options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        case .poweredOff:
            problem = "Bluetooth is off. Turn it on to find the robot."
            stop()
        case .unauthorized:
            problem = "Bluetooth access is denied. Allow it in Settings › Microduck."
            stop()
        case .unsupported:
            problem = "This device has no Bluetooth LE."
            stop()
        default:
            break  // .unknown or .resetting: centralManagerDidUpdateState calls again.
        }
    }

    private func record(_ robot: Robot) {
        if let i = robots.firstIndex(where: { $0.id == robot.id }) {
            if robots[i] != robot { robots[i] = robot }
        } else {
            robots.append(robot)
        }
    }

    /// The IPv4 address from the advertised name's last word, else from the manufacturer data
    /// (company 0xFFFF, then the four address bytes).
    nonisolated static func ipv4(name: String?, manufacturer: Data?) -> String? {
        if let word = name?.split(separator: " ").last, let ip = IPv4Address(String(word)), ip != .any {
            return String(word)
        }
        guard let data = manufacturer, data.count >= 6, data[data.startIndex] == 0xFF,
              data[data.startIndex + 1] == 0xFF else { return nil }
        let bytes = data.dropFirst(2).prefix(4)
        guard bytes.contains(where: { $0 != 0 }) else { return nil }
        return bytes.map(String.init).joined(separator: ".")
    }
}

extension RobotFinder: CBCentralManagerDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        MainActor.assumeIsolated {
            if let manager = self.central { startIfReady(manager) }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                                    advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name
        let data = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data
        guard let ip = Self.ipv4(name: name, manufacturer: data) else { return }
        let robot = Robot(id: peripheral.identifier, name: name ?? "Robot", ip: ip)
        MainActor.assumeIsolated { record(robot) }
    }
}
