import Foundation
import AVFoundation
import CoreMedia
import Photos

enum TSRemuxError: LocalizedError {
    case invalidInput
    case noH264VideoFound(String)
    case writerFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidInput: return "無法讀取來源 TS 檔案"
        case .noH264VideoFound(let detail): return "未偵測到 H.264 視訊軌（\(detail)）"
        case .writerFailed(let msg): return "MP4 封裝失敗：\(msg)"
        }
    }
}

/// 無損將 MPEG-TS (H.264) 轉封裝為 MP4（不重新編碼、不降畫質，完成前不刪除原檔）
enum TSRemuxer {
    static func mp4URL(for tsURL: URL) -> URL {
        tsURL.deletingPathExtension().appendingPathExtension("mp4")
    }

    static func remuxToMP4(tsURL: URL) async throws -> URL {
        let outURL = mp4URL(for: tsURL)
        return try await Task.detached(priority: .utility) {
            try performRemux(tsURL: tsURL, outURL: outURL)
            return outURL
        }.value
    }

    static func saveMP4ToPhotos(mp4URL: URL) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw TSRemuxError.writerFailed("未取得「照片」儲存權限")
        }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: mp4URL)
        }
    }

    // MARK: - Pure Swift MPEG-TS H.264 Demux + AVAssetWriter Passthrough

    private static func performRemux(tsURL: URL, outURL: URL) throws {
        guard let data = try? Data(contentsOf: tsURL, options: [.mappedIfSafe]), data.count > 188 else {
            throw TSRemuxError.invalidInput
        }

        let packetSize = detectPacketSize(data: data)
        let total = data.count

        var pmtPID: UInt16?
        var videoPID: UInt16?
        var audioPID: UInt16?
        var parsedPMT = false

        var pesBuffer = Data()
        pesBuffer.reserveCapacity(524_288)
        var currentPTS: Int64?
        var fallbackPTS: Int64 = 0

        var audioPESBuffer = Data()
        audioPESBuffer.reserveCapacity(16_384)
        var currentAudioPTS: Int64?

        var sps: Data?
        var pps: Data?
        var accessUnits: [(pts: Int64, nalus: [Data])] = []
        accessUnits.reserveCapacity(2000)
        var audioSamples: [(pts: Int64, sampleRate: Double, channels: UInt32, profile: UInt32, payload: Data)] = []
        audioSamples.reserveCapacity(3000)

        func flushPES() {
            guard !pesBuffer.isEmpty else { return }
            let nalus = splitAnnexBNALUs(pesBuffer)
            var frameNALUs: [Data] = []
            for nalu in nalus {
                guard let first = nalu.first else { continue }
                let naluType = first & 0x1F
                if naluType == 7 {
                    sps = nalu
                } else if naluType == 8 {
                    pps = nalu
                } else if naluType == 1 || naluType == 5 {
                    frameNALUs.append(nalu)
                }
            }
            if !frameNALUs.isEmpty {
                let pts = currentPTS ?? fallbackPTS
                fallbackPTS += 3000
                accessUnits.append((pts, frameNALUs))
            }
            pesBuffer.removeAll(keepingCapacity: true)
        }

        func flushAudioPES() {
            guard !audioPESBuffer.isEmpty, let baseAudioPTS = currentAudioPTS else {
                audioPESBuffer.removeAll(keepingCapacity: true)
                return
            }
            let frames = parseADTSFrames(audioPESBuffer)
            var offsetPTS: Int64 = 0
            for frame in frames {
                let pts = baseAudioPTS + offsetPTS
                audioSamples.append((pts, frame.sampleRate, frame.channels, frame.profile, frame.payload))
                let frameDuration90k = Int64((1024.0 / frame.sampleRate) * 90_000.0)
                offsetPTS += max(1, frameDuration90k)
            }
            audioPESBuffer.removeAll(keepingCapacity: true)
        }

        data.withUnsafeBytes { rawBuf in
            guard let bytes = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
            var offset = 0
            while offset < min(total, packetSize * 2) && bytes[offset] != 0x47 {
                offset += 1
            }

            while offset + packetSize <= total {
                let pktStart = (packetSize == 192) ? offset + 4 : offset
                guard bytes[pktStart] == 0x47 else {
                    offset += 1
                    continue
                }

                let pusi = (bytes[pktStart + 1] & 0x40) != 0
                let pid = UInt16(bytes[pktStart + 1] & 0x1F) << 8 | UInt16(bytes[pktStart + 2])
                let afc = (bytes[pktStart + 3] >> 4) & 0x03

                var payloadIdx = pktStart + 4
                if afc == 2 || afc == 3 {
                    if payloadIdx < pktStart + 188 {
                        let adaptLen = Int(bytes[payloadIdx])
                        payloadIdx += 1 + adaptLen
                    }
                }

                if afc == 1 || afc == 3, payloadIdx < pktStart + 188 {
                    let payloadEnd = pktStart + 188
                    if pid == 0x0000 && pmtPID == nil {
                        let ptrField = pusi ? Int(bytes[payloadIdx]) + 1 : 0
                        let sec = payloadIdx + ptrField
                        if sec + 8 < payloadEnd {
                            let sectionLen = Int(bytes[sec + 1] & 0x0F) << 8 | Int(bytes[sec + 2])
                            var pos = sec + 8
                            let endPos = min(payloadEnd, sec + 3 + sectionLen - 4)
                            while pos + 4 <= endPos {
                                let progNum = UInt16(bytes[pos]) << 8 | UInt16(bytes[pos + 1])
                                let candidatePID = (UInt16(bytes[pos + 2] & 0x1F) << 8) | UInt16(bytes[pos + 3])
                                if progNum != 0 {
                                    pmtPID = candidatePID
                                    break
                                }
                                pos += 4
                            }
                        }
                    } else if let pmt = pmtPID, pid == pmt && !parsedPMT {
                        let ptrField = pusi ? Int(bytes[payloadIdx]) + 1 : 0
                        let sec = payloadIdx + ptrField
                        if sec + 12 < payloadEnd {
                            let sectionLen = Int(bytes[sec + 1] & 0x0F) << 8 | Int(bytes[sec + 2])
                            let progInfoLen = Int(bytes[sec + 10] & 0x0F) << 8 | Int(bytes[sec + 11])
                            var pos = sec + 12 + progInfoLen
                            let endPos = min(payloadEnd, sec + 3 + sectionLen - 4)
                            while pos + 5 <= endPos {
                                let streamType = bytes[pos]
                                let elemPID = (UInt16(bytes[pos + 1] & 0x1F) << 8) | UInt16(bytes[pos + 2])
                                let esInfoLen = Int(bytes[pos + 3] & 0x0F) << 8 | Int(bytes[pos + 4])
                                if streamType == 0x1B && videoPID == nil {
                                    videoPID = elemPID
                                } else if streamType == 0x0F && audioPID == nil {
                                    audioPID = elemPID
                                }
                                pos += 5 + esInfoLen
                            }
                            parsedPMT = true
                        }
                    }

                    if pusi && payloadIdx + 4 <= payloadEnd &&
                       bytes[payloadIdx] == 0x00 && bytes[payloadIdx + 1] == 0x00 && bytes[payloadIdx + 2] == 0x01 {
                        let streamID = bytes[payloadIdx + 3]
                        if videoPID == nil && (0xE0...0xEF).contains(streamID) {
                            videoPID = pid
                        } else if audioPID == nil && (0xC0...0xDF).contains(streamID) {
                            audioPID = pid
                        }
                    }

                    if let vPID = videoPID, pid == vPID {
                        if pusi {
                            flushPES()
                            if payloadIdx + 9 <= payloadEnd &&
                               bytes[payloadIdx] == 0x00 && bytes[payloadIdx + 1] == 0x00 && bytes[payloadIdx + 2] == 0x01 {
                                let flags = bytes[payloadIdx + 7]
                                let hdrLen = Int(bytes[payloadIdx + 8])
                                if (flags & 0x80) != 0 && payloadIdx + 14 <= payloadEnd {
                                    currentPTS = parsePTSPointer(bytes, at: payloadIdx + 9)
                                }
                                let esStart = payloadIdx + 9 + hdrLen
                                if esStart < payloadEnd {
                                    pesBuffer.append(bytes + esStart, count: payloadEnd - esStart)
                                }
                            }
                        } else if !pesBuffer.isEmpty || currentPTS != nil {
                            pesBuffer.append(bytes + payloadIdx, count: payloadEnd - payloadIdx)
                        }
                    } else if let aPID = audioPID, pid == aPID {
                        if pusi {
                            flushAudioPES()
                            if payloadIdx + 9 <= payloadEnd &&
                               bytes[payloadIdx] == 0x00 && bytes[payloadIdx + 1] == 0x00 && bytes[payloadIdx + 2] == 0x01 {
                                let flags = bytes[payloadIdx + 7]
                                let hdrLen = Int(bytes[payloadIdx + 8])
                                if (flags & 0x80) != 0 && payloadIdx + 14 <= payloadEnd {
                                    currentAudioPTS = parsePTSPointer(bytes, at: payloadIdx + 9)
                                }
                                let esStart = payloadIdx + 9 + hdrLen
                                if esStart < payloadEnd {
                                    audioPESBuffer.append(bytes + esStart, count: payloadEnd - esStart)
                                }
                            }
                        } else if !audioPESBuffer.isEmpty || currentAudioPTS != nil {
                            audioPESBuffer.append(bytes + payloadIdx, count: payloadEnd - payloadIdx)
                        }
                    }
                }

                offset += packetSize
            }
        }
        flushPES()
        flushAudioPES()

        guard let spsData = sps, let ppsData = pps, !accessUnits.isEmpty else {
            let detail = "pmt=\(pmtPID.map(String.init) ?? "nil"), vid=\(videoPID.map(String.init) ?? "nil"), sps=\(sps != nil), pps=\(pps != nil), frames=\(accessUnits.count)"
            throw TSRemuxError.noH264VideoFound(detail)
        }

        // 建立 CMVideoFormatDescription
        var formatDesc: CMVideoFormatDescription?
        let status = spsData.withUnsafeBytes { spsBuf in
            ppsData.withUnsafeBytes { ppsBuf in
                let ptrs: [UnsafePointer<UInt8>] = [
                    spsBuf.baseAddress!.assumingMemoryBound(to: UInt8.self),
                    ppsBuf.baseAddress!.assumingMemoryBound(to: UInt8.self)
                ]
                let sizes: [Int] = [spsData.count, ppsData.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: ptrs,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &formatDesc
                )
            }
        }

        guard status == noErr, let formatDesc else {
            throw TSRemuxError.writerFailed("無法建立 H.264 格式描述")
        }

        let tempOut = outURL.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".mp4")
        if FileManager.default.fileExists(atPath: tempOut.path) {
            try? FileManager.default.removeItem(at: tempOut)
        }

        let writer = try AVAssetWriter(outputURL: tempOut, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: formatDesc)
        input.expectsMediaDataInRealTime = false
        guard writer.canAdd(input) else {
            throw TSRemuxError.writerFailed("無法加入視訊軌道")
        }
        writer.add(input)

        var audioInput: AVAssetWriterInput?
        var audioFormatDesc: CMAudioFormatDescription?
        if let firstAudio = audioSamples.first {
            var asbd = AudioStreamBasicDescription(
                mSampleRate: firstAudio.sampleRate,
                mFormatID: kAudioFormatMPEG4AAC,
                mFormatFlags: UInt32(firstAudio.profile),
                mBytesPerPacket: 0,
                mFramesPerPacket: 1024,
                mBytesPerFrame: 0,
                mChannelsPerFrame: firstAudio.channels,
                mBitsPerChannel: 0,
                mReserved: 0
            )
            var aDesc: CMAudioFormatDescription?
            let srIdx = Self.adtsSampleRates.firstIndex(of: firstAudio.sampleRate) ?? 4
            let ascByte1 = UInt8(((firstAudio.profile & 0x1F) << 3) | UInt32((srIdx >> 1) & 0x07))
            let ascByte2 = UInt8(((srIdx & 0x01) << 7) | (Int(firstAudio.channels & 0x0F) << 3))
            let magicCookieBytes: [UInt8] = [ascByte1, ascByte2]
            let createStatus = magicCookieBytes.withUnsafeBytes { cookieBuf in
                CMAudioFormatDescriptionCreate(
                    allocator: kCFAllocatorDefault,
                    asbd: &asbd,
                    layoutSize: 0,
                    layout: nil,
                    magicCookieSize: cookieBuf.count,
                    magicCookie: cookieBuf.baseAddress,
                    extensions: nil,
                    formatDescriptionOut: &aDesc
                )
            }
            if createStatus == noErr, let aDesc {
                let aInput = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: aDesc)
                aInput.expectsMediaDataInRealTime = false
                if writer.canAdd(aInput) {
                    writer.add(aInput)
                    audioInput = aInput
                    audioFormatDesc = aDesc
                }
            }
        }

        guard writer.startWriting() else {
            throw TSRemuxError.writerFailed(writer.error?.localizedDescription ?? "startWriting 失敗")
        }

        let basePTS = min(accessUnits[0].pts, audioSamples.first?.pts ?? accessUnits[0].pts)
        writer.startSession(atSourceTime: .zero)

        var vIdx = 0
        var aIdx = 0
        var lastVideoRelPTS: Int64 = -1
        var lastAudioRelPTS: Int64 = -1
        let hasAudio = (audioInput != nil && audioFormatDesc != nil)
        var avccData = Data()
        avccData.reserveCapacity(262_144)

        // 依 PTS 交錯寫入視訊與音訊，避免 AVAssetWriter 因單軌超前而卡住等待
        while vIdx < accessUnits.count || (hasAudio && aIdx < audioSamples.count) {
            let writeVideo: Bool
            if !hasAudio || aIdx >= audioSamples.count {
                writeVideo = true
            } else if vIdx >= accessUnits.count {
                writeVideo = false
            } else {
                writeVideo = accessUnits[vIdx].pts <= audioSamples[aIdx].pts
            }

            if writeVideo {
                let unit = accessUnits[vIdx]
                while !input.isReadyForMoreMediaData {
                    if writer.status != .writing {
                        try? FileManager.default.removeItem(at: tempOut)
                        throw TSRemuxError.writerFailed(writer.error?.localizedDescription ?? "寫入視訊中斷")
                    }
                    usleep(500)
                }

                try autoreleasepool {
                    avccData.removeAll(keepingCapacity: true)
                    var isKeyFrame = false
                    for nalu in unit.nalus {
                        if let f = nalu.first, (f & 0x1F) == 5 { isKeyFrame = true }
                        var lenBE = UInt32(nalu.count).bigEndian
                        withUnsafeBytes(of: &lenBE) { avccData.append(contentsOf: $0) }
                        avccData.append(nalu)
                    }

                    var blockBuffer: CMBlockBuffer?
                    let dataLen = avccData.count
                    let blockStatus = avccData.withUnsafeMutableBytes { rawPtr -> OSStatus in
                        guard let baseAddr = rawPtr.baseAddress else { return -1 }
                        var buf: CMBlockBuffer?
                        let st1 = CMBlockBufferCreateWithMemoryBlock(
                            allocator: kCFAllocatorDefault,
                            memoryBlock: nil,
                            blockLength: dataLen,
                            blockAllocator: kCFAllocatorDefault,
                            customBlockSource: nil,
                            offsetToData: 0,
                            dataLength: dataLen,
                            flags: 0,
                            blockBufferOut: &buf
                        )
                        guard st1 == kCMBlockBufferNoErr, let created = buf else { return st1 }
                        let st2 = CMBlockBufferReplaceDataBytes(
                            with: baseAddr,
                            blockBuffer: created,
                            offsetIntoDestination: 0,
                            dataLength: dataLen
                        )
                        blockBuffer = created
                        return st2
                    }

                    if blockStatus == kCMBlockBufferNoErr, let blockBuffer {
                        let relPTS = max(lastVideoRelPTS + 1, unit.pts - basePTS)
                        lastVideoRelPTS = relPTS
                        let ptsTime = CMTime(value: relPTS, timescale: 90_000)
                        let nextRelPTS = (vIdx + 1 < accessUnits.count) ? max(relPTS + 1, accessUnits[vIdx + 1].pts - basePTS) : relPTS + 3000
                        let duration = CMTime(value: nextRelPTS - relPTS, timescale: 90_000)

                        var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: ptsTime, decodeTimeStamp: .invalid)
                        var sampleBuffer: CMSampleBuffer?
                        var sampleSize = dataLen
                        let sbStatus = CMSampleBufferCreateReady(
                            allocator: kCFAllocatorDefault,
                            dataBuffer: blockBuffer,
                            formatDescription: formatDesc,
                            sampleCount: 1,
                            sampleTimingEntryCount: 1,
                            sampleTimingArray: &timing,
                            sampleSizeEntryCount: 1,
                            sampleSizeArray: &sampleSize,
                            sampleBufferOut: &sampleBuffer
                        )

                        if sbStatus == noErr, let sampleBuffer {
                            if !isKeyFrame, let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true) {
                                let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
                                CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(), Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
                            }
                            input.append(sampleBuffer)
                        }
                    }
                }
                vIdx += 1
            } else if let aInput = audioInput, let aDesc = audioFormatDesc {
                let sample = audioSamples[aIdx]
                while !aInput.isReadyForMoreMediaData {
                    if writer.status != .writing {
                        try? FileManager.default.removeItem(at: tempOut)
                        throw TSRemuxError.writerFailed(writer.error?.localizedDescription ?? "寫入音訊中斷")
                    }
                    usleep(500)
                }

                autoreleasepool {
                    var rawPayload = sample.payload
                    let dataLen = rawPayload.count
                    var blockBuffer: CMBlockBuffer?
                    let st = rawPayload.withUnsafeMutableBytes { rawPtr -> OSStatus in
                        guard let baseAddr = rawPtr.baseAddress else { return -1 }
                        var buf: CMBlockBuffer?
                        let s1 = CMBlockBufferCreateWithMemoryBlock(
                            allocator: kCFAllocatorDefault,
                            memoryBlock: nil,
                            blockLength: dataLen,
                            blockAllocator: kCFAllocatorDefault,
                            customBlockSource: nil,
                            offsetToData: 0,
                            dataLength: dataLen,
                            flags: 0,
                            blockBufferOut: &buf
                        )
                        guard s1 == kCMBlockBufferNoErr, let created = buf else { return s1 }
                        let s2 = CMBlockBufferReplaceDataBytes(
                            with: baseAddr,
                            blockBuffer: created,
                            offsetIntoDestination: 0,
                            dataLength: dataLen
                        )
                        blockBuffer = created
                        return s2
                    }

                    if st == kCMBlockBufferNoErr, let blockBuffer {
                        let relPTS = max(lastAudioRelPTS + 1, sample.pts - basePTS)
                        lastAudioRelPTS = relPTS
                        let ptsTime = CMTime(value: relPTS, timescale: 90_000)
                        let duration = CMTime(value: 1024, timescale: CMTimeScale(sample.sampleRate))
                        var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: ptsTime, decodeTimeStamp: .invalid)
                        var sampleBuffer: CMSampleBuffer?
                        var sampleSize = dataLen
                        let sbStatus = CMSampleBufferCreateReady(
                            allocator: kCFAllocatorDefault,
                            dataBuffer: blockBuffer,
                            formatDescription: aDesc,
                            sampleCount: 1,
                            sampleTimingEntryCount: 1,
                            sampleTimingArray: &timing,
                            sampleSizeEntryCount: 1,
                            sampleSizeArray: &sampleSize,
                            sampleBufferOut: &sampleBuffer
                        )
                        if sbStatus == noErr, let sampleBuffer {
                            aInput.append(sampleBuffer)
                        }
                    }
                }
                aIdx += 1
            }
        }

        input.markAsFinished()
        audioInput?.markAsFinished()

        let sem = DispatchSemaphore(value: 0)
        writer.finishWriting { sem.signal() }
        sem.wait()

        if writer.status != .completed {
            try? FileManager.default.removeItem(at: tempOut)
            throw TSRemuxError.writerFailed(writer.error?.localizedDescription ?? "finishWriting 失敗")
        }

        if FileManager.default.fileExists(atPath: outURL.path) {
            try FileManager.default.removeItem(at: outURL)
        }
        try FileManager.default.moveItem(at: tempOut, to: outURL)
    }

    private static func detectPacketSize(data: Data) -> Int {
        if data.count > 384 && data[0] == 0x47 && data[188] == 0x47 {
            return 188
        }
        if data.count > 388 && data[4] == 0x47 && data[196] == 0x47 {
            return 192
        }
        return 188
    }

    private static func parsePTSPointer(_ bytes: UnsafePointer<UInt8>, at i: Int) -> Int64 {
        let p1 = Int64((bytes[i] >> 1) & 0x07) << 30
        let p2 = Int64(bytes[i + 1]) << 22
        let p3 = Int64((bytes[i + 2] >> 1) & 0x7F) << 15
        let p4 = Int64(bytes[i + 3]) << 7
        let p5 = Int64((bytes[i + 4] >> 1) & 0x7F)
        return p1 | p2 | p3 | p4 | p5
    }

    private static func splitAnnexBNALUs(_ data: Data) -> [Data] {
        let bytes = [UInt8](data)
        let count = bytes.count
        var nalus: [Data] = []
        var i = 0
        var start: Int?

        while i < count - 3 {
            if bytes[i] == 0x00 && bytes[i + 1] == 0x00 && bytes[i + 2] == 0x01 {
                if let s = start, i > s {
                    nalus.append(Data(bytes[s..<i]))
                }
                i += 3
                start = i
            } else if i < count - 4 && bytes[i] == 0x00 && bytes[i + 1] == 0x00 && bytes[i + 2] == 0x00 && bytes[i + 3] == 0x01 {
                if let s = start, i > s {
                    nalus.append(Data(bytes[s..<i]))
                }
                i += 4
                start = i
            } else {
                i += 1
            }
        }
        if let s = start, s < count {
            nalus.append(Data(bytes[s..<count]))
        }
        return nalus
    }

    private static let adtsSampleRates: [Double] = [
        96000, 88200, 64000, 48000, 44100, 32000,
        24000, 22050, 16000, 12000, 11025, 8000, 7350
    ]

    private static func parseADTSFrames(_ data: Data) -> [(sampleRate: Double, channels: UInt32, profile: UInt32, payload: Data)] {
        let bytes = [UInt8](data)
        let count = bytes.count
        var result: [(Double, UInt32, UInt32, Data)] = []
        var i = 0

        while i + 7 <= count {
            if bytes[i] == 0xFF && (bytes[i + 1] & 0xF0) == 0xF0 {
                let protectionAbsent = (bytes[i + 1] & 0x01) != 0
                let headerSize = protectionAbsent ? 7 : 9
                let profile = UInt32((bytes[i + 2] >> 6) & 0x03) + 1
                let srIndex = Int((bytes[i + 2] >> 2) & 0x0F)
                let channels = UInt32(((bytes[i + 2] & 0x01) << 2) | ((bytes[i + 3] >> 6) & 0x03))
                let frameLength = (Int(bytes[i + 3] & 0x03) << 11) | (Int(bytes[i + 4]) << 3) | Int(bytes[i + 5] >> 5)

                if srIndex < adtsSampleRates.count,
                   frameLength > headerSize,
                   i + frameLength <= count {
                    let payload = Data(bytes[(i + headerSize)..<(i + frameLength)])
                    result.append((adtsSampleRates[srIndex], max(1, channels), profile, payload))
                    i += frameLength
                    continue
                }
            }
            i += 1
        }
        return result
    }
}
