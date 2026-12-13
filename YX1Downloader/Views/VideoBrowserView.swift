import SwiftUI
import AVKit

struct VideoBrowserView: View {
    @EnvironmentObject var viewModel: AppViewModel
    @Binding var selectedTab: Int
    @State private var previewVideo: VideoFile?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                filterPanel

                if viewModel.flattenedBrowserVideos.isEmpty {
                    ContentUnavailableViewCompat(
                        title: viewModel.allPairedVideos.isEmpty ? "尚未載入影片清單" : "此條件無符合影片",
                        subtitle: viewModel.allPairedVideos.isEmpty
                            ? "請先連上行車記錄器 Wi-Fi 並點擊「主頁 → 連線並重新整理」"
                            : "請調整時間範圍或分類篩選",
                        systemImage: "film.stack"
                    )
                } else {
                    List {
                        Section {
                            ForEach(viewModel.flattenedBrowserVideos) { video in
                                VideoStreamRowView(
                                    video: video,
                                    isSelected: viewModel.selectedFilePaths.contains(video.path),
                                    onToggleSelect: { toggleSelection(video.path) },
                                    onPreview: { previewVideo = video }
                                )
                                .task {
                                    if video.camera == .front && viewModel.cameraMode != .frontOnly {
                                        await viewModel.verifyRearIfNeeded(for: video)
                                    }
                                }
                            }
                        } header: {
                            HStack {
                                Text("共 \(viewModel.flattenedBrowserVideos.count) 部（最新優先 · 前後交錯）")
                                Spacer()
                                if viewModel.isVerifyingRear {
                                    Text("檢查後鏡頭中...")
                                        .font(.caption2)
                                        .foregroundStyle(.orange)
                                }
                            }
                        }
                    }
                    .listStyle(.plain)
                }

