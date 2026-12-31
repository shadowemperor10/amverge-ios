import Foundation

final class AMVergeBridge {
    typealias ResolveFn = (String, String) -> Void
    typealias RejectFn = (String, String) -> Void
    typealias EmitFn = (String, String) -> Void

    private let resolveFn: ResolveFn
    private let rejectFn: RejectFn
    private let emitFn: EmitFn
    private let queue = DispatchQueue(label: "app.amverge.bridge", qos: .userInitiated, attributes: .concurrent)

    let videoEngine: VideoEngine
    let aiEngine: AiAndScoutEngine

    init(resolve: @escaping ResolveFn, reject: @escaping RejectFn, emit: @escaping EmitFn) {
        self.resolveFn = resolve
        self.rejectFn = reject
        self.emitFn = emit

        let emitter: (String, [String: Any]) -> Void = { name, dict in
            if let data = try? JSONSerialization.data(withJSONObject: dict),
               let json = String(data: data, encoding: .utf8) {
                emit(name, json)
            }
        }
        self.videoEngine = VideoEngine(emit: emitter)
        self.aiEngine = AiAndScoutEngine(rootDir: videoEngine.rootDir, emit: emitter)
    }

    func handleInvoke(reqId: String, cmd: String, argsJson: String) {
        queue.async { [weak self] in
            guard let self = self else { return }
            let args = (try? JSONSerialization.jsonObject(with: Data(argsJson.utf8)) as? [String: Any]) ?? [:]
            do {
                let result = try self.dispatch(cmd: cmd, args: args)
                let outJson = self.serialize(result)
                self.resolveFn(reqId, outJson)
            } catch {
                self.rejectFn(reqId, error.localizedDescription)
            }
        }
    }

    private func serialize(_ val: Any?) -> String {
        guard let val = val else { return "null" }
        if val is NSNull { return "null" }
        if let s = val as? String {
            if let d = try? JSONSerialization.data(withJSONObject: [s]), let str = String(data: d, encoding: .utf8) {
                return String(str.dropFirst().dropLast())
            }
            return "\"\""
        }
        if let b = val as? Bool { return b ? "true" : "false" }
        if let n = val as? NSNumber { return n.stringValue }
        if JSONSerialization.isValidJSONObject(val),
           let d = try? JSONSerialization.data(withJSONObject: val),
           let str = String(data: d, encoding: .utf8) {
            return str
        }
        return "null"
    }

    private func str(_ args: [String: Any], _ key: String, _ fallback: String = "") -> String {
        return (args[key] as? String) ?? fallback
    }

