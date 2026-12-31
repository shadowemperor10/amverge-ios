import Foundation

struct ModelSpec {
    let fileName: String
    let url: String
    let minBytes: Int64
    let label: String
}

final class AiAndScoutEngine {
    typealias EventEmitter = (String, [String: Any]) -> Void

    private let emit: EventEmitter
    let packsRoot: URL
    private let scoutDir: URL

    let packModels: [String: [ModelSpec]] = [
        "ml": [
            ModelSpec(
                fileName: "transnetv2.onnx",
                url: "https://download.shotai.io/model/shot-detection/transnetv2_open_fp16.onnx",
                minBytes: 10_000_000,
                label: "TransNetV2 Scene Detection (16 MB)"
            )
        ],
        "depth": [
            ModelSpec(
                fileName: "depth_anything_v2_small_int8.onnx",
                url: "https://huggingface.co/onnx-community/depth-anything-v2-small/resolve/main/onnx/model_quantized.onnx",
                minBytes: 20_000_000,
                label: "Depth-Anything-V2 Small INT8 (27 MB)"
            )
        ],
        "scout": [
            ModelSpec(
                fileName: "siglip2_vision_int8.onnx",
                url: "https://huggingface.co/onnx-community/siglip2-base-patch16-224-ONNX/resolve/main/onnx/vision_model_quantized.onnx",
                minBytes: 80_000_000,
                label: "SigLIP 2 Vision Encoder INT8 (90 MB)"
            ),
            ModelSpec(
                fileName: "siglip2_text_int8.onnx",
                url: "https://huggingface.co/onnx-community/siglip2-base-patch16-224-ONNX/resolve/main/onnx/text_model_quantized.onnx",
                minBytes: 240_000_000,
                label: "SigLIP 2 Text Encoder INT8 (270 MB)"
            ),
            ModelSpec(
                fileName: "tokenizer.model",
                url: "https://huggingface.co/onnx-community/siglip2-base-patch16-224-ONNX/resolve/main/tokenizer.model",
                minBytes: 3_000_000,
                label: "SigLIP 2 SentencePiece Tokenizer (4 MB)"
            )
        ],
        "vocals": [
            ModelSpec(
                fileName: "Kim_Vocal_2.onnx",
                url: "https://huggingface.co/Derur/UVR-models/resolve/main/Kim_Vocal_2.onnx",
                minBytes: 55_000_000,
                label: "UVR MDX-Net Kim_Vocal_2 (67 MB)"
            )
        ],
        "characters": [
            ModelSpec(
                fileName: "anime_face_yolov8s.onnx",
                url: "https://huggingface.co/deepghs/anime_face_detection/resolve/main/face_detect_v1.4_s/model.onnx",
                minBytes: 35_000_000,
                label: "Anime Face YOLOv8s (45 MB)"
            )
        ]
    ]

    init(rootDir: URL, emit: @escaping EventEmitter) {
        self.emit = emit
        self.packsRoot = rootDir.appendingPathComponent("ai_env/packs", isDirectory: true)
        self.scoutDir = rootDir.appendingPathComponent("scout_dbs", isDirectory: true)
        try? FileManager.default.createDirectory(at: packsRoot, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: scoutDir, withIntermediateDirectories: true)
    }

    var transnetModelURL: URL {
        packsRoot.appendingPathComponent("ml/transnetv2.onnx")
    }

