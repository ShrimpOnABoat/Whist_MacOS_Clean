import Foundation
import WebRTC

struct CallPeerDiagnosticSample {
    let attempt: UUID?
    let state: RTCPeerConnectionState?
    let remotePresence: TableCallPresence?
    let retryScheduled: Bool
    let playbackEnabled: Bool?
    let videoAvailable: Bool
    let statistics: CallMediaStatistics?
}

struct CallMediaStatistics {
    let route: String?
    let audioReceived: Int64?
    let audioSent: Int64?
    let videoReceived: Int64?
    let videoSent: Int64?
    let videoDecoded: Int64?

    init(_ report: RTCStatisticsReport) {
        let statistics = report.statistics
        route = report.selectedICERoute

        func counter(_ key: String, direction: String, media: String) -> Int64? {
            let values = statistics.values.compactMap { stat -> Int64? in
                guard stat.type == direction,
                      (stat.values["kind"] ?? stat.values["mediaType"]) as? String == media else { return nil }
                return (stat.values[key] as? NSNumber)?.int64Value
            }
            return values.isEmpty ? nil : values.reduce(0, +)
        }

        audioReceived = counter("packetsReceived", direction: "inbound-rtp", media: "audio")
        audioSent = counter("packetsSent", direction: "outbound-rtp", media: "audio")
        videoReceived = counter("packetsReceived", direction: "inbound-rtp", media: "video")
        videoSent = counter("packetsSent", direction: "outbound-rtp", media: "video")
        videoDecoded = counter("framesDecoded", direction: "inbound-rtp", media: "video")
    }
}

private extension RTCStatisticsReport {
    var selectedICERoute: String? {
        let selectedPair = statistics.values.lazy.compactMap { stat -> RTCStatistics? in
            guard stat.type == "transport", let id = stat.values["selectedCandidatePairId"] as? String else { return nil }
            return self.statistics[id]
        }.first
        guard let pair = selectedPair,
              let local = pair.values["localCandidateId"] as? String,
              let remote = pair.values["remoteCandidateId"] as? String,
              let localType = statistics[local]?.values["candidateType"] as? String,
              let remoteType = statistics[remote]?.values["candidateType"] as? String,
              ["host", "srflx", "prflx", "relay"].contains(localType),
              ["host", "srflx", "prflx", "relay"].contains(remoteType) else { return nil }
        let name = localType == "relay" || remoteType == "relay" ? "relais TURN" : "directe"
        return "\(name) (\(localType) → \(remoteType))"
    }
}

