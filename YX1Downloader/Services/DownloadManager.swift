import Foundation
import UIKit

@MainActor
final class DownloadManager: NSObject, ObservableObject {
    @Published private(set) var tasks: [DownloadTaskItem] = []
    @Published var maxConcurrency: Int = 4 {
        didSet {
            scheduleNextIfNeeded()
        }
    }
    /// 預設關閉單檔分段（1 段），需要時再由使用者手動開啟
    @Published var segmentsPerFile: Int = 1
    @Published var autoSaveToPhotos: Bool = false
    @Published private(set) var autoSaveStatusMessage: String?
    @Published private(set) var detectedRangeSupport: Bool?
    @Published private(set) var totalSpeedBytesPerSec: Double = 0

    private var urlSession: URLSession!
    private var rangeSession: URLSession!
    private var activeTasks: [Int: String] = [:] // URLSessionTask.taskIdentifier -> taskItem.id
    private var sessionTasks: [String: URLSessionDownloadTask] = [:]
    private var rangeTasks: [String: Task<Void, Never>] = [:]
    private var lastSampleBytes: [String: Int64] = [:]
    private var lastSampleTime: [String: Date] = [:]
    private var speedTimer: Timer?
    private let client = AITClient()
    private var rangeProbeTask: Task<Bool, Never>?

    override init() {
        super.init()
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        // 主機可能排隊處理多條連線，放寬閒置逾時避免排隊中的連線被誤判失敗
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 600
        config.httpMaximumConnectionsPerHost = 16
        config.networkServiceType = .responsiveData
        config.waitsForConnectivity = false
        self.urlSession = URLSession(configuration: config, delegate: self, delegateQueue: nil)

        let rangeConfig = URLSessionConfiguration.ephemeral
        rangeConfig.urlCache = nil
        rangeConfig.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        // 分段請求用較短的 15 秒卡頓偵測，避免在 99% 時卡住一整分鐘
        rangeConfig.timeoutIntervalForRequest = 15
        rangeConfig.timeoutIntervalForResource = 300
        rangeConfig.httpMaximumConnectionsPerHost = 16
        rangeConfig.networkServiceType = .responsiveData
        rangeConfig.waitsForConnectivity = false
        self.rangeSession = URLSession(configuration: rangeConfig)
    }

    // MARK: - Storage Paths

