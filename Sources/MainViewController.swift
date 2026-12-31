import UIKit
import WebKit
import PhotosUI
import UniformTypeIdentifiers

final class MainViewController: UIViewController, WKScriptMessageHandler, WKNavigationDelegate, PHPickerViewControllerDelegate, UIDocumentPickerDelegate {
    private var webView: WKWebView!
    private var mediaServer: LocalMediaServer?
    private var bridge: AMVergeBridge!

    private var pendingDialogReqId: String?
    private var pendingDialogMultiple: Bool = false

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        let webRoot = Bundle.main.resourceURL!.appendingPathComponent("web")
        let server = LocalMediaServer(webRoot: webRoot)
        let port: UInt16
        do {
            port = try server.start()
            self.mediaServer = server
        } catch {
            port = 8080
        }

        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.allowsPictureInPictureMediaPlayback = true

        let ucc = WKUserContentController()
        ucc.add(self, name: "amverge")

        let bridgeScript = """
        window.AMVergeNative = {
          invoke: function(reqId, cmd, argsJson) {
            window.webkit.messageHandlers.amverge.postMessage({ type: 'invoke', reqId: reqId, cmd: cmd, argsJson: argsJson || '{}' });
          },
          openDialog: function(reqId, optionsJson) {
            window.webkit.messageHandlers.amverge.postMessage({ type: 'openDialog', reqId: reqId, optionsJson: optionsJson || '{}' });
          },
          saveDialog: function(reqId, optionsJson) {
            window.webkit.messageHandlers.amverge.postMessage({ type: 'saveDialog', reqId: reqId, optionsJson: optionsJson || '{}' });
          },
          openExternal: function(url) {
            window.webkit.messageHandlers.amverge.postMessage({ type: 'openExternal', url: url || '' });
          },
          windowAction: function(action) {
            window.webkit.messageHandlers.amverge.postMessage({ type: 'windowAction', action: action || '' });
          },
          getAppVersion: function() {
            return '2.5.0';
          }
        };
        """
        ucc.addUserScript(WKUserScript(source: bridgeScript, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        config.userContentController = ucc

        let wv = WKWebView(frame: view.bounds, configuration: config)
        wv.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        wv.isOpaque = false
        wv.backgroundColor = .black
        wv.scrollView.backgroundColor = .black
        wv.scrollView.bounces = false
        wv.navigationDelegate = self
        view.addSubview(wv)
        self.webView = wv

        self.bridge = AMVergeBridge(
            resolve: { [weak self] reqId, json in self?.resolveJS(reqId: reqId, payloadJson: json) },
            reject: { [weak self] reqId, err in self?.rejectJS(reqId: reqId, errorMsg: err) },
            emit: { [weak self] eventName, json in self?.emitJS(eventName: eventName, payloadJson: json) }
        )

        if let url = URL(string: "http://127.0.0.1:\(port)/app/index.html") {
            wv.load(URLRequest(url: url))
        }
    }

    deinit {
        mediaServer?.stop()
    }

    // MARK: - WKScriptMessageHandler
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let type = body["type"] as? String else { return }

        switch type {
        case "invoke":
            let reqId = body["reqId"] as? String ?? ""
            let cmd = body["cmd"] as? String ?? ""
            let argsJson = body["argsJson"] as? String ?? "{}"
            bridge.handleInvoke(reqId: reqId, cmd: cmd, argsJson: argsJson)

        case "openDialog":
            let reqId = body["reqId"] as? String ?? ""
            let optionsJson = body["optionsJson"] as? String ?? "{}"
            handleOpenDialog(reqId: reqId, optionsJson: optionsJson)

        case "saveDialog":
            let reqId = body["reqId"] as? String ?? ""
            let optionsJson = body["optionsJson"] as? String ?? "{}"
            handleSaveDialog(reqId: reqId, optionsJson: optionsJson)

        case "openExternal":
            if let urlStr = body["url"] as? String, let url = URL(string: urlStr) {
                UIApplication.shared.open(url)
            }

        case "windowAction":
            break

        default:
            break
        }
    }

    // MARK: - Native Pickers
    private func handleOpenDialog(reqId: String, optionsJson: String) {
        let opts = (try? JSONSerialization.jsonObject(with: Data(optionsJson.utf8)) as? [String: Any]) ?? [:]
        let isDirectory = opts["directory"] as? Bool ?? false
        let multiple = opts["multiple"] as? Bool ?? false

        if isDirectory {
            let exportsDir = bridge.videoEngine.exportsDir.path
            resolveJS(reqId: reqId, payloadJson: jsonQuote(exportsDir))
            return
        }

        self.pendingDialogReqId = reqId
        self.pendingDialogMultiple = multiple

        let sheet = UIAlertController(title: "Import Video", message: "Choose a source", preferredStyle: .actionSheet)
        sheet.addAction(UIAlertAction(title: "Photos Library", style: .default) { [weak self] _ in
            self?.presentPhotosPicker(multiple: multiple)
        })
        sheet.addAction(UIAlertAction(title: "Files App", style: .default) { [weak self] _ in
            self?.presentFilesPicker(multiple: multiple)
        })
        sheet.addAction(UIAlertAction(title: "Cancel", style: .cancel) { [weak self] _ in
            guard let self = self, let id = self.pendingDialogReqId else { return }
            self.pendingDialogReqId = nil
            self.resolveJS(reqId: id, payloadJson: "null")
        })
        if let pop = sheet.popoverPresentationController {
            pop.sourceView = view
            pop.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
        }
        present(sheet, animated: true)
    }

