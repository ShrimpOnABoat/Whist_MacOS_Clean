//
//  GM+P2P.swift
//  Whist
//
//  Created by Tony Buffard on 2025-05-24.
//

import Foundation
import SwiftUI
import WebRTC
import FirebaseFirestore
import FirebaseAuth

extension GameManager {
    private func shouldOffer(from localPlayerId: PlayerId, to peerId: PlayerId) -> Bool {
        switch localPlayerId {
        case .dd:
            return peerId == .gg
        case .gg:
            return peerId == .toto
        case .toto:
            return peerId == .dd
        }
    }

    @MainActor
    private func resetReconnectRetries(for peerId: PlayerId) {
        p2pReconnectRetryCounts[peerId] = 0
        p2pReconnectTasks.removeValue(forKey: peerId)?.cancel()
    }

    @MainActor
    private func newP2PAttemptId(for peerId: PlayerId, reason: String) -> String {
        let attemptId = UUID().uuidString
        activeP2PAttemptIds[peerId] = attemptId
        logger.logRTC("GM: New P2P attempt for \(peerId.rawValue), attempt=\(attemptId), reason=\(reason)")
        return attemptId
    }

    @MainActor
    private func adoptP2PAttemptId(_ attemptId: String, for peerId: PlayerId, reason: String) {
        let previousAttemptId = activeP2PAttemptIds[peerId]
        if previousAttemptId != attemptId {
            logger.logRTC("GM: Adopting P2P attempt for \(peerId.rawValue), attempt=\(attemptId), previous=\(previousAttemptId ?? "nil"), reason=\(reason)")
        }
        activeP2PAttemptIds[peerId] = attemptId
    }

    @MainActor
    private func activeP2PAttemptId(for peerId: PlayerId) -> String? {
        activeP2PAttemptIds[peerId]
    }

    @MainActor
    private func validateP2PAttemptId(_ incomingAttemptId: String, for peerId: PlayerId, context: String) -> Bool {
        guard let expectedAttemptId = activeP2PAttemptIds[peerId] else {
            logger.logRTC("GM: Rejecting \(context) from \(peerId.rawValue), attempt=\(incomingAttemptId), because there is no active local attempt.")
            return false
        }
        guard expectedAttemptId == incomingAttemptId else {
            logger.logRTC("GM: Rejecting \(context) from \(peerId.rawValue), expected attempt=\(expectedAttemptId), got=\(incomingAttemptId)")
            return false
        }
        return true
    }

