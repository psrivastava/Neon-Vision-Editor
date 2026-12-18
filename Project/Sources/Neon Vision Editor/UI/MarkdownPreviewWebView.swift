import SwiftUI
import WebKit

#if os(macOS)
import AppKit
#elseif os(iOS) || os(visionOS)
import UIKit
#endif

#if os(macOS)


// MARK: - Types

@MainActor
struct MarkdownPreviewWebView: NSViewRepresentable {
    let html: String
    var baseURL: URL?
    var allowsContentJavaScript: Bool = false
    var documentID: UUID?
    var synchronizedScrollFraction: CGFloat? = nil
    /// FORK: pageZoom-based zoom level. 1.0 = native. Clamped by caller.
    var zoom: CGFloat = 1.0
    /// FORK: callback invoked when a pinch gesture or Cmd+scroll produces a
    /// new zoom level. The caller clamps and persists it.
    var onZoomChange: ((CGFloat) -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> WKWebView {
        let webView = makeConfiguredWebView(allowsContentJavaScript: allowsContentJavaScript, scrollMessageHandler: context.coordinator)
        webView.wantsLayer = true
        webView.layer?.backgroundColor = NSColor.clear.cgColor
        webView.navigationDelegate = context.coordinator
        context.coordinator.loadedHTML = html
        context.coordinator.loadedBaseURL = baseURL
        context.coordinator.loadedDocumentID = documentID
        context.coordinator.canPatchContent = !allowsContentJavaScript
        webView.loadHTMLString(html, baseURL: baseURL)
        applyMacOverlayScrollerStyle(in: webView)
        DispatchQueue.main.async {
            applyMacOverlayScrollerStyle(in: webView)
        }
        context.coordinator.lastHTML = html
        context.coordinator.lastBaseURL = baseURL
        context.coordinator.documentID = documentID
        context.coordinator.updateSynchronizedScroll(webView: webView, fraction: synchronizedScrollFraction)
        webView.pageZoom = zoom
        if let zoomView = webView as? NVEMarkdownPreviewZoomWebView {
            zoomView.currentZoom = zoom
            zoomView.minZoom = 0.5
            zoomView.maxZoom = 3.0
            zoomView.onZoomChange = onZoomChange
        }
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        let documentChanged = context.coordinator.documentID != documentID
        let policyChanged = webView.configuration.defaultWebpagePreferences.allowsContentJavaScript != allowsContentJavaScript
        webView.configuration.defaultWebpagePreferences.allowsContentJavaScript = allowsContentJavaScript
        context.coordinator.canPatchContent = !allowsContentJavaScript && !policyChanged
        applyMacOverlayScrollerStyle(in: webView)
        context.coordinator.documentID = documentID
        context.coordinator.updateSynchronizedScroll(webView: webView, fraction: synchronizedScrollFraction)
        if abs(webView.pageZoom - zoom) > 0.001 { webView.pageZoom = zoom }
        if let zoomView = webView as? NVEMarkdownPreviewZoomWebView {
            zoomView.currentZoom = zoom
            zoomView.onZoomChange = onZoomChange
        }
        guard documentChanged || policyChanged || context.coordinator.lastHTML != html || context.coordinator.lastBaseURL != baseURL else { return }
        context.coordinator.scheduleReloadPreservingScroll(webView: webView, html: html, baseURL: baseURL)
        context.coordinator.lastHTML = html
        context.coordinator.lastBaseURL = baseURL
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var lastHTML: String = ""
        var lastBaseURL: URL?
        var loadedHTML = ""
        var loadedBaseURL: URL?
        var loadedDocumentID: UUID?
        var isLoaded = false
        var canPatchContent = true
        private var pendingReload: DispatchWorkItem?
        private var reloadGeneration: Int = 0
        private let reloadCoalescingDelay: TimeInterval = 0.06
        private var pendingSynchronizedScrollFraction: CGFloat?
        private var lastAppliedSynchronizedScrollFraction: CGFloat?

        func updateSynchronizedScroll(webView: WKWebView, fraction: CGFloat?) {
            pendingSynchronizedScrollFraction = fraction.map { min(max($0, 0), 1) }
            guard let fraction = pendingSynchronizedScrollFraction,
                  lastAppliedSynchronizedScrollFraction.map({ abs($0 - fraction) > 0.001 }) ?? true else { return }
            let script = "(() => { const max = Math.max(0, document.documentElement.scrollHeight - window.innerHeight); window.__nveApplyingSynchronizedScroll = true; window.scrollTo({ top: max * \(fraction), left: 0, behavior: 'auto' }); requestAnimationFrame(() => { window.__nveApplyingSynchronizedScroll = false; }); })();"
            webView.evaluateJavaScript(script, completionHandler: nil)
            lastAppliedSynchronizedScrollFraction = fraction
        }

        var documentID: UUID?

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            if handleMarkdownPreviewCodeCopyMessage(message) { return }
            guard message.name == Self.scrollMessageName,
                  let payload = message.body as? [String: Any],
                  let fraction = payload["fraction"] as? Double,
                  let documentID else { return }
            NotificationCenter.default.post(
                name: .markdownPreviewViewportDidChange,
                object: nil,
                userInfo: [
                    EditorCommandUserInfo.documentID: documentID.uuidString,
                    EditorCommandUserInfo.viewportTopFraction: min(max(fraction, 0), 1)
                ]
            )
        }

        private static let scrollMessageName = "nvePreviewScroll"

        func scheduleReloadPreservingScroll(webView: WKWebView, html: String, baseURL: URL?) {
            EditorPerformanceMonitor.shared.markPreviewReloadScheduled(coalesced: pendingReload != nil)
            pendingReload?.cancel()
            reloadGeneration &+= 1
            let generation = reloadGeneration
            let workItem = DispatchWorkItem { [weak self, weak webView] in
                guard let self, let webView, self.reloadGeneration == generation else { return }
                self.reloadPreservingScroll(webView: webView, html: html, baseURL: baseURL, generation: generation)
                self.pendingReload = nil
            }
            pendingReload = workItem
            DispatchQueue.main.asyncAfter(deadline: .now() + reloadCoalescingDelay, execute: workItem)
        }

        func reloadPreservingScroll(webView: WKWebView, html: String, baseURL: URL?, generation: Int) {
            if canPatchContent, isLoaded, loadedBaseURL == baseURL,
               loadedDocumentID == documentID,
               let script = MarkdownPreviewContentUpdate.script(from: loadedHTML, to: html) {
                webView.evaluateJavaScript(script) { [weak self, weak webView] value, error in
                    guard let self, let webView, self.reloadGeneration == generation else { return }
                    if error == nil, value as? Bool == true {
                        self.loadedHTML = html
                        self.lastAppliedSynchronizedScrollFraction = nil
                        self.updateSynchronizedScroll(webView: webView, fraction: self.pendingSynchronizedScrollFraction)
                    } else {
                        self.loadFullPreview(webView: webView, html: html, baseURL: baseURL, generation: generation)
                    }
                }
                return
            }
            loadFullPreview(webView: webView, html: html, baseURL: baseURL, generation: generation)
        }

        private func loadFullPreview(webView: WKWebView, html: String, baseURL: URL?, generation: Int) {
            let capture = "(() => { const max = Math.max(1, document.documentElement.scrollHeight - window.innerHeight); return window.scrollY / max; })();"
            webView.evaluateJavaScript(capture) { [weak self, weak webView] value, _ in
                guard let self, let webView, self.reloadGeneration == generation else { return }
                let ratio = value as? Double ?? 0
                EditorPerformanceMonitor.shared.markPreviewReloadExecuted()
                self.isLoaded = false
                self.loadedHTML = html
                self.loadedBaseURL = baseURL
                self.loadedDocumentID = self.documentID
                webView.loadHTMLString(html, baseURL: baseURL)
                let clamped = min(1.0, max(0.0, ratio))
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self, weak webView] in
                    guard let self, let webView, self.reloadGeneration == generation else { return }
                    let restore = "(() => { const max = Math.max(0, document.documentElement.scrollHeight - window.innerHeight); window.__nveApplyingSynchronizedScroll = true; window.scrollTo({ top: max * \(clamped), left: 0, behavior: 'auto' }); requestAnimationFrame(() => { window.__nveApplyingSynchronizedScroll = false; }); })();"
                    webView.evaluateJavaScript(restore, completionHandler: nil)
                    self.lastAppliedSynchronizedScrollFraction = nil
                    self.updateSynchronizedScroll(webView: webView, fraction: self.pendingSynchronizedScrollFraction)
                }
            }
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
        ) {
            if navigationAction.navigationType == .linkActivated,
               let url = navigationAction.request.url,
               Self.isExternalHTTPURL(url) {
                Task { @MainActor in
                    openExternalPreviewURL(url)
                }
                decisionHandler(.cancel)
                return
            }
            guard navigationAction.navigationType == .other,
                  let url = navigationAction.request.url,
                  isSafePreviewNavigationURL(url, relativeTo: lastBaseURL) else {
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            isLoaded = true
            applyMacOverlayScrollerStyle(in: webView)
            lastAppliedSynchronizedScrollFraction = nil
            updateSynchronizedScroll(webView: webView, fraction: pendingSynchronizedScrollFraction)
        }

        private static func isExternalHTTPURL(_ url: URL) -> Bool {
            let scheme = url.scheme?.lowercased()
            return scheme == "http" || scheme == "https"
        }
    }
}
#elseif os(iOS) || os(visionOS)
@MainActor
struct MarkdownPreviewWebView: UIViewRepresentable {
    let html: String
    var baseURL: URL?
    var allowsContentJavaScript: Bool = false
    var documentID: UUID?
    var synchronizedScrollFraction: CGFloat? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> WKWebView {
        let webView = makeConfiguredWebView(allowsContentJavaScript: allowsContentJavaScript, scrollMessageHandler: context.coordinator)
        webView.navigationDelegate = context.coordinator
        context.coordinator.loadedHTML = html
        context.coordinator.loadedBaseURL = baseURL
        context.coordinator.loadedDocumentID = documentID
        context.coordinator.canPatchContent = !allowsContentJavaScript
        webView.loadHTMLString(html, baseURL: baseURL)
        context.coordinator.lastHTML = html
        context.coordinator.lastBaseURL = baseURL
        context.coordinator.documentID = documentID
        context.coordinator.updateSynchronizedScroll(webView: webView, fraction: synchronizedScrollFraction)
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        let documentChanged = context.coordinator.documentID != documentID
        let policyChanged = webView.configuration.defaultWebpagePreferences.allowsContentJavaScript != allowsContentJavaScript
        webView.configuration.defaultWebpagePreferences.allowsContentJavaScript = allowsContentJavaScript
        context.coordinator.canPatchContent = !allowsContentJavaScript && !policyChanged
        context.coordinator.documentID = documentID
        context.coordinator.updateSynchronizedScroll(webView: webView, fraction: synchronizedScrollFraction)
        guard documentChanged || policyChanged || context.coordinator.lastHTML != html || context.coordinator.lastBaseURL != baseURL else { return }
        context.coordinator.scheduleReloadPreservingScroll(webView: webView, html: html, baseURL: baseURL)
        context.coordinator.lastHTML = html
        context.coordinator.lastBaseURL = baseURL
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var lastHTML: String = ""
        var lastBaseURL: URL?
        var loadedHTML = ""
        var loadedBaseURL: URL?
        var loadedDocumentID: UUID?
        var isLoaded = false
        var canPatchContent = true
        private var pendingReload: DispatchWorkItem?
        private var reloadGeneration: Int = 0
        private let reloadCoalescingDelay: TimeInterval = 0.06
        private var pendingSynchronizedScrollFraction: CGFloat?
        private var lastAppliedSynchronizedScrollFraction: CGFloat?

        func updateSynchronizedScroll(webView: WKWebView, fraction: CGFloat?) {
            pendingSynchronizedScrollFraction = fraction.map { min(max($0, 0), 1) }
            guard let fraction = pendingSynchronizedScrollFraction,
                  lastAppliedSynchronizedScrollFraction.map({ abs($0 - fraction) > 0.001 }) ?? true else { return }
            let script = "(() => { const max = Math.max(0, document.documentElement.scrollHeight - window.innerHeight); window.__nveApplyingSynchronizedScroll = true; window.scrollTo({ top: max * \(fraction), left: 0, behavior: 'auto' }); requestAnimationFrame(() => { window.__nveApplyingSynchronizedScroll = false; }); })();"
            webView.evaluateJavaScript(script, completionHandler: nil)
            lastAppliedSynchronizedScrollFraction = fraction
        }

        var documentID: UUID?

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            if handleMarkdownPreviewCodeCopyMessage(message) { return }
            guard message.name == Self.scrollMessageName,
                  let payload = message.body as? [String: Any],
                  let fraction = payload["fraction"] as? Double,
                  let documentID else { return }
            NotificationCenter.default.post(
                name: .markdownPreviewViewportDidChange,
                object: nil,
                userInfo: [
                    EditorCommandUserInfo.documentID: documentID.uuidString,
                    EditorCommandUserInfo.viewportTopFraction: min(max(fraction, 0), 1)
                ]
            )
        }

