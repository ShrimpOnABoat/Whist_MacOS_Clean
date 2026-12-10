//
//  FirebaseSignalingManager.swift
//  Whist
//
//  Created by Tony Buffard on 2025-04-19.
//

// FirebaseSignalingManager.swift
// Manages the WebRTC signaling layer using Firebase Firestore

import Foundation
import FirebaseFirestore
import WebRTC

class FirebaseSignalingManager {
    static let shared = FirebaseSignalingManager()
    
    // Callbacks for GameManager
    var onOfferReceived: ((_ fromId: PlayerId, _ sdp: RTCSessionDescription, _ attemptId: String) -> Void)?
    var onAnswerReceived: ((_ fromId: PlayerId, _ sdp: RTCSessionDescription, _ attemptId: String) -> Void)?
    var onRemoteIceCandidateReceived: ((_ fromId: PlayerId, _ candidate: RTCIceCandidate, _ attemptId: String) -> Void)?
    var onRepairRequested: ((PlayerId, String, String?) -> Void)?
    
    private var listenerRegistrations: [ListenerRegistration] = []
    private var listenerGeneration = UUID()
    private let db = Firestore.firestore()
    private let listenerStateQueue = DispatchQueue(label: "Whist.FirebaseSignalingManager.listener-state")
    private let iceSendQueue = DispatchQueue(label: "Whist.FirebaseSignalingManager.ice-send")
    private var lastProcessedOfferByDocId: [String: String] = [:]
    private var lastProcessedAnswerByDocId: [String: String] = [:]
    private var processedCandidatesByDocId: [String: Set<String>] = [:]
    private var lastRepairByDocId: [String: String] = [:]
    private var pendingIceCandidateStringsByDocId: [String: [String]] = [:]
    private var iceFlushWorkItemsByDocId: [String: DispatchWorkItem] = [:]
    private let iceBatchDebounce: TimeInterval = 0.3
    private let signalingDocumentTTL: TimeInterval = 120.0
    
    var validateSession: ((_ peerId: PlayerId, _ incomingSessionId: String?) -> Bool)?
    
    func documentName(from: PlayerId, to: PlayerId) -> String {
        return "\(from.rawValue)_to_\(to.rawValue)"
    }

    func isSignalingDataFresh(_ data: [String: Any], docId: String) -> Bool {
        guard let updatedAt = data["updatedAt"] as? Timestamp else {
            logger.logRTC("Firebase [\(docId)]: Missing updatedAt. Ignoring stale or legacy signaling document.")
            return false
        }

        let age = Date().timeIntervalSince(updatedAt.dateValue())
        guard age <= signalingDocumentTTL else {
            logger.logRTC("Firebase [\(docId)]: Ignoring stale signaling document. Age=\(String(format: "%.1f", age))s, ttl=\(signalingDocumentTTL)s.")
            return false
        }

        return true
    }
    
    func sendOffer(from senderId: PlayerId, to receiverId: PlayerId, sdp: RTCSessionDescription, sessionId: String, attemptId: String) async throws {
        let docId = documentName(from: senderId, to: receiverId)
        let offerData: [String: Any] = [
            "offer": sdp.sdp,
            "iceCandidates": FieldValue.delete(),
            "sessionId": sessionId,
            "attemptId": attemptId,
            "updatedAt": FieldValue.serverTimestamp()
        ]
        logger.logRTC("Firebase [\(docId)]: Sending offer attempt=\(attemptId)")
        try await db.collection("signaling").document(docId).setData(offerData, merge: true)
    }
    
    func sendAnswer(from senderId: PlayerId, to receiverId: PlayerId, sdp: RTCSessionDescription, sessionId: String, attemptId: String) async throws {
        let docId = documentName(from: senderId, to: receiverId)
        let answerData: [String: Any] = [
            "answer": sdp.sdp,
            "iceCandidates": FieldValue.delete(),
            "sessionId": sessionId,
            "attemptId": attemptId,
            "updatedAt": FieldValue.serverTimestamp()
        ]
        logger.logRTC("Firebase [\(docId)]: Sending answer attempt=\(attemptId)")
        try await db.collection("signaling").document(docId).setData(answerData, merge: true)
    }

    func requestConnectionRepair(from sender: PlayerId, session: String, to peer: PlayerId, peerSession: String?) {
        let docId = documentName(from: sender, to: peer)
        var request: [String: Any] = [
            "id": UUID().uuidString,
            "senderSession": session,
            "createdAt": Timestamp(date: Date())
        ]
        if let peerSession { request["recipientSession"] = peerSession }
        // Merge this field independently from SDP and ICE so either operation can finish first.
        db.collection("signaling").document(docId).setData(["repair": request], mergeFields: ["repair"]) { error in
            if let error {
                logger.log("Could not request connection repair with \(peer.rawValue): \(error.localizedDescription)")
            }
        }
    }
    
