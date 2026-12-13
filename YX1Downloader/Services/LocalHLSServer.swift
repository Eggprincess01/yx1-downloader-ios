import Foundation
import Network

/// 本機輕量 HTTP 伺服器，將本機 .TS 檔案包裝為 VOD .m3u8 供 AVPlayer 原生播放與拖曳進度
final class LocalHLSServer {
    static let shared = LocalHLSServer()

    private var listener: NWListener?
    private(set) var port: UInt16 = 0
    private var registeredFiles: [String: URL] = [:]
    private var registeredRemoteURLs: [String: URL] = [:]
    private var urlToKey: [URL: String] = [:]
    private let lock = NSLock()

    private init() {}

    func startIfNeeded() {
        lock.lock()
        defer { lock.unlock() }
        guard listener == nil else { return }

        do {
            let params = NWParameters.tcp
            let listener = try NWListener(using: params, on: .any)
            listener.newConnectionHandler = { [weak self] conn in
                self?.handleConnection(conn)
            }
            listener.stateUpdateHandler = { [weak self] state in
                if case .ready = state, let port = listener.port?.rawValue {
                    self?.port = port
                }
            }
            listener.start(queue: DispatchQueue(label: "com.local.yx1.hlsserver", attributes: .concurrent))
            self.listener = listener
        } catch {
            print("LocalHLSServer start error: \(error)")
        }
    }

    func registerAndPlaylistURL(for fileURL: URL) -> URL? {
        startIfNeeded()
        // 等待 port 就緒（最多 0.5 秒）
        for _ in 0..<25 where port == 0 {
            Thread.sleep(forTimeInterval: 0.02)
        }
        guard port > 0 else { return nil }

        lock.lock()
        let key: String
        if let existing = urlToKey[fileURL] {
            key = existing
        } else {
            key = UUID().uuidString
            registeredFiles[key] = fileURL
            urlToKey[fileURL] = key
        }
        lock.unlock()

        return URL(string: "http://127.0.0.1:\(port)/\(key)/index.m3u8")
    }

    /// 供線上預覽主機上的遠端 .TS 檔案（免先下載整支影片）
    func registerRemotePlaylistURL(for remoteTSURL: URL) -> URL? {
        startIfNeeded()
        for _ in 0..<25 where port == 0 {
            Thread.sleep(forTimeInterval: 0.02)
        }
        guard port > 0 else { return nil }

        lock.lock()
        let key: String
        if let existing = urlToKey[remoteTSURL] {
            key = existing
        } else {
            key = "remote_" + UUID().uuidString
            registeredRemoteURLs[key] = remoteTSURL
            urlToKey[remoteTSURL] = key
        }
        lock.unlock()

        return URL(string: "http://127.0.0.1:\(port)/\(key)/index.m3u8")
    }

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: DispatchQueue.global(qos: .userInitiated))
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, _, _ in
            guard let self, let data, let reqStr = String(data: data, encoding: .utf8) else {
                connection.cancel()
                return
            }
            self.processRequest(reqStr, on: connection)
        }
    }

    private func processRequest(_ request: String, on connection: NWConnection) {
        let lines = request.components(separatedBy: "\r\n")
        guard let firstLine = lines.first else {
            connection.cancel()
            return
        }
        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2 else {
            connection.cancel()
            return
        }
        let pathParts = parts[1].split(separator: "/").map(String.init)
        guard pathParts.count >= 2 else {
            sendNotFound(on: connection)
            return
        }
        let key = pathParts[0]
        let resource = pathParts[1]

        lock.lock()
        let fileURL = registeredFiles[key]
        let remoteURL = registeredRemoteURLs[key]
        lock.unlock()

        if let remoteURL, resource == "index.m3u8" {
            let playlist = """
            #EXTM3U
            #EXT-X-VERSION:3
            #EXT-X-TARGETDURATION:180
            #EXT-X-PLAYLIST-TYPE:VOD
            #EXTINF:120.0,
            \(remoteURL.absoluteString)
            #EXT-X-ENDLIST
            """
            let body = Data(playlist.utf8)
            let header = "HTTP/1.1 200 OK\r\nContent-Type: application/vnd.apple.mpegurl\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
            var payload = Data(header.utf8)
            payload.append(body)
            connection.send(content: payload, completion: .contentProcessed { _ in connection.cancel() })
            return
        }

        guard let fileURL, FileManager.default.fileExists(atPath: fileURL.path) else {
            sendNotFound(on: connection)
            return
        }

        if resource == "index.m3u8" {
            let playlist = """
            #EXTM3U
            #EXT-X-VERSION:3
            #EXT-X-TARGETDURATION:180
            #EXT-X-PLAYLIST-TYPE:VOD
            #EXTINF:120.0,
            http://127.0.0.1:\(port)/\(key)/video.ts
            #EXT-X-ENDLIST
            """
            let body = Data(playlist.utf8)
            let header = "HTTP/1.1 200 OK\r\nContent-Type: application/vnd.apple.mpegurl\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
            var payload = Data(header.utf8)
            payload.append(body)
            connection.send(content: payload, completion: .contentProcessed { _ in connection.cancel() })
            return
        }

        if resource == "video.ts" {
            let fileSize = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? Int64) ?? 0
            let rangeHeader = lines.first { $0.lowercased().hasPrefix("range:") }
            var start: Int64 = 0
            var end: Int64 = max(0, fileSize - 1)
            var isPartial = false

            if let rangeHeader, let eq = rangeHeader.firstIndex(of: "=") {
                let spec = rangeHeader[rangeHeader.index(after: eq)...].trimmingCharacters(in: .whitespaces)
                let bounds = spec.replacingOccurrences(of: "bytes=", with: "").split(separator: "-", omittingEmptySubsequences: false)
                if let s = Int64(bounds[0]) {
                    start = s
                    isPartial = true
                    if bounds.count > 1, let e = Int64(bounds[1]) {
                        end = min(e, fileSize - 1)
                    }
                }
            }

            let length = max(0, end - start + 1)
            let statusLine = isPartial ? "HTTP/1.1 206 Partial Content" : "HTTP/1.1 200 OK"
            var header = "\(statusLine)\r\nContent-Type: video/mp2t\r\nAccept-Ranges: bytes\r\nContent-Length: \(length)\r\n"
            if isPartial {
                header += "Content-Range: bytes \(start)-\(end)/\(fileSize)\r\n"
            }
            header += "Connection: close\r\n\r\n"

            guard let handle = try? FileHandle(forReadingFrom: fileURL) else {
                sendNotFound(on: connection)
                return
            }
            try? handle.seek(toOffset: UInt64(start))

            connection.send(content: Data(header.utf8), completion: .contentProcessed { _ in
                Self.streamFile(handle: handle, remaining: length, on: connection)
            })
            return
        }

        sendNotFound(on: connection)
    }

    private static func streamFile(handle: FileHandle, remaining: Int64, on connection: NWConnection) {
        if remaining <= 0 {
            try? handle.close()
            connection.cancel()
            return
        }
        let chunkSize = Int(min(262_144, remaining))
        let chunk = handle.readData(ofLength: chunkSize)
        if chunk.isEmpty {
            try? handle.close()
            connection.cancel()
            return
        }
        connection.send(content: chunk, completion: .contentProcessed { error in
            if error != nil {
                try? handle.close()
                connection.cancel()
                return
            }
            streamFile(handle: handle, remaining: remaining - Int64(chunk.count), on: connection)
        })
    }

    private func sendNotFound(on connection: NWConnection) {
        let resp = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(resp.utf8), completion: .contentProcessed { _ in connection.cancel() })
    }
}
