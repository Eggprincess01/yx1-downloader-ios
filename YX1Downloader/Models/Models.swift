import Foundation

enum CameraLens: String, Codable, CaseIterable, Hashable {
    case front = "F"
    case rear = "R"

    var displayName: String {
        switch self {
        case .front: return "前鏡頭"
        case .rear: return "後鏡頭"
        }
    }

    var folderName: String {
        switch self {
        case .front: return "Front"
        case .rear: return "Rear"
        }
    }
}

enum VideoCategory: String, Codable, CaseIterable, Hashable {
    case normal = "Normal"
    case event = "Event"

    var displayName: String {
        switch self {
        case .normal: return "一般錄影"
        case .event: return "緊急錄影"
        }
    }
}

enum CameraSelectionMode: String, CaseIterable, Identifiable {
    case both = "前後鏡頭"
    case frontOnly = "僅前鏡頭"
    case rearOnly = "僅後鏡頭"

    var id: String { rawValue }
}

struct VideoFile: Identifiable, Hashable, Codable {
    let path: String
    let fileName: String
    let statusFlag: String
    let sizeBytes: Int64
    let permissions: String
    let dateString: String
    let timeString: String
    let recordingStart: Date
    let camera: CameraLens
    let category: VideoCategory
    let sequenceNumber: String?

    var id: String { path }

    var downloadURL: URL {
        URL(string: "\(AITClient.currentBaseURLString)\(path)")!
    }

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
    }

    var sizeMB: Double {
        Double(sizeBytes) / 1_048_576.0
    }
}

enum RearCheckState: Hashable {
    case unchecked
    case checking
    case available
    case unavailable
}

struct PairedVideoItem: Identifiable, Hashable {
    var front: VideoFile?
    var rear: VideoFile?
    var rearCheckState: RearCheckState = .unchecked

    var id: String {
        if let front { return front.path }
        if let rear { return rear.path }
        return UUID().uuidString
    }

    var primaryVideo: VideoFile {
        front ?? rear!
    }

    var dateString: String { primaryVideo.dateString }
    var timeString: String { primaryVideo.timeString }
    var recordingStart: Date { primaryVideo.recordingStart }
    var sequenceNumber: String? { primaryVideo.sequenceNumber }

    var totalBytes: Int64 {
        (front?.sizeBytes ?? 0) + (rear?.sizeBytes ?? 0)
    }
}

enum DownloadTaskStatus: Equatable {
    case queued
    case downloading
    case paused
    case completed
    case failed(String)
    case cancelled

    var label: String {
        switch self {
        case .queued: return "等待中"
        case .downloading: return "下載中"
        case .paused: return "已暫停"
        case .completed: return "已完成"
        case .failed(let reason): return "失敗：\(reason)"
        case .cancelled: return "已取消"
        }
    }

    var isFinished: Bool {
        switch self {
        case .completed, .failed, .cancelled:
            return true
        default:
            return false
        }
    }
}

struct DownloadTaskItem: Identifiable {
    let id: String
    let video: VideoFile
    var status: DownloadTaskStatus = .queued
    var downloadedBytes: Int64 = 0
    var totalBytes: Int64
    var speedBytesPerSec: Double = 0
    var localURL: URL?
    var resumeData: Data?

    init(video: VideoFile) {
        self.id = video.path
        self.video = video
        self.totalBytes = video.sizeBytes
    }

    var progress: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1.0, max(0.0, Double(downloadedBytes) / Double(totalBytes)))
    }

    var percentageText: String {
        String(format: "%.1f%%", progress * 100.0)
    }

    var speedMBpsText: String {
        String(format: "%.2f MB/s", speedBytesPerSec / 1_048_576.0)
    }

    var etaText: String {
        guard status == .downloading, speedBytesPerSec > 1024, totalBytes > downloadedBytes else {
            return "--"
        }
        let remainingSeconds = Int(Double(totalBytes - downloadedBytes) / speedBytesPerSec)
        let mins = remainingSeconds / 60
        let secs = remainingSeconds % 60
        if mins > 0 {
            return String(format: "%d分%02d秒", mins, secs)
        }
        return "\(secs)秒"
    }
}

struct RangeProbeResult {
    let supportsRange: Bool
    let statusCode: Int
    let contentRange: String?
    let acceptRanges: String?
    let contentLength: Int64?
    let message: String
}

struct BenchmarkResult: Identifiable {
    let id = UUID()
    let concurrency: Int
    let totalBytes: Int64
    let elapsedSeconds: Double
    let completedCount: Int
    let failedCount: Int
    let timestamp: Date

    var speedMBps: Double {
        guard elapsedSeconds > 0 else { return 0 }
        return (Double(totalBytes) / 1_048_576.0) / elapsedSeconds
    }
}

struct HostPropertyItem: Identifiable, Hashable {
    let key: String
    let value: String
    var id: String { key }
}

struct LocalMediaGroup: Identifiable, Hashable {
    let id: String
    let dateString: String
    let baseKey: String
    let frontURL: URL?
    let rearURL: URL?
    let mp4FrontURL: URL?
    let mp4RearURL: URL?

    var displayTime: String {
        // 從 FILE261212-000001-000224F.TS 擷取 HH:MM:SS
        let parts = baseKey.split(separator: "-")
        if parts.count >= 2, parts[1].count == 6 {
            let t = String(parts[1])
            let h = t.prefix(2)
            let m = t.dropFirst(2).prefix(2)
            let s = t.dropFirst(4).prefix(2)
            return "\(h):\(m):\(s)"
        }
        return baseKey
    }
}
