import Foundation
import AVFoundation
import UIKit
import Photos
import onnxruntime_objc

final class VideoEngine {
    typealias EventEmitter = (String, [String: Any]) -> Void

    private let emit: EventEmitter
    private let cancelLock = NSLock()
    private var detectCancels: [String: Bool] = [:]
    private var exportCanceled = false

    let rootDir: URL
    let episodesDir: URL
    let exportsDir: URL
    let importsDir: URL
    let scenepacksDir: URL

    init(emit: @escaping EventEmitter) {
        self.emit = emit
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        self.rootDir = docs.appendingPathComponent("AMVerge", isDirectory: true)
        self.episodesDir = rootDir.appendingPathComponent("episodes", isDirectory: true)
        self.exportsDir = rootDir.appendingPathComponent("exports", isDirectory: true)
        self.importsDir = rootDir.appendingPathComponent("imports", isDirectory: true)
        self.scenepacksDir = rootDir.appendingPathComponent("scenepacks", isDirectory: true)
        for d in [rootDir, episodesDir, exportsDir, importsDir, scenepacksDir] {
            try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
    }

    func getEpisodesDir(customPath: String?) -> URL {
        if let p = customPath?.trimmingCharacters(in: .whitespacesAndNewlines), !p.isEmpty, p != "null" {
            let u = URL(fileURLWithPath: p, isDirectory: true)
            try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
            return u
        }
        return episodesDir
    }

    func abortDetect(_ episodeCacheId: String) {
        cancelLock.lock()
        if episodeCacheId.isEmpty {
            for k in detectCancels.keys { detectCancels[k] = true }
        } else {
            detectCancels[episodeCacheId] = true
        }
        cancelLock.unlock()
    }

    private func isCanceled(_ episodeCacheId: String) -> Bool {
        cancelLock.lock()
        defer { cancelLock.unlock() }
        return detectCancels[episodeCacheId] == true
    }

    func abortExport() {
        cancelLock.lock()
        exportCanceled = true
        cancelLock.unlock()
    }

    func emitProgress(_ pct: Int, _ msg: String) {
        emit("scene_progress", ["percent": pct, "message": msg])
    }

    func emitConsole(_ level: String, _ msg: String) {
        emit("console_log", ["source": "ios", "level": level, "message": msg])
    }

    func getVideoDuration(_ path: String) -> Double {
        let asset = AVURLAsset(url: URL(fileURLWithPath: path))
        let secs = CMTimeGetSeconds(asset.duration)
        return secs.isFinite && secs > 0 ? secs : 0.0
    }

    // MARK: - Scene Detection (TransNetV2 ONNX + Visual MAD/Histogram Fallback)
    func detectScenes(
        videoPath: String,
        episodeCacheId: String,
        customPath: String?,
        sceneDetectionMethod: String,
        importMethod: String,
        transnetModelURL: URL
    ) throws -> [String: Any] {
        guard FileManager.default.fileExists(atPath: videoPath) else {
            throw NSError(domain: "VideoEngine", code: 1, userInfo: [NSLocalizedDescriptionKey: "Video file not found: \(videoPath)"])
        }

        cancelLock.lock()
        detectCancels[episodeCacheId] = false
        cancelLock.unlock()
        defer {
            cancelLock.lock()
            detectCancels.removeValue(forKey: episodeCacheId)
            cancelLock.unlock()
        }

        let sourceURL = URL(fileURLWithPath: videoPath)
        let asset = AVURLAsset(url: sourceURL)
        let totalSec = max(0.5, CMTimeGetSeconds(asset.duration).isFinite ? CMTimeGetSeconds(asset.duration) : 1.0)

        let methodLower = sceneDetectionMethod.lowercased()
        let useNeural = (methodLower.isEmpty || methodLower.contains("ai") || methodLower.contains("transnet") || methodLower.contains("ml"))
            && FileManager.default.fileExists(atPath: transnetModelURL.path)

        emitProgress(5, (useNeural ? "TransNetV2 AI scanning " : "Visual scene detection on ") + sourceURL.lastPathComponent + "...")
        emitConsole("log", (useNeural ? "Running TransNetV2 ONNX scene detection on " : "Running visual scene detection on ") + sourceURL.lastPathComponent)

        let (frames, timestamps) = try decodeTinyRgbFrames(asset: asset, totalSec: totalSec, episodeCacheId: episodeCacheId)
        if isCanceled(episodeCacheId) {
            throw NSError(domain: "VideoEngine", code: 2, userInfo: [NSLocalizedDescriptionKey: "Scene detection was canceled."])
        }

        var cutTimes: [Double] = []
        if frames.count >= 4 {
            if useNeural {
                do {
                    cutTimes = try runTransNetV2(modelURL: transnetModelURL, frames: frames, timestamps: timestamps, episodeCacheId: episodeCacheId)
                } catch {
                    if isCanceled(episodeCacheId) { throw error }
                    emitConsole("log", "TransNetV2 fallback to visual detector: \(error.localizedDescription)")
                    cutTimes = runVisualCutDetector(frames: frames, timestamps: timestamps)
                }
            } else {
                cutTimes = runVisualCutDetector(frames: frames, timestamps: timestamps)
            }
        }

        let scenes = buildRanges(from: cutTimes, totalSec: totalSec)

        let epDir = getEpisodesDir(customPath: customPath).appendingPathComponent(episodeCacheId, isDirectory: true)
        let thumbsDir = epDir.appendingPathComponent("thumbs", isDirectory: true)
        try FileManager.default.createDirectory(at: thumbsDir, withIntermediateDirectories: true)

        var initialClips: [[String: Any]] = []
        var scenesArray: [[String: Any]] = []
        let origName = sourceURL.lastPathComponent

        for (i, r) in scenes.enumerated() {
            let thumbFile = thumbsDir.appendingPathComponent("scene_\(i).jpg")
            scenesArray.append(["scene_index": i, "start_sec": r.0, "end_sec": r.1])
            initialClips.append([
                "scene_index": i,
                "path": videoPath,
                "thumbnail": thumbFile.path,
                "thumbnail_ready": false,
                "original_file": origName,
                "original_path": videoPath,
                "start_sec": r.0,
                "end_sec": r.1,
                "clip_path": NSNull(),
                "clip_mode": "range_copy"
            ])
        }

        emitProgress(74, "Detected \(scenes.count) scenes")
        emitConsole("log", "Detected \(scenes.count) scenes.")

        if let clipsData = try? JSONSerialization.data(withJSONObject: initialClips),
           let clipsJson = String(data: clipsData, encoding: .utf8) {
            emit("initial_clips_ready", ["clips_json": clipsJson, "episode_cache_id": episodeCacheId])
        }

        // Generate real JPEG thumbnails with AVAssetImageGenerator
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 240, height: 240)
        gen.requestedTimeToleranceBefore = CMTime(seconds: 0.08, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(seconds: 0.08, preferredTimescale: 600)

        for (i, r) in scenes.enumerated() {
            if isCanceled(episodeCacheId) {
                throw NSError(domain: "VideoEngine", code: 2, userInfo: [NSLocalizedDescriptionKey: "Scene detection was canceled."])
            }
            let mid = (r.0 + r.1) * 0.5
            let cmTime = CMTime(seconds: mid, preferredTimescale: 600)
            let thumbFile = thumbsDir.appendingPathComponent("scene_\(i).jpg")
            if let cgImg = try? gen.copyCGImage(at: cmTime, actualTime: nil) {
                let uiImg = UIImage(cgImage: cgImg)
                if let jpg = uiImg.jpegData(compressionQuality: 0.72) {
                    try? jpg.write(to: thumbFile)
                }
            }
            initialClips[i]["thumbnail_ready"] = true
            emit("thumbnail_ready", ["position": i, "episode_cache_id": episodeCacheId])
            if i % 4 == 0 || i == scenes.count - 1 {
                let pct = 75 + Int((Double(i + 1) / Double(max(1, scenes.count))) * 23.0)
                emitProgress(pct, "Thumbnails \(i + 1)/\(scenes.count)")
            }
        }

        let manifest: [String: Any] = [
            "source": [
                "videoPath": videoPath,
                "importMethod": "video_files",
                "sceneDetectionMethod": sceneDetectionMethod
            ],
            "scenes": scenesArray,
            "initialClips": initialClips
        ]
        if let mData = try? JSONSerialization.data(withJSONObject: manifest) {
            try? mData.write(to: epDir.appendingPathComponent("manifest.json"))
        }

        emitProgress(100, "Done")
        emit("phase1_complete", ["episode_cache_id": episodeCacheId])
        return manifest
    }

    private func decodeTinyRgbFrames(asset: AVURLAsset, totalSec: Double, episodeCacheId: String) throws -> ([[UInt8]], [Double]) {
        guard let track = asset.tracks(withMediaType: .video).first else {
            throw NSError(domain: "VideoEngine", code: 3, userInfo: [NSLocalizedDescriptionKey: "No video track found."])
        }
        let reader = try AVAssetReader(asset: asset)
        let outputSettings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
        output.alwaysCopiesSampleData = false
        reader.add(output)
        reader.startReading()

        let minInterval = totalSec > 300.0 ? 0.08 : 0.038
        var lastPts = -1.0
        var frames: [[UInt8]] = []
        var timestamps: [Double] = []
        var lastPct = 6

        let tw = 48
        let th = 27
        let frameBytes = tw * th * 3

        while reader.status == .reading {
            if isCanceled(episodeCacheId) {
                reader.cancelReading()
                throw NSError(domain: "VideoEngine", code: 2, userInfo: [NSLocalizedDescriptionKey: "Canceled"])
            }
            guard let sb = output.copyNextSampleBuffer() else { break }
            let pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sb))
            guard pts.isFinite else { continue }
            if !frames.isEmpty && (pts - lastPts < minInterval) { continue }
            guard let pb = CMSampleBufferGetImageBuffer(sb) else { continue }

            CVPixelBufferLockBaseAddress(pb, .readOnly)
            let w = CVPixelBufferGetWidth(pb)
            let h = CVPixelBufferGetHeight(pb)
            let bpr = CVPixelBufferGetBytesPerRow(pb)
            if let base = CVPixelBufferGetBaseAddress(pb) {
                let ptr = base.assumingMemoryBound(to: UInt8.self)
                var rgb = [UInt8](repeating: 0, count: frameBytes)
                var outIdx = 0
                for dy in 0..<th {
                    let sy = min(h - 1, (dy * h) / th)
                    let rowOff = sy * bpr
                    for dx in 0..<tw {
                        let sx = min(w - 1, (dx * w) / tw)
                        let px = rowOff + sx * 4
                        rgb[outIdx] = ptr[px + 2]     // R
                        rgb[outIdx + 1] = ptr[px + 1] // G
                        rgb[outIdx + 2] = ptr[px]     // B
                        outIdx += 3
                    }
                }
                frames.append(rgb)
                timestamps.append(max(0.0, pts))
                lastPts = pts
            }
            CVPixelBufferUnlockBaseAddress(pb, .readOnly)

            let pct = 6 + Int(min(44.0, (pts / max(0.1, totalSec)) * 44.0))
            if pct >= lastPct + 3 {
                lastPct = pct
                emitProgress(pct, "Scanning video frames (\(frames.count))...")
            }
        }
        return (frames, timestamps)
    }

    private func runTransNetV2(modelURL: URL, frames: [[UInt8]], timestamps: [Double], episodeCacheId: String) throws -> [Double] {
        let n = frames.count
        let window = 100
        let stride = 50
        let pad = 25
        let frameBytes = 48 * 27 * 3
        let totalWindows = (n + stride - 1) / stride

        let env = try ORTEnv(loggingLevel: .warning)
        let opts = try ORTSessionOptions()
        try opts.setIntraOpNumThreads(2)
        try opts.setGraphOptimizationLevel(.basic)
        let session = try ORTSession(env: env, modelPath: modelURL.path, sessionOptions: opts)
        let inName = try session.inputNames().first ?? "frames_uint8"
        let outName = try session.outputNames().first ?? "frame_probabilities"

        var probs = [Float](repeating: 0, count: n)
        let shape: [NSNumber] = [1, NSNumber(value: window), 27, 48, 3]

        for wIdx in 0..<totalWindows {
            if isCanceled(episodeCacheId) {
                throw NSError(domain: "VideoEngine", code: 2, userInfo: [NSLocalizedDescriptionKey: "Canceled"])
            }
            var raw = Data(capacity: window * frameBytes)
            let centerStart = wIdx * stride
            for i in 0..<window {
                let srcIdx = max(0, min(n - 1, centerStart - pad + i))
                raw.append(contentsOf: frames[srcIdx])
            }
            let tensor = try ORTValue(tensorData: NSMutableData(data: raw), elementType: .uInt8, shape: shape)
            let outputs = try session.run(withInputs: [inName: tensor], outputNames: Set([outName]), runOptions: nil)
            if let outVal = outputs[outName] ?? outputs.values.first {
                let outData = try outVal.tensorData()
                let winProbs: [Float] = Data(referencing: outData).withUnsafeBytes {
                    Array($0.bindMemory(to: Float.self))
                }
                for k in 0..<stride {
                    let dst = centerStart + k
                    if dst >= n || (pad + k) >= winProbs.count { break }
                    probs[dst] = winProbs[pad + k]
                }
            }
            let pct = 50 + Int((Double(wIdx + 1) / Double(max(1, totalWindows))) * 22.0)
            emitProgress(pct, "TransNetV2 AI detecting scenes (\(wIdx + 1)/\(totalWindows))...")
        }

        var nanCount = 0
        for i in 0..<n {
            if !probs[i].isFinite {
                nanCount += 1
                probs[i] = 0
            }
        }
        if nanCount > max(5, n / 20) {
            throw NSError(domain: "VideoEngine", code: 4, userInfo: [NSLocalizedDescriptionKey: "Non-finite FP16 probabilities"])
        }

        var cuts: [Double] = []
        let threshold: Float = 0.45
        let minGap = 0.45
        var lastCut = -1.0
        for i in 1..<(n - 1) {
            let p = probs[i]
            if !p.isFinite || p < threshold { continue }
            if p <= probs[i - 1] || p < probs[i + 1] { continue }
            let cutSec = timestamps[min(n - 1, i + 1)]
            if cutSec - lastCut >= minGap {
                cuts.append(cutSec)
                lastCut = cutSec
            }
        }
        return cuts
    }

    private func runVisualCutDetector(frames: [[UInt8]], timestamps: [Double]) -> [Double] {
        let n = frames.count
        let frameBytes = 48 * 27 * 3
        var scores = [Float](repeating: 0, count: n)
        var prevHist = colorHist(frames[0])

        for i in 1..<n {
            let a = frames[i - 1]
            let b = frames[i]
            var diff = 0
            for j in 0..<frameBytes {
                let d = Int(a[j]) - Int(b[j])
                diff += d < 0 ? -d : d
            }
            let mad = Float(diff) / Float(frameBytes * 255)
            let curHist = colorHist(b)
            let hDist = histDist(prevHist, curHist)
            prevHist = curHist
            scores[i] = 0.55 * mad + 0.45 * hDist
        }

        var cuts: [Double] = []
        var lastCut = -1.0
        for i in 2..<(n - 1) {
            let s = scores[i]
            if s < 0.18 || s <= scores[i - 1] || s < scores[i + 1] { continue }
            var sum: Float = 0
            var cnt = 0
            for k in max(1, i - 8)...min(n - 1, i + 8) {
                if abs(k - i) <= 1 { continue }
                sum += scores[k]
                cnt += 1
            }
            let localMean = cnt > 0 ? sum / Float(cnt) : 0.05
            if s > max(0.22, localMean * 2.8 + 0.08) {
                let cutSec = timestamps[i]
                if cutSec - lastCut >= 0.45 {
                    cuts.append(cutSec)
                    lastCut = cutSec
                }
            }
        }
        return cuts
    }

    private func colorHist(_ rgb: [UInt8]) -> [Int] {
        var h = [Int](repeating: 0, count: 64)
        var i = 0
        while i + 2 < rgb.count {
            let r = Int(rgb[i] >> 6)
            let g = Int(rgb[i + 1] >> 6)
            let b = Int(rgb[i + 2] >> 6)
            h[(r << 4) | (g << 2) | b] += 1
            i += 3
        }
        return h
    }

    private func histDist(_ h1: [Int], _ h2: [Int]) -> Float {
        var sum = 0
        for i in 0..<64 {
            let d = h1[i] - h2[i]
            sum += d < 0 ? -d : d
        }
        return Float(sum) / Float(2 * 48 * 27)
    }

    private func buildRanges(from cuts: [Double], totalSec: Double) -> [(Double, Double)] {
        var pts: [Double] = [0.0]
        var last = 0.0
        for t in cuts {
            if t - last >= 0.40 && totalSec - t >= 0.25 {
                pts.append(round(t * 1000.0) / 1000.0)
                last = t
            }
        }
        pts.append(round(totalSec * 1000.0) / 1000.0)
        var ranges: [(Double, Double)] = []
        for i in 0..<(pts.count - 1) {
            if pts[i + 1] - pts[i] >= 0.20 {
                ranges.append((pts[i], pts[i + 1]))
            }
        }
        if ranges.isEmpty {
            ranges.append((0.0, max(0.5, totalSec)))
        }
        return ranges
    }

    // MARK: - Frame-Accurate Cut, Merge & Export to Photos
    func smartCut(inputPath: String, outputPath: String, startSec: Double, endSec: Double) throws {
        let asset = AVURLAsset(url: URL(fileURLWithPath: inputPath))
        let outURL = URL(fileURLWithPath: outputPath)
        try? FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: outURL)

        let total = max(0.1, CMTimeGetSeconds(asset.duration))
        let s = max(0.0, min(startSec, total))
        let e = (endSec > s + 0.05) ? min(endSec, total) : total
        let range = CMTimeRange(start: CMTime(seconds: s, preferredTimescale: 600),
                                duration: CMTime(seconds: max(0.05, e - s), preferredTimescale: 600))

        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHighestQuality) else {
            throw NSError(domain: "VideoEngine", code: 10, userInfo: [NSLocalizedDescriptionKey: "Could not create AVAssetExportSession"])
        }
        session.outputURL = outURL
        session.outputFileType = .mp4
        session.timeRange = range
        session.shouldOptimizeForNetworkUse = true

        let sem = DispatchSemaphore(value: 0)
        session.exportAsynchronously { sem.signal() }
        sem.wait()

        if session.status != .completed {
            throw session.error ?? NSError(domain: "VideoEngine", code: 11, userInfo: [NSLocalizedDescriptionKey: "Export failed"])
        }
    }

    func losslessMerge(specs: [(String, Double, Double)], outputPath: String) throws {
        let comp = AVMutableComposition()
        guard let vTrack = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw NSError(domain: "VideoEngine", code: 12, userInfo: [NSLocalizedDescriptionKey: "Could not create video track"])
        }
        let aTrack = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        var cursor = CMTime.zero

        for (path, startSec, endSec) in specs {
            let asset = AVURLAsset(url: URL(fileURLWithPath: path))
            let dur = max(0.1, CMTimeGetSeconds(asset.duration))
            let s = max(0.0, min(startSec, dur))
            let e = (endSec > s + 0.05) ? min(endSec, dur) : dur
            let range = CMTimeRange(start: CMTime(seconds: s, preferredTimescale: 600),
                                    duration: CMTime(seconds: max(0.05, e - s), preferredTimescale: 600))
            if let srcV = asset.tracks(withMediaType: .video).first {
                try vTrack.insertTimeRange(range, of: srcV, at: cursor)
            }
            if let srcA = asset.tracks(withMediaType: .audio).first, let aTrack = aTrack {
                try? aTrack.insertTimeRange(range, of: srcA, at: cursor)
            }
            cursor = CMTimeAdd(cursor, range.duration)
        }

        let outURL = URL(fileURLWithPath: outputPath)
        try? FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: outURL)

        guard let session = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetHighestQuality) else {
            throw NSError(domain: "VideoEngine", code: 13, userInfo: [NSLocalizedDescriptionKey: "Could not create merge export session"])
        }
        session.outputURL = outURL
        session.outputFileType = .mp4
        session.shouldOptimizeForNetworkUse = true

        let sem = DispatchSemaphore(value: 0)
        session.exportAsynchronously { sem.signal() }
        sem.wait()

        if session.status != .completed {
            throw session.error ?? NSError(domain: "VideoEngine", code: 14, userInfo: [NSLocalizedDescriptionKey: "Merge export failed"])
        }
    }

    func saveToPhotos(_ fileURL: URL) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else { return }
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: fileURL)
            }, completionHandler: nil)
        }
    }

    func exportClips(clips: [[String: Any]], savePath: String, merge: Bool) throws -> [String] {
        cancelLock.lock()
        exportCanceled = false
        cancelLock.unlock()

        let outDir = savePath.isEmpty ? exportsDir : URL(fileURLWithPath: savePath, isDirectory: true)
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        var exported: [String] = []
        if merge && clips.count > 1 {
            var specs: [(String, Double, Double)] = []
            for c in clips {
                let p = (c["path"] as? String) ?? (c["original_path"] as? String) ?? ""
                let s = (c["start_sec"] as? Double) ?? (c["startSec"] as? Double) ?? 0.0
                let e = (c["end_sec"] as? Double) ?? (c["endSec"] as? Double) ?? 0.0
                if !p.isEmpty { specs.append((p, s, e)) }
            }
            let outFile = outDir.appendingPathComponent("AMVerge_merged_\(Int(Date().timeIntervalSince1970)).mp4")
            emit("export_progress", ["percent": 20, "message": "Merging \(specs.count) clips..."])
            try losslessMerge(specs: specs, outputPath: outFile.path)
            saveToPhotos(outFile)
            exported.append(outFile.path)
            emit("export_progress", ["percent": 100, "message": "Saved merged clip to Photos"])
        } else {
            for (idx, c) in clips.enumerated() {
                cancelLock.lock()
                let stop = exportCanceled
                cancelLock.unlock()
                if stop { break }
                let p = (c["path"] as? String) ?? (c["original_path"] as? String) ?? ""
                guard !p.isEmpty else { continue }
                let s = (c["start_sec"] as? Double) ?? (c["startSec"] as? Double) ?? 0.0
                let e = (c["end_sec"] as? Double) ?? (c["endSec"] as? Double) ?? 0.0
                let base = URL(fileURLWithPath: p).deletingPathExtension().lastPathComponent
                let outFile = outDir.appendingPathComponent("\(base)_clip_\(idx + 1)_\(Int(Date().timeIntervalSince1970)).mp4")
                let pct = Int((Double(idx) / Double(max(1, clips.count))) * 95.0)
                emit("export_progress", ["percent": pct, "message": "Exporting clip \(idx + 1)/\(clips.count)..."])
                try smartCut(inputPath: p, outputPath: outFile.path, startSec: s, endSec: e)
                saveToPhotos(outFile)
                exported.append(outFile.path)
            }
            emit("export_progress", ["percent": 100, "message": "Exported \(exported.count) clip(s) to Photos"])
        }
        return exported
    }

    func folderSize(_ url: URL) -> Int64 {
        var total: Int64 = 0
        if let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) {
            for case let fileURL as URL in e {
                if let vals = try? fileURL.resourceValues(forKeys: [.fileSizeKey]), let sz = vals.fileSize {
                    total += Int64(sz)
                }
            }
        }
        return total
    }
}