        private static let scrollMessageName = "nvePreviewScroll"

        func scheduleReloadPreservingScroll(webView: WKWebView, html: String, baseURL: URL?) {
            EditorPerformanceMonitor.shared.markPreviewReloadScheduled(coalesced: pendingReload != nil)
            pendingReload?.cancel()
            reloadGeneration &+= 1
            let generation = reloadGeneration
            let workItem = DispatchWorkItem { [weak self, weak webView] in
                guard let self, let webView, self.reloadGeneration == generation else { return }
                self.reloadPreservingScroll(webView: webView, html: html, baseURL: baseURL, generation: generation)
                self.pendingReload = nil
            }
            pendingReload = workItem
            DispatchQueue.main.asyncAfter(deadline: .now() + reloadCoalescingDelay, execute: workItem)
        }

        func reloadPreservingScroll(webView: WKWebView, html: String, baseURL: URL?, generation: Int) {
            if canPatchContent, isLoaded, loadedBaseURL == baseURL,
               loadedDocumentID == documentID,
               let script = MarkdownPreviewContentUpdate.script(from: loadedHTML, to: html) {
                webView.evaluateJavaScript(script) { [weak self, weak webView] value, error in
                    guard let self, let webView, self.reloadGeneration == generation else { return }
                    if error == nil, value as? Bool == true {
                        self.loadedHTML = html
                        self.lastAppliedSynchronizedScrollFraction = nil
                        self.updateSynchronizedScroll(webView: webView, fraction: self.pendingSynchronizedScrollFraction)
                    } else {
                        self.loadFullPreview(webView: webView, html: html, baseURL: baseURL, generation: generation)
                    }
                }
                return
            }
            loadFullPreview(webView: webView, html: html, baseURL: baseURL, generation: generation)
        }

