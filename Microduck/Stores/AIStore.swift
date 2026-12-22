import AVFoundation
import Foundation
import Observation

/// One dialogue entry in the robot's AI conversation.
struct AIMessage: Identifiable, Equatable {
    let id: Int
    var role: String
    var type: String
    var text: String
    var final: Bool
    var blocked: Bool
    var audioID: String?
    var toolName: String?
    var arguments: JSON
    var result: JSON
    var captureID: String?
    var imageAvailable: Bool
    var question: String?
    var parentID: Int?
    var distance: JSON

    init(_ j: JSON) {
        id = j["id"].int ?? 0
        role = j["role"].string ?? "system"
        type = j["type"].string ?? "text"
        text = j["text"].string ?? ""
        final = j["final"].bool ?? true
        blocked = j["blocked"].bool ?? false
        audioID = j["audio_id"].string.flatMap { AIStore.isHexID($0) ? $0 : nil }
        toolName = j["name"].string
        arguments = j["arguments"]
        result = j["result"]
        captureID = j["capture_id"].string.flatMap { AIStore.isHexID($0) ? $0 : nil }
        imageAvailable = j["image_available"].bool ?? false
        question = j["question"].text
        parentID = j["parent_id"].int
        distance = j["distance"]
    }

    static let toolLabels: [String: String] = [
        "express_emotion": "Expression", "perform_skill": "Trick", "sit_down": "Sit down", "stand_up": "Stand up",
        "head_expression": "Head gesture", "head_pose": "Head pose", "walk_short": "Short walk",
        "stop_moving": "Stop moving", "body_pose": "Body pose", "mouth_pose": "Mouth", "stay_silent": "Stay silent",
        "inspect_scene": "Look with camera", "switch_voice": "Switch voice", "list_voices": "List voices",
    ]

    /// Whether the conversation view shows this entry (task rows and unknown tools are internal).
    var isVisible: Bool {
        if type.hasPrefix("task") { return false }
        if type == "action" { return toolName.map { Self.toolLabels[$0] != nil } ?? false }
        return true
    }

