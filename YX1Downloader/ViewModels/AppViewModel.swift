import Foundation
import SwiftUI

enum VideoCategoryFilter: String, CaseIterable, Identifiable {
    case all = "全部"
    case normal = "一般"
    case event = "緊急"
    var id: String { rawValue }
}

@MainActor
final class AppViewModel: ObservableObject {
    @Published var hostIP: String = AITClient.currentHostIP {
        didSet {
            let trimmed = hostIP.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                AITClient.currentHostIP = trimmed
            }
        }
    }
    @Published var isDiscoveringIP: Bool = false
    @Published var isConnected: Bool = false
    @Published var isCheckingConnection: Bool = false
    @Published var isLoadingList: Bool = false
    @Published var isVerifyingRear: Bool = false
    @Published var connectionStatusText: String = "尚未連線"
    @Published var loadedVideoCount: Int = 0
    @Published var errorMessage: String?
    @Published var rawDirDebugPreview: String?

    @Published var allPairedVideos: [PairedVideoItem] = []
    @Published var selectedIds: Set<String> = []
    @Published var selectedFilePaths: Set<String> = []

    // 篩選條件（預設不啟用時間篩選，載入後直接顯示全部影片）
    @Published var isTimeFilterEnabled: Bool = false
    @Published var startDate: Date
    @Published var endDate: Date
    @Published var includeOverlapping: Bool = true
    @Published var cameraMode: CameraSelectionMode = .both
    @Published var categoryFilter: VideoCategoryFilter = .all

    // P1 探測結果
    @Published var rangeProbeResult: RangeProbeResult?
    @Published var isProbingRange: Bool = false

    // 主機資訊與 RTSP
    @Published var hostProperties: [HostPropertyItem] = []
    @Published var isLoadingProperties: Bool = false

    // 本機已下載媒體
    @Published var localMediaGroups: [LocalMediaGroup] = []

    let client = AITClient()
    let downloadManager = DownloadManager()

    init() {
        let cal = Calendar.current
        self.startDate = cal.startOfDay(for: Date())
        self.endDate = Date()
        reloadLocalMedia()
    }

    var filteredVideos: [PairedVideoItem] {
        var list = allPairedVideos

        switch categoryFilter {
        case .all:
            break
        case .normal:
            list = list.filter { $0.primaryVideo.category == .normal }
        case .event:
            list = list.filter { $0.primaryVideo.category == .event }
        }

        if isTimeFilterEnabled {
            list = AITParser.filterVideos(
                list,
                startDate: startDate,
                endDate: endDate,
                includeOverlapping: includeOverlapping
            )
        }
        // 最新影片排在最上面（與官方 APP 一致）
        return list.sorted { $0.recordingStart > $1.recordingStart }
    }

    /// 展開為「前、後、前、後」獨立列表項目（依目前鏡頭篩選與排序）
    var flattenedBrowserVideos: [VideoFile] {
        var result: [VideoFile] = []
        for item in filteredVideos {
            switch cameraMode {
            case .both:
                if let front = item.front { result.append(front) }
                if let rear = item.rear { result.append(rear) }
            case .frontOnly:
                if let front = item.front { result.append(front) }
            case .rearOnly:
                if let rear = item.rear { result.append(rear) }
            }
        }
        return result
    }

    var rtspURLs: [String] {
        var urls: [String] = []
        for item in hostProperties {
            let v = item.value.trimmingCharacters(in: .whitespacesAndNewlines)
            if v.lowercased().hasPrefix("rtsp://") {
                if !urls.contains(v) { urls.append(v) }
            } else if v.hasPrefix("/liveRTSP/") || v.hasPrefix("/txRTSP/") {
                let full = "rtsp://\(hostIP)\(v)"
                if !urls.contains(full) { urls.append(full) }
            }
        }
        return urls
    }

    var freeDiskSpaceText: String {
        let homeURL = URL(fileURLWithPath: NSHomeDirectory())
        if let values = try? homeURL.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let bytes = values.volumeAvailableCapacityForImportantUsage {
            return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        }
        return "未知"
    }

    func applyPreset20261212() {
        if let s = AITParser.dateTimeFormatter.date(from: "2026-12-12 00:00:00"),
           let e = AITParser.dateTimeFormatter.date(from: "2026-12-12 02:00:00") {
            isTimeFilterEnabled = true
            startDate = s
            endDate = e
            cameraMode = .both
            includeOverlapping = true
        }
    }

    func autoDetectIP() async {
        isDiscoveringIP = true
        connectionStatusText = "正在自動偵測主機 IP..."
        if let detected = await client.discoverDashcamIP() {
            hostIP = detected
            AITClient.currentHostIP = detected
            connectionStatusText = "已偵測到主機：\(detected)"
        } else {
            connectionStatusText = "未自動偵測到主機，請確認 Wi-Fi 連線"
        }
        isDiscoveringIP = false
    }

    func connectAndLoadVideos() async {
        errorMessage = nil
        isCheckingConnection = true
        connectionStatusText = "正在自動偵測並連線..."

        if let detected = await client.discoverDashcamIP() {
            hostIP = detected
            AITClient.currentHostIP = detected
        }

        do {
            _ = try await client.checkConnection(hostIP: hostIP)
            isConnected = true
            connectionStatusText = "已連線至記錄器 (\(hostIP))"
        } catch {
            isConnected = false
            connectionStatusText = "未連線"
            errorMessage = error.localizedDescription
            isCheckingConnection = false
            return
        }
        isCheckingConnection = false

        isLoadingList = true
        loadedVideoCount = 0
        rawDirDebugPreview = nil
        do {
            let videos = try await client.fetchVideoList(
                pageSize: 500,
                onPageLoaded: { count in
                    Task { @MainActor in
                        self.loadedVideoCount = count
                    }
                },
                onFirstRawSample: { preview in
                    Task { @MainActor in
                        self.rawDirDebugPreview = preview
                    }
                }
            )
            allPairedVideos = videos.map { video in
                if video.camera == .front {
                    return PairedVideoItem(front: video, rear: nil, rearCheckState: .unchecked)
                } else {
                    return PairedVideoItem(front: nil, rear: video, rearCheckState: .available)
                }
            }
            loadedVideoCount = allPairedVideos.count
        } catch {
            errorMessage = "讀取影片清單失敗：\(error.localizedDescription)"
        }
        isLoadingList = false
    }

    func loadHostProperties() async {
        guard !isLoadingProperties else { return }
        isLoadingProperties = true
        do {
            hostProperties = try await client.fetchHostProperties()
        } catch {
            errorMessage = "讀取主機參數失敗：\(error.localizedDescription)"
        }
        isLoadingProperties = false
    }

    func verifyRearForFiltered() async {
        guard isConnected, !isVerifyingRear else { return }
        isVerifyingRear = true
        let targetIds = Set(filteredVideos.filter { $0.front != nil && $0.rearCheckState == .unchecked }.map(\.id))
        await verifyRear(forIds: targetIds)
        isVerifyingRear = false
    }

    private func verifyRear(forIds targetIds: Set<String>) async {
        for idx in allPairedVideos.indices where targetIds.contains(allPairedVideos[idx].id) {
            allPairedVideos[idx].rearCheckState = .checking
        }

        let indices = allPairedVideos.indices.filter { targetIds.contains(allPairedVideos[$0].id) }
        for chunkStart in stride(from: 0, to: indices.count, by: 4) {
            let chunk = Array(indices[chunkStart..<min(chunkStart + 4, indices.count)])
            await withTaskGroup(of: (Int, VideoFile?).self) { group in
                for idx in chunk {
                    if let front = allPairedVideos[idx].front {
                        group.addTask { [client] in
                            let rear = await client.verifyRearFile(for: front)
                            return (idx, rear)
                        }
                    }
                }
                for await (idx, rear) in group {
                    if let rear {
                        allPairedVideos[idx].rear = rear
                        allPairedVideos[idx].rearCheckState = .available
                    } else {
                        allPairedVideos[idx].rearCheckState = .unavailable
                    }
                }
            }
        }
    }

    private var activeRearCheckCount = 0

    func verifyRearIfNeeded(for frontVideo: VideoFile) async {
        guard isConnected, frontVideo.camera == .front, activeRearCheckCount < 4 else { return }
        guard let idx = allPairedVideos.firstIndex(where: { $0.front?.path == frontVideo.path }),
              allPairedVideos[idx].rearCheckState == .unchecked else { return }

        activeRearCheckCount += 1
        defer { activeRearCheckCount = max(0, activeRearCheckCount - 1) }

        allPairedVideos[idx].rearCheckState = .checking
        if let rear = await client.verifyRearFile(for: frontVideo) {
            allPairedVideos[idx].rear = rear
            allPairedVideos[idx].rearCheckState = .available
        } else {
            allPairedVideos[idx].rearCheckState = .unavailable
        }
    }

    func selectAllFiltered() {
        selectedIds = Set(filteredVideos.map(\.id))
        selectedFilePaths = Set(flattenedBrowserVideos.map(\.path))
    }

    func deselectAll() {
        selectedIds.removeAll()
        selectedFilePaths.removeAll()
    }

    func enqueueSelected() async {
        let files = flattenedBrowserVideos.filter { selectedFilePaths.contains($0.path) }
        if !files.isEmpty {
            downloadManager.enqueue(videos: files, skipExisting: true)
            return
        }
        let targetItems = filteredVideos.filter { selectedIds.contains($0.id) }
        await enqueueItems(targetItems)
    }

    func enqueueSingleVideo(_ video: VideoFile) {
        downloadManager.enqueue(videos: [video], skipExisting: true)
    }

    func enqueueAllFiltered() async {
        await enqueueItems(filteredVideos)
    }

    private func enqueueItems(_ items: [PairedVideoItem]) async {
        guard !items.isEmpty else { return }

        if cameraMode != .frontOnly {
            let uncheckedIds = Set(items.filter { $0.front != nil && $0.rearCheckState == .unchecked }.map(\.id))
            if !uncheckedIds.isEmpty {
                isVerifyingRear = true
                await verifyRear(forIds: uncheckedIds)
                isVerifyingRear = false
            }
        }

        let updatedMap = Dictionary(uniqueKeysWithValues: allPairedVideos.map { ($0.id, $0) })
        var filesToDownload: [VideoFile] = []

        for item in items {
            let latest = updatedMap[item.id] ?? item
            switch cameraMode {
            case .both:
                if let front = latest.front { filesToDownload.append(front) }
                if let rear = latest.rear { filesToDownload.append(rear) }
            case .frontOnly:
                if let front = latest.front { filesToDownload.append(front) }
            case .rearOnly:
                if let rear = latest.rear { filesToDownload.append(rear) }
            }
        }

        downloadManager.enqueue(videos: filesToDownload, skipExisting: true)
    }

    func runHTTPRangeProbe() async {
        guard let sample = filteredVideos.first?.front ?? allPairedVideos.first?.front else {
            rangeProbeResult = RangeProbeResult(
                supportsRange: false,
                statusCode: 0,
                contentRange: nil,
                acceptRanges: nil,
                contentLength: nil,
                message: "請先讀取影片清單再進行 Range 探測"
            )
            return
        }
        isProbingRange = true
        rangeProbeResult = await client.probeHTTPRange(for: sample)
        isProbingRange = false
    }

    func reloadLocalMedia() {
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first!
        let root = docs.appendingPathComponent("YX-1", isDirectory: true)
        guard let dateDirs = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) else {
            localMediaGroups = []
            return
        }

        var groupsMap: [String: (date: String, baseKey: String, front: URL?, rear: URL?, mp4F: URL?, mp4R: URL?)] = [:]

        for dateDir in dateDirs {
            let dateStr = dateDir.lastPathComponent
            for lensFolder in ["Front", "Rear"] {
                let dirURL = dateDir.appendingPathComponent(lensFolder, isDirectory: true)
                guard let files = try? fm.contentsOfDirectory(at: dirURL, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) else {
                    continue
                }
                for fileURL in files {
                    let ext = fileURL.pathExtension.lowercased()
                    guard ext == "ts" || ext == "mp4" else { continue }
                    let stem = fileURL.deletingPathExtension().lastPathComponent
                    // 去掉尾碼 F 或 R 作為前後配對鍵
                    let baseKey = (stem.hasSuffix("F") || stem.hasSuffix("R")) ? String(stem.dropLast()) : stem
                    let groupKey = "\(dateStr)/\(baseKey)"
                    var entry = groupsMap[groupKey] ?? (dateStr, baseKey, nil, nil, nil, nil)
                    if lensFolder == "Front" {
                        if ext == "ts" { entry.front = fileURL } else { entry.mp4F = fileURL }
                    } else {
                        if ext == "ts" { entry.rear = fileURL } else { entry.mp4R = fileURL }
                    }
                    groupsMap[groupKey] = entry
                }
            }
        }

        localMediaGroups = groupsMap.map { key, val in
            LocalMediaGroup(
                id: key,
                dateString: val.date,
                baseKey: val.baseKey,
                frontURL: val.front,
                rearURL: val.rear,
                mp4FrontURL: val.mp4F,
                mp4RearURL: val.mp4R
            )
        }
        .sorted { $0.id > $1.id }
    }
}
