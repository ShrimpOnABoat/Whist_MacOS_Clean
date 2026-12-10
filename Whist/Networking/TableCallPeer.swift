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

/// Owns one media-only connection. Signaling travels over the game's data channel.
@MainActor
final class TableCallPeer: NSObject {
    let attempt: UUID
    private(set) var unavailableSince: Date? = Date()
    private(set) var connection: RTCPeerConnection!
    private var microphoneSender: RTCRtpSender?
    private var pendingLocalCandidates: [RTCIceCandidate] = []
    private var pendingRemoteCandidates: [RTCIceCandidate] = []
    private var localDescriptionSent = false
    private var remoteDescriptionSet = false
    private(set) var playbackEnabled = true
    private var closed = false

    var onSignal: ((TableCallSignal.Payload) -> Bool)?
    var onChange: (() -> Void)?
    var onFailure: (() -> Void)?

    var connected: Bool { connection.connectionState == .connected }
    var video: RTCVideoTrack? {
        connection.receivers.lazy.compactMap { $0.track as? RTCVideoTrack }.first
    }

    init?(attempt: UUID, factory: RTCPeerConnectionFactory, audio: RTCAudioTrack, video: RTCVideoTrack) {
        self.attempt = attempt
        super.init()
        guard let connection = factory.peerConnection(
            with: P2PConnectionManager.makeRTCConfiguration(),
            constraints: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil),
            delegate: self
        ) else { return nil }
        self.connection = connection

        // WebRTC can match senders created by addTrack to an incoming offer.
        guard let microphoneSender = connection.add(audio, streamIds: ["whist-table"]),
              let videoSender = connection.add(video, streamIds: ["whist-table"]) else {
            connection.close()
            return nil
        }
        self.microphoneSender = microphoneSender
        // Reserve the audio section while muted without connecting the microphone.
        microphoneSender.track = nil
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
        flushLocalCandidates()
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

    func flushLocalCandidates() {
        guard localDescriptionSent, !closed else { return }
        while let candidate = pendingLocalCandidates.first {
            guard onSignal?(.candidate(attempt, candidate.sdp, candidate.sdpMLineIndex, candidate.sdpMid)) == true
            else { return }
            pendingLocalCandidates.removeFirst()
        }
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
            if connected {
                unavailableSince = nil
            } else if unavailableSince == nil {
                unavailableSince = Date()
            }
            if connection.connectionState == .failed { onFailure?() } else { onChange?() }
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
            pendingLocalCandidates.append(candidate)
            flushLocalCandidates()
        }
    }
}
