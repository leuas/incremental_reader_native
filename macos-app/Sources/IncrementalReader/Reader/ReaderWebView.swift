import AppKit
import SwiftUI
import WebKit

/// Custom WKURLSchemeHandler mapping `irmedia://<relpath>` to `data/media/<relpath>` so SuperMemo local images never break!
final class LocalMediaSchemeHandler: NSObject, WKURLSchemeHandler {
    private let mediaRootProvider: () -> URL

    init(mediaRootProvider: @escaping () -> URL) {
        self.mediaRootProvider = mediaRootProvider
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else {
            urlSchemeTask.didFailWithError(URLError(.badURL))
            return
        }
        let host = (url.host ?? "").lowercased()
        let rawPath = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        var decodedPath = rawPath.removingPercentEncoding ?? rawPath

        var mode = host
        if host == "localhost" {
            if decodedPath.hasPrefix("abs/") {
                mode = "abs"
                decodedPath = String(decodedPath.dropFirst(4))
            } else if decodedPath.hasPrefix("local/") {
                mode = "local"
                decodedPath = String(decodedPath.dropFirst(6))
            }
        }

        let root = mediaRootProvider().standardizedFileURL
        let homeDir = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).standardizedFileURL
        let smImportedDir = homeDir.appendingPathComponent("supermemo_collection/imported_images", isDirectory: true)
        let sm20ElementsDir = homeDir.appendingPathComponent("sm20_collection/all/elements", isDirectory: true)
        let basename = (decodedPath as NSString).lastPathComponent

        var candidates: [URL] = []
        if mode == "abs" {
            let absURL = URL(fileURLWithPath: "/" + decodedPath).standardizedFileURL
            if absURL.path.hasPrefix(homeDir.path) {
                candidates.append(absURL)
            }
        } else {
            let localURL = root.appendingPathComponent(decodedPath).standardizedFileURL
            if localURL.path.hasPrefix(root.path) {
                candidates.append(localURL)
            }
        }

        if !decodedPath.isEmpty {
            candidates.append(root.appendingPathComponent("elements").appendingPathComponent(decodedPath).standardizedFileURL)
            candidates.append(sm20ElementsDir.appendingPathComponent(decodedPath).standardizedFileURL)
        }
        if !basename.isEmpty {
            candidates.append(root.appendingPathComponent(basename).standardizedFileURL)
            candidates.append(root.appendingPathComponent("imported_images").appendingPathComponent(basename).standardizedFileURL)
            candidates.append(smImportedDir.appendingPathComponent(basename).standardizedFileURL)
        }

        let resolvedURL = candidates.first { FileManager.default.fileExists(atPath: $0.path) }
        guard let fileURL = resolvedURL,
              let data = try? Data(contentsOf: fileURL) else {
            let resp = HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/plain"])
                ?? URLResponse(url: url, mimeType: "text/plain", expectedContentLength: 0, textEncodingName: nil)
            urlSchemeTask.didReceive(resp)
            urlSchemeTask.didFinish()
            return
        }

        let mime = Self.mimeType(for: fileURL.pathExtension.lowercased())
        let resp = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: [
                "Content-Type": mime,
                "Content-Length": "\(data.count)",
                "Access-Control-Allow-Origin": "*",
                "Cache-Control": "no-cache"
            ]
        ) ?? URLResponse(url: url, mimeType: mime, expectedContentLength: data.count, textEncodingName: nil)
        urlSchemeTask.didReceive(resp)
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}

    private static func mimeType(for ext: String) -> String {
        switch ext {
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "svg": return "image/svg+xml"
        case "bmp": return "image/bmp"
        case "mp3": return "audio/mpeg"
        case "wav": return "audio/wav"
        default: return "application/octet-stream"
        }
    }
}

/// Transparent native WKWebView rich-text surface with live CSS-variable typography & bidirectional Swift bridge.
struct ReaderWebView: NSViewRepresentable {
    let nodeKey: String
    let html: String
    let highlights: [HighlightInfo]
    let isTopic: Bool
    let mediaRoot: URL
    @ObservedObject var typography: TypographySettings
    let commandTrigger: (cmd: ReaderCommand, seq: Int)?

