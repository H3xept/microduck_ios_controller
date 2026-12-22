import Foundation
import Observation
import WebRTC

/// Receive-only video from the robot's head camera.
///
/// The robot's media service (mediad) speaks the GStreamer webrtcsink signalling protocol.
/// The phone console relays it at `GET /api/mobile/camera/signal` (a WebSocket). The sequence:
/// welcome → list → startSession(producer) → sessionStarted → the robot sends an SDP offer and
/// ICE candidates → the phone answers. Media then flows peer to peer over the LAN (no STUN).
@MainActor @Observable
final class CameraSession {
    enum Phase: Equatable {
        case idle
        case connecting(String)
        case live
        case failed(String)
    }

    private(set) var phase: Phase = .idle
    private(set) var track: RTCVideoTrack?
    private(set) var fps: Double?
    private(set) var megabitsPerSecond: Double?

    private static let factory: RTCPeerConnectionFactory = {
        RTCInitializeSSL()
        return RTCPeerConnectionFactory(encoderFactory: RTCDefaultVideoEncoderFactory(),
                                        decoderFactory: RTCDefaultVideoDecoderFactory())
    }()

    private var generation = 0
    private var socket: URLSessionWebSocketTask?
    private var peer: RTCPeerConnection?
    private var observer: PeerObserver?
    private var sessionID: String?
    private var sessionRequested = false
    private var pendingICE: [RTCIceCandidate] = []
    private var deadline: Task<Void, Never>?
    private var statsTask: Task<Void, Never>?
    private var previousStats: (at: Double, bytes: Double, frames: Double)?

    var isActive: Bool {
        switch phase {
        case .connecting, .live: true
        default: false
        }
    }

    func connect(using client: RobotClient) {
        disconnect(report: false)
        let generation = self.generation
        phase = .connecting("Connecting to the camera…")
        let socket = client.webSocket(path: "/api/mobile/camera/signal")
        self.socket = socket
        socket.resume()
        deadline = Task { [weak self] in
            try? await Task.sleep(for: .seconds(20))
            guard let self, !Task.isCancelled, generation == self.generation, self.phase != .live else { return }
            self.fail(self.sessionID == nil
                ? "The camera service did not answer. Check that mediad is running."
                : "Video setup timed out. Check the Wi-Fi link to the robot.")
        }
        Task { [weak self] in
            while true {
                let message: URLSessionWebSocketTask.Message
                do {
                    message = try await socket.receive()
                } catch {
                    guard let self, generation == self.generation else { return }
                    self.fail(self.sessionID == nil
                        ? "Cannot open the camera link. Check that the robot console is up to date and mediad is running."
                        : "The camera link closed.")
                    return
                }
                guard let self, generation == self.generation else { return }
                let text: String? = switch message {
                case .string(let s): s
                case .data(let d): String(data: d, encoding: .utf8)
                @unknown default: nil
                }
                guard let text, let json = try? JSON(parsing: Data(text.utf8)) else { continue }
                await self.handle(json, generation: generation)
            }
        }
    }

    func disconnect() { disconnect(report: true) }

    private func disconnect(report: Bool) {
        generation += 1
        deadline?.cancel()
        statsTask?.cancel()
        if let sessionID { send(["type": "endSession", "sessionId": .string(sessionID)]) }
        if let track { track.isEnabled = false }
        peer?.close()
        peer = nil
        observer = nil
        socket?.cancel(with: .normalClosure, reason: nil)
        socket = nil
        track = nil
        sessionID = nil
        sessionRequested = false
        pendingICE = []
        previousStats = nil
        fps = nil
        megabitsPerSecond = nil
        if report { phase = .idle }
    }

    private func fail(_ message: String) {
        disconnect(report: false)
        phase = .failed(message)
    }

    private func send(_ message: JSON) {
        guard let socket, let data = try? message.encoded(), let text = String(data: data, encoding: .utf8) else { return }
        socket.send(.string(text)) { _ in }
    }

    private func handle(_ msg: JSON, generation: Int) async {
        switch msg["type"].string {
        case "welcome":
            send(["type": "list"])
        case "list":
            guard !sessionRequested, sessionID == nil else { return }
            guard let producer = msg["producers"][0]["id"].string else {
                // A freshly started mediad greets before its encoder is ready. Ask again shortly.
                phase = .connecting("The camera is starting…")
                try? await Task.sleep(for: .milliseconds(250))
                if generation == self.generation, !sessionRequested { send(["type": "list"]) }
                return
            }
            sessionRequested = true
            send(["type": "startSession", "peerId": .string(producer)])
        case "sessionStarted":
            guard let id = msg["sessionId"].string else { return }
            sessionID = id
            startPeer(generation: generation)
        case "peer":
            guard let peer, msg["sessionId"].string == sessionID else { return }
            if let sdp = msg["sdp"]["sdp"].string, let kind = msg["sdp"]["type"].string {
                await applyRemote(sdp: sdp, type: kind, on: peer, generation: generation)
            } else if let candidate = msg["ice"]["candidate"].string {
                let ice = RTCIceCandidate(sdp: candidate, sdpMLineIndex: Int32(msg["ice"]["sdpMLineIndex"].int ?? 0),
                                          sdpMid: msg["ice"]["sdpMid"].string)
                if peer.remoteDescription != nil { try? await peer.add(ice) } else { pendingICE.append(ice) }
            }
        case "error":
            fail(msg["details"].text.map { "Camera service error: \($0)" } ?? "The camera service reported an error.")
        case "endSession":
            fail("The robot ended the video session.")
        default:
            break
        }
    }