        private func loadFullPreview(webView: WKWebView, html: String, baseURL: URL?, generation: Int) {
            let capture = "(() => { const max = Math.max(1, document.documentElement.scrollHeight - window.innerHeight); return window.scrollY / max; })();"
            webView.evaluateJavaScript(capture) { [weak self, weak webView] value, _ in
                guard let self, let webView, self.reloadGeneration == generation else { return }
                let ratio = value as? Double ?? 0
                EditorPerformanceMonitor.shared.markPreviewReloadExecuted()
                self.isLoaded = false
                self.loadedHTML = html
                self.loadedBaseURL = baseURL
                self.loadedDocumentID = self.documentID
                webView.loadHTMLString(html, baseURL: baseURL)
                let clamped = min(1.0, max(0.0, ratio))
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self, weak webView] in
                    guard let self, let webView, self.reloadGeneration == generation else { return }
                    let restore = "(() => { const max = Math.max(0, document.documentElement.scrollHeight - window.innerHeight); window.__nveApplyingSynchronizedScroll = true; window.scrollTo({ top: max * \(clamped), left: 0, behavior: 'auto' }); requestAnimationFrame(() => { window.__nveApplyingSynchronizedScroll = false; }); })();"
                    webView.evaluateJavaScript(restore, completionHandler: nil)
                    self.lastAppliedSynchronizedScrollFraction = nil
                    self.updateSynchronizedScroll(webView: webView, fraction: self.pendingSynchronizedScrollFraction)
                }
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            isLoaded = true
            lastAppliedSynchronizedScrollFraction = nil
            updateSynchronizedScroll(webView: webView, fraction: pendingSynchronizedScrollFraction)
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
        ) {
            if navigationAction.navigationType == .linkActivated,
               let url = navigationAction.request.url,
               Self.isExternalHTTPURL(url) {
                Task { @MainActor in
                    openExternalPreviewURL(url)
                }
                decisionHandler(.cancel)
                return
            }
            guard navigationAction.navigationType == .other,
                  let url = navigationAction.request.url,
                  isSafePreviewNavigationURL(url, relativeTo: lastBaseURL) else {
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }

        private static func isExternalHTTPURL(_ url: URL) -> Bool {
            let scheme = url.scheme?.lowercased()
            return scheme == "http" || scheme == "https"
        }
    }
}
#endif

