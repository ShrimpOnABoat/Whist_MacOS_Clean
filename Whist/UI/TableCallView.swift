import SwiftUI
import WebRTC

struct CallPortrait: View {
    @EnvironmentObject private var call: TableCall
    @ObservedObject var player: Player
    let isLocal: Bool
    let offline: Bool
    let size: CGFloat

    private var avatar: some View {
        (player.image ?? Image(player.id.rawValue))
            .resizable()
            .scaledToFit()
    }

    var body: some View {
        ZStack {
            Circle().fill(
                LinearGradient(
                    colors: [GameVisualStyle.playerAccentHighlight(for: player.id),
                             GameVisualStyle.playerAccent(for: player.id),
                             GameVisualStyle.playerAccentShadow(for: player.id)],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                )
            )
            avatar
            if !offline, let track = call.video(for: player.id, local: isLocal) {
                CallVideoView(track: track)
                    .scaleEffect(x: isLocal ? -1 : 1, y: 1)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .grayscale(offline ? 1 : 0)
        .opacity(offline ? 0.72 : 1)
        .overlay(alignment: .bottom) {
            if !offline, call.activeSpeakers.contains(player.id) {
                Image(systemName: "waveform")
                    .font(.system(size: max(11, min(size * 0.11, 22)), weight: .semibold))
                    .foregroundStyle(.green)
                    .padding(4)
                    .background(.black.opacity(0.62), in: Capsule())
                    .padding(.bottom, size * 0.04)
                    .accessibilityLabel("Parle")
            }
        }
    }
}

private struct CallVideoView: NSViewRepresentable {
    let track: RTCVideoTrack

    final class Coordinator {
        var track: RTCVideoTrack?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> RTCMTLNSVideoView {
        let view = RTCMTLNSVideoView(frame: .zero)
        view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        view.setContentHuggingPriority(.defaultLow, for: .vertical)
        return view
    }

    func updateNSView(_ view: RTCMTLNSVideoView, context: Context) {
        guard context.coordinator.track != track else { return }
        context.coordinator.track?.remove(view)
        context.coordinator.track = track
        track.add(view)
    }

    static func dismantleNSView(_ view: RTCMTLNSVideoView, coordinator: Coordinator) {
        coordinator.track?.remove(view)
        coordinator.track = nil
    }
}

struct TableCallControls: View {
    @EnvironmentObject private var call: TableCall

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .center, spacing: 15) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Caméra").font(.subheadline.weight(.semibold))
                    HStack {
                        Picker("Caméra", selection: Binding(get: { call.cameraID }, set: call.selectCamera)) {
                            if call.cameras.isEmpty {
                                Text("Aucune caméra").tag("")
                            }
                            ForEach(call.cameras, id: \.uniqueID) { camera in
                                Text(camera.localizedName).tag(camera.uniqueID)
                            }
                        }
                        .labelsHidden()
                        .disabled(call.cameras.isEmpty)
                        deviceButton(
                            enabled: call.cameraEnabled,
                            icon: "video.fill", offIcon: "video.slash",
                            label: call.cameraEnabled ? "Couper la caméra" : "Activer la caméra",
                            action: call.toggleCamera
                        )
                        .disabled(call.cameras.isEmpty)
                    }
                }

                Divider().frame(height: 42)
                VStack(alignment: .leading, spacing: 5) {
                    Text("Microphone").font(.subheadline.weight(.semibold))
                    HStack {
                        Button {
                            if let settings = URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension") {
                                NSWorkspace.shared.open(settings)
                            }
                        } label: {
                            Label(call.systemMicrophoneName, systemImage: "gearshape")
                                .lineLimit(1)
                                .frame(maxWidth: .infinity)
                        }
                        .help("Choisir l’entrée dans Réglages Système > Son")
                        deviceButton(
                            enabled: call.microphoneEnabled,
                            icon: "mic.fill", offIcon: "mic.slash",
                            label: call.microphoneEnabled ? "Couper le microphone" : "Activer le microphone",
                            action: call.toggleMicrophone
                        )
                        .disabled(call.sharedAudioWith != nil)
                    }
                }

                Divider().frame(height: 42)
                VStack(alignment: .leading, spacing: 5) {
                    Text("Audio partagé").font(.subheadline.weight(.semibold))
                    Menu {
                        Button("Désactivé") { call.useSharedAudio(from: nil) }
                        ForEach(call.audioHosts, id: \.self) { player in
                            Button("Utiliser l’audio de \(player.displayName)") { call.useSharedAudio(from: player) }
                        }
                        if call.audioHosts.isEmpty {
                            Text("Aucun micro disponible dans l’appel")
                        }
                    } label: {
                        Text(call.sharedAudioWith?.displayName ?? "Désactivé")
                    }
                    .help("Si vous êtes dans la même pièce, utilisez le microphone et les haut-parleurs de l’autre joueur.")
                    .disabled(!call.isJoined)
                }
                .frame(minWidth: 108)
            }
            if let status = call.status {
                Text(status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(15)
        .background(.black.opacity(0.34), in: RoundedRectangle(cornerRadius: 14))
        .overlay {
            RoundedRectangle(cornerRadius: 14).strokeBorder(.white.opacity(0.23))
        }

    }

    private func deviceButton(
        enabled: Bool, icon: String, offIcon: String, label: String, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: enabled ? icon : offIcon)
                .frame(width: 20)
                .foregroundStyle(enabled ? Color.green : .secondary)
        }
        .accessibilityLabel(label)
        .help(label)
    }
}

struct CallJoinButton: View {
    @EnvironmentObject private var call: TableCall

    var body: some View {
        Button {
            if call.isJoined { call.leave() } else { call.join() }
        } label: {
            Label(call.isJoined ? "Quitter l’appel" : "Rejoindre l’appel",
                  systemImage: call.isJoined ? "phone.down.fill" : "phone.fill")
                .fontWeight(.semibold)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
        }
        .controlSize(.large)
        .buttonStyle(.borderedProminent)
        .tint(call.isJoined ? Color(red: 0.62, green: 0.17, blue: 0.19) : Color(red: 0.08, green: 0.43, blue: 0.24))
    }
}
