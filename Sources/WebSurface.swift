import AppKit
import CoreImage
import CryptoKit
import WebKit

/// The browser is lazy, private to this render, and lives for the whole job.
/// A completed snapshot owns its backing store even if evicted from this cache.
final class WebFallback: NSObject, WKNavigationDelegate {
    private let media = LayerAssets()
    private var web: WKWebView?
    private var window: NSWindow?
    private var navigation: WKNavigation?
    private var loaded = false
    private var loadError: Error?
    private(set) var navigations = 0, renders = 0, hits = 0, failures = 0
    private(set) var seconds = 0.0, snapshotSeconds = 0.0
    private let memo = ByteLRU<CIImage>(maxBytes: 192 << 20, maxCount: 512)
    var definitions = [String]()

    private func host() throws -> WKWebView {
        if let web { return web }
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.setURLSchemeHandler(media, forURLScheme: "fm-asset")
        let size = NSSize(width: 64, height: 64)
        let view = WKWebView(frame: NSRect(origin: .zero, size: size), configuration: config)
        view.setValue(false, forKey: "drawsBackground")
        view.navigationDelegate = self
        let win = NSWindow(contentRect: NSRect(origin: NSPoint(x: -20000, y: -20000), size: size),
                           styleMask: .borderless, backing: .buffered, defer: false)
        win.contentView = view
        win.orderBack(nil)
        window = win
        let page = """
        <!doctype html><meta charset=utf-8>
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src fm-asset: data: blob:; style-src 'unsafe-inline'; font-src fm-asset: data:">
        <style>html,body {margin:0; padding:0; overflow:hidden; background:transparent; width:100%; height:100%}
        * { box-sizing:border-box }</style>
        <style id="fonts"></style><div id="defs"></div><div id="layer"></div>
        """
        loaded = false
        loadError = nil
        navigation = view.loadHTMLString(page, baseURL: URL(string: "fm-asset://local/"))
        navigations += 1
        try wait { loaded || loadError != nil }
        if let loadError { throw loadError }
        web = view
        return view
    }

    func webView(_ view: WKWebView, didFinish nav: WKNavigation!) {
        if nav === navigation { loaded = true }
    }

    func webView(_ view: WKWebView, didFail nav: WKNavigation!, withError error: Error) {
        if nav === navigation { loadError = error }
    }

    func webView(_ view: WKWebView, didFailProvisionalNavigation nav: WKNavigation!, withError error: Error) {
        if nav === navigation { loadError = error }
    }

    func webViewWebContentProcessDidTerminate(_ view: WKWebView) {
        web = nil
        loadError = RenderError("WebKit process terminated")
    }