    @MainActor
    func scheduleReconnectAttempt(for peerId: PlayerId, reason: String, fallbackPhase: P2PConnectionPhase,
                                  relayOnly: Bool = false) {
        guard let player = gameState.players.first(where: { $0.id == peerId }), player.firebasePresenceOnline else {
            logger.logRTC("GM: \(reason) - Peer \(peerId.rawValue) is offline. Skipping reconnect.")
            updatePlayerConnectionPhase(playerId: peerId, phase: fallbackPhase)
            return
        }

        guard player.connectionPhase != .connected, p2pReconnectTasks[peerId] == nil else { return }
        // Keep trying slowly after a prolonged outage, with only one retry per peer.
        let attempt = min((p2pReconnectRetryCounts[peerId] ?? 0) + 1, 7)

        p2pReconnectRetryCounts[peerId] = attempt
        let delay = min(baseP2PReconnectDelay * pow(2.0, Double(attempt - 1)), maxP2PReconnectDelay)
        logger.logRTC("GM: \(reason) - Scheduling reconnect attempt \(attempt) for \(peerId.rawValue) in \(delay)s.")

        p2pReconnectTasks[peerId] = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard !Task.isCancelled, let self else { return }
                self.p2pReconnectTasks.removeValue(forKey: peerId)
                guard self.gameState.getPlayer(by: peerId).connectionPhase != .connected else { return }
                guard self.gameState.getPlayer(by: peerId).firebasePresenceOnline else {
                    logger.logRTC("GM: \(reason) - Peer \(peerId.rawValue) went offline before retry.")
                    self.updatePlayerConnectionPhase(playerId: peerId, phase: fallbackPhase)
                    return
                }
                self.attemptP2PConnection(with: peerId, reason: reason, relayOnly: relayOnly)
            } catch {
                logger.log("GM: \(reason) - Retry sleep interrupted for \(peerId.rawValue).")
            }
        }
    }
    
    func updateLocalPlayer(_ playerId: PlayerId, name: String, image: Image) {
        guard let playerIndex = gameState.players.firstIndex(where: { $0.id == playerId }) else {
            logger.log("Error: Player with ID \(playerId) not found in gameState during update.")
            return
        }
        
        let player = gameState.players[playerIndex]
        player.username = name
        if player.image == nil {
            player.image = image
        }
        
        player.tablePosition = .local
        
        logger.log("Player \(playerId) updated successfully with name: \(name)")
        
        // Log connected players
        let connectedUsernames = gameState.players.filter { $0.isP2PConnected }.map { $0.username }
        logger.log("Players connected: \(connectedUsernames.joined(separator: ", "))")
        displayPlayers() // Log detailed player status
        
        if !gameState.playOrder.isEmpty {
            gameState.updatePlayerReferences()
        }
    }
    
    // MARK: - Signaling Setup
    
    func startNetworkingIfNeeded(authenticate: @escaping () async throws -> Void = {
        _ = try await Auth.auth().signInAnonymously()
    }) {
        guard let localPlayerIdEnum = PlayerId(rawValue: preferences.playerId) else {
            logger.log("Cannot start networking without a valid player identity.")
            return
        }
        guard !networkingStarted, networkingStartupTask == nil else { return }

        // Reserve startup synchronously: view appearance and activation can both
        // arrive before the task starts. Firebase listeners must wait for auth.
        networkingStartupTask = Task { [self] in
            defer {
                networkingStartupTask = nil
                if preferences.playerId != localPlayerIdEnum.rawValue {
                    startNetworkingIfNeeded()
                }
            }
            var retryDelay: UInt64 = 1
            while !Task.isCancelled {
                do {
                    try await authenticate()
                    break
                } catch {
                    logger.log("Firebase sign-in failed: \(error.localizedDescription). Retrying automatically.")
                    do {
                        try await Task.sleep(nanoseconds: retryDelay * 1_000_000_000)
                    } catch { return }
                    retryDelay = min(retryDelay * 2, 30)
                }
            }
            guard !Task.isCancelled else { return }
            guard preferences.playerId == localPlayerIdEnum.rawValue else {
                // The identity picker may have changed while signing in.
                return
            }
            let otherPlayerIds = PlayerId.allCases.filter { $0 != localPlayerIdEnum }

            // Important startup order:
            // 1) clear own stale signaling docs
            // 2) wire signaling + WebRTC callbacks/listeners
            // 3) only then start presence monitoring that can trigger attempts
            // This avoids a race where presence triggers a new offer that gets
            // deleted by startup cleanup.
            await clearSignalingDataIfNeeded()
            guard !Task.isCancelled, preferences.playerId == localPlayerIdEnum.rawValue else { return }

            // Inject validation logic into signaling manager
            signalingManager.validateSession = { [weak self = self] (peerId, incomingSessionId) in
                guard let self, self.gameState.getPlayer(by: peerId).firebasePresenceOnline,
                      let session = PresenceManager.shared.getSessionId(for: peerId) else { return false }
                return session == incomingSessionId
            }

            // Assign FSM callbacks
            signalingManager.onOfferReceived = { [weak self = self] (fromId, sdp, attemptId) in
                self?.handleReceivedOffer(from: fromId, sdp: sdp, attemptId: attemptId)
            }
            signalingManager.onAnswerReceived = { [weak self = self] (fromId, sdp, attemptId) in
                self?.handleReceivedAnswer(from: fromId, sdp: sdp, attemptId: attemptId)
            }
            signalingManager.onRemoteIceCandidateReceived = { [weak self = self] (fromId, candidate, attemptId) in
                self?.handleReceivedRemoteIceCandidate(from: fromId, candidate: candidate, attemptId: attemptId)
            }
            signalingManager.onRepairRequested = { [weak self] peerId, senderSession, recipientSession in
                self?.handleConnectionRepairRequest(from: peerId, senderSession: senderSession,
                                                    recipientSession: recipientSession)
            }
            
            setupConnectionManagerCallbacks(localPlayerId: localPlayerIdEnum)
            signalingManager.setupFirebaseListeners(localPlayerId: localPlayerIdEnum)

            // Presence is started after startup cleanup + listener wiring.
            PresenceManager.shared.onPeerPresenceChanged = { [weak self = self] (changedPeerId, isOnline) in
                self?.handlePeerPresenceChange(peerId: changedPeerId, isOnline: isOnline)
            }
            PresenceManager.shared.onPeerStateChanged = { [weak self] peerId, state in
                self?.updatePlayerWithState(from: peerId, with: state)
            }
            PresenceManager.shared.configure(with: localPlayerIdEnum.rawValue)
            PresenceManager.shared.startMonitoringPeerPresence(for: otherPlayerIds, localPlayerId: localPlayerIdEnum)

            networkingStarted = true
            sendStateToPlayers()
            setupSignaling()
        }
    }

    func repairNetwork() async {
        guard !isRepairingNetwork, networkingStarted,
              let localId = PlayerId(rawValue: preferences.playerId) else { return }
        isRepairingNetwork = true
        defer { isRepairingNetwork = false }

        let presence = PresenceManager.shared
        let session = presence.currentSessionId
        let otherIds = PlayerId.allCases.filter { $0 != localId }
        let initialProblems = otherIds.filter { !hasHealthyGameConnection(to: $0) }
        let oldAttempts = activeP2PAttemptIds
        var requested: Set<PlayerId> = []
        func repair(_ id: PlayerId) {
            guard requested.insert(id).inserted else { return }
            lastRecoveredActionByPeer.removeValue(forKey: id)
            let peer = gameState.getPlayer(by: id)
            let peerSession = peer.firebasePresenceOnline ? presence.getSessionId(for: id) : nil
            signalingManager.requestConnectionRepair(from: localId, session: session, to: id, peerSession: peerSession)
            restartGameConnectionIfOfferer(to: id, localId: localId)
        }
        presence.repairOnlineStatus()
        presence.startMonitoringPeerPresence(for: otherIds, localPlayerId: localId)
        signalingManager.setupFirebaseListeners(localPlayerId: localId, resetState: false)
        restartActionSequenceObservation()
        for id in initialProblems { repair(id) }

        // Try immediately even if no counter notification arrived for the missing move.
        let recovery = await recoverActions(from: nextMissingActionSequence)
        guard preferences.playerId == localId.rawValue else { return }

        let recentlyRecovered = Date().addingTimeInterval(-20)
        for id in otherIds where !hasHealthyGameConnection(to: id)
            || (lastRecoveredActionByPeer[id] ?? .distantPast) >= recentlyRecovered {
            repair(id)
            lastRecoveredActionByPeer.removeValue(forKey: id)
        }
        let affectedPeers = otherIds.filter { requested.contains($0) }

        // A link can report open while its replacement is still being negotiated.
        func repaired(_ id: PlayerId) -> Bool {
            hasHealthyGameConnection(to: id) &&
                (initialProblems.contains(id) || activeP2PAttemptIds[id] != oldAttempts[id])
        }
        for _ in 0..<24 {
            if affectedPeers.allSatisfy(repaired) { break }
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
        }
        guard preferences.playerId == localId.rawValue else { return }

        var results: [String] = []
        switch recovery {
        case .recovered(0):
            results.append(needsActionCatchUp ? "Des actions sont encore attendues." : "Aucune nouvelle action trouvée.")
        case .recovered(let count):
            results.append(count == 1 ? "1 action récupérée." : "\(count) actions récupérées.")
        case .failed:
            results.append("Impossible de vérifier les actions enregistrées pour le moment.")
        case .deferred:
            results.append("La vérification des actions reprendra dès que possible.")
        }
        let restored = affectedPeers.filter(repaired).map(\.displayName)
        let waiting = affectedPeers.filter { !repaired($0) }.map(\.displayName)
        if !restored.isEmpty {
            results.append("Connexion rétablie avec \(restored.joined(separator: ", ")).")
        }
        if !waiting.isEmpty {
            results.append("Reconnexion demandée pour \(waiting.joined(separator: ", ")).")
        }
        if affectedPeers.isEmpty {
            results.append("Les connexions de jeu sont actives.")
        }
        if !presence.publishedOnline {
            results.append("La présence locale reste à confirmer.")
        }
        networkRepairMessage = results.joined(separator: "\n")
    }

    private func hasHealthyGameConnection(to peerId: PlayerId) -> Bool {
        let peer = gameState.getPlayer(by: peerId)
        return peer.firebasePresenceOnline && peer.isP2PConnected && connectionManager.hasOpenDataChannels(with: peerId)
    }

    private func handleConnectionRepairRequest(from peerId: PlayerId, senderSession: String, recipientSession: String?) {
        let presence = PresenceManager.shared
        guard networkingStarted, let localId = PlayerId(rawValue: preferences.playerId),
              recipientSession == nil || recipientSession == presence.currentSessionId,
              gameState.getPlayer(by: peerId).firebasePresenceOnline == false ||
                  presence.getSessionId(for: peerId) == senderSession else { return }

        presence.repairOnlineStatus()
        presence.startMonitoringPeerPresence(for: [peerId], localPlayerId: localId)
        restartGameConnectionIfOfferer(to: peerId, localId: localId)
        scheduleCatchUp(reason: "Peer requested connection repair", force: true, delay: 0)
    }

    private func restartGameConnectionIfOfferer(to peerId: PlayerId, localId: PlayerId) {
        guard shouldOffer(from: localId, to: peerId) else { return }
        resetReconnectRetries(for: peerId)
        if gameState.getPlayer(by: peerId).firebasePresenceOnline {
            let relayOnly = !hasHealthyGameConnection(to: peerId) && shouldRetryThroughRelay(with: peerId)
            attemptP2PConnection(with: peerId, reason: "Requested connection repair", relayOnly: relayOnly)
        } else {
            cancelConnectionTimer(for: peerId)
            cancelIceDisconnectionTimer(for: peerId)
            connectionManager.closeConnection(for: peerId)
            updatePlayerConnectionPhase(playerId: peerId, phase: .idle)
        }
    }
    
    private func clearSignalingDataIfNeeded() async {
        // MODIFICATION: Only clear for the local player
        guard let localPlayerId = PlayerId(rawValue: preferences.playerId) else { // Make sure to get localPlayerId correctly
            logger.log("⚠️ Cannot clear signaling data: localPlayerId not set or invalid from preferences.")
            return
        }
        
        logger.debug("Clearing signaling data for local player: \(localPlayerId.rawValue).")
        do {
            // This clears documents where localPlayerId is the SENDER (e.g., localPlayer_to_peerX)
            try await self.signalingManager.clearSignalingData(for: localPlayerId.rawValue)
            logger.logRTC("Successfully initiated clearing of signaling data for \(localPlayerId.rawValue).")
        } catch {
            logger.log("🚨 Error initiating clearing of signaling data for \(localPlayerId.rawValue): \(error.localizedDescription)")
        }
    }
    
    private func setupSignaling() {
        guard !preferences.playerId.isEmpty else {
            logger.log("setupSignaling: Cannot setup, playerId is empty.")
            return
        }
        
        let localPlayerId = PlayerId(rawValue: preferences.playerId)!
        let otherPlayerIds = PlayerId.allCases.filter { $0 != localPlayerId }
        
        logger.debug("Setting up signaling for \(localPlayerId). Implementing deterministic offer chain.")
        
        for peerId in otherPlayerIds {
            if peerId == localPlayerId { continue }

            self.updatePlayerConnectionPhase(playerId: peerId, phase: .initiating)

            if !gameState.getPlayer(by: peerId).firebasePresenceOnline {
                logger.logRTC("Signaling: Peer \(peerId.rawValue) is offline. Will not attempt to offer/answer now.")
                self.updatePlayerConnectionPhase(playerId: peerId, phase: .idle)
                continue
            }

            attemptP2PConnection(with: peerId, reason: "initial signaling setup")
        }
    }
    
    func decodeAndProcessAction(from peerId: PlayerId, message: String) {
        logger.log("Decoding and processing action from \(peerId)...")
        guard let actionData = message.data(using: .utf8) else {
            logger.log("Failed to convert message string to Data from \(peerId)")
            return
        }
        
        do {
            let gameAction = try JSONDecoder().decode(GameAction.self, from: actionData)
            logger.log("Successfully decoded action: \(gameAction.type)")
            // Use handleReceivedAction to process or queue the action
            handleReceivedAction(gameAction)
        } catch {
            logger.log("Failed to decode GameAction from \(peerId): \(error.localizedDescription)")
            logger.log("Raw message data: \(message)") // Log the raw message on error
        }
    }
    
    private func setupConnectionManagerCallbacks(localPlayerId: PlayerId) {
        logger.logRTC(" GM Setup: Setting up P2PConnectionManager callbacks for \(localPlayerId.rawValue).")
        
        connectionManager.onIceCandidateGenerated = { [weak self] (peerId, candidate) in
            // ADD: Log callback execution start
            logger.logRTC(" GM Callback: onIceCandidateGenerated called for peer \(peerId.rawValue).")
            guard let self = self else {
                logger.logRTC(" GM Callback: ERROR - self is nil in onIceCandidateGenerated.")
                return
            }
            // Update phase if it's still in offering/answering
            let player = self.gameState.getPlayer(by: peerId)
            if [.offering, .answering, .waitingForAnswer, .waitingForOffer, .initiating].contains(player.connectionPhase) {
                self.updatePlayerConnectionPhase(playerId: peerId, phase: .exchangingNetworkInfo)
            }
            logger.logRTC(" GM Callback: Starting Task to send ICE candidate from \(localPlayerId.rawValue) to \(peerId.rawValue).")
            guard let attemptId = self.activeP2PAttemptId(for: peerId) else {
                logger.logRTC(" GM Callback: Dropping local ICE for \(peerId.rawValue) because there is no active attempt.")
                return
            }
            Task {
                logger.logRTC(" GM Callback Task: Inside Task. Attempting to send ICE candidate via signalingManager...")
                do {
                    try await self.signalingManager.sendIceCandidate(
                        from: localPlayerId,
                        to: peerId,
                        candidate: candidate,
                        sessionId: PresenceManager.shared.currentSessionId,
                        attemptId: attemptId)
                    logger.logRTC(" GM Callback Task: signalingManager.sendIceCandidate successful for \(peerId.rawValue).")
                } catch {
                    logger.log(" GM Callback Task: ERROR calling signalingManager.sendIceCandidate for \(peerId.rawValue): \(error)")
                }
            }
        }
        
        connectionManager.onConnectionEstablished = { [weak self] peerId in
            guard let self, self.gameState.getPlayer(by: peerId).connectionPhase != .connected else { return }
            logger.logRTC("✅ P2P Connection established with \(peerId.rawValue)")
            self.resetReconnectRetries(for: peerId)
            self.cancelConnectionTimer(for: peerId)
            self.updatePlayerConnectionPhase(playerId: peerId, phase: .connected)
            self.sendStateToPlayers()
            
            // Catchup in case actions were sent while we were offline
            self.scheduleCatchUp(reason: "P2P connection established with \(peerId.rawValue)", force: true)
        }
        
        connectionManager.onMessageReceived = { [weak self] (peerId, message) in
            Task { @MainActor in
                guard let self else { return }
                logger.log("📩 P2P Message received from \(peerId.rawValue)")
                self.decodeAndProcessAction(from: peerId, message: message)
            }
        }
        
        connectionManager.onError = { [weak self] peerId, error in
            guard let self else { return }
            logger.log("P2P error with \(peerId.rawValue): \(error.localizedDescription)")
            let relayOnly = self.shouldRetryThroughRelay(with: peerId)
            self.connectionManager.closeConnection(for: peerId)
            self.updatePlayerConnectionPhase(playerId: peerId, phase: .failed)
            self.scheduleCatchUp(reason: "Game data channel lost", force: true)
            self.scheduleReconnectAttempt(for: peerId, reason: "P2P error", fallbackPhase: .failed, relayOnly: relayOnly)
        }

        connectionManager.onIceConnectionStateChanged = { [weak self] peerId, newState in
            guard let self else { return }
            let phase = self.gameState.getPlayer(by: peerId).connectionPhase
            switch newState {
            case .connected, .completed:
                // ICE can connect before SCTP can send game actions.
                if self.connectionManager.hasOpenDataChannels(with: peerId) {
                    self.connectionManager.onConnectionEstablished?(peerId)
                }
            case .disconnected:
                if [.connected, .connecting, .exchangingNetworkInfo].contains(phase) {
                    self.updatePlayerConnectionPhase(playerId: peerId, phase: .iceReconnecting)
                    self.startIceDisconnectionTimer(for: peerId)
                    self.scheduleCatchUp(reason: "ICE disconnected", force: true)
                }
            case .checking:
                if [.initiating, .offering, .waitingForAnswer, .answering, .waitingForOffer, .exchangingNetworkInfo].contains(phase) {
                    self.updatePlayerConnectionPhase(playerId: peerId, phase: .connecting)
                }
            default:
                break
            }
        }

        connectionManager.onSignalingStateChanged = { [weak self] (peerId, newState) in
            guard self != nil else { return }
            logger.logRTC("GM: Signaling State for \(peerId) changed to \(newState.rawValue)")
        }
        
        logger.log(" GM Setup: Finished setting up P2PConnectionManager callbacks.")// ADD: Log setup finish
    }
    
    // Helper to update phase and trigger UI refresh
    @MainActor
    func updatePlayerConnectionPhase(playerId: PlayerId, phase: P2PConnectionPhase) {
        if phase == .connected {
            resetReconnectRetries(for: playerId)
        }
        guard let playerIndex = gameState.players.firstIndex(where: { $0.id == playerId }) else {
            logger.log("Error: Player \(playerId) not found to update connection phase.")
            return
        }
        if gameState.players[playerIndex].connectionPhase != phase {
            cancelConnectionTimer(for: playerId)
            cancelIceDisconnectionTimer(for: playerId)
            gameState.players[playerIndex].connectionPhase = phase
            logger.logRTC("Player \(playerId) phase -> \(phase.rawValue)")

            let player = gameState.players[playerIndex]

            if phase == .idle || phase == .disconnected || phase == .failed {
                if player.connectedSessionId != nil {
                    logger.logRTC("Clearing connectedSessionId for \(playerId.rawValue)")
                }
                if activeP2PAttemptIds[playerId] != nil {
                    logger.logRTC("Clearing active P2P attempt for \(playerId.rawValue)")
                }
                activeP2PAttemptIds.removeValue(forKey: playerId)
                player.connectedSessionId = nil
            }

            if phase == .connected {
                let sid = PresenceManager.shared.getSessionId(for: playerId)
                player.connectedSessionId = sid
                logger.logRTC("Connected to \(playerId.rawValue) sessionId=\(sid ?? "nil")")
            }
            
            // Start new timer based on phase
            switch phase {
            case .waitingForOffer:
                startConnectionTimer(for: playerId, timeout: offerWaitTimeout, timedOutPhase: phase)
            case .waitingForAnswer:
                startConnectionTimer(for: playerId, timeout: answerWaitTimeout, timedOutPhase: phase)
            case .exchangingNetworkInfo, .connecting: // Group these as post-SDP exchange
                startConnectionTimer(for: playerId, timeout: iceExchangeTimeout, timedOutPhase: phase)
            case .offering, .answering: // These phases should also have a timeout if they get stuck before transitioning
                startConnectionTimer(for: playerId, timeout: answerWaitTimeout, timedOutPhase: phase) // Reuse answerWait or a specific one
            case .connected, .failed, .disconnected, .idle, .initiating, .iceReconnecting:
                // No timer needed or implicitly covered, existing timer already cancelled.
                break
            }
            
            displayPlayers()
            
            if phase == .connected {
                checkAndAdvanceStateIfNeeded()
            }
            DispatchQueue.main.async {
                self.objectWillChange.send()
            }
        }
    }
    
    private func startConnectionTimer(for peerId: PlayerId, timeout: TimeInterval, timedOutPhase: P2PConnectionPhase) {
        // Ensure no duplicate timer
        connectionAttemptTimers[peerId]?.invalidate()
        
        logger.logRTC("GM: Starting \(timeout)s connection timer for \(peerId.rawValue) (phase: \(timedOutPhase.rawValue)).")
        let timer = Timer(timeInterval: timeout, repeats: false) { [weak self] firedTimer in
            Task { @MainActor in
                guard let self, self.connectionAttemptTimers[peerId] === firedTimer,
                      self.gameState.getPlayer(by: peerId).connectionPhase == timedOutPhase else { return }
                logger.logRTC("GM: Connection timer FIRED for \(peerId.rawValue) (phase: \(timedOutPhase.rawValue)).")
                self.handleConnectionTimeout(for: peerId, timedOutPhase: timedOutPhase)
            }
        }
        connectionAttemptTimers[peerId] = timer
        RunLoop.main.add(timer, forMode: .common)
    }
    
    private func cancelConnectionTimer(for peerId: PlayerId) {
        if let timer = connectionAttemptTimers[peerId] {
            timer.invalidate()
            connectionAttemptTimers.removeValue(forKey: peerId)
            logger.logRTC("GM: Cancelled connection timer for \(peerId.rawValue).")
        }
    }
    
    
    @MainActor
    private func handleConnectionTimeout(for peerId: PlayerId, timedOutPhase: P2PConnectionPhase) {
        logger.log("GM: Handling connection TIMEOUT for \(peerId.rawValue). Player was in phase: \(timedOutPhase.rawValue).")
        let relayOnly = [.exchangingNetworkInfo, .connecting].contains(timedOutPhase) && shouldRetryThroughRelay(with: peerId)
        
        // Mark as failed first
        updatePlayerConnectionPhase(playerId: peerId, phase: .failed) // This will also cancel the timer
        
        // Clean up local WebRTC resources for this peer
        connectionManager.closeConnection(for: peerId)
        
        // A peer may already be publishing the next offer. Leave its document intact.
        scheduleReconnectAttempt(for: peerId, reason: "Connection timeout", fallbackPhase: .disconnected, relayOnly: relayOnly)
    }

    private func shouldRetryThroughRelay(with peerId: PlayerId) -> Bool {
        // Give TURN a dedicated attempt after a transport failure. If that fails,
        // the next retry can use all available candidates again.
        connectionManager.gameConnection(for: peerId)?.configuration.iceTransportPolicy == .all
    }

    @MainActor
    func handleReceivedOffer(from peerId: PlayerId, sdp: RTCSessionDescription, attemptId: String) {
        guard let localId = PlayerId(rawValue: preferences.playerId),
              !shouldOffer(from: localId, to: peerId),
              gameState.getPlayer(by: peerId).firebasePresenceOnline,
              activeP2PAttemptId(for: peerId) != attemptId else { return }

        // A new attempt replaces a half-open connection even if its local state still says connected.
        resetReconnectRetries(for: peerId)
        connectionManager.closeConnection(for: peerId)
        adoptP2PAttemptId(attemptId, for: peerId, reason: "received offer")
        updatePlayerConnectionPhase(playerId: peerId, phase: .answering)
        connectionManager.createAnswer(to: peerId, from: sdp) { [weak self] _, result in
            Task { @MainActor in
                guard let self, self.isCurrentNegotiation(attemptId, with: peerId) else { return }
                do {
                    try await self.signalingManager.sendAnswer(
                        from: localId, to: peerId, sdp: result.get(),
                        sessionId: PresenceManager.shared.currentSessionId, attemptId: attemptId)
                    guard self.isCurrentNegotiation(attemptId, with: peerId) else { return }
                    if self.gameState.getPlayer(by: peerId).connectionPhase == .answering {
                        self.updatePlayerConnectionPhase(playerId: peerId, phase: .exchangingNetworkInfo)
                    }
                    self.connectionManager.localDescriptionPublished(for: peerId)
                } catch {
                    self.failNegotiation(attemptId, with: peerId, error: error)
                }
            }
        }
    }

    @MainActor
    func handleReceivedAnswer(from peerId: PlayerId, sdp: RTCSessionDescription, attemptId: String) {
        guard validateP2PAttemptId(attemptId, for: peerId, context: "answer"),
              connectionManager.signalingState(for: peerId) == .haveLocalOffer else { return }
        updatePlayerConnectionPhase(playerId: peerId, phase: .exchangingNetworkInfo)
        connectionManager.setRemoteDescription(for: peerId, sdp) { [weak self] error in
            guard let error else { return }
            Task { @MainActor in
                self?.failNegotiation(attemptId, with: peerId, error: error)
            }
        }
    }

    private func isCurrentNegotiation(_ attemptId: String, with peerId: PlayerId) -> Bool {
        activeP2PAttemptId(for: peerId) == attemptId && connectionManager.signalingState(for: peerId) != nil
    }

    private func failNegotiation(_ attemptId: String, with peerId: PlayerId, error: Error) {
        guard isCurrentNegotiation(attemptId, with: peerId) else { return }
        logger.log("P2P negotiation with \(peerId.rawValue) failed: \(error.localizedDescription)")
        connectionManager.closeConnection(for: peerId)
        updatePlayerConnectionPhase(playerId: peerId, phase: .failed)
        scheduleReconnectAttempt(for: peerId, reason: "Signaling failed", fallbackPhase: .disconnected)
    }

    @MainActor
    func handleReceivedRemoteIceCandidate(from peerId: PlayerId, candidate: RTCIceCandidate, attemptId: String) {
        guard isCurrentNegotiation(attemptId, with: peerId) else { return }
        let phase = gameState.getPlayer(by: peerId).connectionPhase
        if [.offering, .waitingForAnswer, .answering].contains(phase) {
            updatePlayerConnectionPhase(playerId: peerId, phase: .exchangingNetworkInfo)
        }

        connectionManager.addIceCandidate(candidate, for: peerId) { error in
            if let error = error {
                // Log the localized description of the error
                logger.log("Error adding received ICE candidate from \(peerId): \(error.localizedDescription)")
            }
        }
    }
    
    @MainActor
    private func handlePeerPresenceChange(peerId: PlayerId, isOnline: Bool) {
        logger.logRTC("Handling presence change for \(peerId.rawValue). Online: \(isOnline)")
        
        let player = gameState.getPlayer(by: peerId)
        player.firebasePresenceOnline = isOnline
        
        if isOnline {
            let expectedSid = PresenceManager.shared.getSessionId(for: peerId)
            let connectedSid = player.connectedSessionId

            // If we think we're connected to this peer, but presence says they restarted (session changed),
            // force a teardown + reconnect even if our currentPhase isn't idle/disconnected.
            if player.isP2PConnected,
               let connectedSid,
               let expectedSid,
               connectedSid != expectedSid {
                logger.logRTC("⚠️ Peer \(peerId.rawValue) restarted (sid \(connectedSid) -> \(expectedSid)). Forcing reset.")
                resetReconnectRetries(for: peerId)
                cancelConnectionTimer(for: peerId)
                cancelIceDisconnectionTimer(for: peerId)
                connectionManager.closeConnection(for: peerId)
                updatePlayerConnectionPhase(playerId: peerId, phase: .disconnected)
                attemptP2PConnection(with: peerId, reason: "peer session changed")
                displayPlayers()
                return
            }
            
            // Peer came online or is confirmed online.
            // Only attempt connection if currently idle, failed, or disconnected from P2P.
            let currentPhase = player.connectionPhase
            if [.idle, .failed, .disconnected].contains(currentPhase), p2pReconnectTasks[peerId] == nil {
                logger.logRTC("Peer \(peerId.rawValue) is online and in phase '\(currentPhase.rawValue)'. Attempting P2P connection.")
                resetReconnectRetries(for: peerId)
                attemptP2PConnection(with: peerId, reason: "peer presence online")
            } else {
                logger.logRTC("Peer \(peerId.rawValue) is online, P2P phase '\(currentPhase.rawValue)' indicates attempt in progress/established. No new action.")
            }
        } else {
            // Peer went offline.
            logger.logRTC("Peer \(peerId.rawValue) went offline.")
            resetReconnectRetries(for: peerId)
            self.cancelConnectionTimer(for: peerId)
            self.cancelIceDisconnectionTimer(for: peerId)
            // Update connection status
            if player.isP2PConnected ||
                [.initiating, .offering, .waitingForAnswer, .answering, .waitingForOffer, .exchangingNetworkInfo, .connecting].contains(player.connectionPhase) {
                updatePlayerConnectionPhase(playerId: peerId, phase: .disconnected) // Sets phase
            } else {
                // If it wasn't even WebRTC connected, ensure its phase reflects it's gone
                updatePlayerConnectionPhase(playerId: peerId, phase: .idle) // Or a new "PeerOffline" phase
            }
            
            // Clear any related signaling data for this peer if appropriate.
            connectionManager.closeConnection(for: peerId)
        }
        
        displayPlayers()
        if gameState.currentPhase == .waitingForPlayers {
            checkAndAdvanceStateIfNeeded()
        }
    }
    
    @MainActor
    private func attemptP2PConnection(with peerId: PlayerId, reason: String, relayOnly: Bool = false) {
        let localPlayerId = PlayerId(rawValue: preferences.playerId)!
        let player = gameState.getPlayer(by: peerId) // Get the player object

        logger.logRTC("GM: Attempting P2P with \(peerId.rawValue). Reason: \(reason). Peer's previous P2P phase: \(player.connectionPhase.rawValue), Firebase Online: \(player.firebasePresenceOnline)")

        let iShouldOffer = shouldOffer(from: localPlayerId, to: peerId)

        cancelConnectionTimer(for: peerId)
        cancelIceDisconnectionTimer(for: peerId)
        connectionManager.closeConnection(for: peerId)

        // Reset phase to initiating to ensure fresh start, timers get cancelled.
        self.updatePlayerConnectionPhase(playerId: peerId, phase: .initiating)

        if iShouldOffer {
            let attemptId = newP2PAttemptId(for: peerId, reason: reason)
            logger.debug("\(localPlayerId.rawValue) is designated offerer to \(peerId.rawValue). Creating an offer (relay only: \(relayOnly)).")
            self.updatePlayerConnectionPhase(playerId: peerId, phase: .offering)

            connectionManager.createOffer(to: peerId, relayOnly: relayOnly) { [weak self] _, result in
                Task { @MainActor in
                    guard let self, self.isCurrentNegotiation(attemptId, with: peerId) else { return }
                    do {
                        try await self.signalingManager.sendOffer(
                            from: localPlayerId, to: peerId, sdp: result.get(),
                            sessionId: PresenceManager.shared.currentSessionId, attemptId: attemptId)
                        guard self.isCurrentNegotiation(attemptId, with: peerId) else { return }
                        if self.gameState.getPlayer(by: peerId).connectionPhase == .offering {
                            self.updatePlayerConnectionPhase(playerId: peerId, phase: .waitingForAnswer)
                        }
                        self.connectionManager.localDescriptionPublished(for: peerId)
                    } catch {
                        self.failNegotiation(attemptId, with: peerId, error: error)
                    }
                }
            }
        } else {
            updatePlayerConnectionPhase(playerId: peerId, phase: .waitingForOffer)
            // An offer and its ICE candidates may have arrived before presence.
            Task {
                await signalingManager.refreshIncomingSignals(from: peerId, to: localPlayerId) {
                    self.gameState.getPlayer(by: peerId).connectionPhase == .waitingForOffer
                }
            }
        }
    }

    @MainActor
    private func startIceDisconnectionTimer(for peerId: PlayerId) {
        // Cancel any existing timer for this peer first
        cancelIceDisconnectionTimer(for: peerId)

        logger.logRTC("GM: Starting \(iceDisconnectionRecoveryTimeout)s ICE disconnection recovery timer for \(peerId.rawValue).")
        let timer = Timer(timeInterval: iceDisconnectionRecoveryTimeout, repeats: false) { [weak self] firedTimer in
            Task { @MainActor in
                guard let self, self.iceDisconnectionTimers[peerId] === firedTimer else { return }
                self.handleIceDisconnectionTimeout(for: peerId)
            }
        }
        iceDisconnectionTimers[peerId] = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    @MainActor
    private func cancelIceDisconnectionTimer(for peerId: PlayerId) {
        if let timer = iceDisconnectionTimers[peerId] {
            timer.invalidate()
            iceDisconnectionTimers.removeValue(forKey: peerId)
            logger.logRTC("GM: Cancelled ICE disconnection recovery timer for \(peerId.rawValue).")
        }
    }

    @MainActor
    private func handleIceDisconnectionTimeout(for peerId: PlayerId) {
        guard let player = gameState.players.first(where: { $0.id == peerId }) else {
            logger.logRTC("GM: ICE Disconnection Timer: Peer \(peerId.rawValue) not found.")
            iceDisconnectionTimers.removeValue(forKey: peerId) // Clean up just in case
            return
        }

        // Check if the connection recovered or failed further *before* the timer fired and changed phase
        if player.connectionPhase != .iceReconnecting {
            logger.logRTC("GM: ICE Disconnection Timer fired for \(peerId.rawValue), but phase is now \(player.connectionPhase.rawValue). Assuming resolved or handled elsewhere.")
            iceDisconnectionTimers.removeValue(forKey: peerId) // Ensure cleanup if timer fired for an old state
            return
        }

        logger.logRTC("GM: ICE Disconnection TIMEOUT for \(peerId.rawValue). ICE did not recover from .disconnected state. Marking as failed.")
        iceDisconnectionTimers.removeValue(forKey: peerId) // Remove the fired timer
        let relayOnly = shouldRetryThroughRelay(with: peerId)

        // Treat as a full P2P failure for this peer
        updatePlayerConnectionPhase(playerId: peerId, phase: .failed) // This will also cancel other timers
        connectionManager.closeConnection(for: peerId) // Clean up WebRTC resources

        // Optionally, attempt to reconnect if peer is still "online" according to Firebase Presence
        if player.firebasePresenceOnline {
            scheduleReconnectAttempt(for: peerId, reason: "ICE disconnection timeout", fallbackPhase: .disconnected, relayOnly: relayOnly)
        } else {
            logger.logRTC("GM: ICE Disconnection Timeout - Peer \(peerId.rawValue) is not Firebase-online. Will not auto-retry P2P now.")
        }
    }
    
}
