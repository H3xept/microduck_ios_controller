import Foundation
import Observation

/// The robot's virtual gamepad ("web pad"), ported from the web console's `Handset`.
///
/// The robot's pad daemon (padd) treats the phone like a physical controller. While any axis
/// is off centre, the phone sends `webpad_state` frames every 100 ms; one neutral frame ends
/// the input, and the robot then releases the phone's ownership by itself. A button press is
/// a frame with the button held followed by a neutral frame. Only one request is in flight
/// at a time; a reply that belongs to an older gesture (`epoch`) is ignored.
@MainActor @Observable
final class Gamepad {
    struct Axes: Equatable {
        /// Left stick. `ly` is negative when pushed forward (up), as on a real gamepad.
        var lx = 0.0, ly = 0.0
        /// Right stick in head mode; `rx` doubles as the turn rate in drive mode.
        var rx = 0.0, ry = 0.0
        /// Left trigger: long quack while held. Right trigger: one short quack per press.
        var lt = 0.0, rt = 0.0
        var dx = 0.0, dy = 0.0

        var isNeutral: Bool { self == Axes() }
        var movesSticks: Bool { lx != 0 || ly != 0 || rx != 0 || ry != 0 }

        var json: JSON {
            ["lx": .number(lx), "ly": .number(ly), "rx": .number(rx), "ry": .number(ry),
             "lt": .number(lt), "rt": .number(rt), "dx": .number(dx), "dy": .number(dy)]
        }
    }

    enum Button: String {
        /// HOME / hold: stand up, or stop the current motion and hold.
        case start
        /// Torque off (relax).
        case select
        /// Switch the sticks between driving and head control.
        case y
    }

    typealias Command = @MainActor (_ action: String, _ fields: JSON) async throws -> JSON

    private(set) var axes = Axes()
    /// True while a button press or play-dead request waits for its receipt.
    private(set) var buttonBusy = false
    private(set) var shortQuackPending = false
    private(set) var lastError: String?

    private let command: Command
    private let release: @MainActor () async throws -> JSON
    private var active = false
    private var used = false
    private var ready = false
    private var preparing: Task<Void, Error>?
    private var epoch = 0
    private var inFlight = false
    private var ticker: Task<Void, Never>?
    private var playDeadUntil: ContinuousClock.Instant?
    var suspended = false

    init(command: @escaping Command, release: @escaping @MainActor () async throws -> JSON) {
        self.command = command
        self.release = release
    }

    var playingDead: Bool {
        guard let until = playDeadUntil else { return false }
        return until > .now
    }

    /// Whether this phone may hold or has recently held the robot's input.
    var ownsInput: Bool { active || used || playingDead }

    // MARK: - Analogue input

    func setAxes(_ next: Axes) {
        var next = next
        next.rt = axes.rt  // the short quack is owned by quack()
        axes = next
        move()
    }

    /// One short quack: right trigger held for one acknowledged frame.
    func quack() {
        guard !buttonBusy, !shortQuackPending else { return }
        lastError = nil
        shortQuackPending = true
        axes.rt = 1
        move()
    }

