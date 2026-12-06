import SwiftUI

struct MatchMakingView: View {
    @EnvironmentObject private var gameManager: GameManager
    @EnvironmentObject private var preferences: Preferences
    let enterTable: () -> Void

    private var identity: PlayerId? { PlayerId(rawValue: preferences.playerId) }

    private var seats: [Player] {
        let players = gameManager.gameState.players
        guard let identity else { return players }
        return players.filter { $0.id == identity } + players.filter { $0.id != identity }
    }

    private var tableReady: Bool {
        identity != nil && gameManager.gameState.currentPhase != .waitingForPlayers &&
            gameManager.gameState.leftPlayer != nil && gameManager.gameState.rightPlayer != nil &&
            gameManager.gameState.dealer != nil
    }

    private var waitingLabel: String {
        guard let identity else { return "Choisissez votre identité pour rejoindre la table." }
        if tableReady { return "La table est prête." }
        let absent = seats.filter { $0.id != identity && !$0.isOnline }.map { $0.id.displayName }
        return absent.isEmpty ? "Préparation de la table…" : "En attente de " + absent.joined(separator: " et ")
    }

    var body: some View {
        GeometryReader { geometry in
            let portraitSize = min((geometry.size.width - 132) / 3, geometry.size.height * 0.30, 300)
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("Salle d’attente")
                        .font(.system(size: 32, weight: .semibold, design: .serif))
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    if identity == nil {
                        Picker("Identité", selection: $preferences.playerId) {
                            Text("Choisir…").tag("")
                            ForEach(PlayerId.allCases, id: \.self) { player in
                                Text(player.displayName).tag(player.rawValue)
                            }
                        }
                        .frame(width: 180)
                    }
                }
                divider

                Spacer(minLength: 0)
                HStack(alignment: .top, spacing: 20) {
                    ForEach(seats) { player in
                        LobbySeat(player: player, isLocal: player.id == identity, size: portraitSize)
                            .frame(maxWidth: .infinity)
                    }
                }
                Spacer(minLength: 0)

                TableCallControls()
                    .disabled(identity == nil)
                divider

                HStack(spacing: 16) {
                    Text(waitingLabel)
                        .font(.system(size: 18, weight: .medium, design: .serif))
                    Spacer()
                    CallJoinButton()
                        .disabled(identity == nil)
                    if tableReady {
                        Button(action: enterTable) {
                            Label("Rejoindre la table", systemImage: "arrow.right")
                                .fontWeight(.semibold)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                        }
                        .controlSize(.large)
                        .buttonStyle(.borderedProminent)
                        .tint(Color(red: 0.08, green: 0.43, blue: 0.24))
                    }
                }
            }
            .padding(.horizontal, 32)
            .padding(.vertical, 28)
            .foregroundStyle(Color(red: 0.97, green: 0.94, blue: 0.88))
        }
        .preferredColorScheme(.dark)
    }

    private var divider: some View {
        Rectangle().fill(.white.opacity(0.24)).frame(height: 1)
    }
}

private struct LobbySeat: View {
    @ObservedObject var player: Player
    let isLocal: Bool
    let size: CGFloat

    private var online: Bool { isLocal || player.isOnline }

    var body: some View {
        VStack(spacing: 7) {
            CallPortrait(player: player, isLocal: isLocal, offline: !online, size: size)
                .overlay {
                    Circle()
                        .strokeBorder(online ? GameVisualStyle.playerAccentHighlight(for: player.id) : .gray, lineWidth: 3)
                }
            Text(player.id.displayName)
                .font(.system(size: 25, weight: .semibold, design: .serif))
            HStack(spacing: 6) {
                if !isLocal {
                    Circle()
                        .fill(online ? Color.green : .gray)
                        .frame(width: 7, height: 7)
                        .accessibilityHidden(true)
                }
                Text(isLocal ? "Vous" : online ? "En ligne" : "Hors ligne")
            }
            .foregroundStyle(.white.opacity(0.78))
        }
        .accessibilityElement(children: .combine)
    }
}