@MainActor
enum NetworkDiagnostic {
    static func collect(game: GameManager, call: TableCall) async throws -> String {
        let timestamp = Date().ISO8601Format()
        let bundle = Bundle.main
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        let local = PlayerId(rawValue: game.preferences.playerId)
        let peers = local.map { player in PlayerId.allCases.filter { $0 != player } } ?? []

        let wasInCall = call.isJoined
        let clock = ContinuousClock()
        let start = clock.now
        var initialSamples: [PlayerId: CallPeerDiagnosticSample] = [:]
        if wasInCall {
            for id in peers {
                initialSamples[id] = await call.diagnosticSample(for: id)
            }
            try await Task.sleep(for: .seconds(2))
        }

        let presence = PresenceManager.shared
        var lines = [
            "Diagnostic Whist — \(timestamp)",
            "Joueur : \(local?.displayName ?? "non sélectionné")",
            "Version : \(version) (\(build)) · \(ProcessInfo.processInfo.operatingSystemVersionString)",
            "",
            "Partie",
            "Phase : \(game.gameState.currentPhase) · Manche : \(game.gameState.round) · Pli : \(game.gameState.currentTrick)",
            "Début de partie (action) : \(game.currentGameStartSequence.map(String.init) ?? "inconnu")",
            "Dernière action appliquée : \(game.lastAppliedSequence) · Prochaine séquence attendue : \(game.nextMissingActionSequence)",
            "Dernière action annoncée par Firestore : \(game.latestServerActionSequence) · Écoute active : \(yesNo(game.actionSequenceObservation != nil))",
            "Actions reçues en attente : \(game.buffered.count + game.pendingActions.filter { $0.type.isDurableOrdered }.count)"
                + " · Actions en cours d’enregistrement : \(game.localActionCommitsInFlight)",
            "Actions manquantes détectées : \(yesNo(game.needsActionCatchUp)) · Rattrapage : \(yesNo(game.catchUpInProgress))"
                + " · Restauration : \(yesNo(game.isRestoring))",
            "Présence Firebase : connexion \(yesNo(presence.isConnectedToServer)) · statut en ligne publié \(yesNo(presence.publishedOnline))",
            "",
            "Appel local : \(yesNo(call.isJoined)) · Microphone : \(yesNo(call.microphoneEnabled))"
                + " · Caméra demandée : \(yesNo(call.cameraEnabled)) · Vidéo locale prête : \(yesNo(call.localVideo?.isEnabled == true))"
        ]
        if let notice = call.notice { lines.append(notice) }
        if let host = call.sharedAudioWith {
            lines.append("Audio partagé par \(host.displayName)")
        }
        if wasInCall {
            let duration = start.duration(to: clock.now).components
            let seconds = Double(duration.seconds) + Double(duration.attoseconds) / 1e18
            lines.append("Fenêtre de mesure des paquets : environ \(String(format: "%.1f", seconds)) s")
        }

        for id in peers {
            try Task.checkCancellation()
            let player = game.gameState.getPlayer(by: id)
            let channels = game.connectionManager.dataChannelStatus(with: id)
            let connection = game.connectionManager.gameConnection(for: id)
            lines += [
                "",
                "Avec \(id.displayName)",
                "Présence en ligne : \(yesNo(player.firebasePresenceOnline)) · Jeu : \(player.connectionPhase.rawValue)",
                "Canaux de jeu entrée / sortie : \(channelState(channels.incoming)) / \(channelState(channels.outgoing))",
                "Nouvelle tentative de jeu prévue : \(yesNo(game.p2pReconnectTasks[id] != nil))"
            ]
            if let connection {
                lines += await gameTransportLines(connection)
            }
            let sample = await call.diagnosticSample(for: id)
            lines.append("Appel : \(callState(sample.state)) · Présence dans l’appel : \(yesNo(sample.remotePresence != nil))"
                         + " · Nouvelle tentative d’appel prévue : \(yesNo(sample.retryScheduled))")
            if let remote = sample.remotePresence {
                lines.append("Microphone distant annoncé : \(yesNo(remote.microphone)) · Caméra distante annoncée : \(yesNo(remote.camera))")
                if let host = remote.sharedAudioWith {
                    lines.append("Audio distant partagé par \(host.displayName)")
                }
            }
            guard let stats = sample.statistics else { continue }
            let before = initialSamples[id]
            let previous = before?.attempt == sample.attempt ? before?.statistics : nil
            lines += [
                "Route audio/vidéo : \(stats.route ?? "indéterminée")",
                "Lecture audio autorisée : \(yesNo(sample.playbackEnabled == true)) · Vidéo disponible à l’écran : \(yesNo(sample.videoAvailable))",
                "Paquets audio reçus / envoyés : \(count(stats.audioReceived, since: previous?.audioReceived)) / \(count(stats.audioSent, since: previous?.audioSent))",
                "Paquets vidéo reçus / envoyés : \(count(stats.videoReceived, since: previous?.videoReceived)) / \(count(stats.videoSent, since: previous?.videoSent))",
                "Images vidéo décodées : \(count(stats.videoDecoded, since: previous?.videoDecoded))"
            ]
            if let before, before.attempt != sample.attempt {
                lines.append("La connexion de l’appel a changé pendant la mesure.")
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func gameTransportLines(_ connection: RTCPeerConnection) async -> [String] {
        let ice = iceState(connection.iceConnectionState)
        let transport = callState(connection.connectionState)
        let relayOnly = connection.configuration.iceTransportPolicy == .relay
        let gatheringDone = connection.iceGatheringState == .complete
        let report = await withCheckedContinuation { continuation in
            connection.statistics { continuation.resume(returning: $0) }
        }
        let relays = report.statistics.values.filter { $0.values["candidateType"] as? String == "relay" }
        let localRelays = relays.filter { $0.type == "local-candidate" }.count
        let remoteRelays = relays.filter { $0.type == "remote-candidate" }.count
        return [
            "Transport de jeu : \(transport) · ICE : \(ice) · Relais uniquement : \(yesNo(relayOnly))",
            "Route de jeu : \(report.selectedICERoute ?? "indéterminée") · Collecte ICE terminée : \(yesNo(gatheringDone))"
                + " · Candidats TURN locaux / distants : \(localRelays) / \(remoteRelays)"
        ]
    }

    private static func count(_ value: Int64?, since previous: Int64?) -> String {
        guard let value else { return "indisponible" }
        if let previous, value >= previous { return "+\(value - previous) (total \(value))" }
        return "\(value) (total)"
    }

    private static func yesNo(_ value: Bool) -> String { value ? "oui" : "non" }

    private static func channelState(_ state: RTCDataChannelState?) -> String {
        switch state {
        case .open: return "ouvert"
        case .connecting: return "en cours"
        case .closing: return "fermeture"
        case .closed: return "fermé"
        case nil: return "absent"
        @unknown default: return "indéterminé"
        }
    }

    private static func iceState(_ state: RTCIceConnectionState) -> String {
        switch state {
        case .new: return "initialisation"
        case .checking: return "vérification"
        case .connected, .completed: return "connecté"
        case .disconnected: return "interrompu"
        case .failed: return "échec"
        case .closed: return "fermé"
        case .count: return "indéterminé"
        @unknown default: return "indéterminé"
        }
    }

    private static func callState(_ state: RTCPeerConnectionState?) -> String {
        switch state {
        case .connected: return "connecté"
        case .new, .connecting: return "en cours"
        case .disconnected: return "interrompu"
        case .failed: return "échec"
        case .closed: return "fermé"
        case nil: return "aucune connexion"
        @unknown default: return "indéterminé"
        }
    }
}
