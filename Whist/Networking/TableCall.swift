import AVFoundation
import Combine
import WebRTC

@MainActor
final class TableCall: ObservableObject {
    @Published private(set) var isJoined = false
    @Published private(set) var cameraEnabled = false
    @Published private(set) var microphoneEnabled = false
    @Published private(set) var sharedAudioWith: PlayerId?
    @Published private(set) var cameraID = ""
    @Published private(set) var cameras: [AVCaptureDevice] = []
    @Published private(set) var notice: String?
    @Published private(set) var activeSpeakers: Set<PlayerId> = []

    private(set) var localVideo: RTCVideoTrack?
    private var identity: PlayerId?
    private var session: UUID?
    private var remotes: [PlayerId: TableCallPresence] = [:]
    private var lastPresence: [PlayerId: Date] = [:]
    private var peers: [PlayerId: TableCallPeer] = [:]
    private var retryAfter: [PlayerId: Date] = [:]
    private var heartbeat: Task<Void, Never>?
    private var cameraOperation: Task<Void, Never>?
    private var microphoneRequest: UUID?
    private weak var transport: P2PConnectionManager?

    private lazy var factory: RTCPeerConnectionFactory = {
        RTCInitializeSSL()
        return RTCPeerConnectionFactory(encoderFactory: RTCDefaultVideoEncoderFactory(),
                                        decoderFactory: RTCDefaultVideoDecoderFactory())
    }()
    private lazy var videoSource = factory.videoSource()
    private lazy var camera = TableCamera(source: videoSource)
    private lazy var localAudio: RTCAudioTrack = {
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: [
            "googEchoCancellation": "true",
            "googNoiseSuppression": "true",
            "googAutoGainControl": "true"
        ])
        return factory.audioTrack(with: factory.audioSource(with: constraints), trackId: "whist-microphone")
    }()

    var systemMicrophoneName: String {
        AVCaptureDevice.default(for: .audio)?.localizedName ?? "Microphone du système"
    }

    var audioHosts: [PlayerId] {
        remotes.keys.filter { id in
            guard let remote = remotes[id] else { return false }
            return remote.microphone && remote.sharedAudioWith == nil && peers[id]?.connected == true
        }.sorted { $0.rawValue < $1.rawValue }
    }

    func configure(identity: PlayerId, connectionManager: P2PConnectionManager) {
        guard self.identity != identity else { return }
        leave()
        self.identity = identity
        transport = connectionManager
        connectionManager.onTableCallMessage = { [weak self] peer, data in
            self?.receive(data, from: peer)
        }
        refreshDevices()
    }

    func refreshDevices() {
        cameras = RTCCameraVideoCapturer.captureDevices()
        if !cameras.contains(where: { $0.uniqueID == cameraID }) {
            let newID = cameras.first(where: { $0.uniqueID == AVCaptureDevice.default(for: .video)?.uniqueID })?.uniqueID
                ?? cameras.first?.uniqueID ?? ""
            selectCamera(newID)
        }
        objectWillChange.send() // The system microphone can change while Réglages is open.
    }

    func join() {
        guard !isJoined, identity != nil else { return }
        session = UUID()
        isJoined = true
        notice = nil
        sendPresence()
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(2))
                } catch { break }
                guard let self else { break }
                tick()
            }
        }
    }

    func leave() {
        let wasJoined = isJoined
        isJoined = false
        if wasJoined, let identity {
            for id in PlayerId.allCases where id != identity {
                _ = send(.presence(nil), to: id)
            }
        }
        session = nil
        heartbeat?.cancel()
        heartbeat = nil
        for peer in peers.values { peer.close() }
        peers.removeAll()
        remotes.removeAll()
        retryAfter.removeAll()
        lastPresence.removeAll()
        activeSpeakers = []
        sharedAudioWith = nil
        microphoneEnabled = false
        microphoneRequest = nil
        cameraEnabled = false
        localVideo?.isEnabled = false
        if cameraOperation != nil { updateCapture() }
        notice = nil
    }

    func toggleCamera() {
        cameraEnabled.toggle()
        localVideo?.isEnabled = false
        notice = nil
        sendPresence()
        updateCapture()
    }

    func selectCamera(_ id: String) {
        guard cameraID != id else { return }
        cameraID = id
        if cameraEnabled {
            localVideo?.isEnabled = false
            sendPresence()
            updateCapture()
        }
    }

    func toggleMicrophone() {
        guard sharedAudioWith == nil, microphoneRequest == nil else { return }
        if microphoneEnabled {
            microphoneEnabled = false
            updateAudio()
            return
        }
        let request = UUID()
        microphoneRequest = request
        Task {
            let granted = await Self.authorize(.audio)
            guard microphoneRequest == request else { return }
            microphoneRequest = nil
            guard granted else {
                notice = "Autorisez le microphone dans Réglages Système."
                return
            }
            microphoneEnabled = true
            notice = nil
            updateAudio()
        }
    }

    func useSharedAudio(from host: PlayerId?) {
        guard host == nil || audioHosts.contains(where: { $0 == host }) else { return }
        sharedAudioWith = host
        if host != nil {
            microphoneEnabled = false
            microphoneRequest = nil
        }
        updateAudio()
    }

    func video(for id: PlayerId, local: Bool) -> RTCVideoTrack? {
        if local { return localVideo?.isEnabled == true ? localVideo : nil }
        guard isJoined, remotes[id]?.camera == true, let peer = peers[id], peer.connected else { return nil }
        return peer.video
    }

    func diagnosticSample(for id: PlayerId) async -> CallPeerDiagnosticSample {
        let presence = remotes[id]
        let peer = peers[id]
        let state = peer?.connection.connectionState
        let playback = peer?.playbackEnabled
        let videoAvailable = video(for: id, local: false) != nil
        let stats: CallMediaStatistics?
        if let peer {
            stats = await withCheckedContinuation { continuation in
                peer.connection.statistics { report in
                    continuation.resume(returning: CallMediaStatistics(report))
                }
            }
        } else {
            stats = nil
        }
        return CallPeerDiagnosticSample(
            attempt: peer?.attempt, state: state, remotePresence: presence,
            retryScheduled: peers[id] == nil && retryAfter[id] != nil,
            playbackEnabled: playback, videoAvailable: videoAvailable, statistics: stats)
    }

    private static func authorize(_ type: AVMediaType) async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: type) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: type)
        default: return false
        }
    }

    private func videoTrack() -> RTCVideoTrack {
        if let localVideo { return localVideo }
        let track = factory.videoTrack(with: videoSource, trackId: "whist-camera")
        track.isEnabled = false
        localVideo = track
        return track
    }

    private func updateCapture() {
        let previous = cameraOperation
        previous?.cancel()
        cameraOperation = Task {
            // Stop and start are asynchronous and must be serialized on device
            // changes, including a quick mute during the permission prompt.
            await previous?.value
            guard !Task.isCancelled else { return }
            await camera.stopCapture()
            guard cameraEnabled, !Task.isCancelled else { return }
            guard await Self.authorize(.video) else {
                guard !Task.isCancelled else { return }
                cameraFailed("Autorisez la caméra dans Réglages Système.")
                return
            }
            guard !Task.isCancelled else { return }
            guard cameras.contains(where: { $0.uniqueID == cameraID && $0.isConnected }) else {
                cameraFailed("La caméra sélectionnée n’est plus connectée.")
                return
            }
            do {
                try await camera.startCapture(deviceID: cameraID)
                guard !Task.isCancelled else { return }
                videoTrack().isEnabled = true
                objectWillChange.send()
                sendPresence()
            } catch {
                guard !Task.isCancelled else { return }
                logger.log("Table camera could not start: \(error)")
                cameraFailed("Impossible d’ouvrir la caméra.")
            }
        }
    }

    private func cameraFailed(_ message: String) {
        cameraEnabled = false
        notice = message
        sendPresence()
    }

    private func updateAudio() {
        for (id, peer) in peers { updateAudio(for: peer, id: id) }
        sendPresence()
    }

    private func updateAudio(for peer: TableCallPeer, id: PlayerId) {
        let play = sharedAudioWith == nil && remotes[id]?.sharedAudioWith != identity
        peer.setAudio(track: play && microphoneEnabled ? localAudio : nil, playback: play)
    }

    private func sendPresence(to target: PlayerId? = nil) {
        guard let identity else { return }
        let state = session.map {
            TableCallPresence(session: $0, camera: localVideo?.isEnabled == true,
                              microphone: microphoneEnabled && sharedAudioWith == nil, sharedAudioWith: sharedAudioWith)
        }
        for id in PlayerId.allCases where id != identity && (target == nil || target == id) {
            _ = send(.presence(state), to: id)
        }
    }

    private func send(_ payload: TableCallSignal.Payload, to id: PlayerId) -> Bool {
        guard let data = try? JSONEncoder().encode(TableCallSignal(sender: session, recipient: remotes[id]?.session, payload: payload))
        else { return false }
        return transport?.sendTableCallMessage(data, to: id) == true
    }

    private func receive(_ data: Data, from id: PlayerId) {
        guard isJoined, let identity, id != identity,
              let signal = try? JSONDecoder().decode(TableCallSignal.self, from: data), signal.version == 1 else { return }
        if case let .presence(state) = signal.payload {
            if let state {
                guard signal.sender == state.session else { return }
            } else {
                guard let active = remotes[id]?.session, signal.sender == active else { return }
            }
            updateRemote(state, id: id)
            return
        }
        guard signal.recipient == session, let remote = remotes[id], signal.sender == remote.session else { return }
        switch signal.payload {
        case let .offer(attempt, sdp):
            guard identity.rawValue > id.rawValue, peers[id]?.attempt != attempt,
                  let peer = makePeer(id, attempt: attempt) else { return }
            Task {
                do { try await peer.answer(sdp) } catch { fail(peer, id: id) }
            }
        case let .answer(attempt, sdp):
            guard identity.rawValue < id.rawValue, let peer = peers[id], peer.attempt == attempt else { return }
            Task {
                do { try await peer.acceptAnswer(sdp) } catch { fail(peer, id: id) }
            }
        case let .candidate(attempt, sdp, index, mid):
            guard let peer = peers[id], peer.attempt == attempt else { return }
            peer.addCandidate(RTCIceCandidate(sdp: sdp, sdpMLineIndex: index, sdpMid: mid))
        case .presence:
            break
        }
    }

    private func updateRemote(_ state: TableCallPresence?, id: PlayerId) {
        let previous = remotes[id]
        lastPresence[id] = state == nil ? nil : Date()
        guard previous != state else { return }
        let sessionChanged = previous?.session != state?.session
        if sessionChanged {
            peers.removeValue(forKey: id)?.close()
            retryAfter.removeValue(forKey: id)
            activeSpeakers.remove(id)
        }
        remotes[id] = state
        if let peer = peers[id] { updateAudio(for: peer, id: id) }
        objectWillChange.send()
        if state != nil {
            if sessionChanged { sendPresence(to: id) }
            maybeOffer(to: id)
        }
    }

    private func makePeer(_ id: PlayerId, attempt: UUID) -> TableCallPeer? {
        guard let peer = TableCallPeer(attempt: attempt, factory: factory, audio: localAudio, video: videoTrack()) else {
            return nil
        }
        peers.removeValue(forKey: id)?.close()
        peers[id] = peer
        updateAudio(for: peer, id: id)
        peer.onSignal = { [weak self] payload in self?.send(payload, to: id) == true }
        peer.onChange = { [weak self] in self?.objectWillChange.send() }
        peer.onFailure = { [weak self, weak peer] in
            if let peer { self?.fail(peer, id: id) }
        }
        return peer
    }

    private func maybeOffer(to id: PlayerId) {
        guard let identity, identity.rawValue < id.rawValue, remotes[id] != nil, peers[id] == nil,
              (retryAfter[id] ?? .distantPast) <= Date(), let peer = makePeer(id, attempt: UUID()) else { return }
        Task {
            do { try await peer.offer() } catch { fail(peer, id: id) }
        }
    }

    private func fail(_ peer: TableCallPeer, id: PlayerId) {
        guard peers[id] === peer else { return }
        peers.removeValue(forKey: id)?.close()
        retryAfter[id] = Date().addingTimeInterval(10)
        activeSpeakers.remove(id)
        objectWillChange.send()
    }

    var status: String? {
        if let notice { return notice }
        if let host = sharedAudioWith, !audioHosts.contains(host) {
            return "L’audio de \(host.displayName) est indisponible."
        }
        if retryAfter.keys.contains(where: { peers[$0]?.connected != true }) {
            return "Une connexion à l’appel a été interrompue. Nouvelle tentative…"
        }
        if isJoined && remotes.isEmpty { return "En attente des autres joueurs dans l’appel…" }
        let connecting = remotes.keys.filter { peers[$0]?.connected != true }.sorted { $0.rawValue < $1.rawValue }
        if !connecting.isEmpty {
            return "Connexion à l’appel avec \(connecting.map(\.displayName).joined(separator: ", "))…"
        }
        return nil
    }

    private func tick() {
        sendPresence()
        let now = Date()
        for id in Array(remotes.keys) {
            if peers[id]?.connected != true, let seen = lastPresence[id], now.timeIntervalSince(seen) > 16 {
                updateRemote(nil, id: id)
                continue
            }
            if let peer = peers[id] {
                peer.flushLocalCandidates()
                if peer.connected {
                    updateSpeaking(peer, id: id)
                } else if let unavailable = peer.unavailableSince, now.timeIntervalSince(unavailable) > 25 {
                    fail(peer, id: id)
                }
            }
            maybeOffer(to: id)
        }
    }

    private func updateSpeaking(_ peer: TableCallPeer, id: PlayerId) {
        peer.connection.statistics { [weak self, weak peer] report in
            let speaking = report.statistics.values.contains { stat in
                let level = (stat.values["audioLevel"] as? NSNumber)?.doubleValue ?? 0
                return stat.type == "inbound-rtp" && level > 0.03
            }
            Task { @MainActor in
                guard let self, let peer, self.peers[id] === peer else { return }
                if speaking != self.activeSpeakers.contains(id) {
                    if speaking { self.activeSpeakers.insert(id) } else { self.activeSpeakers.remove(id) }
                }
            }
        }
    }
}
