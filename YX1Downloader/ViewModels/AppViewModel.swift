import Foundation
import SwiftUI

@MainActor
final class AppViewModel: ObservableObject {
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

    // 篩選條件
    @Published var startDate: Date
    @Published var endDate: Date
    @Published var includeOverlapping: Bool = true
    @Published var cameraMode: CameraSelectionMode = .both

    // P1 探測結果
    @Published var rangeProbeResult: RangeProbeResult?
    @Published var isProbingRange: Bool = false

    let client = AITClient()
    let downloadManager = DownloadManager()

    init() {
        let cal = Calendar.current
        let defaultStart = AITParser.dateTimeFormatter.date(from: "2026-12-12 00:00:00") ?? cal.startOfDay(for: Date())
        let defaultEnd = AITParser.dateTimeFormatter.date(from: "2026-12-12 02:00:00") ?? Date()
        self.startDate = defaultStart
        self.endDate = defaultEnd
    }

    var filteredVideos: [PairedVideoItem] {
        AITParser.filterVideos(
            allPairedVideos,
            startDate: startDate,
            endDate: endDate,
            includeOverlapping: includeOverlapping
        )
    }

    var availableDates: [String] {
        Array(Set(allPairedVideos.map(\.dateString))).sorted()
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
            startDate = s
            endDate = e
            cameraMode = .both
            includeOverlapping = true
        }
    }

    func connectAndLoadVideos() async {
        errorMessage = nil
        isCheckingConnection = true
        connectionStatusText = "正在檢查 192.72.1.1..."

        do {
            _ = try await client.checkConnection()
            isConnected = true
            connectionStatusText = "已連線至 YX-1"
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

        // 保守併發數 4，避免對主機造成過大壓力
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

    func selectAllFiltered() {
        selectedIds = Set(filteredVideos.map(\.id))
    }

    func deselectAll() {
        selectedIds.removeAll()
    }

    func enqueueSelected() async {
        let targetItems = filteredVideos.filter { selectedIds.contains($0.id) }
        await enqueueItems(targetItems)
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
}