    private func wait(_ done: () -> Bool) throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 15
        while !done() {
            if let loadError { throw loadError }
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw RenderError("Timed out drawing layer") }
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.002))
        }
    }

    private static let update = """
        const doc = document;
        const sheet = doc.getElementById('fonts');
        const filters = doc.getElementById('defs');
        const box = doc.getElementById('layer');
        if (sheet.textContent !== faces) sheet.textContent = faces;
        if (filters._key !== defs) {
            filters._key = defs;
            filters.innerHTML = defs;
        }
        box.style.cssText = style;
        box.innerHTML = markup;
        void box.offsetWidth;
        const images = Array.from(box.querySelectorAll('img')).map(img => img.decode().catch(() => {throw new Error("Could not decode " + img.src)}));
        const loaded = new Set();
        for (const img of doc.querySelectorAll('image,feImage')) {
            const href = img.href?.baseVal;
            if (href && !href.startsWith('#') && !loaded.has(href)) {
                loaded.add(href);
                const source = new Image();
                source.src = href;
                images.push(source.decode().catch(() => {throw new Error("Could not decode " + href)}));
            }
        }
        await Promise.all([doc.fonts.ready, ...images]);
        return true;
        """

    func render(html: String, inherited c: Computed, matrix m: CGAffineTransform, opacity: Double,
                size: CGSize, fontFaces: String) -> CIImage? {
        let start = ProcessInfo.processInfo.systemUptime
        defer { seconds += ProcessInfo.processInfo.systemUptime - start }
        let wrapper = "position:absolute;left:0;top:0;transform-origin:0 0;transform:matrix(\(m.a),\(m.b),\(m.c),\(m.d),\(m.tx),\(m.ty));opacity:\(opacity);" +
            "font-family:\(c.fontFamily);font-size:\(c.fontSize)px;font-weight:\(Int(c.fontWeight));font-style:\(c.italic ? "italic" : "normal");color:\(CSS.computed(c.color));letter-spacing:\(c.letterSpacing)px;text-align:\(c.textAlign);white-space:\(c.whiteSpace)"
        let defs = html.contains("url(") || html.contains("href=\"#") ? definitions.joined() : ""
        let key = Data(SHA256.hash(data: Data("\(size)\0\(wrapper)\0\(fontFaces)\0\(defs)\0\(html)".utf8))).base64EncodedString()
        if let cached = memo.get(key) { hits += 1; return cached }
        do {
            guard size.width >= 1, size.height >= 1, size.width <= 16384, size.height <= 16384,
                  size.width * size.height <= 32_000_000 else { throw RenderError("Layer too large \(size)") }
            let view = try host()
            if view.frame.size != size {
                window?.setContentSize(size)
                view.frame = CGRect(origin: .zero, size: size)
            }
            var update: Result<Any, Error>?
            view.callAsyncJavaScript(Self.update, arguments: ["style":wrapper, "markup":media.expose(html),
                "defs":media.expose(defs), "faces":media.expose(fontFaces)], in: nil, in: .defaultClient) { update = $0 }
            try wait { update != nil }
            _ = try update?.get()
            let t = ProcessInfo.processInfo.systemUptime
            let config = WKSnapshotConfiguration()
            config.rect = CGRect(origin: .zero, size: size)
            config.afterScreenUpdates = true
            config.snapshotWidth = NSNumber(value: size.width / (window?.backingScaleFactor ?? 1))
            var done = false, result: CGImage?, error: Error?
            view.takeSnapshot(with: config) { image, failure in
                defer { done = true }
                error = failure
                if let image {
                    var r = CGRect(origin: .zero, size: image.size)
                    result = image.cgImage(forProposedRect: &r, context: nil, hints: nil)
                }
            }
            try wait { done }
            snapshotSeconds += ProcessInfo.processInfo.systemUptime - t
            if let error { throw error }
            guard let cg = result else { throw RenderError("Missing WebKit pixels") }
            let image = CIImage(cgImage: cg).transformed(by: CGAffineTransform(
                scaleX: size.width / Double(cg.width), y: size.height / Double(cg.height)))
            memo.set(key, image, cost: cg.bytesPerRow * cg.height)
            renders += 1
            return image
        } catch {
            if failures == 0 { log("Layer snapshot failed: \(error)") }
            failures += 1
            return nil
        }
    }
}

// Give the isolated WebKit document access to the specific media supplied
// by the renderer. Avoid granting the page read access to the whole disk.
private final class LayerAssets: NSObject, WKURLSchemeHandler {
    private var files = [String: URL]()
    private var ids = [String: String]()
    private let urls = try! NSRegularExpression(pattern: #"file://[^"'<>\n]+"#)

    func expose(_ markup: String) -> String {
        guard markup.contains("file://") else { return markup }
        var output = markup
        let matches = urls.matches(in: markup, range: NSRange(markup.startIndex..., in: markup))
        for match in matches.reversed() {
            guard let range = Range(match.range, in: output) else { continue }
            let raw = String(output[range]).replacingOccurrences(of: "&amp;", with: "&")
            if let id = ids[raw] { output.replaceSubrange(range, with: id); continue }
            guard let file = URL(string: raw), file.isFileURL else { continue }
            let id = "fm-asset://local/" + UUID().uuidString
            files[id] = file
            ids[raw] = id
            output.replaceSubrange(range, with: id)
        }
        return output
    }

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url, let file = files[url.absoluteString] else {
            task.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        do {
            let data = try Data(contentsOf: file, options: .mappedIfSafe)
            let response = URLResponse(url: url, mimeType: JSRuntime.mime(file.path),
                                       expectedContentLength: data.count, textEncodingName: nil)
            task.didReceive(response)
            task.didReceive(data)
            task.didFinish()
        } catch { task.didFailWithError(error) }
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
}