    /// The text of an action receipt, as the web console words it.
    var actionSummary: String {
        let label = toolName.flatMap { Self.toolLabels[$0] } ?? "Action"
        var detail = ""
        if let a = arguments.object {
            detail = a.sorted { $0.key < $1.key }.compactMap { key, value -> String? in
                switch value {
                case .string(let s): "\(key): \(s)"
                case .number(let n): "\(key): \(n.formatted())"
                case .bool(let b): "\(key): \(b)"
                default: nil
                }
            }.joined(separator: ", ")
        }
        let outcome: String
        if result.isNull {
            outcome = final ? "" : "Running…"
        } else if result["accepted"].bool == false {
            outcome = "Not executed: " + (result["reason"].text.map(ServerText.english) ?? "refused")
        } else {
            switch result["status"].string {
            case "silence_no_action": outcome = "Stayed silent"
            case "completed": outcome = "Finished"
            default: outcome = "Received"
            }
        }
        return [label + (detail.isEmpty ? "" : " (\(detail))"), outcome].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

/// The robot's live voice assistant (Doubao realtime voice on the robot's own mic and speaker).
///
/// The phone only watches and steers: it reads `/api/ai/status`, follows `/api/ai/stream`
/// (server-sent events), and can replay reply audio that the robot streams as PCM chunks.
@MainActor @Observable
final class AIStore {
    struct MicLevel: Equatable {
        var dbfs: Double
        var blocked: Bool
        var blockReason: String
        var receivedAt: Date
        var uploadedSeconds: Double?
    }

    private(set) var status: JSON = .null
    private(set) var loaded = false
    private(set) var messages: [AIMessage] = []
    private(set) var phase = "stopped"
    private(set) var note: String?
    private(set) var mic: MicLevel?
    private(set) var busy: String?
    private(set) var streamLive = false
    private(set) var playingAudioID: String?
    private(set) var readyClips: Set<String> = []
    private(set) var photos: [String: Data] = [:]
    var error: String?

    private weak var client: RobotClient?
    private var cursor = 0
    private var instanceID: String?
    private var revision = -1
    private var allMessages: [Int: AIMessage] = [:]
    private var streamTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var clips: [String: Clip] = [:]
    private var clipOrder: [String] = []
    private var player: AVAudioPlayer?
    private var playerDelegate: PlayerDelegate?

    private struct Clip {
        var data = Data()
        var next = 0
        var done = false
    }

    // MARK: - Status fields

    var running: Bool { status["running"].bool ?? false }
    var ready: Bool { running && status["provider_ready"].bool == true }
    var connecting: Bool { running && status["provider_ready"].bool != true }
    var sessionError: String? { status["error"].text.map(ServerText.english) }
    var voiceUnlocked: Bool { status["voice_unlocked"].bool ?? false }
    var speechPending: Bool { status["speech"]["phase"].string == "pending" }
    var muted: Bool { status["muted"].bool ?? false }
    var credentialsPresent: Bool { status["credentials_present"].bool ?? false }
    var persona: String { status["persona"].string ?? "" }
    var voiceID: String? { status["voice_id"].text }
    var voices: [(name: String, id: String)] {
        (status["voices"].array ?? []).compactMap { v in v["id"].text.map { (v["name"].text ?? $0, $0) } }
    }
    var voicePending: Bool { ["pending", "unconfirmed"].contains(status["voice_selection"]["phase"].string ?? "") }
    var vision: JSON { status["vision"] }
    var cameraAlwaysOn: Bool { vision["enabled"].bool ?? false }
    var visionBusy: Bool { ["queued", "waiting_motion", "capturing", "recognizing"].contains(vision["phase"].string ?? "") }
    var visionCredentials: Bool { vision["credentials_present"].bool ?? false }
    var visionModel: String { vision["model"].string ?? "" }

    var phaseLabel: String {
        if !running { return "Stopped" }
        if connecting { return "Connecting…" }
        return [
            "listening": "Listening", "transcribing": "Hearing you", "committing": "Sending", "waiting": "Thinking",
            "delayed": "Thinking (slow)", "replying": "Speaking", "acting": "Performing", "vision": "Looking",
            "ready": "Ready", "error": "Error", "connecting": "Connecting…", "stopped": "Stopped",
        ][phase] ?? phase.capitalized
    }

    /// 0...16 bars, as the web console draws the robot's microphone level.
    var micBars: Int {
        guard running, let mic, Date.now.timeIntervalSince(mic.receivedAt) < 1.5 else { return 0 }
        return Int((min(max((mic.dbfs + 60) / 54, 0), 1) * 16).rounded(.up))
    }

    static func isHexID(_ s: String) -> Bool {
        s.count == 32 && s.allSatisfy { $0.isHexDigit && !$0.isUppercase }
    }

    // MARK: - Lifecycle

    func attach(_ client: RobotClient?) {
        guard client !== self.client else { return }
        detach()
        self.client = client
        reset()
    }

    func activate() {
        guard client != nil, streamTask == nil else { return }
        streamTask = Task { [weak self] in await self?.runStream() }
    }

    func detach() {
        streamTask?.cancel()
        streamTask = nil
        streamLive = false
    }

    private func reset() {
        cursor = 0
        revision = -1
        allMessages = [:]
        messages = []
        clips = [:]
        clipOrder = []
        readyClips = []
        photos = [:]
        mic = nil
        status = .null
        loaded = false
        stopAudio()
    }

    private func runStream() async {
        var backoff = 1.0
        while !Task.isCancelled {
            guard let client else { return }
            do {
                try await loadStatus()
                for try await event in client.events(path: "/api/ai/stream?after=\(cursor)") {
                    streamLive = true
                    backoff = 1
                    guard let row = try? JSON(parsing: Data(event.data.utf8)) else { continue }
                    if event.event == "audio" { handleAudio(row) } else { handle(row) }
                }
            } catch is CancellationError {
                return
            } catch let error as RobotError where error.status == 401 {
                _ = try? await client.hello()
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
            streamLive = false
            try? await Task.sleep(for: .seconds(backoff))
            backoff = min(backoff * 2, 8)
        }
    }

    private func loadStatus() async throws {
        guard let client else { return }
        accept(status: try await client.get("/api/ai/status", timeout: 15))
    }

    private func scheduleRefresh() {
        guard refreshTask == nil else { return }
        refreshTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(50))
            guard let self else { return }
            try? await self.loadStatus()
            self.refreshTask = nil
        }
    }

    private func accept(status next: JSON) {
        let nextInstance = next["instance_id"].string
        if let nextInstance, let instanceID, nextInstance != instanceID {
            // The robot's console restarted: its history and cursor start over.
            reset()
        }
        if let nextInstance { instanceID = nextInstance }
        if let c = next["event_cursor"].int, nextInstance == instanceID, c < cursor, loaded { return }
        status = next
        loaded = true
        if let c = next["event_cursor"].int { cursor = max(cursor, c) }
        let conv = next["conversation"]
        if let rev = conv["revision"].int, rev >= revision {
            revision = rev
            phase = conv["phase"].string ?? phase
            note = conv["note"].text.map(ServerText.english)
            allMessages = [:]
            for m in conv["messages"].array ?? [] {
                let message = AIMessage(m)
                allMessages[message.id] = message
            }
            rebuildMessages()
        }
        if let m = next["mic_level"].object, let dbfs = m["dbfs"]?.double {
            mic = MicLevel(dbfs: dbfs, blocked: m["input_blocked"]?.bool ?? false, blockReason: m["block_reason"]?.string ?? "",
                           receivedAt: .distantPast, uploadedSeconds: m["uploaded_seconds"]?.double)
        }
    }

    private func handle(_ row: JSON) {
        guard let id = row["id"].int, id > cursor else { return }
        cursor = id
        if let other = row["instance_id"].string, other != instanceID { scheduleRefresh() }
        let kind = row["kind"].string ?? ""
        if let update = row["conversation_update"].object { apply(conversation: .object(update)) }
        switch kind {
        case "mic_level":
            if let dbfs = row["dbfs"].double {
                mic = MicLevel(dbfs: dbfs, blocked: row["input_blocked"].bool ?? false, blockReason: row["block_reason"].string ?? "",
                               receivedAt: .now, uploadedSeconds: row["uploaded_seconds"].double)
            }
        case "input_gate":
            mic?.blocked = row["blocked"].bool ?? false
            mic?.blockReason = row["reason"].string ?? ""
        case "audio_state":
            patch("muted", row["muted"])
        case "voice_state":
            if let unlocked = row["unlocked"].bool { patch("voice_unlocked", .bool(unlocked)) }
            if row["speech"].exists { patch("speech", row["speech"]) }
        case "speech_control":
            var speech = status["speech"].object ?? [:]
            for key in ["phase", "request_id", "message", "enabled"] where row[key].exists { speech[key] = row[key] }
            patch("speech", .object(speech))
        case "vision_state", "vision_preview", "camera_exposure", "vision_image", "vision_timing", "vision_result":
            if kind == "vision_preview", row["preview_current"].bool == false { break }
            var vision = status["vision"].object ?? [:]
            for (key, value) in row.object ?? [:] where !["id", "at", "kind", "conversation_update"].contains(key) {
                vision[key] = value
            }
            patch("vision", .object(vision))
        case "camera_profile":
            patch("camera_profile", row)
        case "voice_selection", "provider_stop", "provider_connecting", "shared_status", "catalog_error":
            scheduleRefresh()
        case "provider_session":
            if row["event"].string == "session.created" { scheduleRefresh() }
        default:
            break
        }
    }

    private func patch(_ key: String, _ value: JSON) {
        guard var o = status.object else { return }
        o[key] = value
        status = .object(o)
    }

    private func apply(conversation update: JSON) {
        guard let rev = update["revision"].int, rev >= revision else { return }
        revision = rev
        if let p = update["phase"].string { phase = p }
        if update["note"].exists { note = update["note"].text.map(ServerText.english) }
        for m in update["messages"].array ?? [] {
            let message = AIMessage(m)
            allMessages[message.id] = message
        }
        if let oldest = update["oldest_id"].int {
            allMessages = allMessages.filter { $0.key >= oldest }
        }
        rebuildMessages()
    }

    private func rebuildMessages() {
        var sorted = allMessages.values.filter(\.isVisible).sorted { $0.id < $1.id }
        // A photo card follows the message that asked for it.
        let visionRows = sorted.filter { $0.type == "vision" && $0.parentID.map { p in sorted.contains { $0.id == p } } == true }
        if !visionRows.isEmpty {
            sorted.removeAll { row in visionRows.contains { $0.id == row.id } }
            for row in visionRows {
                if let index = sorted.firstIndex(where: { $0.id == row.parentID }) { sorted.insert(row, at: index + 1) }
            }
        }
        messages = sorted
        for m in sorted where m.imageAvailable { if let id = m.captureID { loadPhoto(id) } }
    }

    // MARK: - Photos

    func loadPhoto(_ id: String) {
        guard photos[id] == nil, let client else { return }
        photos[id] = Data()
        Task {
            if let data = try? await client.data(path: "/api/ai/vision/frame?id=\(id)") {
                photos[id] = data
            } else {
                photos[id] = nil
            }
        }
    }

    // MARK: - Reply audio

    private func handleAudio(_ row: JSON) {
        guard row["kind"].string == "assistant_audio_replay", let id = row["audio_id"].string, Self.isHexID(id) else { return }
        let sequence = row["sequence"].int ?? -1
        switch row["phase"].string {
        case "chunk":
            if sequence == 0 { clips[id] = Clip() }
            guard var clip = clips[id], !clip.done, clip.next == sequence,
                  let data = row["data"].string.flatMap({ Data(base64Encoded: $0) }), data.count % 2 == 0 else {
                clips[id] = nil
                return
            }
            clip.data.append(data)
            clip.next += 1
            clips[id] = clip
        case "end":
            guard var clip = clips[id], !clip.done, clip.next == sequence, !clip.data.isEmpty else {
                clips[id] = nil
                return
            }
            clip.done = true
            clips[id] = clip
            clipOrder.append(id)
            readyClips.insert(id)
            trimClips()
        default:
            clips[id] = nil
        }
    }

    private func trimClips() {
        var total = clipOrder.reduce(0) { $0 + (clips[$1]?.data.count ?? 0) }
        while clipOrder.count > 200 || total > 32 << 20 {
            let id = clipOrder.removeFirst()
            total -= clips[id]?.data.count ?? 0
            clips[id] = nil
            readyClips.remove(id)
        }
    }

    func toggleAudio(_ id: String) {
        if playingAudioID == id { stopAudio(); return }
        stopAudio()
        guard let clip = clips[id], clip.done else { return }
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
            try AVAudioSession.sharedInstance().setActive(true)
            let player = try AVAudioPlayer(data: Self.wav(pcm: clip.data, rate: 24000))
            let delegate = PlayerDelegate { [weak self] in
                Task { @MainActor in if self?.playingAudioID == id { self?.stopAudio() } }
            }
            player.delegate = delegate
            player.play()
            self.player = player
            playerDelegate = delegate
            playingAudioID = id
        } catch {
            self.error = "Cannot play the reply: \(error.localizedDescription)"
        }
    }

