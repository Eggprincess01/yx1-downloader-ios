import Foundation

enum AITParser {
    private static let entryRegex: NSRegularExpression = {
        let pattern = #"(/SD/[^\s<>"']+?\.(?:TS|MP4))\s+(\S+)\s+(\d+)\s+(\S+)\s+(\d{4}-\d{2}-\d{2})\s+(\d{2}:\d{2}:\d{2})"#
        return try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }()

    private static let filenameRegex: NSRegularExpression = {
        let pattern = #"FILE(\d{6})-(\d{6})-(\d+)([FR])\.(?:TS|MP4)"#
        return try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }()

    static let dateTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        return formatter
    }()

    private static let tagStripRegex: NSRegularExpression = {
        try! NSRegularExpression(pattern: #"<[^>]+>"#, options: [])
    }()

    private static let fallbackPathRegex: NSRegularExpression = {
        try! NSRegularExpression(pattern: #"(/SD/[^\s<>"']+?\.(?:TS|MP4))"#, options: [.caseInsensitive])
    }()

    private static let fallbackDateTimeRegex: NSRegularExpression = {
        try! NSRegularExpression(pattern: #"(\d{4}-\d{2}-\d{2})\s+(\d{2}:\d{2}:\d{2})"#, options: [])
    }()

    private static let fallbackSizeRegex: NSRegularExpression = {
        try! NSRegularExpression(pattern: #"\b(\d{5,})\b"#, options: [])
    }()

    /// 解析 `Config.cgi?action=dir` 回傳內容（支援純文字、XML 或 HTML 包裝，不假設以換行分隔）
    static func parseDirectoryResponse(_ raw: String) -> [VideoFile] {
        // 先將 XML/HTML 標籤轉為空白，讓標籤分隔的欄位也能被正規表示式正確匹配
        let rawRange = NSRange(raw.startIndex..<raw.endIndex, in: raw)
        let normalized = tagStripRegex.stringByReplacingMatches(in: raw, options: [], range: rawRange, withTemplate: " ")

        let nsRange = NSRange(normalized.startIndex..<normalized.endIndex, in: normalized)
        let matches = entryRegex.matches(in: normalized, options: [], range: nsRange)

        var results: [VideoFile] = []
        results.reserveCapacity(matches.count)

        for match in matches {
            guard
                let pathRange = Range(match.range(at: 1), in: normalized),
                let statusRange = Range(match.range(at: 2), in: normalized),
                let sizeRange = Range(match.range(at: 3), in: normalized),
                let permRange = Range(match.range(at: 4), in: normalized),
                let dateRange = Range(match.range(at: 5), in: normalized),
                let timeRange = Range(match.range(at: 6), in: normalized)
            else { continue }

            let path = String(normalized[pathRange])
            let statusFlag = String(normalized[statusRange])
            let sizeBytes = Int64(normalized[sizeRange]) ?? 0
            let permissions = String(normalized[permRange])
            let dateString = String(normalized[dateRange])
            let timeString = String(normalized[timeRange])

            guard let recordingStart = dateTimeFormatter.date(from: "\(dateString) \(timeString)") else {
                continue
            }

            let fileName = (path as NSString).lastPathComponent
            let (camera, seq) = parseFileNameMetadata(fileName: fileName, path: path)
            let category: VideoCategory = path.localizedCaseInsensitiveContains("/Event/") || path.localizedCaseInsensitiveContains("/Protect/")
                ? .event
                : .normal

            results.append(
                VideoFile(
                    path: path,
                    fileName: fileName,
                    statusFlag: statusFlag,
                    sizeBytes: sizeBytes,
                    permissions: permissions,
                    dateString: dateString,
                    timeString: timeString,
                    recordingStart: recordingStart,
                    camera: camera,
                    category: category,
                    sequenceNumber: seq
                )
            )
        }

        var seenPaths = Set(results.map(\.path))

        // Fallback：針對未被標準格式匹配到的路徑，改以路徑為錨點擷取大小與日期時間
        let pathMatches = fallbackPathRegex.matches(in: normalized, options: [], range: nsRange)
        for (idx, pMatch) in pathMatches.enumerated() {
            guard let pathRange = Range(pMatch.range(at: 1), in: normalized) else { continue }
            let path = String(normalized[pathRange])
            if seenPaths.contains(path) { continue }
            seenPaths.insert(path)
            let sliceStart = pathRange.upperBound
            let sliceEnd: String.Index
            if idx + 1 < pathMatches.count, let nextRange = Range(pathMatches[idx + 1].range(at: 1), in: normalized) {
                sliceEnd = nextRange.lowerBound
            } else {
                sliceEnd = normalized.index(sliceStart, offsetBy: 180, limitedBy: normalized.endIndex) ?? normalized.endIndex
            }
            let window = String(normalized[sliceStart..<sliceEnd])
            let windowNS = NSRange(window.startIndex..<window.endIndex, in: window)

            guard let dtMatch = fallbackDateTimeRegex.firstMatch(in: window, options: [], range: windowNS),
                  let dRange = Range(dtMatch.range(at: 1), in: window),
                  let tRange = Range(dtMatch.range(at: 2), in: window) else {
                continue
            }

            let dateString = String(window[dRange])
            let timeString = String(window[tRange])
            guard let recordingStart = dateTimeFormatter.date(from: "\(dateString) \(timeString)") else {
                continue
            }

            var sizeBytes: Int64 = 0
            if let sMatch = fallbackSizeRegex.firstMatch(in: window, options: [], range: windowNS),
               let sRange = Range(sMatch.range(at: 1), in: window) {
                sizeBytes = Int64(window[sRange]) ?? 0
            }

            let fileName = (path as NSString).lastPathComponent
            let (camera, seq) = parseFileNameMetadata(fileName: fileName, path: path)
            let category: VideoCategory = path.localizedCaseInsensitiveContains("/Event/") || path.localizedCaseInsensitiveContains("/Protect/")
                ? .event
                : .normal

            results.append(
                VideoFile(
                    path: path,
                    fileName: fileName,
                    statusFlag: "",
                    sizeBytes: sizeBytes,
                    permissions: "",
                    dateString: dateString,
                    timeString: timeString,
                    recordingStart: recordingStart,
                    camera: camera,
                    category: category,
                    sequenceNumber: seq
                )
            )
        }

        return results
    }

    static func parseFileNameMetadata(fileName: String, path: String) -> (CameraLens, String?) {
        let nsRange = NSRange(fileName.startIndex..<fileName.endIndex, in: fileName)
        if let match = filenameRegex.firstMatch(in: fileName, options: [], range: nsRange),
           let seqRange = Range(match.range(at: 3), in: fileName),
           let camRange = Range(match.range(at: 4), in: fileName) {
            let seq = String(fileName[seqRange])
            let camChar = String(fileName[camRange]).uppercased()
            return (camChar == "R" ? .rear : .front, seq)
        }

        if path.localizedCaseInsensitiveContains("/R/") {
            return (.rear, nil)
        }
        return (.front, nil)
    }

    /// 由前鏡頭路徑推導對應的後鏡頭路徑（必須再經 HEAD 實測驗證，不可直接假設存在）
    static func deriveRearPath(from frontPath: String) -> String? {
        guard frontPath.contains("/F/") else { return nil }
        var rearPath = frontPath.replacingOccurrences(of: "/F/", with: "/R/")
        if rearPath.hasSuffix("F.TS") {
            rearPath = String(rearPath.dropLast(4)) + "R.TS"
        } else if rearPath.hasSuffix("f.ts") {
            rearPath = String(rearPath.dropLast(4)) + "r.ts"
        } else {
            return nil
        }
        return rearPath
    }

    /// 依真實錄影時間篩選（支援跨日、開始時間基準與重疊區間模式）
    static func filterVideos(
        _ items: [PairedVideoItem],
        startDate: Date,
        endDate: Date,
        includeOverlapping: Bool,
        estimatedDurationSeconds: TimeInterval = 60
    ) -> [PairedVideoItem] {
        guard startDate <= endDate else { return [] }
        return items.filter { item in
            let videoStart = item.recordingStart
            if includeOverlapping {
                let videoEnd = videoStart.addingTimeInterval(estimatedDurationSeconds)
                return videoEnd >= startDate && videoStart <= endDate
            } else {
                return videoStart >= startDate && videoStart <= endDate
            }
        }
    }
}
