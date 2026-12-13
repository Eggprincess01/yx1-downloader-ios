import SwiftUI
import AVKit

struct LocalMediaView: View {
    @EnvironmentObject var viewModel: AppViewModel
    @State private var activePlayerGroup: LocalMediaGroup?
    @State private var remuxStatusMessage: String?
    @State private var isRemuxing: Bool = false

    var body: some View {
        NavigationStack {
            List {
                if let msg = remuxStatusMessage {
                    Section {
                        HStack {
                            if isRemuxing { ProgressView().padding(.trailing, 4) }
                            Text(msg)
                                .font(.caption)
                                .foregroundStyle(isRemuxing ? Color.secondary : Color.green)
                        }
                    }
                }

                if viewModel.localMediaGroups.isEmpty {
                    Section {
                        VStack(spacing: 10) {
                            Image(systemName: "folder.badge.questionmark")
                                .font(.system(size: 36))
                                .foregroundStyle(.secondary)
                            Text("尚無已下載的本機影片")
                                .font(.headline)
                            Text("請先從「影片瀏覽」下載影片，完成後即可在此播放、雙鏡頭同步檢視或無損轉存相簿。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 24)
                    }
                } else {
                    Section("已下載影片 (\(viewModel.localMediaGroups.count) 組)") {
                        ForEach(viewModel.localMediaGroups) { group in
                            LocalMediaRow(
                                group: group,
                                onPlay: { activePlayerGroup = group },
                                onSaveToPhotos: { lens in
                                    Task { await convertAndSave(group: group, lens: lens) }
                                }
                            )
                        }
                    }
                }
            }
            .navigationTitle("本機媒體")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        viewModel.reloadLocalMedia()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                }
            }
            .onAppear {
                viewModel.reloadLocalMedia()
            }
            .sheet(item: $activePlayerGroup) { group in
                DualSyncPlayerSheet(group: group)
            }
        }
    }

    private func convertAndSave(group: LocalMediaGroup, lens: CameraLens) async {
        let tsURL = (lens == .front) ? group.frontURL : group.rearURL
        let existingMP4 = (lens == .front) ? group.mp4FrontURL : group.mp4RearURL
        guard let targetTS = tsURL ?? existingMP4 else { return }

        isRemuxing = true
        remuxStatusMessage = "正在無損轉封裝 \(lens.displayName) MP4（保留原始 TS）..."
        do {
            let mp4URL: URL
            if let existingMP4 {
                mp4URL = existingMP4
            } else {
                mp4URL = try await TSRemuxer.remuxToMP4(tsURL: targetTS)
            }
            try await TSRemuxer.saveMP4ToPhotos(mp4URL: mp4URL)
            viewModel.reloadLocalMedia()
            remuxStatusMessage = "已將 \(group.dateString) \(group.displayTime)（\(lens.displayName)）無損存入「照片」相簿！"
        } catch {
            remuxStatusMessage = "轉存失敗：\(error.localizedDescription)"
        }
        isRemuxing = false
    }
}

private struct LocalMediaRow: View {
    let group: LocalMediaGroup
    let onPlay: () -> Void
    let onSaveToPhotos: (CameraLens) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("\(group.dateString) \(group.displayTime)")
                    .font(.headline)
                Spacer()
                Button("播放") { onPlay() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }

            HStack(spacing: 10) {
                if let frontURL = group.frontURL {
                    Menu {
                        Button("無損轉 MP4 存入照片") { onSaveToPhotos(.front) }
                        ShareLink(item: group.mp4FrontURL ?? frontURL) {
                            Label("分享 / 另存檔案", systemImage: "square.and.arrow.up")
                        }
                    } label: {
                        Label(group.mp4FrontURL != nil ? "前鏡頭 (含MP4)" : "前鏡頭 (TS)", systemImage: "video")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }

                if let rearURL = group.rearURL {
                    Menu {
                        Button("無損轉 MP4 存入照片") { onSaveToPhotos(.rear) }
                        ShareLink(item: group.mp4RearURL ?? rearURL) {
                            Label("分享 / 另存檔案", systemImage: "square.and.arrow.up")
                        }
                    } label: {
                        Label(group.mp4RearURL != nil ? "後鏡頭 (含MP4)" : "後鏡頭 (TS)", systemImage: "video.fill")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            }
        }
        .padding(.vertical, 4)
    }
}

private struct DualSyncPlayerSheet: View {
    let group: LocalMediaGroup
    @Environment(\.dismiss) private var dismiss

    @State private var frontPlayer: AVPlayer?
    @State private var rearPlayer: AVPlayer?
    @State private var isPlaying: Bool = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                if let frontPlayer {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("前鏡頭")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        VideoPlayer(player: frontPlayer)
                            .frame(minHeight: 210)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                    }
                }

                if let rearPlayer {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("後鏡頭")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        VideoPlayer(player: rearPlayer)
                            .frame(minHeight: 210)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                    }
                }

                HStack(spacing: 20) {
                    Button {
                        toggleSyncPlay()
                    } label: {
                        Label(isPlaying ? "同步暫停" : "雙鏡頭同步播放", systemImage: isPlaying ? "pause.fill" : "play.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)

                    Button {
                        seekBoth(to: .zero)
                    } label: {
                        Label("回到開頭", systemImage: "backward.end.fill")
                    }
                    .buttonStyle(.bordered)
                }
                .padding(.top, 4)

                Spacer()
            }
            .padding()
            .navigationTitle("\(group.dateString) \(group.displayTime)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("關閉") {
                        frontPlayer?.pause()
                        rearPlayer?.pause()
                        dismiss()
                    }
                }
            }
            .onAppear {
                setupPlayers()
            }
            .onDisappear {
                frontPlayer?.pause()
                rearPlayer?.pause()
            }
        }
    }

    private func setupPlayers() {
        if let fURL = group.mp4FrontURL ?? group.frontURL {
            let playURL = (fURL.pathExtension.lowercased() == "ts")
                ? (LocalHLSServer.shared.registerAndPlaylistURL(for: fURL) ?? fURL)
                : fURL
            frontPlayer = AVPlayer(url: playURL)
        }
        if let rURL = group.mp4RearURL ?? group.rearURL {
            let playURL = (rURL.pathExtension.lowercased() == "ts")
                ? (LocalHLSServer.shared.registerAndPlaylistURL(for: rURL) ?? rURL)
                : rURL
            let player = AVPlayer(url: playURL)
            player.isMuted = true
            rearPlayer = player
        }
        toggleSyncPlay()
    }

    private func toggleSyncPlay() {
        if isPlaying {
            frontPlayer?.pause()
            rearPlayer?.pause()
            isPlaying = false
        } else {
            frontPlayer?.play()
            rearPlayer?.play()
            isPlaying = true
        }
    }

    private func seekBoth(to time: CMTime) {
        frontPlayer?.seek(to: time)
        rearPlayer?.seek(to: time)
    }
}