    private func handleSaveDialog(reqId: String, optionsJson: String) {
        let opts = (try? JSONSerialization.jsonObject(with: Data(optionsJson.utf8)) as? [String: Any]) ?? [:]
        let defaultName = (opts["defaultPath"] as? String).flatMap { URL(fileURLWithPath: $0).lastPathComponent } ?? "amverge_export_\(Int(Date().timeIntervalSince1970)).mp4"
        let outPath = bridge.videoEngine.exportsDir.appendingPathComponent(defaultName).path
        resolveJS(reqId: reqId, payloadJson: jsonQuote(outPath))
    }

    private func presentPhotosPicker(multiple: Bool) {
        var config = PHPickerConfiguration(photoLibrary: .shared())
        config.filter = .videos
        config.selectionLimit = multiple ? 10 : 1
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = self
        present(picker, animated: true)
    }

    private func presentFilesPicker(multiple: Bool) {
        let types: [UTType] = [.movie, .mpeg4Movie, .quickTimeMovie, .video, .image, .audio]
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
        picker.allowsMultipleSelection = multiple
        picker.delegate = self
        present(picker, animated: true)
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        guard let reqId = pendingDialogReqId else { return }
        let multiple = pendingDialogMultiple
        pendingDialogReqId = nil

        if results.isEmpty {
            resolveJS(reqId: reqId, payloadJson: "null")
            return
        }

        let importsDir = bridge.videoEngine.importsDir
        let group = DispatchGroup()
        var paths: [String] = []
        let lock = NSLock()

        for res in results {
            let provider = res.itemProvider
            if provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier) {
                group.enter()
                provider.loadFileRepresentation(forTypeIdentifier: UTType.movie.identifier) { url, _ in
                    defer { group.leave() }
                    guard let src = url else { return }
                    let name = src.lastPathComponent.isEmpty ? "video_\(Int(Date().timeIntervalSince1970)).mp4" : src.lastPathComponent
                    let dst = importsDir.appendingPathComponent("\(Int(Date().timeIntervalSince1970))_\(name)")
                    try? FileManager.default.removeItem(at: dst)
                    if (try? FileManager.default.copyItem(at: src, to: dst)) != nil {
                        lock.lock()
                        paths.append(dst.path)
                        lock.unlock()
                    }
                }
            }
        }

        group.notify(queue: .main) { [weak self] in
            guard let self = self else { return }
            if paths.isEmpty {
                self.resolveJS(reqId: reqId, payloadJson: "null")
            } else if multiple {
                let data = (try? JSONSerialization.data(withJSONObject: paths)) ?? Data("[]".utf8)
                self.resolveJS(reqId: reqId, payloadJson: String(data: data, encoding: .utf8) ?? "[]")
            } else {
                self.resolveJS(reqId: reqId, payloadJson: self.jsonQuote(paths[0]))
            }
        }
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        guard let reqId = pendingDialogReqId else { return }
        pendingDialogReqId = nil
        resolveJS(reqId: reqId, payloadJson: "null")
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let reqId = pendingDialogReqId else { return }
        let multiple = pendingDialogMultiple
        pendingDialogReqId = nil

        let importsDir = bridge.videoEngine.importsDir
        var paths: [String] = []
        for url in urls {
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            let dst = importsDir.appendingPathComponent("\(Int(Date().timeIntervalSince1970))_\(url.lastPathComponent)")
            try? FileManager.default.removeItem(at: dst)
            if (try? FileManager.default.copyItem(at: url, to: dst)) != nil {
                paths.append(dst.path)
            }
        }

        if paths.isEmpty {
            resolveJS(reqId: reqId, payloadJson: "null")
        } else if multiple {
            let data = (try? JSONSerialization.data(withJSONObject: paths)) ?? Data("[]".utf8)
            resolveJS(reqId: reqId, payloadJson: String(data: data, encoding: .utf8) ?? "[]")
        } else {
            resolveJS(reqId: reqId, payloadJson: jsonQuote(paths[0]))
        }
    }

    // MARK: - JS Callback Helpers
    private func jsonQuote(_ s: String) -> String {
        if let data = try? JSONSerialization.data(withJSONObject: [s]),
           let arr = String(data: data, encoding: .utf8),
           arr.count >= 2 {
            return String(arr.dropFirst().dropLast())
        }
        return "\"\""
    }

    private func resolveJS(reqId: String, payloadJson: String) {
        let js = "window.__amvergeResolve && window.__amvergeResolve(\(jsonQuote(reqId)), \(jsonQuote(payloadJson)));"
        DispatchQueue.main.async { [weak self] in
            self?.webView?.evaluateJavaScript(js, completionHandler: nil)
        }
    }

    private func rejectJS(reqId: String, errorMsg: String) {
        let js = "window.__amvergeReject && window.__amvergeReject(\(jsonQuote(reqId)), \(jsonQuote(errorMsg)));"
        DispatchQueue.main.async { [weak self] in
            self?.webView?.evaluateJavaScript(js, completionHandler: nil)
        }
    }

    private func emitJS(eventName: String, payloadJson: String) {
        let js = "window.__amvergeEmit && window.__amvergeEmit(\(jsonQuote(eventName)), \(jsonQuote(payloadJson)));"
        DispatchQueue.main.async { [weak self] in
            self?.webView?.evaluateJavaScript(js, completionHandler: nil)
        }
    }
}