    var onSaveHTML: (String) -> Void
    var onEditingChanged: (Bool) -> Void
    var onSelectionChanged: (String) -> Void
    var onExtract: (String) -> Void
    var onCloze: (String) -> Void
    var onJumpChild: (Int64) -> Void
    var onFindResult: (Int, Int) -> Void = { _, _ in }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        let ucc = WKUserContentController()
        ucc.add(context.coordinator, name: "irBridge")
        config.userContentController = ucc
        config.setURLSchemeHandler(
            LocalMediaSchemeHandler { [weak coord = context.coordinator] in
                coord?.parent.mediaRoot ?? FileManager.default.temporaryDirectory
            },
            forURLScheme: "irmedia"
        )

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.setValue(false, forKey: "drawsBackground")
        webView.navigationDelegate = context.coordinator
        context.coordinator.webView = webView

        let shell = ReaderHTMLTemplate.buildShellHTML(typography: typography)
        webView.loadHTMLString(shell, baseURL: URL(string: "irmedia://localhost/"))
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        context.coordinator.parent = self
        guard context.coordinator.isShellReady else { return }

        // 1. Live zero-flicker typography & theme CSS variable update
        let typoSig = "\(typography.fontFamily)|\(typography.fontSize)|\(typography.lineHeight)|\(typography.paragraphSpacing)|\(typography.cardPadding)|\(typography.cardMinHeight)|\(typography.fillViewportHeight)|\(typography.effectiveIsDark)|\(typography.themeRaw)"
        if context.coordinator.lastTypoSig != typoSig {
            context.coordinator.lastTypoSig = typoSig
            let js = ReaderHTMLTemplate.typographyUpdateJS(typography: typography)
            webView.evaluateJavaScript(js, completionHandler: nil)
        }

        // 2. Always load when switching to a different nodeKey; only skip reload mid-edit on the SAME node!
        let nodeChanged = context.coordinator.lastNodeKey != nodeKey
        if nodeChanged {
            context.coordinator.isEditing = false
            context.coordinator.lastNodeKey = nodeKey
        }
        let contentSig = "\(nodeKey)::\(html.hashValue)::\(highlights.count)"
        if context.coordinator.lastContentSig != contentSig && (nodeChanged || !context.coordinator.isEditing) {
            context.coordinator.lastContentSig = contentSig
            let rewritten = ReaderHTMLTemplate.rewriteLocalMediaURLs(html)
            let hlJson = (try? String(data: JSONEncoder().encode(highlights), encoding: .utf8)) ?? "[]"
            let escapedHtml = ReaderHTMLTemplate.jsStringLiteral(rewritten)
            let js = "window.__irLoadContent(\(ReaderHTMLTemplate.jsStringLiteral(nodeKey)), \(escapedHtml), \(hlJson), \(isTopic ? "true" : "false"));"
            webView.evaluateJavaScript(js, completionHandler: nil)
        }

