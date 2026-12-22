import Foundation
import Observation

/// Everything the app knows about one robot, and every control command it can send.
///
/// The phone console on the robot (`zero_web.py`, port 8091) keeps one monotonically
/// increasing `seq` per phone `client`: a command whose `seq` is not above the last accepted
/// one is dropped. The store therefore owns a single counter and stamps every control call.
@MainActor @Observable
final class RobotStore {
    enum Connection: Equatable {
        case disconnected
        case connecting
        case connected
        case failed(String)
    }

    struct Notice: Identifiable, Equatable {
        let id = UUID()
        var text: String
        var isError: Bool
    }

    var host: String = UserDefaults.standard.string(forKey: "robotHost") ?? "192.168.1.250"
    var port: Int = UserDefaults.standard.object(forKey: "robotPort") as? Int ?? 8091

    private(set) var connection: Connection = .disconnected
    private(set) var client: RobotClient?
    private(set) var hostname: String?
    private(set) var status = RobotStatus()
    private(set) var statusLive = false
    private(set) var lastStatusAt: Date?
    private(set) var catalog = SkillCatalog()
    private(set) var catalogError: String?
    private(set) var volume: Int?
    private(set) var volumeBusy = false
    private(set) var driveMode: String?
    private(set) var driveModeBusy = false
    private(set) var inputMode: String?
    private(set) var behavior = BehaviorState()
    private(set) var behaviorBusy: String?
    private(set) var pickup = PickupState()
    private(set) var pickupBusy = false
    private(set) var faceLight = FaceLightState()
    private(set) var faceLightBusy = false
    /// The trick or expression the robot accepted most recently, with its expected end.
    private(set) var performing: (name: String, until: Date)?
    private(set) var pendingSkill: String?
    var notice: Notice?

    let camera = CameraSession()
    private(set) var gamepad: Gamepad!

    private var seq = 0
    private var inputModeSeq = 0
    private var statusTask: Task<Void, Never>?

    init() {
        gamepad = Gamepad(
            command: { [unowned self] action, fields in try await self.control(action, fields) },
            release: { [unowned self] in try await self.release() })
    }

    var isConnected: Bool { connection == .connected }

    // MARK: - Connection