    func sendIceCandidate(from senderId: PlayerId, to receiverId: PlayerId, candidate: RTCIceCandidate, sessionId: String, attemptId: String) async throws {
        let docId = documentName(from: senderId, to: receiverId)
        let candidateDict: [String: String] = [
            "sdp": candidate.sdp,
            "sdpMid": candidate.sdpMid ?? "",
            "sdpMLineIndex": String(candidate.sdpMLineIndex),
            "sid": sessionId,
            "aid": attemptId
        ]
        guard let candidateData = try? JSONEncoder().encode(candidateDict),
              let candidateString = String(data: candidateData, encoding: .utf8) else {
            logger.log("Error encoding ICE candidate to JSON string")
            return
        }

        queueIceCandidateString(candidateString, forDocumentId: docId)
    }
    
    private func extractIds(from docId: String) -> (from: PlayerId, to: PlayerId)? {
        let parts = docId.split(separator: "_to_")
        guard parts.count == 2,
              let fromId = PlayerId(rawValue: String(parts[0])),
              let toId = PlayerId(rawValue: String(parts[1])) else {
            return nil
        }
        return (from: fromId, to: toId)
    }
    
    @MainActor
    func setupFirebaseListeners(localPlayerId: PlayerId, resetState: Bool = true) {
        logger.logRTC(" Firebase Listeners: Setting up for \(localPlayerId.rawValue)")

        let generation = UUID()
        listenerGeneration = generation
        listenerRegistrations.forEach { $0.remove() }
        listenerRegistrations.removeAll()
        if resetState {
            listenerStateQueue.sync {
                lastProcessedOfferByDocId.removeAll()
                lastProcessedAnswerByDocId.removeAll()
                processedCandidatesByDocId.removeAll()
                lastRepairByDocId.removeAll()
            }
        }

        for peerId in PlayerId.allCases where peerId != localPlayerId {
            let docId = documentName(from: peerId, to: localPlayerId)
            let listener = db.collection("signaling").document(docId)
                .addSnapshotListener(includeMetadataChanges: true) { [weak self] snapshot, error in
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.listenerGeneration == generation else { return }
                        self.handleIncomingDocumentSnapshot(snapshot, error: error, from: peerId, docId: docId)
                    }
                }
            listenerRegistrations.append(listener)
        }
        