    private func startPeer(generation: Int) {
        let config = RTCConfiguration()
        config.iceServers = []
        config.sdpSemantics = .unifiedPlan
        let observer = PeerObserver()
        observer.onCandidate = { [weak self] candidate in
            let sdp = candidate.sdp
            let index = Double(candidate.sdpMLineIndex)
            Task { @MainActor in
                guard let self, generation == self.generation, let id = self.sessionID else { return }
                self.send(["type": "peer", "sessionId": .string(id),
                           "ice": ["candidate": .string(sdp), "sdpMLineIndex": .number(index)]])
            }
        }
        observer.onTrack = { [weak self] track in
            // WebRTC tracks are thread-safe Objective-C objects; hand this one to the main actor.
            nonisolated(unsafe) let track = track
            Task { @MainActor in
                guard let self, generation == self.generation else { return }
                self.track = track
            }
        }
        observer.onState = { [weak self] state in
            Task { @MainActor in
                guard let self, generation == self.generation else { return }
                switch state {
                case .connected:
                    self.deadline?.cancel()
                    self.phase = .live
                case .failed, .disconnected:
                    self.fail("The video link dropped. Check the network and reconnect.")
                default: break
                }
            }
        }
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        guard let peer = Self.factory.peerConnection(with: config, constraints: constraints, delegate: observer) else {
            fail("The phone could not create a video connection.")
            return
        }
        self.peer = peer
        self.observer = observer
        phase = .connecting("Negotiating video…")
        statsTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, generation == self.generation else { return }
                await self.sampleStats()
            }
        }
    }

    private func applyRemote(sdp: String, type: String, on peer: RTCPeerConnection, generation: Int) async {
        do {
            let kind: RTCSdpType = type == "offer" ? .offer : type == "answer" ? .answer : .prAnswer
            try await peer.setRemoteDescription(RTCSessionDescription(type: kind, sdp: sdp))
            guard generation == self.generation else { return }
            let pending = pendingICE
            pendingICE = []
            for ice in pending { try? await peer.add(ice) }
            guard kind == .offer else { return }
            let constraints = RTCMediaConstraints(mandatoryConstraints: ["OfferToReceiveVideo": "true"], optionalConstraints: nil)
            let answer = try await peer.answer(for: constraints)
            guard generation == self.generation else { return }
            try await peer.setLocalDescription(answer)
            guard generation == self.generation, let id = sessionID else { return }
            send(["type": "peer", "sessionId": .string(id), "sdp": ["type": "answer", "sdp": .string(answer.sdp)]])
        } catch {
            guard generation == self.generation else { return }
            fail("Video negotiation failed: \(error.localizedDescription)")
        }
    }

    private func sampleStats() async {
        guard let peer else { return }
        let report = await peer.statistics()
        for stats in report.statistics.values where stats.type == "inbound-rtp" {
            guard (stats.values["kind"] as? String) == "video" else { continue }
            let bytes = (stats.values["bytesReceived"] as? NSNumber)?.doubleValue ?? 0
            let frames = (stats.values["framesDecoded"] as? NSNumber)?.doubleValue ?? 0
            let at = stats.timestamp_us / 1_000_000
            if let fps = (stats.values["framesPerSecond"] as? NSNumber)?.doubleValue {
                self.fps = fps
            } else if let previous = previousStats, at > previous.at {
                fps = (frames - previous.frames) / (at - previous.at)
            }
            if let previous = previousStats, at > previous.at {
                megabitsPerSecond = (bytes - previous.bytes) * 8 / (at - previous.at) / 1e6
            }
            previousStats = (at, bytes, frames)
        }
    }
}

/// WebRTC calls its delegate on its own signalling thread; this forwards what the session needs.
private nonisolated final class PeerObserver: NSObject, RTCPeerConnectionDelegate, @unchecked Sendable {
    var onCandidate: (@Sendable (RTCIceCandidate) -> Void)?
    var onTrack: (@Sendable (RTCVideoTrack) -> Void)?
    var onState: (@Sendable (RTCPeerConnectionState) -> Void)?

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {
        if let track = stream.videoTracks.first { onTrack?(track) }
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        onCandidate?(candidate)
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCPeerConnectionState) {
        onState?(newState)
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd rtpReceiver: RTCRtpReceiver, streams mediaStreams: [RTCMediaStream]) {
        if let track = rtpReceiver.track as? RTCVideoTrack { onTrack?(track) }
    }
}