    private func dispatch(cmd: String, args: [String: Any]) throws -> Any? {
        switch cmd {
        // --- App & Storage ---
        case "get_default_episodes_dir":
            return videoEngine.episodesDir.path

        case "get_default_export_dir", "get_default_save_dir":
            return videoEngine.exportsDir.path

        case "get_app_version":
            return "2.5.0"

        case "get_storage_stats":
            let epBytes = videoEngine.folderSize(videoEngine.episodesDir)
            let expBytes = videoEngine.folderSize(videoEngine.exportsDir)
            let aiBytes = videoEngine.folderSize(aiEngine.packsRoot)
            return [
                "episodesBytes": epBytes,
                "exportsBytes": expBytes,
                "aiBytes": aiBytes,
                "totalBytes": epBytes + expBytes + aiBytes
            ]

        case "save_app_state":
            let key = str(args, "key", "state")
            let val = args["value"] ?? NSNull()
            let stateDir = videoEngine.rootDir.appendingPathComponent("state", isDirectory: true)
            try? FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
            let data = Data(serialize(val).utf8)
            try data.write(to: stateDir.appendingPathComponent("\(key).json"))
            return "ok"

        case "load_app_state":
            let key = str(args, "key", "state")
            let f = videoEngine.rootDir.appendingPathComponent("state/\(key).json")
            guard let data = try? Data(contentsOf: f),
                  let obj = try? JSONSerialization.jsonObject(with: data) else { return nil }
            return obj

        // --- Episodes & Scene Detection ---
        case "detect_scenes", "start_scene_detection":
            let videoPath = str(args, "videoPath", str(args, "video_path"))
            let epId = str(args, "episodeCacheId", str(args, "episode_cache_id", "ep_\(Int(Date().timeIntervalSince1970))"))
            let customPath = args["customPath"] as? String
            let method = str(args, "sceneDetectionMethod", str(args, "scene_detection_method", "transnetv2"))
            let importMethod = str(args, "importMethod", str(args, "import_method", "video_files"))
            return try videoEngine.detectScenes(
                videoPath: videoPath,
                episodeCacheId: epId,
                customPath: customPath,
                sceneDetectionMethod: method,
                importMethod: importMethod,
                transnetModelURL: aiEngine.transnetModelURL
            )

        case "abort_detect_scenes":
            videoEngine.abortDetect(str(args, "episodeCacheId"))
            return "ok"

        case "resume_episode_clips", "abort_resume_episode":
            return "ok"

        case "read_episode_manifest":
            let epId = str(args, "episodeCacheId")
            let customPath = args["customPath"] as? String
            let mf = videoEngine.getEpisodesDir(customPath: customPath).appendingPathComponent("\(epId)/manifest.json")
            guard let data = try? Data(contentsOf: mf),
                  let obj = try? JSONSerialization.jsonObject(with: data) else { return nil }
            return obj

        case "list_cached_episodes":
            let customPath = args["customPath"] as? String
            let dir = videoEngine.getEpisodesDir(customPath: customPath)
            let items = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
            var list: [[String: Any]] = []
            for item in items {
                let mf = item.appendingPathComponent("manifest.json")
                if FileManager.default.fileExists(atPath: mf.path) {
                    list.append(["id": item.lastPathComponent, "path": item.path])
                }
            }
            return list

        case "delete_episode_cache":
            let epId = str(args, "episodeCacheId")
            let customPath = args["customPath"] as? String
            let dir = videoEngine.getEpisodesDir(customPath: customPath).appendingPathComponent(epId)
            try? FileManager.default.removeItem(at: dir)
            return "ok"

        case "get_video_duration":
            return videoEngine.getVideoDuration(str(args, "videoPath", str(args, "path")))

        // --- Export, Split & Merge ---
        case "export_clips":
            let clips = args["clips"] as? [[String: Any]] ?? []
            let savePath = str(args, "savePath")
            let merge = args["mergeEnabled"] as? Bool ?? false
            return try videoEngine.exportClips(clips: clips, savePath: savePath, merge: merge)

        case "abort_export":
            videoEngine.abortExport()
            return "Export canceled."

        case "fast_split":
            let input = str(args, "inputPath", str(args, "videoPath"))
            let output = str(args, "outputPath")
            let start = (args["start_sec"] as? Double) ?? (args["startSec"] as? Double) ?? (args["start"] as? Double) ?? 0.0
            let end = (args["end_sec"] as? Double) ?? (args["endSec"] as? Double) ?? (args["end"] as? Double) ?? 0.0
            try videoEngine.smartCut(inputPath: input, outputPath: output, startSec: start, endSec: end)
            videoEngine.saveToPhotos(URL(fileURLWithPath: output))
            return output

        case "fast_merge":
            let arr = args["clips"] as? [Any] ?? []
            let output = str(args, "outputPath")
            var specs: [(String, Double, Double)] = []
            for item in arr {
                if let p = item as? String {
                    specs.append((p, 0.0, 0.0))
                } else if let o = item as? [String: Any] {
                    let p = (o["input"] as? String) ?? (o["path"] as? String) ?? ""
                    let s = (o["start"] as? Double) ?? 0.0
                    let e = (o["end"] as? Double) ?? 0.0
                    if !p.isEmpty { specs.append((p, s, e)) }
                }
            }
            try videoEngine.losslessMerge(specs: specs, outputPath: output)
            videoEngine.saveToPhotos(URL(fileURLWithPath: output))
            return output

        // --- AI Features & Models ---
        case "list_ai_compute_devices":
            return aiEngine.listComputeDevices()

        case "check_ai_status", "get_ai_status":
            return aiEngine.checkAiStatus()

        case "install_ai_feature", "install_ai_pack":
            let pack = str(args, "feature", str(args, "pack", "all"))
            return try aiEngine.installPack(pack)

        case "uninstall_ai_feature", "uninstall_ai_pack":
            let pack = str(args, "feature", str(args, "pack", "all"))
            return aiEngine.uninstallPack(pack)

        case "reveal_in_file_manager", "check_for_updates", "discord_rpc_update", "set_discord_rpc":
            return "ok"

        default:
            return nil
        }
    }
}