    func isPackInstalled(_ packId: String) -> Bool {
        if packId == "upscale" { return true }
        guard let specs = packModels[packId] else { return false }
        let dir = packsRoot.appendingPathComponent(packId, isDirectory: true)
        for s in specs {
            let f = dir.appendingPathComponent(s.fileName)
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: f.path),
                  let sz = (attrs[.size] as? NSNumber)?.int64Value,
                  sz >= s.minBytes else {
                return false
            }
        }
        return true
    }

    func packSizeBytes(_ packId: String) -> Int64 {
        let dir = packsRoot.appendingPathComponent(packId, isDirectory: true)
        var total: Int64 = 0
        if let e = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey]) {
            for case let u as URL in e {
                if let sz = (try? u.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
                    total += Int64(sz)
                }
            }
        }
        return total
    }

    func checkAiStatus() -> [String: Any] {
        let ml = isPackInstalled("ml")
        let depth = isPackInstalled("depth")
        let scout = isPackInstalled("scout")
        let vocals = isPackInstalled("vocals")
        let chars = isPackInstalled("characters")
        let totalModels = ["ml", "depth", "scout", "vocals", "characters"].reduce(Int64(0)) { $0 + packSizeBytes($1) }
        return [
            "installed": ml || depth || scout || vocals || chars,
            "ml": ml,
            "depth": depth,
            "scout": scout,
            "upscale": true,
            "vocals": vocals,
            "characters": chars,
            "envSizeBytes": totalModels,
            "modelsSizeBytes": totalModels,
            "scoutModelSizeBytes": packSizeBytes("scout")
        ]
    }

    func listComputeDevices() -> [[String: Any]] {
        return [
            [
                "id": "coreml",
                "name": "Apple Neural Engine + CoreML (On-Device)",
                "backend": "coreml",
                "recommended": true
            ],
            [
                "id": "cpu",
                "name": "Apple Silicon CPU (ARM64 NEON)",
                "backend": "cpu",
                "recommended": false
            ]
        ]
    }

    func installPack(_ packId: String) throws -> [String: Any] {
        let targets: [String] = (packId == "all") ? ["ml", "depth", "scout", "vocals", "characters"] : [packId]
        var allSpecs: [(String, ModelSpec)] = []
        for t in targets {
            if let list = packModels[t] {
                for s in list { allSpecs.append((t, s)) }
            }
        }

        if allSpecs.isEmpty {
            emit("ai_install_progress", ["percent": 100, "message": "Installed.", "log": "Ready."])
            return checkAiStatus()
        }

        for (idx, item) in allSpecs.enumerated() {
            let (pid, spec) = item
            let dir = packsRoot.appendingPathComponent(pid, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let dst = dir.appendingPathComponent(spec.fileName)

            if let attrs = try? FileManager.default.attributesOfItem(atPath: dst.path),
               let sz = (attrs[.size] as? NSNumber)?.int64Value,
               sz >= spec.minBytes {
                let pct = Int((Double(idx + 1) / Double(allSpecs.count)) * 100.0)
                emit("ai_install_progress", ["percent": pct, "message": "Verified \(spec.label)", "log": "Already downloaded: \(spec.fileName)"])
                continue
            }

            let basePct = Int((Double(idx) / Double(allSpecs.count)) * 100.0)
            emit("ai_install_progress", ["percent": max(2, basePct), "message": "Downloading \(spec.label)...", "log": "Fetching \(spec.url)"])

            guard let url = URL(string: spec.url) else {
                throw NSError(domain: "AiEngine", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid model URL"])
            }
            var req = URLRequest(url: url)
            req.timeoutInterval = 300
            let sem = DispatchSemaphore(value: 0)
            var dlErr: Error?
            var tempURL: URL?

            let task = URLSession.shared.downloadTask(with: req) { tmp, resp, err in
                defer { sem.signal() }
                if let err = err {
                    dlErr = err
                    return
                }
                if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
                    dlErr = NSError(domain: "AiEngine", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode) downloading \(spec.fileName)"])
                    return
                }
                tempURL = tmp
            }
            task.resume()
            sem.wait()

            if let e = dlErr { throw e }
            guard let tmp = tempURL else {
                throw NSError(domain: "AiEngine", code: 2, userInfo: [NSLocalizedDescriptionKey: "Download failed for \(spec.fileName)"])
            }
            try? FileManager.default.removeItem(at: dst)
            try FileManager.default.moveItem(at: tmp, to: dst)

            let endPct = Int((Double(idx + 1) / Double(allSpecs.count)) * 100.0)
            emit("ai_install_progress", ["percent": endPct, "message": "Downloaded \(spec.label)", "log": "Saved \(spec.fileName)"])
        }

        emit("ai_install_progress", ["percent": 100, "message": "Installed.", "log": "All models verified on disk."])
        return checkAiStatus()
    }

    func uninstallPack(_ packId: String) -> [String: Any] {
        let targets: [String] = (packId == "all") ? ["ml", "depth", "scout", "vocals", "characters"] : [packId]
        for t in targets {
            let dir = packsRoot.appendingPathComponent(t, isDirectory: true)
            try? FileManager.default.removeItem(at: dir)
        }
        return checkAiStatus()
    }
}