        logger.logRTC(" Firebase Listeners: Setup complete for \(localPlayerId.rawValue)")
    }

    func clearSignalingData(for playerId: String) async throws {
        let signalingRef = db.collection("signaling")
        let batch = db.batch()
        var docsToDeleteCount = 0
        
        let outgoingQuery = signalingRef.whereField(FieldPath.documentID(), isGreaterThanOrEqualTo: "\(playerId)_to_").whereField(FieldPath.documentID(), isLessThan: "\(playerId)_to_\u{f8ff}")
        
        do {
            let outgoingDocs = try await outgoingQuery.getDocuments()
            for document in outgoingDocs.documents {
                batch.deleteDocument(document.reference)
                docsToDeleteCount += 1
                logger.logRTC("Firebase: Queued deletion for outgoing doc: \(document.documentID)")
            }
            
            if docsToDeleteCount > 0 {
                logger.logRTC("Firebase: Committing batch delete for \(docsToDeleteCount) signaling documents related to \(playerId).")
                try await batch.commit()
                logger.logRTC("Firebase: Successfully cleared signaling data for \(playerId).")
            } else {
                logger.logRTC("Firebase: No signaling documents found to clear for \(playerId).")
            }
        } catch {
            logger.log("Firebase: Error clearing signaling data for \(playerId): \(error.localizedDescription)")
            throw error
        }
    }
    
    @MainActor
    func refreshIncomingSignals(from peerId: PlayerId, to localId: PlayerId,
                                whileWaiting: () -> Bool) async {
        let docId = documentName(from: peerId, to: localId)
        guard let snapshot = try? await db.collection("signaling").document(docId).getDocument(source: .server),
              whileWaiting() else { return }
        handleIncomingDocumentSnapshot(snapshot, error: nil, from: peerId, docId: docId)
    }

    deinit {
        listenerRegistrations.forEach { $0.remove() }
    }

    @MainActor
    private func handleIncomingDocumentSnapshot(_ snapshot: DocumentSnapshot?, error: Error?, from fromId: PlayerId, docId: String) {
        if let error {
            logger.log("Firebase listener error for \(docId): \(error.localizedDescription)")
            return
        }

        guard let snapshot else { return }

        guard snapshot.exists, let data = snapshot.data() else {
            listenerStateQueue.sync {
                lastProcessedOfferByDocId.removeValue(forKey: docId)
                lastProcessedAnswerByDocId.removeValue(forKey: docId)
                processedCandidatesByDocId.removeValue(forKey: docId)
            }
            return
        }

        if !snapshot.metadata.isFromCache, let request = data["repair"] as? [String: Any],
           let id = request["id"] as? String, let createdAt = request["createdAt"] as? Timestamp,
           abs(createdAt.dateValue().timeIntervalSinceNow) < 90,
           let senderSession = request["senderSession"] as? String,
           lastRepairByDocId[docId] != id {
            lastRepairByDocId[docId] = id
            onRepairRequested?(fromId, senderSession, request["recipientSession"] as? String)
        }

        guard isSignalingDataFresh(data, docId: docId),
              let sessionId = data["sessionId"] as? String,
              validateSession?(fromId, sessionId) ?? true,
              let attemptId = data["attemptId"] as? String, !attemptId.isEmpty else { return }

        if let offer = data["offer"] as? String,
           markDescriptionReceived(attemptId, for: docId, isOffer: true) {
            onOfferReceived?(fromId, RTCSessionDescription(type: .offer, sdp: offer), attemptId)
        }
        if let answer = data["answer"] as? String,
           markDescriptionReceived(attemptId, for: docId, isOffer: false) {
            onAnswerReceived?(fromId, RTCSessionDescription(type: .answer, sdp: answer), attemptId)
        }
        // Older clients can append candidates before publishing SDP. Process those
        // only once the matching attempt is visible, after delivering the SDP.
        for candidateString in data["iceCandidates"] as? [String] ?? [] {
            guard let json = try? JSONDecoder().decode([String: String].self, from: Data(candidateString.utf8)),
                  json["sid"] == sessionId, json["aid"] == attemptId,
                  let sdp = json["sdp"], let mid = json["sdpMid"],
                  let indexString = json["sdpMLineIndex"], let index = Int32(indexString),
                  markCandidateReceived(candidateString, for: docId) else { continue }
            onRemoteIceCandidateReceived?(fromId, RTCIceCandidate(sdp: sdp, sdpMLineIndex: index, sdpMid: mid), attemptId)
        }
    }

    private func markDescriptionReceived(_ attemptId: String, for docId: String, isOffer: Bool) -> Bool {
        listenerStateQueue.sync {
            if isOffer {
                guard lastProcessedOfferByDocId[docId] != attemptId else { return false }
                lastProcessedOfferByDocId[docId] = attemptId
            } else {
                guard lastProcessedAnswerByDocId[docId] != attemptId else { return false }
                lastProcessedAnswerByDocId[docId] = attemptId
            }
            processedCandidatesByDocId.removeValue(forKey: docId)
            return true
        }
    }

    private func markCandidateReceived(_ candidate: String, for docId: String) -> Bool {
        listenerStateQueue.sync {
            processedCandidatesByDocId[docId, default: []].insert(candidate).inserted
        }
    }

    private func queueIceCandidateString(_ candidateString: String, forDocumentId docId: String) {
        iceSendQueue.async { [self] in
            self.pendingIceCandidateStringsByDocId[docId, default: []].append(candidateString)
            self.iceFlushWorkItemsByDocId[docId]?.cancel()

            let workItem = DispatchWorkItem { [weak self] in
                self?.flushIceCandidateBatch(forDocumentId: docId)
            }
            self.iceFlushWorkItemsByDocId[docId] = workItem
            self.iceSendQueue.asyncAfter(deadline: .now() + self.iceBatchDebounce, execute: workItem)
        }
    }

    private func flushIceCandidateBatch(forDocumentId docId: String) {
        iceFlushWorkItemsByDocId.removeValue(forKey: docId)
        let candidateStrings = pendingIceCandidateStringsByDocId.removeValue(forKey: docId) ?? []

        guard !candidateStrings.isEmpty else { return }

        Task {
            do {
                let candidateDataForFirestore: [String: Any] = [
                    "iceCandidates": FieldValue.arrayUnion(candidateStrings),
                    "updatedAt": FieldValue.serverTimestamp()
                ]
                logger.logRTC("Firebase [\(docId)]: Sending \(candidateStrings.count) ICE candidate(s)")
                try await db.collection("signaling").document(docId).setData(candidateDataForFirestore, merge: true)
            } catch {
                logger.log("Firebase [\(docId)]: Failed to send batched ICE candidates: \(error.localizedDescription)")
            }
        }
    }
}