    private func move() {
        guard !buttonBusy, !suspended else { return }
        if axes.isNeutral {
            if active { Task { await stop(neutral: true) } }
            return
        }
        guard !active else { return }
        active = true
        epoch += 1
        ticker?.cancel()
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.active else { return }
                await self.tick()
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    func prepare() async throws {
        if ready { return }
        if preparing == nil {
            preparing = Task { [command] in _ = try await command("connect", [:]) }
        }
        let task = preparing!
        defer { preparing = nil }
        try await task.value
        ready = true
    }

    private func tick() async {
        guard active, !inFlight else { return }
        inFlight = true
        let epoch = self.epoch
        var sendAgain = false
        defer {
            inFlight = false
            if sendAgain { Task { await self.tick() } }
        }
        do {
            try await prepare()
            guard epoch == self.epoch, active, !suspended else { return }
            used = true
            let sent = axes
            _ = try await command("webpad_state", ["frame": ["axes": sent.json, "buttons": []]])
            guard epoch == self.epoch else { return }
            if sent.movesSticks { playDeadUntil = nil }
            if sent.rt != 0 {
                // One acknowledged right-trigger frame per tap, then let go at once.
                axes.rt = 0
                move()
                sendAgain = active
            } else if axes.rt == 0 {
                shortQuackPending = false
            }
        } catch {
            guard epoch == self.epoch, !(error is CancellationError) else { return }
            ready = false
            axes = Axes()
            lastError = "Remote control: \(error.localizedDescription)"
            // stop() cancels the ticker, and this code runs inside it, so release from a new task.
            Task { await self.stop(quiet: true) }
        }
    }

    /// Ends the current gesture. `neutral` sends one centred frame (the robot then releases the
    /// phone itself); otherwise the phone releases its input explicitly.
    @discardableResult
    func stop(quiet: Bool = false, neutral: Bool = false) async -> Bool {
        let owned = used || (!neutral && playingDead)
        epoch += 1
        let epoch = self.epoch
        active = false
        buttonBusy = false
        used = false
        if !neutral { playDeadUntil = nil }
        ticker?.cancel()
        ticker = nil
        axes = Axes()
        guard owned else {
            shortQuackPending = false
            return true
        }
        defer { if epoch == self.epoch { shortQuackPending = false } }
        do {
            if neutral {
                _ = try await command("webpad_state", ["frame": ["axes": Axes().json, "buttons": []]])
            } else {
                _ = try await release()
            }
            return true
        } catch {
            guard epoch == self.epoch, !(error is CancellationError) else { return false }
            if !quiet { lastError = "Release remote control: \(error.localizedDescription)" }
            if neutral {
                do { _ = try await release() } catch {
                    lastError = "Release remote control: \(error.localizedDescription)"
                }
            }
            return false
        }
    }

    // MARK: - Buttons

    /// Presses and releases a pad button. Returns the robot's reply to the release frame.
    @discardableResult
    func tap(_ button: Button) async throws -> JSON {
        if buttonBusy && !(button == .select && playingDead) {
            throw RobotError(message: "The previous button is still waiting for the robot.")
        }
        lastError = nil
        await stop(neutral: !playingDead)
        buttonBusy = true
        epoch += 1
        let epoch = self.epoch
        defer { if epoch == self.epoch { Task { await self.stop() } } }
        try await prepare()
        guard epoch == self.epoch, !suspended else { throw RobotError(message: "The app left the screen; the press was cancelled.") }
        used = true
        _ = try await command("webpad_state", ["frame": ["axes": Axes().json, "buttons": [.string(button.rawValue)]]])
        guard epoch == self.epoch, !suspended else { throw RobotError(message: "The app left the screen before the robot confirmed.") }
        let idle = try await command("webpad_state", ["frame": ["axes": Axes().json, "buttons": []]])
        if epoch == self.epoch { used = false }
        return idle
    }

    /// Play dead runs locally on the robot and then holds for a time the robot names. The phone
    /// keeps ownership for that time so moving a stick or pressing Relax can cancel it.
    func playDead() async throws {
        guard !buttonBusy, !playingDead else { throw RobotError(message: "The previous action is still running.") }
        lastError = nil
        await stop()
        buttonBusy = true
        playDeadUntil = .now + .seconds(86_400)
        let epoch = self.epoch
        defer { if epoch == self.epoch { buttonBusy = false } }
        do {
            let result = try await command("skill", ["skill": "play_dead"])
            guard epoch == self.epoch else { return }
            guard result["play_dead_local"].bool == true else {
                throw RobotError(message: "The robot's console changed version. Reconnect and try again.")
            }
            playDeadUntil = .now + .milliseconds(result["play_dead_hold_ms"].int ?? 0)
        } catch {
            guard epoch == self.epoch else { return }
            await stop()
            throw error
        }
    }

    /// Stops any gesture before a one-shot skill so the pad does not fight it.
    func yieldForSkill() async {
        if ownsInput { await stop() }
    }

    /// The robot restarted its pad session (for example after a reconnect).
    func reset() {
        ready = false
        preparing?.cancel()
        preparing = nil
    }

    func clearError() { lastError = nil }
}
