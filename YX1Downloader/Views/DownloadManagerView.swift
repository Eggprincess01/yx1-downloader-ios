import SwiftUI

struct DownloadManagerView: View {
    @EnvironmentObject var viewModel: AppViewModel
    @ObservedObject private var manager: DownloadManager

    private let concurrencyOptions = [1, 2, 4, 6, 8, 10, 12]
    private let segmentOptions = [1, 2, 4]

    init() {
        // Placeholder; replaced by environmentObject in body via viewModel.downloadManager
        _manager = ObservedObject(wrappedValue: DownloadManager())
    }

    var body: some View {
        DownloadManagerContent(
            manager: viewModel.downloadManager,
            concurrencyOptions: concurrencyOptions,
            segmentOptions: segmentOptions
        )
    }
}

private struct DownloadManagerContent: View {
    @ObservedObject var manager: DownloadManager
    let concurrencyOptions: [Int]
    let segmentOptions: [Int]

    var body: some View {
        NavigationStack {
            List {
                Section("整體進度與並行設定") {
                    VStack(alignment: .leading, spacing: 8) {
                        ProgressView(value: manager.overallProgress)
                        HStack {
                            Text(String(format: "%.1f%%", manager.overallProgress * 100))
                                .font(.headline)
                            Spacer()
                            Text(String(format: "%.2f MB/s", manager.totalSpeedBytesPerSec / 1_048_576.0))
                                .font(.subheadline)
                                .foregroundStyle(.blue)
                            Text("· 預估剩餘 \(manager.overallETAText)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        HStack {
                            Text("完成 \(manager.completedCount)")
                                .foregroundStyle(.green)
                            Text("· 剩餘 \(manager.remainingCount)")
                            Text("· 失敗 \(manager.failedCount)")
                                .foregroundStyle(manager.failedCount > 0 ? .red : .secondary)
                        }
                        .font(.caption)
                    }

                    Picker("同時下載數量", selection: $manager.maxConcurrency) {
                        ForEach(concurrencyOptions, id: \.self) { count in
                            Text("\(count)").tag(count)
                        }
                    }
                    .pickerStyle(.segmented)

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("單檔分段（HTTP Range 206）")
                                .font(.caption)
                            Spacer()
                            if let supported = manager.detectedRangeSupport {
                                Text(supported ? "主機支援 206" : "不支援（自動單段）")
                                    .font(.caption2)
                                    .foregroundStyle(supported ? .green : .orange)
                            }
                        }
                        Picker("單檔分段", selection: $manager.segmentsPerFile) {
                            ForEach(segmentOptions, id: \.self) { seg in
                                Text(seg == 1 ? "關閉 (1段)" : "\(seg) 段").tag(seg)
                            }
                        }
                        .pickerStyle(.segmented)
                    }

                    Toggle("下載完成自動無損轉 MP4 存相簿", isOn: $manager.autoSaveToPhotos)
                        .font(.subheadline)

                    if manager.failedCount > 0 {
                        Button("全部失敗重試") {
                            manager.retryAllFailed()
                        }
                    }
                }

                Section("下載任務清單 (\(manager.tasks.count))") {
                    if manager.tasks.isEmpty {
                        Text("尚無下載任務，請從「影片瀏覽」加入影片")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(manager.tasks) { task in
                            DownloadTaskRow(task: task, manager: manager)
                        }
                    }
                }
            }
            .navigationTitle("下載管理")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("清除已完成") {
                        manager.clearFinished()
                    }
                    .disabled(manager.completedCount == 0)
                }
            }
        }
    }
}

private struct DownloadTaskRow: View {
    let task: DownloadTaskItem
    @ObservedObject var manager: DownloadManager

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(task.video.camera.displayName)
                    .font(.caption2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(task.video.camera == .front ? Color.blue.opacity(0.15) : Color.green.opacity(0.15))
                    .clipShape(Capsule())

                Text(task.video.fileName)
                    .font(.subheadline)
                    .lineLimit(1)

                Spacer()
                Text(task.status.label)
                    .font(.caption)
                    .foregroundStyle(statusColor)
            }

            Text("\(task.video.dateString) \(task.video.timeString)")
                .font(.caption2)
                .foregroundStyle(.secondary)

            ProgressView(value: task.progress)

            HStack {
                Text("\(ByteCountFormatter.string(fromByteCount: task.downloadedBytes, countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: task.totalBytes, countStyle: .file))")
                Spacer()
                if task.status == .downloading {
                    Text("\(task.speedMBpsText) · 剩 \(task.etaText)")
                } else {
                    Text(task.percentageText)
                }
            }
            .font(.caption2)
            .foregroundStyle(.secondary)

            HStack(spacing: 12) {
                switch task.status {
                case .downloading:
                    Button("暫停") { manager.pause(taskId: task.id) }
                    Button("取消", role: .destructive) { manager.cancel(taskId: task.id) }
                case .paused:
                    Button("繼續") { manager.resume(taskId: task.id) }
                    Button("取消", role: .destructive) { manager.cancel(taskId: task.id) }
                case .failed:
                    Button("重試") { manager.retry(taskId: task.id) }
                case .completed:
                    Button("重新下載") { manager.redownload(taskId: task.id) }
                case .queued:
                    Button("取消", role: .destructive) { manager.cancel(taskId: task.id) }
                case .cancelled:
                    Button("重新下載") { manager.retry(taskId: task.id) }
                }
            }
            .font(.caption)
            .buttonStyle(.borderless)
        }
        .padding(.vertical, 4)
    }

    private var statusColor: Color {
        switch task.status {
        case .completed: return .green
        case .downloading: return .blue
        case .failed: return .red
        case .paused: return .orange
        case .queued, .cancelled: return .secondary
        }
    }
}