    static func destinationURL(for video: VideoFile) -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        return docs
            .appendingPathComponent("YX-1", isDirectory: true)
            .appendingPathComponent(video.dateString, isDirectory: true)
            .appendingPathComponent(video.camera.folderName, isDirectory: true)
            .appendingPathComponent(video.fileName)
    }

    static func alreadyDownloadedAndValid(video: VideoFile) -> Bool {
        let dest = destinationURL(for: video)
        guard FileManager.default.fileExists(atPath: dest.path),
              let attrs = try? FileManager.default.attributesOfItem(atPath: dest.path),
              let fileSize = attrs[.size] as? Int64 else {
            return false
        }
        return video.sizeBytes > 0 ? fileSize == video.sizeBytes : fileSize > 0
    }

    // MARK: - Computed Metrics

    var completedCount: Int {
        tasks.filter { $0.status == .completed }.count
    }

    var failedCount: Int {
        tasks.filter {
            if case .failed = $0.status { return true }
            return false
        }.count
    }

    var remainingCount: Int {
        tasks.filter {
            switch $0.status {
            case .queued, .downloading, .paused: return true
            default: return false
            }
        }.count
    }

    var overallProgress: Double {
        let total = tasks.reduce(Int64(0)) { $0 + max($1.totalBytes, 1) }
        guard total > 0 else { return 0 }
        let downloaded = tasks.reduce(Int64(0)) {
            $0 + ($1.status == .completed ? $1.totalBytes : $1.downloadedBytes)
        }
        return min(1.0, max(0.0, Double(downloaded) / Double(total)))
    }

    var overallETAText: String {
        guard totalSpeedBytesPerSec > 1024 else { return "--" }
        let remainingBytes = tasks.reduce(Int64(0)) { sum, item in
            switch item.status {
            case .queued, .downloading, .paused:
                return sum + max(0, item.totalBytes - item.downloadedBytes)
            default:
                return sum
            }
        }
        guard remainingBytes > 0 else { return "--" }
        let seconds = Int(Double(remainingBytes) / totalSpeedBytesPerSec)
        let mins = seconds / 60
        let secs = seconds % 60
        if mins >= 60 {
            return String(format: "%d時%02d分", mins / 60, mins % 60)
        } else if mins > 0 {
            return String(format: "%d分%02d秒", mins, secs)
        }
        return "\(secs)秒"
    }

    // MARK: - Queue Management

    func enqueue(videos: [VideoFile], skipExisting: Bool = true) {
        for video in videos {
            if let existingIndex = tasks.firstIndex(where: { $0.id == video.path }) {
                switch tasks[existingIndex].status {
                case .failed, .cancelled:
                    tasks[existingIndex].status = .queued
                    tasks[existingIndex].downloadedBytes = 0
                    tasks[existingIndex].resumeData = nil
                default:
                    break
                }
                continue
            }

            var item = DownloadTaskItem(video: video)
            if skipExisting && Self.alreadyDownloadedAndValid(video: video) {
                item.status = .completed
                item.downloadedBytes = video.sizeBytes
                item.localURL = Self.destinationURL(for: video)
            }
            tasks.append(item)
        }
        startSpeedTimerIfNeeded()
        scheduleNextIfNeeded()
    }

    func pause(taskId: String) {
        guard let index = tasks.firstIndex(where: { $0.id == taskId }),
              tasks[index].status == .downloading else { return }

        tasks[index].status = .paused
        tasks[index].speedBytesPerSec = 0

        if let rangeTask = rangeTasks.removeValue(forKey: taskId) {
            rangeTask.cancel()
            scheduleNextIfNeeded()
            return
        }

        if let dlTask = sessionTasks[taskId] {
            dlTask.cancel { [weak self] resumeData in
                Task { @MainActor in
                    guard let self, let idx = self.tasks.firstIndex(where: { $0.id == taskId }) else { return }
                    self.tasks[idx].resumeData = resumeData
                    self.sessionTasks.removeValue(forKey: taskId)
                    self.scheduleNextIfNeeded()
                }
            }
        }
    }

    func resume(taskId: String) {
        guard let index = tasks.firstIndex(where: { $0.id == taskId }),
              tasks[index].status == .paused else { return }
        tasks[index].status = .queued
        scheduleNextIfNeeded()
    }

    func retry(taskId: String) {
        guard let index = tasks.firstIndex(where: { $0.id == taskId }) else { return }
        tasks[index].status = .queued
        tasks[index].downloadedBytes = 0
        tasks[index].speedBytesPerSec = 0
        tasks[index].resumeData = nil
        scheduleNextIfNeeded()
    }

    func redownload(taskId: String) {
        guard let index = tasks.firstIndex(where: { $0.id == taskId }) else { return }
        let dest = Self.destinationURL(for: tasks[index].video)
        try? FileManager.default.removeItem(at: dest)
        tasks[index].status = .queued
        tasks[index].downloadedBytes = 0
        tasks[index].speedBytesPerSec = 0
        tasks[index].localURL = nil
        tasks[index].resumeData = nil
        scheduleNextIfNeeded()
    }

    func cancel(taskId: String) {
        guard let index = tasks.firstIndex(where: { $0.id == taskId }) else { return }
        rangeTasks.removeValue(forKey: taskId)?.cancel()
        sessionTasks[taskId]?.cancel()
        sessionTasks.removeValue(forKey: taskId)
        tasks[index].status = .cancelled
        tasks[index].speedBytesPerSec = 0
        scheduleNextIfNeeded()
    }

    func retryAllFailed() {
        for index in tasks.indices {
            if case .failed = tasks[index].status {
                tasks[index].status = .queued
                tasks[index].downloadedBytes = 0
                tasks[index].resumeData = nil
            }
        }
        scheduleNextIfNeeded()
    }

    func clearFinished() {
        tasks.removeAll { $0.status == .completed || $0.status == .cancelled }
    }

    // MARK: - Scheduling

    private func scheduleNextIfNeeded() {
        let activeCount = tasks.filter { $0.status == .downloading }.count
        UIApplication.shared.isIdleTimerDisabled = activeCount > 0 || remainingCount > 0

        guard activeCount < maxConcurrency else { return }
        let availableSlots = maxConcurrency - activeCount

        let queuedIndices = tasks.indices.filter { tasks[$0].status == .queued }.prefix(availableSlots)
        for idx in queuedIndices {
            startTask(at: idx)
        }

        if tasks.allSatisfy({ $0.status.isFinished }) {
            stopSpeedTimer()
            totalSpeedBytesPerSec = 0
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    private func startTask(at index: Int) {
        let item = tasks[index]
        tasks[index].status = .downloading
        lastSampleBytes[item.id] = item.downloadedBytes
        lastSampleTime[item.id] = Date()
        startSpeedTimerIfNeeded()

        if segmentsPerFile > 1 && item.totalBytes >= 4_194_304 && detectedRangeSupport != false {
            let task = Task { [weak self] in
                guard let self else { return }
                await self.runSegmentedDownload(itemId: item.id, video: item.video, expectedSize: item.totalBytes)
            }
            rangeTasks[item.id] = task
            return
        }

        startSingleStreamTask(item: item)
    }

    private func startSingleStreamTask(item: DownloadTaskItem) {
        let dlTask: URLSessionDownloadTask
        if let resumeData = item.resumeData {
            dlTask = urlSession.downloadTask(withResumeData: resumeData)
        } else {
            var request = URLRequest(url: item.video.downloadURL)
            request.httpMethod = "GET"
            dlTask = urlSession.downloadTask(with: request)
        }

        activeTasks[dlTask.taskIdentifier] = item.id
        sessionTasks[item.id] = dlTask
        dlTask.resume()
    }

    // MARK: - P1 HTTP Range Multi-Segment Download

    private func runSegmentedDownload(itemId: String, video: VideoFile, expectedSize: Int64) async {
        // 首次先探測一次主機是否支援 HTTP 206
        // 只探測一次，避免多個任務同時對主機送出探測請求
        if detectedRangeSupport == nil {
            if rangeProbeTask == nil {
                let probeClient = client
                rangeProbeTask = Task {
                    await probeClient.probeHTTPRange(for: video).supportsRange
                }
            }
            if let probeTask = rangeProbeTask {
                detectedRangeSupport = await probeTask.value
            }
        }

        if detectedRangeSupport == false {
            guard let idx = tasks.firstIndex(where: { $0.id == itemId }),
                  tasks[idx].status == .downloading else { return }
            rangeTasks.removeValue(forKey: itemId)
            startSingleStreamTask(item: tasks[idx])
            return
        }

        let segCount = max(2, segmentsPerFile)
        let chunkSize = expectedSize / Int64(segCount)
        var ranges: [(index: Int, start: Int64, end: Int64)] = []
        for i in 0..<segCount {
            let start = Int64(i) * chunkSize
            let end = (i == segCount - 1) ? (expectedSize - 1) : (start + chunkSize - 1)
            ranges.append((i, start, end))
        }

        let workDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

        let progressTracker = SegmentProgressTracker(count: segCount)

        do {
            try await withThrowingTaskGroup(of: (Int, URL).self) { group in
                for seg in ranges {
                    let partURL = workDir.appendingPathComponent("part_\(seg.index).ts")
                    group.addTask { [rangeSession] in
                        try await Self.downloadSegmentWithRetry(
                            session: rangeSession!,
                            url: video.downloadURL,
                            start: seg.start,
                            end: seg.end,
                            partURL: partURL,
                            maxRetries: 8
                        ) { bytesForSeg in
                            let totalNow = await progressTracker.update(index: seg.index, bytes: bytesForSeg)
                            await MainActor.run {
                                if let idx = self.tasks.firstIndex(where: { $0.id == itemId }) {
                                    self.tasks[idx].downloadedBytes = totalNow
                                }
                            }
                        }
                        return (seg.index, partURL)
                    }
                }

                var parts: [(Int, URL)] = []
                for try await result in group {
                    parts.append(result)
                }
                parts.sort { $0.0 < $1.0 }

                let destURL = Self.destinationURL(for: video)
                let actualSize = try await Task.detached(priority: .utility) {
                    try Self.mergeParts(parts: parts, destURL: destURL, expectedSize: expectedSize)
                }.value

                try? FileManager.default.removeItem(at: workDir)
                rangeTasks.removeValue(forKey: itemId)
                if let idx = tasks.firstIndex(where: { $0.id == itemId }) {
                    tasks[idx].downloadedBytes = actualSize
                    tasks[idx].localURL = destURL
                    tasks[idx].status = .completed
                    tasks[idx].speedBytesPerSec = 0
                }
                autoSaveToPhotosIfNeeded(tsURL: destURL)
                scheduleNextIfNeeded()
            }
        } catch is CancellationError {
            try? FileManager.default.removeItem(at: workDir)
        } catch {
            try? FileManager.default.removeItem(at: workDir)
            rangeTasks.removeValue(forKey: itemId)
            if let idx = tasks.firstIndex(where: { $0.id == itemId }),
               tasks[idx].status == .downloading {
                // 分段下載失敗時不直接判定失敗，自動改用單一連線重新下載整個檔案
                tasks[idx].downloadedBytes = 0
                tasks[idx].resumeData = nil
                lastSampleBytes[itemId] = 0
                lastSampleTime[itemId] = Date()
                startSingleStreamTask(item: tasks[idx])
            }
        }
    }

    private nonisolated static func mergeParts(
        parts: [(Int, URL)],
        destURL: URL,
        expectedSize: Int64
    ) throws -> Int64 {
        try FileManager.default.createDirectory(
            at: destURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if FileManager.default.fileExists(atPath: destURL.path) {
            try FileManager.default.removeItem(at: destURL)
        }
        FileManager.default.createFile(atPath: destURL.path, contents: nil)
        do {
            let outHandle = try FileHandle(forWritingTo: destURL)
            for (_, partURL) in parts {
                let inHandle = try FileHandle(forReadingFrom: partURL)
                while true {
                    let chunk = inHandle.readData(ofLength: 1_048_576)
                    if chunk.isEmpty { break }
                    outHandle.write(chunk)
                }
                try? inHandle.close()
            }
            try outHandle.synchronize()
            try outHandle.close()
        } catch {
            try? FileManager.default.removeItem(at: destURL)
            throw error
        }

        let attrs = try FileManager.default.attributesOfItem(atPath: destURL.path)
        let actualSize = (attrs[.size] as? Int64) ?? 0
        guard actualSize == expectedSize else {
            try? FileManager.default.removeItem(at: destURL)
            throw NSError(
                domain: "YX1Downloader",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "合併後大小不符 (\(actualSize)/\(expectedSize))"]
            )
        }
        return actualSize
    }

    private nonisolated static func downloadSegmentWithRetry(
        session: URLSession,
        url: URL,
        start: Int64,
        end: Int64,
        partURL: URL,
        maxRetries: Int,
        onBytes: @escaping @Sendable (Int64) async -> Void
    ) async throws {
        let expectedLen = end - start + 1
        var lastError: Error?

        // 分段檔只建立一次；斷線後從「已寫入的位置」接續，不再整段重來
        if FileManager.default.fileExists(atPath: partURL.path) {
            try FileManager.default.removeItem(at: partURL)
        }
        FileManager.default.createFile(atPath: partURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: partURL)
        defer { try? handle.close() }

        var written: Int64 = 0          // 已確實寫入磁碟的位元組數
        var failuresWithoutProgress = 0 // 連續「沒有任何進度」的失敗次數

        func flush(_ buffer: inout Data) {
            guard !buffer.isEmpty else { return }
            // 絕不寫超過該分段應有長度（防止主機多送資料）
            let allowed = Int(min(Int64(buffer.count), expectedLen - written))
            if allowed > 0 {
                handle.write(buffer.prefix(allowed))
                written += Int64(allowed)
            }
            buffer.removeAll(keepingCapacity: true)
        }

        while written < expectedLen {
            try Task.checkCancellation()
            let writtenBeforeAttempt = written
            let curStart = start + written
            var buffer = Data()
            buffer.reserveCapacity(131_072)

            do {
                var request = URLRequest(url: url)
                request.httpMethod = "GET"
                request.setValue("bytes=\(curStart)-\(end)", forHTTPHeaderField: "Range")

                let (asyncBytes, response) = try await session.bytes(for: request)
                guard let httpResp = response as? HTTPURLResponse, httpResp.statusCode == 206 else {
                    throw NSError(
                        domain: "YX1Downloader",
                        code: -2,
                        userInfo: [NSLocalizedDescriptionKey: "未回傳 HTTP 206 分段回應"]
                    )
                }

                // 確認主機回傳的起點正確，避免資料錯位造成影片損毀
                if let contentRange = httpResp.value(forHTTPHeaderField: "Content-Range") {
                    let normalizedCR = contentRange.lowercased().replacingOccurrences(of: " ", with: "")
                    if !normalizedCR.hasPrefix("bytes\(curStart)-") {
                        throw NSError(
                            domain: "YX1Downloader",
                            code: -5,
                            userInfo: [NSLocalizedDescriptionKey: "主機回傳分段起點不符 (\(contentRange))"]
                        )
                    }
                }

                for try await byte in asyncBytes {
                    buffer.append(byte)
                    if buffer.count >= 65_536 || written + Int64(buffer.count) >= expectedLen {
                        flush(&buffer)
                        await onBytes(written)
                        if written >= expectedLen { break }
                    }
                }
                flush(&buffer)
                await onBytes(written)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // 斷線前已收到的資料仍是正確的，先寫入再重試
                flush(&buffer)
                await onBytes(written)
                lastError = error
                if (error as NSError).code == -5 { throw error }
            }

            if written >= expectedLen { return }

            if written > writtenBeforeAttempt {
                failuresWithoutProgress = 0
            } else {
                failuresWithoutProgress += 1
            }
            if failuresWithoutProgress >= maxRetries {
                throw lastError ?? NSError(
                    domain: "YX1Downloader",
                    code: -3,
                    userInfo: [NSLocalizedDescriptionKey: "分段不完整 (\(written)/\(expectedLen))"]
                )
            }
            let backoff = UInt64(min(2.0, 0.3 * Double(failuresWithoutProgress + 1)) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: backoff)
        }
    }

    private func autoSaveToPhotosIfNeeded(tsURL: URL) {
        guard autoSaveToPhotos else { return }
        let fileName = tsURL.lastPathComponent
        autoSaveStatusMessage = "正在背景轉存相簿：\(fileName)..."
        Task.detached(priority: .utility) { [weak self] in
            do {
                let mp4URL = try await TSRemuxer.remuxToMP4(tsURL: tsURL)
                try await TSRemuxer.saveMP4ToPhotos(mp4URL: mp4URL)
                await MainActor.run {
                    self?.autoSaveStatusMessage = "已自動轉存相簿：\(fileName)"
                }
            } catch {
                await MainActor.run {
                    self?.autoSaveStatusMessage = "自動轉存失敗 (\(fileName))：\(error.localizedDescription)"
                }
            }
        }
    }

    // MARK: - Speed Sampling

    private func startSpeedTimerIfNeeded() {
        guard speedTimer == nil else { return }
        speedTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.updateSpeedMetrics()
            }
        }
    }

    private func stopSpeedTimer() {
        speedTimer?.invalidate()
        speedTimer = nil
    }

    private func updateSpeedMetrics() {
        let now = Date()
        var aggregateSpeed: Double = 0

        for idx in tasks.indices {
            let id = tasks[idx].id
            guard tasks[idx].status == .downloading else {
                tasks[idx].speedBytesPerSec = 0
                continue
            }

            let currentBytes = tasks[idx].downloadedBytes
            let prevBytes = lastSampleBytes[id] ?? currentBytes
            let prevTime = lastSampleTime[id] ?? now
            let dt = now.timeIntervalSince(prevTime)

            if dt >= 0.3 {
                let speed = max(0, Double(currentBytes - prevBytes) / dt)
                tasks[idx].speedBytesPerSec = speed
                lastSampleBytes[id] = currentBytes
                lastSampleTime[id] = now
                aggregateSpeed += speed
            } else {
                aggregateSpeed += tasks[idx].speedBytesPerSec
            }
        }

        totalSpeedBytesPerSec = aggregateSpeed
    }
}

