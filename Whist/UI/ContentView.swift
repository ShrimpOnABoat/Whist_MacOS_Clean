//
//  ContentView.swift
//  Whist
//
//  Created by Tony Buffard on 2024-11-18.
//  Main view that decides which screen to display.

import AVFoundation
import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var gameManager: GameManager
    @EnvironmentObject private var preferences: Preferences
    @EnvironmentObject private var call: TableCall
    @State private var felt: FeltBackgroundView?
    @State private var showCallControls = false
    @State private var enteredTable = false

    private var inLobby: Bool {
        !enteredTable || PlayerId(rawValue: preferences.playerId) == nil || gameManager.gameState.currentPhase == .waitingForPlayers
    }

    var body: some View {
        ZStack {
            felt?.allowsHitTesting(false).accessibilityHidden(true)
            if inLobby {
                MatchMakingView { enteredTable = true }
            } else {
                GameView(feltColorIndex: felt?.baseColorIndex ?? 0)
                    .overlay(alignment: .topTrailing) {
                        Button {
                            showCallControls.toggle()
                        } label: {
                            Image(systemName: call.isJoined ? "phone.fill" : "phone")
                                .foregroundStyle(call.isJoined ? Color.green : .primary)
                                .padding(7)
                        }
                        .buttonStyle(.bordered)
                        .accessibilityLabel("Appel de la table")
                        .help("Appel de la table")
                        .popover(isPresented: $showCallControls, arrowEdge: .bottom) {
                            VStack(alignment: .trailing, spacing: 14) {
                                TableCallControls()
                                CallJoinButton()
                            }
                            .padding(16)
                            .frame(width: 680)
                        }
                        .padding(12)
                    }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .alert("Réparer la connexion", isPresented: Binding(
            get: { gameManager.networkRepairMessage != nil },
            set: { if !$0 { gameManager.networkRepairMessage = nil } }
        )) {
            Button("OK", role: .cancel) { gameManager.networkRepairMessage = nil }
        } message: {
            Text(gameManager.networkRepairMessage ?? "")
        }
        .task(id: preferences.playerId) {
            if !preferences.playerId.isEmpty { await gameManager.refreshAnnualChampion() }
        }
        // Start P2P networking when view appears or playerId changes
        .onAppear {
            if felt == nil { refreshFelt() }
            if inLobby { call.refreshDevices() }
            identifyAndUpdateLocalPlayer()
        }
        .onDisappear { call.leave() }
        .onChange(of: preferences.selectedFeltIndex) { _ in refreshFelt() }
        .onChange(of: preferences.wearIntensity) { _ in refreshFelt(keepColor: true) }
        .onChange(of: preferences.motif) { _ in refreshFelt(keepColor: true) }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
            Task { await gameManager.refreshAnnualChampion() }
        }
        .onChange(of: preferences.playerId) { _ in
            enteredTable = false
            identifyAndUpdateLocalPlayer()
        }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasConnectedNotification)) { _ in
            if PlayerId(rawValue: preferences.playerId) != nil { call.refreshDevices() }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasDisconnectedNotification)) { _ in
            if PlayerId(rawValue: preferences.playerId) != nil { call.refreshDevices() }
        }
        // Handle app refresh/reactivation (macOS version)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willBecomeActiveNotification)) { _ in
            guard PlayerId(rawValue: preferences.playerId) != nil else { return }
            identifyAndUpdateLocalPlayer()
            call.refreshDevices()
            Task { await gameManager.refreshAnnualChampion() }
        }
    }
    private func refreshFelt(keepColor: Bool = false) {
        let enabledColors = preferences.enabledRandomColors
        let colors = enabledColors.indices.filter { enabledColors[$0] }
        let color = (keepColor ? felt?.baseColorIndex : nil) ?? colors.randomElement() ?? 0
        felt = FeltBackgroundView(
            baseColorIndex: color,
            radialShadingStrength: 0.58,
            wearIntensity: preferences.wearIntensity ? Double.random(in: 0...1) : 0,
            motifVisibility: preferences.motif ? 0.13 : 0,
            motifScale: 0.42,
            showScratches: Bool.random()
        )
    }

    private func identifyAndUpdateLocalPlayer() {
        guard let id = PlayerId(rawValue: preferences.playerId) else { return }
        call.configure(identity: id, connectionManager: gameManager.connectionManager)
        gameManager.updateLocalPlayer(id, name: id.rawValue, image: Image(id.rawValue))
        logger.setLocalPlayer(with: id.rawValue)
        gameManager.startNetworkingIfNeeded()
    }
}