                bottomActionBar
            }
            .navigationTitle("影片瀏覽")
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button(viewModel.selectedFilePaths.count == viewModel.flattenedBrowserVideos.count && !viewModel.flattenedBrowserVideos.isEmpty ? "取消全選" : "全選") {
                        if viewModel.selectedFilePaths.count == viewModel.flattenedBrowserVideos.count {
                            viewModel.deselectAll()
                        } else {
                            viewModel.selectAllFiltered()
                        }
                    }
                    .disabled(viewModel.flattenedBrowserVideos.isEmpty)

                    Button("驗證全部後鏡頭") {
                        Task { await viewModel.verifyRearForFiltered() }
                    }
                    .disabled(viewModel.filteredVideos.isEmpty || viewModel.isVerifyingRear || !viewModel.isConnected)
                }
            }
            .sheet(item: $previewVideo) { video in
                RemotePreviewPlayerSheet(video: video) {
                    viewModel.enqueueSingleVideo(video)
                    previewVideo = nil
                    selectedTab = 2
                }
            }
        }
    }

    private var filterPanel: some View {
        VStack(spacing: 8) {
            HStack {
                Toggle("啟用時間篩選", isOn: $viewModel.isTimeFilterEnabled)
                    .font(.subheadline)
                Spacer()
                Picker("鏡頭", selection: $viewModel.cameraMode) {
                    ForEach(CameraSelectionMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.menu)
            }

            Picker("分類", selection: $viewModel.categoryFilter) {
                ForEach(VideoCategoryFilter.allCases) { cat in
                    Text(cat.rawValue).tag(cat)
                }
            }
            .pickerStyle(.segmented)

            if viewModel.isTimeFilterEnabled {
                DatePicker("開始時間", selection: $viewModel.startDate, displayedComponents: [.date, .hourAndMinute])
                    .font(.subheadline)
                DatePicker("結束時間", selection: $viewModel.endDate, displayedComponents: [.date, .hourAndMinute])
                    .font(.subheadline)
                Toggle("包含重疊區間", isOn: $viewModel.includeOverlapping)
                    .font(.caption)
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(Color(.secondarySystemBackground))
    }

    private var bottomActionBar: some View {
        HStack(spacing: 12) {
            Button {
                Task {
                    await viewModel.enqueueSelected()
                    selectedTab = 2
                }
            } label: {
                Text("下載已選 (\(viewModel.selectedFilePaths.count))")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(viewModel.selectedFilePaths.isEmpty)

            Button {
                Task {
                    await viewModel.enqueueAllFiltered()
                    selectedTab = 2
                }
            } label: {
                Text("下載全部 (\(viewModel.flattenedBrowserVideos.count))")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(viewModel.flattenedBrowserVideos.isEmpty || viewModel.isVerifyingRear)
        }
        .padding()
        .background(Color(.systemBackground))
    }

    private func toggleSelection(_ path: String) {
        if viewModel.selectedFilePaths.contains(path) {
            viewModel.selectedFilePaths.remove(path)
        } else {
            viewModel.selectedFilePaths.insert(path)
        }
    }
}

private struct VideoStreamRowView: View {
    let video: VideoFile
    let isSelected: Bool
    let onToggleSelect: () -> Void
    let onPreview: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button(action: onToggleSelect) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                    .font(.title3)
            }
            .buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(video.camera.displayName)
                        .font(.caption2.bold())
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(video.camera == .front ? Color.blue.opacity(0.15) : Color.green.opacity(0.15))
                        .foregroundStyle(video.camera == .front ? .blue : .green)
                        .clipShape(Capsule())

                    if video.category == .event {
                        Text("緊急")
                            .font(.caption2.bold())
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.red.opacity(0.15))
                            .foregroundStyle(.red)
                            .clipShape(Capsule())
                    }

                    Text("\(video.dateString) \(video.timeString)")
                        .font(.subheadline.bold())

                    Spacer()

                    if let seq = video.sequenceNumber {
                        Text("#\(seq)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                HStack {
                    Text(video.fileName)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Text(video.formattedSize)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            Button {
                onPreview()
            } label: {
                Label("預覽", systemImage: "play.circle.fill")
                    .font(.caption)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.vertical, 4)
    }
}

private struct RemotePreviewPlayerSheet: View {
    let video: VideoFile
    let onDownload: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?
    @State private var errorText: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                if let player {
                    VideoPlayer(player: player)
                        .frame(minHeight: 260)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                } else if let errorText {
                    Text(errorText)
                        .font(.caption)
                        .foregroundStyle(.red)
                } else {
                    ProgressView("正在載入線上預覽串流...")
                        .frame(minHeight: 260)
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(video.camera.displayName)
                            .font(.caption.bold())
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(video.camera == .front ? Color.blue.opacity(0.15) : Color.green.opacity(0.15))
                            .clipShape(Capsule())
                        Text("\(video.dateString) \(video.timeString)")
                            .font(.headline)
                        Spacer()
                        Text(video.formattedSize)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Text(video.fileName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Button {
                    player?.pause()
                    onDownload()
                } label: {
                    Label("下載這段影片（\(video.formattedSize)）", systemImage: "arrow.down.circle.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)

                Spacer()
            }
            .padding()
            .navigationTitle("線上預覽")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("關閉") {
                        player?.pause()
                        dismiss()
                    }
                }
            }
            .onAppear {
                if let playlistURL = LocalHLSServer.shared.registerRemotePlaylistURL(for: video.downloadURL) {
                    let avPlayer = AVPlayer(url: playlistURL)
                    self.player = avPlayer
                    avPlayer.play()
                } else {
                    self.errorText = "無法啟動本機串流預覽伺服器"
                }
            }
            .onDisappear {
                player?.pause()
            }
        }
    }
}

private struct ContentUnavailableViewCompat: View {
    let title: String
    let subtitle: String
    let systemImage: String

    var body: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: systemImage)
                .font(.system(size: 44))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.headline)
            Text(subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Spacer()
        }
    }
}