private func isSafePreviewNavigationURL(_ url: URL, relativeTo baseURL: URL?) -> Bool {
    if url.scheme?.lowercased() == "about" {
        return url.absoluteString == "about:blank"
    }
    guard url.isFileURL, let baseURL, baseURL.isFileURL else { return false }
    let basePath = baseURL.standardizedFileURL.path.hasSuffix("/")
        ? baseURL.standardizedFileURL.path
        : baseURL.standardizedFileURL.path + "/"
    let standardizedURLPath = url.standardizedFileURL.path
    let standardizedBasePath = baseURL.standardizedFileURL.path
    return standardizedURLPath == standardizedBasePath || standardizedURLPath.hasPrefix(basePath)
}

@MainActor
private func makeConfiguredWebView(
    allowsContentJavaScript: Bool,
    scrollMessageHandler: WKScriptMessageHandler? = nil
) -> WKWebView {
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .nonPersistent()
    configuration.defaultWebpagePreferences.allowsContentJavaScript = allowsContentJavaScript
    if let scrollMessageHandler {
        configuration.userContentController.add(scrollMessageHandler, name: "nvePreviewScroll")
        configuration.userContentController.addUserScript(
            WKUserScript(
                source: """
                (() => {
                  let lastFraction = -1;
                  let postScroll = () => {
                    const max = Math.max(1, document.documentElement.scrollHeight - window.innerHeight);
                    const fraction = Math.min(1, Math.max(0, window.scrollY / max));
                    if (window.__nveApplyingSynchronizedScroll) {
                      lastFraction = fraction;
                      return;
                    }
                    if (Math.abs(fraction - lastFraction) > 0.002) {
                      lastFraction = fraction;
                      window.webkit.messageHandlers.nvePreviewScroll.postMessage({ fraction });
                    }
                  };
                  window.addEventListener('scroll', postScroll, { passive: true });
                  window.addEventListener('load', postScroll, { once: true });
                })();
                """,
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: true
            )
        )
    }
    if let scrollMessageHandler {
        installMarkdownPreviewCodeCopyBridge(in: configuration.userContentController, handler: scrollMessageHandler)
    }
    // FORK: table sort + filter widgets on Markdown preview. The preview
    // disables content JS, so this must be a WKUserScript (privileged).
    installMarkdownPreviewTableToolsBridge(in: configuration.userContentController)
#if os(macOS)
    configuration.userContentController.addUserScript(makeMacPreviewOverlayScrollerUserScript())
#endif
#if os(macOS)
    let webView = NVEMarkdownPreviewZoomWebView(frame: .zero, configuration: configuration)
    // We handle pinch/zoom via pageZoom so the toolbar, Cmd+scroll, and
    // trackpad pinch all drive one unified zoom state.
    webView.allowsMagnification = false
#else
    let webView = WKWebView(frame: .zero, configuration: configuration)
#endif
#if os(macOS)
    webView.setValue(false, forKey: "drawsBackground")
    applyMacOverlayScrollerStyle(in: webView)
#else
    webView.isOpaque = false
    webView.backgroundColor = .clear
    webView.scrollView.backgroundColor = .clear
    webView.scrollView.alwaysBounceHorizontal = false
    webView.scrollView.showsHorizontalScrollIndicator = false
#endif
    webView.allowsBackForwardNavigationGestures = false
#if os(iOS) || os(visionOS)
    webView.scrollView.contentInsetAdjustmentBehavior = .never
#endif
    return webView
}