        // 3. Dispatch imperative commands from native NSEvent shortcuts
        if let trig = commandTrigger, trig.seq != context.coordinator.lastCmdSeq {
            context.coordinator.lastCmdSeq = trig.seq
            switch trig.cmd {
            case .startEdit:
                webView.evaluateJavaScript("window.__irStartEdit();", completionHandler: nil)
            case .exitEdit:
                webView.evaluateJavaScript("window.__irExitEdit();", completionHandler: nil)
            case .extract:
                webView.evaluateJavaScript("window.__irRequestAction('extract');", completionHandler: nil)
            case .cloze:
                webView.evaluateJavaScript("window.__irRequestAction('cloze');", completionHandler: nil)
            case .setReadingPoint:
                webView.evaluateJavaScript("window.__irSetReadingPoint();", completionHandler: nil)
            case .jumpReadingPoint:
                webView.evaluateJavaScript("window.__irJumpReadingPoint();", completionHandler: nil)
            case .findInPage(let q):
                let qLit = ReaderHTMLTemplate.jsStringLiteral(q)
                webView.evaluateJavaScript("window.__irFind(\(qLit));", completionHandler: nil)
            case .findNext:
                webView.evaluateJavaScript("window.__irFindStep(1);", completionHandler: nil)
            case .findPrev:
                webView.evaluateJavaScript("window.__irFindStep(-1);", completionHandler: nil)
            case .clearFind:
                webView.evaluateJavaScript("window.__irClearFind();", completionHandler: nil)
            case .tagPendingMark(let kind, let cid):
                let kLit = ReaderHTMLTemplate.jsStringLiteral(kind)
                webView.evaluateJavaScript("window.__irTagPendingMark(\(kLit), \(cid));", completionHandler: nil)
            }
        }
    }

    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        var parent: ReaderWebView
        weak var webView: WKWebView?
        var isShellReady: Bool = false
        var isEditing: Bool = false
        var lastNodeKey: String = ""
        var lastContentSig: String = ""
        var lastTypoSig: String = ""
        var lastCmdSeq: Int = -1

        init(_ parent: ReaderWebView) {
            self.parent = parent
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            isShellReady = true
            lastTypoSig = ""
            lastContentSig = ""
            let js = ReaderHTMLTemplate.typographyUpdateJS(typography: parent.typography)
            webView.evaluateJavaScript(js, completionHandler: nil)
            let rewritten = ReaderHTMLTemplate.rewriteLocalMediaURLs(parent.html)
            let hlJson = (try? String(data: JSONEncoder().encode(parent.highlights), encoding: .utf8)) ?? "[]"
            let loadJS = "window.__irLoadContent(\(ReaderHTMLTemplate.jsStringLiteral(parent.nodeKey)), \(ReaderHTMLTemplate.jsStringLiteral(rewritten)), \(hlJson), \(parent.isTopic ? "true" : "false"));"
            webView.evaluateJavaScript(loadJS, completionHandler: nil)
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if navigationAction.navigationType == .linkActivated, let url = navigationAction.request.url,
               url.scheme == "http" || url.scheme == "https" {
                NSWorkspace.shared.open(url)
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any],
                  let type = body["type"] as? String else { return }

            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                switch type {
                case "ready":
                    self.isShellReady = true
                    self.lastTypoSig = ""
                    self.lastContentSig = ""
                    if let wv = self.webView {
                        let js = ReaderHTMLTemplate.typographyUpdateJS(typography: self.parent.typography)
                        wv.evaluateJavaScript(js, completionHandler: nil)
                        let rewritten = ReaderHTMLTemplate.rewriteLocalMediaURLs(self.parent.html)
                        let hlJson = (try? String(data: JSONEncoder().encode(self.parent.highlights), encoding: .utf8)) ?? "[]"
                        let loadJS = "window.__irLoadContent(\(ReaderHTMLTemplate.jsStringLiteral(self.parent.nodeKey)), \(ReaderHTMLTemplate.jsStringLiteral(rewritten)), \(hlJson), \(self.parent.isTopic ? "true" : "false"));"
                        wv.evaluateJavaScript(loadJS, completionHandler: nil)
                    }
                case "editingChanged":
                    let ed = (body["editing"] as? Bool) ?? false
                    self.isEditing = ed
                    self.parent.onEditingChanged(ed)
                case "saveHTML":
                    if let html = body["html"] as? String {
                        let msgKey = body["key"] as? String
                        if msgKey == nil || msgKey == self.parent.nodeKey {
                            self.parent.onSaveHTML(html)
                        }
                    }
                case "selectionChanged":
                    let txt = (body["text"] as? String) ?? ""
                    self.parent.onSelectionChanged(txt)
                case "extract":
                    let txt = (body["text"] as? String) ?? ""
                    self.parent.onExtract(txt)
                case "cloze":
                    let txt = (body["text"] as? String) ?? ""
                    self.parent.onCloze(txt)
                case "jumpChild":
                    if let cid = body["childId"] as? Int64 {
                        self.parent.onJumpChild(cid)
                    } else if let cidNum = body["childId"] as? NSNumber {
                        self.parent.onJumpChild(cidNum.int64Value)
                    }
                case "findResult":
                    let cur = (body["current"] as? Int) ?? (body["current"] as? NSNumber)?.intValue ?? 0
                    let tot = (body["total"] as? Int) ?? (body["total"] as? NSNumber)?.intValue ?? 0
                    self.parent.onFindResult(cur, tot)
                default:
                    break
                }
            }
        }
    }
}
