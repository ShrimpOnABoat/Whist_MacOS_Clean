import WebRTC

struct TableCallSignal: Codable {
    enum Payload: Codable {
        case presence(TableCallPresence?)
        case offer(UUID, String)
        case answer(UUID, String)
        case candidate(UUID, String, Int32, String?)
    }

    var version = 1
    var sender: UUID?
    var recipient: UUID?
    var payload: Payload

}

struct TableCallPresence: Codable, Equatable {
    let session: UUID
    var camera: Bool
    var microphone: Bool
    var sharedAudioWith: PlayerId?
}

/// Owns one media-only connection. Signaling travels over the game's data
/// channel, but media uses a separate connection with no TURN relay.
@MainActor
final class TableCallPeer: NSObject {
    let attempt: UUID
    let created = Date()
    private(set) var connection: RTCPeerConnection!
    private var microphoneSender: RTCRtpSender?
    private var pendingLocalCandidates: [RTCIceCandidate] = []
    private var pendingRemoteCandidates: [RTCIceCandidate] = []
    private var localDescriptionSent = false
    private var remoteDescriptionSet = false
    private var playbackEnabled = true
    private var closed = false

    var onSignal: ((TableCallSignal.Payload) -> Bool)?
    var onChange: (() -> Void)?
    var onFailure: (() -> Void)?

    var connected: Bool { connection.connectionState == .connected }
    var video: RTCVideoTrack? {
        connection.receivers.lazy.compactMap { $0.track as? RTCVideoTrack }.first
    }

    init?(attempt: UUID, factory: RTCPeerConnectionFactory, video: RTCVideoTrack) {
        self.attempt = attempt
        super.init()
        let configuration = RTCConfiguration()
        configuration.sdpSemantics = .unifiedPlan
        configuration.iceServers = [RTCIceServer(urlStrings: ["stun:stun.relay.metered.ca:80"])]
        guard let connection = factory.peerConnection(
            with: configuration,
            constraints: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil),
            delegate: self
        ) else { return nil }
        self.connection = connection

        // Reserve both media sections up front. Track toggles then need no new offer.
        let audio = connection.addTransceiver(of: .audio)
        microphoneSender = audio?.sender
        guard let videoSender = connection.add(video, streamIds: ["whist-table"]), microphoneSender != nil else {
            connection.close()
            return nil
        }
        let parameters = videoSender.parameters
        for encoding in parameters.encodings {
            encoding.maxBitrateBps = 300_000
        }
        videoSender.parameters = parameters
    }

    func offer() async throws {
        let description = try await connection.offer(for: constraints)
        try await publish(description)
    }

    func answer(_ sdp: String) async throws {
        try await accept(RTCSessionDescription(type: .offer, sdp: sdp))
        let description = try await connection.answer(for: constraints)
        try await publish(description)
    }

    func acceptAnswer(_ sdp: String) async throws {
        try await accept(RTCSessionDescription(type: .answer, sdp: sdp))
    }

    func addCandidate(_ candidate: RTCIceCandidate) {
        guard !closed else { return }
        if remoteDescriptionSet {
            connection.add(candidate) { _ in }
        } else if pendingRemoteCandidates.count < 64 {
            pendingRemoteCandidates.append(candidate)
        }
    }

    func setAudio(track: RTCAudioTrack?, playback: Bool) {
        if microphoneSender?.track?.trackId != track?.trackId {
            microphoneSender?.track = track
        }
        playbackEnabled = playback
        applyPlayback()
    }

    func close() {
        closed = true
        onChange = nil
        onFailure = nil
        onSignal = nil
        connection.close()
    }

    private var constraints: RTCMediaConstraints {
        RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
    }

    private func publish(_ description: RTCSessionDescription) async throws {
        guard !closed else { throw CancellationError() }
        try await connection.setLocalDescription(description)
        guard !closed, onSignal?(description.type == .offer
            ? .offer(attempt, description.sdp) : .answer(attempt, description.sdp)) == true else {
            throw CancellationError()
        }
        localDescriptionSent = true
        for candidate in pendingLocalCandidates { send(candidate) }
        pendingLocalCandidates.removeAll()
    }

    private func accept(_ description: RTCSessionDescription) async throws {
        guard !closed else { throw CancellationError() }
        try await connection.setRemoteDescription(description)
        guard !closed else { throw CancellationError() }
        remoteDescriptionSet = true
        for candidate in pendingRemoteCandidates { addCandidate(candidate) }
        pendingRemoteCandidates.removeAll()
        applyPlayback()
        onChange?()
    }

    private func send(_ candidate: RTCIceCandidate) {
        _ = onSignal?(.candidate(attempt, candidate.sdp, candidate.sdpMLineIndex, candidate.sdpMid))
    }

    private func applyPlayback() {
        for receiver in connection.receivers {
            if let track = receiver.track as? RTCAudioTrack {
                track.isEnabled = playbackEnabled
            }
        }
    }
}

extension TableCallPeer: RTCPeerConnectionDelegate {
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    nonisolated func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}

    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCPeerConnectionState) {
        Task { @MainActor in
            guard !closed else { return }
            if newState == .failed { onFailure?() } else { onChange?() }
        }
    }

    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didAdd receiver: RTCRtpReceiver, streams: [RTCMediaStream]) {
        Task { @MainActor in
            guard !closed else { return }
            applyPlayback()
            onChange?()
        }
    }

    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        Task { @MainActor in
            guard !closed else { return }
            if localDescriptionSent {
                send(candidate)
            } else {
                pendingLocalCandidates.append(candidate)
            }
        }
    }
}