#if os(macOS)
@MainActor
func makeMacPreviewOverlayScrollerUserScript() -> WKUserScript {
    WKUserScript(
        source: """
        (() => {
          const styleID = 'nve-overlay-scrollbars';
          if (!document.getElementById(styleID)) {
            const style = document.createElement('style');
            style.id = styleID;
            style.textContent = `
              *::-webkit-scrollbar {
                width: 8px;
                height: 8px;
              }
              *::-webkit-scrollbar-track,
              *::-webkit-scrollbar-corner {
                background: transparent;
              }
              *::-webkit-scrollbar-thumb {
                background-color: transparent;
                background-clip: padding-box;
                border: 2px solid transparent;
                border-radius: 999px;
              }
              html.nve-scroll-active *::-webkit-scrollbar-thumb,
              html.nve-scroll-active::-webkit-scrollbar-thumb {
                background-color: rgba(128, 128, 128, 0.72);
              }
            `;
            (document.head || document.documentElement).appendChild(style);
          }

          let hideTask;
          const showOverlayScroller = () => {
            document.documentElement.classList.add('nve-scroll-active');
            clearTimeout(hideTask);
            hideTask = setTimeout(() => {
              document.documentElement.classList.remove('nve-scroll-active');
            }, 850);
          };
          window.addEventListener('scroll', showOverlayScroller, { capture: true, passive: true });
        })();
        """,
        injectionTime: .atDocumentStart,
        forMainFrameOnly: false
    )
}
#endif

