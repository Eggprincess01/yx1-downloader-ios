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

    /// 解析 `Config.cgi?action=dir` 回傳內容（支援純文字或 HTML 包裝，不假設以換行分隔）
    static func parseDirectoryResponse(_ raw: String) -> [VideoFile] {
        let nsRange = NSRange(raw.startIndex..<raw.endIndex, in: raw)
        let matches = entryRegex.matches(in: raw, options: [], range: nsRange)

        var results: [VideoFile] = []
        results.reserveCapacity(matches.count)

        for match in matches {
            guard
                let pathRange = Range(match.range(at: 1), in: raw),
                let statusRange = Range(match.range(at: 2), in: raw),
                let sizeRange = Range(match.range(at: 3), in: raw),
                let permRange = Range(match.range(at: 4), in: raw),
                let dateRange = Range(match.range(at: 5), in: raw),
                let timeRange = Range(match.range(at: 6), in: raw)
            else { continue }

            let path = String(raw[pathRange])
            let statusFlag = String(raw[statusRange])
            let sizeBytes = Int64(raw[sizeRange]) ?? 0
            let permissions = String(raw[permRange])
            let dateString = String(raw[dateRange])
            let timeString = String(raw[timeRange])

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