private actor SegmentProgressTracker {
    private var perSegment: [Int64]

    init(count: Int) {
        self.perSegment = Array(repeating: 0, count: count)
    }

    func update(index: Int, bytes: Int64) -> Int64 {
        guard index >= 0 && index < perSegment.count else { return 0 }
        perSegment[index] = bytes
        return perSegment.reduce(0, +)
    }
}

// MARK: - URLSessionDownloadDelegate

extension DownloadManager: URLSessionDownloadDelegate {
    nonisolated func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let taskId = downloadTask.taskIdentifier
        Task { @MainActor in
            guard let itemId = self.activeTasks[taskId],
                  let idx = self.tasks.firstIndex(where: { $0.id == itemId }) else { return }
            self.tasks[idx].downloadedBytes = totalBytesWritten
            if totalBytesExpectedToWrite > 0 {
                self.tasks[idx].totalBytes = totalBytesExpectedToWrite
            }
        }
    }

    nonisolated func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        let taskId = downloadTask.taskIdentifier
        let tempCopy = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".ts")
        let moveSuccess: Bool
        do {
            if FileManager.default.fileExists(atPath: tempCopy.path) {
                try FileManager.default.removeItem(at: tempCopy)
            }
            try FileManager.default.moveItem(at: location, to: tempCopy)
            moveSuccess = true
        } catch {
            moveSuccess = false
        }

        let responseStatus = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0

        Task { @MainActor in
            guard let itemId = self.activeTasks.removeValue(forKey: taskId),
                  let idx = self.tasks.firstIndex(where: { $0.id == itemId }) else {
                try? FileManager.default.removeItem(at: tempCopy)
                return
            }
            self.sessionTasks.removeValue(forKey: itemId)

            guard moveSuccess else {
                self.tasks[idx].status = .failed("暫存檔寫入失敗")
                self.scheduleNextIfNeeded()
                return
            }

            guard (200...299).contains(responseStatus) || responseStatus == 0 else {
                try? FileManager.default.removeItem(at: tempCopy)
                self.tasks[idx].status = .failed("HTTP \(responseStatus)")
                self.scheduleNextIfNeeded()
                return
            }

            let attrs = try? FileManager.default.attributesOfItem(atPath: tempCopy.path)
            let actualSize = (attrs?[.size] as? Int64) ?? 0
            let expectedSize = self.tasks[idx].totalBytes

            if expectedSize > 0 && actualSize != expectedSize {
                try? FileManager.default.removeItem(at: tempCopy)
                self.tasks[idx].status = .failed("檔案不完整 (\(actualSize)/\(expectedSize) bytes)")
                self.scheduleNextIfNeeded()
                return
            }

            let destURL = Self.destinationURL(for: self.tasks[idx].video)
            do {
                try FileManager.default.createDirectory(
                    at: destURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                if FileManager.default.fileExists(atPath: destURL.path) {
                    try FileManager.default.removeItem(at: destURL)
                }
                try FileManager.default.moveItem(at: tempCopy, to: destURL)
                self.tasks[idx].downloadedBytes = actualSize
                self.tasks[idx].localURL = destURL
                self.tasks[idx].status = .completed
                self.tasks[idx].speedBytesPerSec = 0
                self.autoSaveToPhotosIfNeeded(tsURL: destURL)
            } catch {
                try? FileManager.default.removeItem(at: tempCopy)
                self.tasks[idx].status = .failed("儲存失敗：\(error.localizedDescription)")
            }

            self.scheduleNextIfNeeded()
        }
    }

    nonisolated func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        guard let error else { return }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            return
        }
        let taskId = task.taskIdentifier
        Task { @MainActor in
            guard let itemId = self.activeTasks.removeValue(forKey: taskId),
                  let idx = self.tasks.firstIndex(where: { $0.id == itemId }) else { return }
            self.sessionTasks.removeValue(forKey: itemId)
            self.tasks[idx].status = .failed(error.localizedDescription)
            self.tasks[idx].speedBytesPerSec = 0
            self.scheduleNextIfNeeded()
        }
    }
}
