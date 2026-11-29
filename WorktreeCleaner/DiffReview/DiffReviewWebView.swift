import SwiftUI
import WebKit
import WorktreeCore

struct DiffReviewWebView: NSViewRepresentable {
  let state: DiffReviewState
  let patch: WorktreeFilePatch
  let selection: DiffFileSelection
  let split: Bool
  let wrap: Bool
  let showContext: Bool
  let onError: (String) -> Void

  func makeCoordinator() -> Coordinator { Coordinator(self) }

  func makeNSView(context: Context) -> WKWebView {
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .nonPersistent()
    configuration.setURLSchemeHandler(ViewerResources(), forURLScheme: "wtc-diff")
    configuration.userContentController.addScriptMessageHandler(
      context.coordinator, contentWorld: .page, name: "diffViewer")
    let view = WKWebView(frame: .zero, configuration: configuration)
    view.navigationDelegate = context.coordinator
    view.underPageBackgroundColor = .textBackgroundColor
    context.coordinator.webView = view
    view.load(URLRequest(url: URL(string: "wtc-diff://viewer/index.html")!))
    return view
  }

  func updateNSView(_ view: WKWebView, context: Context) {
    context.coordinator.parent = self
    context.coordinator.render()
  }

  static func dismantleNSView(_ view: WKWebView, coordinator: Coordinator) {
    coordinator.contentTask?.cancel()
    view.stopLoading()
    view.configuration.userContentController.removeScriptMessageHandler(
      forName: "diffViewer", contentWorld: .page)
    view.navigationDelegate = nil
  }

  @MainActor
  final class Coordinator: NSObject, WKScriptMessageHandlerWithReply, WKNavigationDelegate {
    var parent: DiffReviewWebView
    weak var webView: WKWebView?
    var contentTask: Task<Void, Never>?
    private var ready = false
    private var lastRequest: String?
    private var generation = UUID().uuidString

    init(_ parent: DiffReviewWebView) { self.parent = parent }

    func render() {
      guard ready, let webView else { return }
      let request =
        parent.selection.patchID + ":" + parent.patch.text
        + ":\(parent.split):\(parent.wrap):\(parent.showContext)"
      guard request != lastRequest else { return }
      lastRequest = request
      generation = UUID().uuidString
      let payload: [String: Any] = [
        "id": generation, "path": parent.selection.file.path, "patch": parent.patch.text,
        "split": parent.split, "wrap": parent.wrap, "expand": parent.showContext,
        "locale": Bundle.main.preferredLocalizations.first ?? "en",
      ]
      webView.callAsyncJavaScript(
        "await window.diffViewer.render(payload)", arguments: ["payload": payload],
        in: nil, in: .page
      ) { [weak self] result in
        if case .failure(let error) = result { self?.parent.onError(error.localizedDescription) }
      }
    }

    func userContentController(
      _ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
      replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void
    ) {
      guard message.frameInfo.isMainFrame,
        message.frameInfo.request.url?.scheme == "wtc-diff",
        let body = message.body as? [String: Any], let kind = body["kind"] as? String
      else {
        replyHandler(nil, L10n.string("diff.viewer_error"))
        return
      }
      if kind == "ready" {
        ready = true
        render()
        replyHandler(nil, nil)
      } else if kind == "error" {
        parent.onError(body["message"] as? String ?? L10n.string("diff.viewer_error"))
        replyHandler(nil, nil)
      } else if kind == "contextUnavailable", body["id"] as? String == generation {
        parent.state.contextError = body["message"] as? String ?? L10n.string("diff.viewer_error")
        replyHandler(nil, nil)
      } else if kind == "contents", body["id"] as? String == generation {
        let selection = parent.selection
        contentTask?.cancel()
        contentTask = Task { [weak self] in
          guard let self else {
            replyHandler(nil, L10n.string("diff.viewer_error"))
            return
          }
          do {
            let contents = try await parent.state.contents(for: selection)
            try Task.checkCancellation()
            guard parent.selection == selection else { throw CancellationError() }
            replyHandler(
              [
                "oldContents": contents.oldContents as Any? ?? NSNull(),
                "newContents": contents.newContents as Any? ?? NSNull(),
              ], nil)
          } catch { replyHandler(nil, error.localizedDescription) }
        }
      } else {
        replyHandler(nil, L10n.string("diff.viewer_error"))
      }
    }

    func webView(
      _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
      decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
      decisionHandler(navigationAction.request.url?.scheme == "wtc-diff" ? .allow : .cancel)
    }
    func webView(
      _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
      withError error: Error
    ) {
      parent.onError(error.localizedDescription)
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
      parent.onError(L10n.string("diff.viewer_error"))
    }
  }
}

private final class ViewerResources: NSObject, WKURLSchemeHandler {
  func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
    do {
      guard let url = urlSchemeTask.request.url, url.host == "viewer",
        let root = Bundle.main.resourceURL?.appending(
          path: "DiffViewer", directoryHint: .isDirectory)
      else { throw CocoaError(.fileNoSuchFile) }
      let rootURL = root.standardizedFileURL
      let resource = rootURL.appending(path: String(url.path.dropFirst())).standardizedFileURL
      guard resource.path.hasPrefix(rootURL.path + "/") else {
        throw CocoaError(.fileReadNoPermission)
      }
      let data = try Data(contentsOf: resource)
      let mime: String
      switch resource.pathExtension {
      case "html": mime = "text/html"
      case "js": mime = "text/javascript"
      case "css": mime = "text/css"
      case "wasm": mime = "application/wasm"
      default: mime = "application/octet-stream"
      }
      urlSchemeTask.didReceive(
        URLResponse(
          url: url, mimeType: mime, expectedContentLength: data.count,
          textEncodingName: mime.hasPrefix("text/") ? "utf-8" : nil))
      urlSchemeTask.didReceive(data)
      urlSchemeTask.didFinish()
    } catch { urlSchemeTask.didFailWithError(error) }
  }

  func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}
}