    func connect() async {
        let host = host.trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty else { return }
        disconnect()
        connection = .connecting
        UserDefaults.standard.set(host, forKey: "robotHost")
        UserDefaults.standard.set(port, forKey: "robotPort")
        let client = RobotClient(host: host, port: port)
        do {
            let hello = try await client.hello()
            guard client.hasSession else { throw RobotError(message: "The robot did not open a session. Use its numeric IP address.") }
            self.client = client
            hostname = hello["hostname"].text
            seq = 0
            inputModeSeq = 0
            gamepad.reset()
            connection = .connected
            startStatusStream()
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await self.refreshDriveMode() }
                group.addTask { await self.refreshCatalog() }
                group.addTask { await self.refreshVolume() }
                group.addTask { await self.refreshBehavior() }
                group.addTask { await self.refreshPickup() }
                group.addTask { await self.refreshFaceLight() }
            }
            do { _ = try await gamepad.prepare() } catch { /* shown when the user drives */ }
        } catch {
            self.client = nil
            connection = .failed(error.localizedDescription)
        }
    }

    func disconnect() {
        statusTask?.cancel()
        statusTask = nil
        camera.disconnect()
        if let client {
            let id = client.clientID
            Task { _ = try? await client.post("/api/mobile/release", ["client": .string(id)], timeout: 4) }
        }
        client = nil
        connection = .disconnected
        statusLive = false
        status = RobotStatus()
        catalog = SkillCatalog()
        performing = nil
    }

    /// Called when the app leaves the foreground: stop motion, video and streams.
    func suspend() {
        gamepad.suspended = true
        Task { await gamepad.stop(quiet: true) }
        camera.disconnect()
        statusTask?.cancel()
        statusTask = nil
        statusLive = false
    }

    func resume() {
        gamepad.suspended = false
        guard isConnected else { return }
        startStatusStream()
        Task { await refreshBehavior() }
    }

    private func startStatusStream() {
        statusTask?.cancel()
        statusTask = Task { [weak self] in
            var backoff = 1.0
            while !Task.isCancelled {
                guard let self, let client = self.client else { return }
                do {
                    for try await event in client.events(path: "/api/mobile/status/stream") {
                        guard let json = try? JSON(parsing: Data(event.data.utf8)) else { continue }
                        self.apply(status: json)
                        backoff = 1
                    }
                } catch is CancellationError {
                    return
                } catch let error as RobotError where error.status == 401 {
                    _ = try? await client.hello()
                } catch {}
                guard !Task.isCancelled else { return }
                self.statusLive = false
                // Fall back to one plain read while the stream reconnects.
                if let json = try? await client.get("/api/mobile/status") { self.apply(status: json) }
                try? await Task.sleep(for: .seconds(backoff))
                backoff = min(backoff * 2, 8)
            }
        }
    }

    private func apply(status json: JSON) {
        status = RobotStatus(json)
        statusLive = true
        lastStatusAt = .now
        if seq == inputModeSeq || inputMode == nil, let mode = status.inputMode { inputMode = mode }
        if let active = status.motion.active, active != behavior.active, behaviorBusy == nil {
            behavior.active = active
        }
    }

    // MARK: - Control channel

    private func timeout(for action: String) -> TimeInterval {
        switch action {
        case "webpad_state": 1.8
        case "set_drive_mode": 40
        default: 12
        }
    }

    /// Sends one `/api/mobile/control` command with the next `seq`.
    @discardableResult
    func control(_ action: String, _ fields: JSON = [:]) async throws -> JSON {
        guard let client else { throw RobotError(message: "Not connected to a robot.") }
        seq += 1
        let sent = seq
        var body = fields.object ?? [:]
        body["action"] = .string(action)
        body["client"] = .string(client.clientID)
        body["seq"] = .number(Double(sent))
        do {
            let reply = try await client.post("/api/mobile/control", .object(body), timeout: timeout(for: action))
            noteInputMode(reply["input_mode"].string, seq: sent)
            return reply
        } catch let error as RobotError {
            noteInputMode(error.inputMode, seq: sent)
            throw error
        }
    }

    func release() async throws -> JSON {
        guard let client else { return [:] }
        seq += 1
        let sent = seq
        let reply = try await client.post("/api/mobile/release", ["client": .string(client.clientID), "seq": .number(Double(sent))])
        noteInputMode(reply["input_mode"].string, seq: sent)
        return reply
    }

    private func noteInputMode(_ mode: String?, seq sent: Int) {
        guard let mode, sent >= inputModeSeq else { return }
        inputModeSeq = sent
        inputMode = mode
    }

    func show(_ error: Error) {
        guard !(error is CancellationError) else { return }
        notice = Notice(text: error.localizedDescription, isError: true)
    }

    func show(_ text: String) { notice = Notice(text: text, isError: false) }

    // MARK: - Pad buttons

    func press(_ button: Gamepad.Button) async {
        do {
            try await gamepad.tap(button)
            switch button {
            case .start: show(status.motion.homed == true ? "Toggled hold / walk." : "Going HOME.")
            case .select: show("Relaxing the motors.")
            case .y: break
            }
        } catch { show(error) }
    }

    // MARK: - Tricks and expressions

    func perform(_ trick: Trick) async {
        if trick.name == "play_dead" {
            pendingSkill = trick.name
            defer { pendingSkill = nil }
            do {
                try await gamepad.playDead()
                performing = (trick.label, .now + 5.2)
            } catch { show(error) }
            return
        }
        await runSkill(trick.name, label: trick.label, seconds: trick.duration ?? 2)
    }

    func perform(_ expression: Emotion, silent: Bool) async {
        let skill = silent ? (expression.silentSkill ?? "emotion_silent_\(expression.name)") : expression.skill
        await runSkill(skill, label: expression.label, seconds: expression.seconds ?? 3)
    }

    private func runSkill(_ skill: String, label: String, seconds: Double) async {
        guard pendingSkill == nil else { return }
        pendingSkill = skill
        defer { pendingSkill = nil }
        await gamepad.yieldForSkill()
        do {
            try await control("skill", ["skill": .string(skill)])
            performing = (label, .now + seconds)
        } catch { show(error) }
    }

    func refreshCatalog() async {
        do {
            catalog = SkillCatalog(try await control("skills"))
            catalogError = nil
        } catch {
            catalogError = error.localizedDescription
        }
    }

    // MARK: - Volume and drive mode

    func refreshVolume() async {
        if let v = try? await control("get_volume")["audio"]["volume"].int { volume = v }
    }

    func setVolume(_ value: Int) async {
        volumeBusy = true
        defer { volumeBusy = false }
        do {
            let reply = try await control("set_volume", ["volume": .number(Double(value))])
            volume = reply["volume"].int ?? reply["audio"]["volume"].int ?? value
        } catch {
            show(error)
            await refreshVolume()
        }
    }

    func refreshDriveMode() async {
        if let mode = try? await control("get_drive_mode")["drive_mode"].text { driveMode = mode }
    }

    func setDriveMode(_ mode: String) async {
        guard mode != driveMode, !driveModeBusy else { return }
        driveModeBusy = true
        defer { driveModeBusy = false }
        await gamepad.stop(quiet: true)
        do {
            let reply = try await control("set_drive_mode", ["mode": .string(mode)])
            if reply["confirmed"].bool == true, reply["drive_mode"].string == mode {
                driveMode = mode
                show(mode == "roller" ? "Roller mode on." : "Walk mode on.")
                if let warning = reply["warning"].text { notice = Notice(text: ServerText.english(warning), isError: true) }
            } else {
                await refreshDriveMode()
                show(RobotError(message: "The robot has not confirmed the switch yet. Check the mode again shortly."))
            }
        } catch {
            show(error)
            await refreshDriveMode()
        }
        await refreshCatalog()
    }

    // MARK: - Behaviors

    private func behaviorRequest(_ action: String) async throws -> BehaviorState {
        guard let client else { throw RobotError(message: "Not connected to a robot.") }
        let timeout: TimeInterval = action == "person" || action == "stop" ? 35 : 15
        let reply = try await client.post("/api/mobile/behavior", ["action": .string(action)], timeout: timeout)
        if reply["requires_person_stop"].bool == true {
            throw RobotError(message: "Person following needs to be stopped from the desktop console.")
        }
        return BehaviorState(reply)
    }

    func refreshBehavior() async {
        guard behaviorBusy == nil, let state = try? await behaviorRequest("status") else { return }
        behavior = state
    }

    func startBehavior(_ name: String) async {
        guard behaviorBusy == nil else { return }
        behaviorBusy = name
        defer { behaviorBusy = nil }
        await gamepad.yieldForSkill()
        do { behavior = try await behaviorRequest(name) } catch { show(error) }
    }

    func stopBehavior() async {
        guard behaviorBusy == nil else { return }
        behaviorBusy = "stop"
        defer { behaviorBusy = nil }
        do { behavior = try await behaviorRequest("stop") } catch { show(error) }
    }

    // MARK: - Pickup detection

    func refreshPickup() async {
        guard let client else { return }
        do {
            pickup = PickupState(try await client.post("/api/mobile/pickup", ["action": "status"], timeout: 30))
        } catch {
            pickup.available = false
            pickup.message = error.localizedDescription
        }
    }

    func setPickup(enabled: Bool? = nil, threshold: Double? = nil) async {
        guard let client, !pickupBusy else { return }
        pickupBusy = true
        defer { pickupBusy = false }
        var body: [String: JSON] = ["action": "set"]
        if let enabled { body["enabled"] = .bool(enabled) }
        if let threshold { body["pause_threshold"] = .number((threshold * 100).rounded() / 100) }
        do {
            pickup = PickupState(try await client.post("/api/mobile/pickup", .object(body), timeout: 30))
        } catch {
            show(error)
            await refreshPickup()
        }
    }

    // MARK: - Face light

    func refreshFaceLight() async {
        guard let client else { return }
        do {
            faceLight = FaceLightState(try await client.post("/api/mobile/face-light", ["action": "status"]))
        } catch {
            faceLight.available = false
            faceLight.message = error.localizedDescription
        }
    }

    func setFaceLight(on: Bool, color: String? = nil, brightness: Int? = nil) async {
        guard let client, !faceLightBusy else { return }
        faceLightBusy = true
        defer { faceLightBusy = false }
        let body: JSON = on
            ? ["action": "set", "on": true, "color": .string(color ?? faceLight.color),
               "brightness": .number(Double(min(max(brightness ?? faceLight.brightness, 1), 100)))]
            : ["action": "set", "on": false]
        do { _ = try await client.post("/api/mobile/face-light", body) } catch { show(error) }
        faceLightBusy = false
        await refreshFaceLight()
    }

    func restartFace() async {
        guard let client, !faceLightBusy else { return }
        faceLightBusy = true
        defer { faceLightBusy = false }
        do {
            let reply = try await client.post("/api/mobile/face-light", ["action": "restart"], timeout: 30)
            if reply["accepted"].bool == true, reply["restarted"].bool == true {
                show("Face controller restarted.")
            } else {
                show(RobotError(message: reply["message"].text.map(ServerText.english) ?? "The face controller did not restart."))
            }
        } catch { show(error) }
        faceLightBusy = false
        await refreshFaceLight()
    }

    // MARK: - Power

    func shutdown() async {
        guard let client else { return }
        await gamepad.stop(quiet: true)
        do {
            let reply = try await client.post("/api/mobile/shutdown", [:], timeout: 24)
            if reply["shutdown_requested"].bool == true {
                show("Shutdown requested. Wait for the lights to go out before switching off.")
            } else {
                show(RobotError(message: "The robot did not confirm the shutdown."))
            }
        } catch { show(error) }
    }

    // MARK: - Camera

    func toggleCamera() {
        guard let client else { return }
        if camera.isActive { camera.disconnect() } else { camera.connect(using: client) }
    }
}
