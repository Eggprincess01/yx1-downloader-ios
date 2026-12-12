import Foundation
import UIKit

@MainActor
final class DownloadManager: NSObject, ObservableObject {
    @Published private(set) var tasks: [DownloadTaskItem] = []
    @Published var maxConcurrency: Int = 2 {
        didSet {
            scheduleNextIfNeeded()
        }
    }
    @Published private(set) var totalSpeedBytesPerSec: Double = 0
    @Published private(set) var benchmarkResults: [BenchmarkResult] = []
    @Published private(set) var isRunningBenchmark: Bool = false

    private var urlSession: URLSession!
    private var activeTasks: [Int: String] = [:] // URLSessionTask.taskIdentifier -> taskItem.id
    private var sessionTasks: [String: URLSessionDownloadTask] = [:]
    private var lastSampleBytes: [String: Int64] = [:]
    private var lastSampleTime: [String: Date] = [:]
    private var speedTimer: Timer?

    override init() {
        super.init()
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 600
        config.httpMaximumConnectionsPerHost = 8
        config.waitsForConnectivity = false
        self.urlSession = URLSession(configuration: config, delegate: self, delegateQueue: nil)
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
                if case .failed = tasks[existingIndex].status {
                    tasks[existingIndex].status = .queued
                    tasks[existingIndex].downloadedBytes = 0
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
              tasks[index].status == .downloading,
              let dlTask = sessionTasks[taskId] else { return }

        tasks[index].status = .paused
        tasks[index].speedBytesPerSec = 0
        dlTask.cancel { [weak self] resumeData in
            Task { @MainActor in
                guard let self, let idx = self.tasks.firstIndex(where: { $0.id == taskId }) else { return }
                self.tasks[idx].resumeData = resumeData
                self.sessionTasks.removeValue(forKey: taskId)
                self.scheduleNextIfNeeded()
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
        startSpeedTimerIfNeeded()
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
        // 先同步將暫存檔移到安全暫存位置，避免系統在 async 切換前清理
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

            // 完整性驗證：比對實際位元組數，未完整不得標記為成功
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