let markdownPreviewCodeCopyMessageName = "nvePreviewCopyCode"

/// The Markdown preview runs with page JavaScript disabled, so the code block
/// Copy button needs an app-owned script. It lives in an isolated content world:
/// authored HTML/SVG preview content can neither see nor call this handler (#1081).
@MainActor
func installMarkdownPreviewCodeCopyBridge(in controller: WKUserContentController, handler: WKScriptMessageHandler) {
    controller.add(handler, contentWorld: .defaultClient, name: markdownPreviewCodeCopyMessageName)
    controller.addUserScript(
        WKUserScript(
            source: makeMarkdownPreviewCodeCopyScriptSource(),
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true,
            in: .defaultClient
        )
    )
}

/// FORK: Installs the table sort + filter enhancer. Runs in `.defaultClient`
/// so it executes regardless of `allowsContentJavaScript` on the preview and
/// stays isolated from untrusted page scripts.
@MainActor
func installMarkdownPreviewTableToolsBridge(in controller: WKUserContentController) {
    controller.addUserScript(
        WKUserScript(
            source: ContentView.markdownPreviewTableToolsScriptSource(),
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true,
            in: .defaultClient
        )
    )
}

@MainActor
func makeMarkdownPreviewCodeCopyScriptSource() -> String {
    """
    (() => {
      const copyCode = (button) => {
        const figure = button.closest('.code-block');
        const code = figure ? figure.querySelector('pre code') : null;
        if (!code) return false;
        let text = code.dataset.rawText || code.textContent || '';
        if (!code.dataset.rawText && text.endsWith('\\n')) text = text.slice(0, -1);
        window.webkit.messageHandlers.\(markdownPreviewCodeCopyMessageName).postMessage({ text });
        if (!button.dataset.nveOriginalLabel) button.dataset.nveOriginalLabel = button.textContent;
        button.textContent = 'Copied';
        clearTimeout(button.__nveCopyReset);
        button.__nveCopyReset = setTimeout(() => {
          button.textContent = button.dataset.nveOriginalLabel || 'Copy';
        }, 1200);
        return true;
      };
      // Visible only inside this isolated world; tests call it directly.
      window.__nveCopyCodeBlock = copyCode;
      document.addEventListener('click', (event) => {
        if (!event.isTrusted) return;
        const target = event.target;
        const button = target && target.closest ? target.closest('.code-block-copy') : null;
        if (!button) return;
        event.preventDefault();
        event.stopPropagation();
        copyCode(button);
      }, true);
    })();
    """
}