    func stopAudio() {
        player?.stop()
        player = nil
        playerDelegate = nil
        playingAudioID = nil
    }

    nonisolated static func wav(pcm: Data, rate: Int) -> Data {
        var d = Data(capacity: 44 + pcm.count)
        func u32(_ v: Int) { withUnsafeBytes(of: UInt32(v).littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: Int) { withUnsafeBytes(of: UInt16(v).littleEndian) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("RIFF".utf8)); u32(36 + pcm.count)
        d.append(contentsOf: Array("WAVEfmt ".utf8)); u32(16); u16(1); u16(1); u32(rate); u32(rate * 2); u16(2); u16(16)
        d.append(contentsOf: Array("data".utf8)); u32(pcm.count)
        d.append(pcm)
        return d
    }

    // MARK: - Commands

    private func command(_ path: String, _ body: JSON = [:], label: String, timeout: TimeInterval = 30) async {
        guard let client, busy == nil else { return }
        busy = label
        defer { busy = nil }
        do {
            let reply = try await client.post("/api/ai/" + path, body, timeout: timeout)
            if reply["running"].exists { accept(status: reply) }
            error = nil
        } catch {
            self.error = error.localizedDescription
            try? await loadStatus()
        }
    }

    func start() async {
        await command("start", label: "start", timeout: 45)
        detach()
        activate()
    }

    func stop() async { await command("stop", label: "stop", timeout: 45) }
    func setSpeech(_ enabled: Bool) async { await command("speech", ["enabled": .bool(enabled)], label: "speech") }
    func setMuted(_ muted: Bool) async { await command("audio", ["muted": .bool(muted)], label: "audio") }
    func commit() async { await command("commit", label: "commit") }
    func selectVoice(_ id: String) async { await command("voice", ["voice_id": .string(id)], label: "voice") }

    func setCameraAlwaysOn(_ on: Bool) async {
        if running {
            await command("camera-mode", ["enabled": .bool(on)], label: "camera", timeout: 45)
        } else {
            await command("configure", ["vision_enabled": .bool(on)], label: "camera")
        }
    }

    func ask(_ question: String) async {
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        await command("vision", ["question": .string(q.isEmpty ? "What is in front of you?" : String(q.prefix(300)))], label: "vision")
    }

    /// Saves AI settings; only the fields given are sent, and only while the session is stopped.
    func configure(apiKey: String?, persona: String?, visionKey: String?, visionModel: String?) async -> Bool {
        var body: [String: JSON] = [:]
        if let apiKey, !apiKey.trimmingCharacters(in: .whitespaces).isEmpty { body["api_key"] = .string(apiKey.trimmingCharacters(in: .whitespaces)) }
        if let persona { body["persona"] = .string(persona) }
        if let visionKey, !visionKey.isEmpty { body["vision_api_key"] = .string(visionKey.trimmingCharacters(in: .whitespaces)) }
        if let visionModel { body["vision_model"] = .string(visionModel) }
        guard !body.isEmpty else { return true }
        await command("configure", .object(body), label: "configure")
        return error == nil
    }
}

private nonisolated final class PlayerDelegate: NSObject, AVAudioPlayerDelegate, @unchecked Sendable {
    let finished: @Sendable () -> Void
    init(finished: @escaping @Sendable () -> Void) { self.finished = finished }
    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) { finished() }
}
