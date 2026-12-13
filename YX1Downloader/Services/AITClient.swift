import Foundation

enum AITClientError: LocalizedError {
    case invalidURL
    case notConnectedToDashcam(String)
    case httpError(Int)
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "無效的主機網址"
        case .notConnectedToDashcam(let detail):
            return "無法連線至記錄器 (\(AITClient.currentHostIP))：\(detail)"
        case .httpError(let code):
            return "主機回傳 HTTP 錯誤碼：\(code)"
        case .invalidResponse:
            return "無法解析主機回應內容"
        }
    }
}

final class AITClient {
    static var currentHostIP: String = "192.72.1.1"
    static var currentBaseURLString: String { "http://\(currentHostIP)" }

    private let session: URLSession

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 30
        config.waitsForConnectivity = false
        self.session = URLSession(configuration: config)
    }

    /// 自動偵測目前 Wi-Fi 網段內的行車記錄器 IP
    func discoverDashcamIP() async -> String? {
        let candidates = NetworkDiscovery.candidateHostIPs()
        return await withTaskGroup(of: String?.self) { group in
            for ip in candidates {
                group.addTask { [session] in
                    guard let url = URL(string: "http://\(ip)/cgi-bin/Config.cgi?action=get&property=App.TimeOut") else {
                        return nil
                    }
                    var request = URLRequest(url: url)
                    request.httpMethod = "GET"
                    request.timeoutInterval = 1.5
                    do {
                        let (data, resp) = try await session.data(for: request)
                        guard let httpResp = resp as? HTTPURLResponse, (200...299).contains(httpResp.statusCode) else {
                            return nil
                        }
                        let text = String(data: data, encoding: .utf8) ?? ""
                        if text.contains("OK") || text.contains("App.TimeOut") {
                            return ip
                        }
                    } catch {}
                    return nil
                }
            }
            for await result in group {
                if let found = result {
                    group.cancelAll()
                    return found
                }
            }
            return nil
        }
    }

    /// 唯讀連線檢查：確認手機已連上行車記錄器 Wi-Fi 才發送後續請求
    func checkConnection(hostIP: String = AITClient.currentHostIP) async throws -> Bool {
        guard let url = URL(string: "http://\(hostIP)/cgi-bin/Config.cgi?action=get&property=App.TimeOut") else {
            throw AITClientError.invalidURL
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 3.0

        do {
            let (data, response) = try await session.data(for: request)
            guard let httpResp = response as? HTTPURLResponse, (200...299).contains(httpResp.statusCode) else {
                throw AITClientError.notConnectedToDashcam("HTTP 狀態異常")
            }
            let text = String(data: data, encoding: .utf8) ?? ""
            if text.contains("OK") || text.contains("App.TimeOut") {
                return true
            }
            throw AITClientError.notConnectedToDashcam("回應非 YX-1 主機格式")
        } catch let error as AITClientError {
            throw error
        } catch {
            throw AITClientError.notConnectedToDashcam(error.localizedDescription)
        }
    }

    /// 分頁讀取影片清單（含一般錄影 Video，並嘗試讀取緊急錄影 Event）
    func fetchVideoList(
        pageSize: Int = 500,
        maxPages: Int = 100,
        onPageLoaded: ((Int) -> Void)? = nil,
        onFirstRawSample: ((String) -> Void)? = nil
    ) async throws -> [VideoFile] {
        var allVideos: [VideoFile] = []
        var seenPaths = Set<String>()

        let properties = ["Video", "Event"]
        for (propIndex, property) in properties.enumerated() {
            var offset = 0
            for pageIndex in 0..<maxPages {
                let urlString = "\(Self.currentBaseURLString)/cgi-bin/Config.cgi?action=dir&format=all&count=\(pageSize)&from=\(offset)&property=\(property)"
                guard let url = URL(string: urlString) else {
                    throw AITClientError.invalidURL
                }

                var request = URLRequest(url: url)
                request.httpMethod = "GET"
                request.timeoutInterval = 15.0

                let data: Data
                let response: URLResponse
                do {
                    (data, response) = try await session.data(for: request)
                } catch {
                    if propIndex > 0 { break }
                    throw error
                }

                guard let httpResp = response as? HTTPURLResponse else {
                    if propIndex > 0 { break }
                    throw AITClientError.invalidResponse
                }
                guard (200...299).contains(httpResp.statusCode) else {
                    if propIndex > 0 { break }
                    throw AITClientError.httpError(httpResp.statusCode)
                }

                let rawText = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
                if propIndex == 0 && pageIndex == 0 {
                    let preview = String(rawText.prefix(500))
                    onFirstRawSample?("HTTP \(httpResp.statusCode) (\(data.count) bytes):\n\(preview)")
                }
                var pageItems = AITParser.parseDirectoryResponse(rawText)
                if property == "Event" {
                    pageItems = pageItems.map { item in
                        VideoFile(
                            path: item.path,
                            fileName: item.fileName,
                            statusFlag: item.statusFlag,
                            sizeBytes: item.sizeBytes,
                            permissions: item.permissions,
                            dateString: item.dateString,
                            timeString: item.timeString,
                            recordingStart: item.recordingStart,
                            camera: item.camera,
                            category: .event,
                            sequenceNumber: item.sequenceNumber
                        )
                    }
                }

                var newCount = 0
                for item in pageItems where !seenPaths.contains(item.path) {
                    seenPaths.insert(item.path)
                    allVideos.append(item)
                    newCount += 1
                }

                onPageLoaded?(allVideos.count)

                if pageItems.count < pageSize || newCount == 0 {
                    break
                }
                offset += pageItems.count
            }
        }

        return allVideos.sorted { $0.recordingStart < $1.recordingStart }
    }

    /// 唯讀取得主機所有參數與 RTSP 串流資訊
    func fetchHostProperties() async throws -> [HostPropertyItem] {
        guard let url = URL(string: "\(Self.currentBaseURLString)/cgi-bin/Config.cgi?action=get&property=*") else {
            throw AITClientError.invalidURL
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 10.0

        let (data, response) = try await session.data(for: request)
        guard let httpResp = response as? HTTPURLResponse, (200...299).contains(httpResp.statusCode) else {
            throw AITClientError.invalidResponse
        }
        let rawText = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
        var items: [HostPropertyItem] = []
        for line in rawText.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let eqIndex = trimmed.firstIndex(of: "=") else { continue }
            let key = String(trimmed[..<eqIndex]).trimmingCharacters(in: .whitespaces)
            let value = String(trimmed[trimmed.index(after: eqIndex)...]).trimmingCharacters(in: .whitespaces)
            if !key.isEmpty {
                items.append(HostPropertyItem(key: key, value: value))
            }
        }
        return items
    }

    /// 實際發送 HEAD 請求驗證後鏡頭檔案是否存在與取得精確檔案大小
    func verifyRearFile(for front: VideoFile) async -> VideoFile? {
        guard let rearPath = AITParser.deriveRearPath(from: front.path),
              let url = URL(string: "\(Self.currentBaseURLString)\(rearPath)") else {
            return nil
        }

        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.timeoutInterval = 5.0

        do {
            let (_, response) = try await session.data(for: request)
            guard let httpResp = response as? HTTPURLResponse,
                  (200...299).contains(httpResp.statusCode) else {
                return nil
            }
            let contentLength = httpResp.expectedContentLength > 0
                ? httpResp.expectedContentLength
                : Int64(httpResp.value(forHTTPHeaderField: "Content-Length") ?? "") ?? 0

            guard contentLength > 0 else { return nil }

            let fileName = (rearPath as NSString).lastPathComponent
            return VideoFile(
                path: rearPath,
                fileName: fileName,
                statusFlag: front.statusFlag,
                sizeBytes: contentLength,
                permissions: front.permissions,
                dateString: front.dateString,
                timeString: front.timeString,
                recordingStart: front.recordingStart,
                camera: .rear,
                category: front.category,
                sequenceNumber: front.sequenceNumber
            )
        } catch {
            return nil
        }
    }

    /// 測試主機是否支援 HTTP Range 分段下載（唯讀探測）
    func probeHTTPRange(for video: VideoFile) async -> RangeProbeResult {
        var request = URLRequest(url: video.downloadURL)
        request.httpMethod = "GET"
        request.setValue("bytes=0-1023", forHTTPHeaderField: "Range")
        request.timeoutInterval = 8.0

        do {
            let (data, response) = try await session.data(for: request)
            guard let httpResp = response as? HTTPURLResponse else {
                return RangeProbeResult(
                    supportsRange: false,
                    statusCode: 0,
                    contentRange: nil,
                    acceptRanges: nil,
                    contentLength: nil,
                    message: "非 HTTP 回應"
                )
            }

            let contentRange = httpResp.value(forHTTPHeaderField: "Content-Range")
            let acceptRanges = httpResp.value(forHTTPHeaderField: "Accept-Ranges")
            let contentLength = Int64(httpResp.value(forHTTPHeaderField: "Content-Length") ?? "")
            let is206 = httpResp.statusCode == 206 && data.count <= 1024

            let message: String
            if is206 {
                message = "支援 HTTP 206 分段下載 (實收 \(data.count) bytes)"
            } else if httpResp.statusCode == 200 {
                message = "不支援分段，主機回傳 HTTP 200 完整檔案（自動退回一般 HTTP 下載）"
            } else {
                message = "主機回傳 HTTP \(httpResp.statusCode)"
            }

            return RangeProbeResult(
                supportsRange: is206,
                statusCode: httpResp.statusCode,
                contentRange: contentRange,
                acceptRanges: acceptRanges,
                contentLength: contentLength,
                message: message
            )
        } catch {
            return RangeProbeResult(
                supportsRange: false,
                statusCode: 0,
                contentRange: nil,
                acceptRanges: nil,
                contentLength: nil,
                message: "探測失敗：\(error.localizedDescription)"
            )
        }
    }
}