/// Returns true when the message was a code-copy request (handled or rejected).
@MainActor
func handleMarkdownPreviewCodeCopyMessage(_ message: WKScriptMessage) -> Bool {
    guard message.name == markdownPreviewCodeCopyMessageName else { return false }
    guard message.frameInfo.isMainFrame,
          let payload = message.body as? [String: Any],
          let text = payload["text"] as? String else { return true }
#if os(macOS)
    let pasteboard = NSPasteboard.general
    pasteboard.clearContents()
    pasteboard.setString(text, forType: .string)
#elseif os(iOS) || os(visionOS)
    UIPasteboard.general.string = text
#endif
    return true
}

@MainActor
private func openExternalPreviewURL(_ url: URL) {
#if os(macOS)
    NSWorkspace.shared.open(url)
#elseif os(iOS) || os(visionOS)
    UIApplication.shared.open(url)
#endif
}

#if os(macOS)
/// FORK: WKWebView subclass that routes trackpad pinch and Cmd+scroll into a
/// SwiftUI-driven zoom state. `allowsMagnification` is disabled on this view
/// so pinch here produces a unified pageZoom change rather than a separate
/// view-level magnification that would fight the toolbar controls.
final class NVEMarkdownPreviewZoomWebView: WKWebView {
    var onZoomChange: ((CGFloat) -> Void)?
    var currentZoom: CGFloat = 1.0
    var minZoom: CGFloat = 0.5
    var maxZoom: CGFloat = 3.0
    /// Points-per-step for Cmd+scroll. Larger = less sensitive.
    private let scrollZoomPointsPerStep: CGFloat = 60

    override func scrollWheel(with event: NSEvent) {
        guard event.modifierFlags.contains(.command), let onZoomChange else {
            super.scrollWheel(with: event)
            return
        }
        // Cmd+wheel/trackpad-pan ⇒ zoom. Positive deltaY (scroll up / two
        // fingers up) grows the preview; negative shrinks it. Mouse wheels
        // give large discrete deltas; precise trackpads give small continuous
        // ones. The divisor normalises both to a smooth rate.
        let dy = event.scrollingDeltaY
        guard abs(dy) > 0.01 else { return }
        let step = dy / scrollZoomPointsPerStep * 0.5
        let proposed = currentZoom + step
        let clamped = min(max(proposed, minZoom), maxZoom)
        if abs(clamped - currentZoom) > 0.001 {
            currentZoom = clamped
            onZoomChange(clamped)
        }
    }

    override func magnify(with event: NSEvent) {
        guard let onZoomChange else {
            super.magnify(with: event)
            return
        }
        // event.magnification is a per-event delta (phase-accumulated). Apply
        // multiplicatively so a steady pinch rate feels linear in perception.
        let proposed = currentZoom * (1 + event.magnification)
        let clamped = min(max(proposed, minZoom), maxZoom)
        if abs(clamped - currentZoom) > 0.001 {
            currentZoom = clamped
            onZoomChange(clamped)
        }
    }
}
#endif
