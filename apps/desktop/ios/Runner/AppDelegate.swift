import Flutter
import UIKit
import WebKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    guard let registrar = engineBridge.pluginRegistry.registrar(
      forPlugin: "NexDeskMobile"
    ) else { return }
    let profile = FlutterMethodChannel(
      name: "dev.nexdesk/mobile_profile", binaryMessenger: registrar.messenger()
    )
    profile.setMethodCallHandler { call, reply in
      switch call.method {
      case "getDirectory":
        reply(UserDefaults.standard.string(forKey: "nexdesk.directory"))
      case "saveDirectory":
        guard let value = call.arguments as? String, let origin = directoryOrigin(value) else {
          reply(FlutterError(code: "origin", message: "Invalid HTTPS origin.", details: nil))
          return
        }
        UserDefaults.standard.set(origin.absoluteString, forKey: "nexdesk.directory")
        reply(nil)
      default:
        reply(FlutterMethodNotImplemented)
      }
    }
    registrar.register(
      NexDeskWebFactory(messenger: registrar.messenger()), withId: "dev.nexdesk/mobile_web"
    )
  }
}

private func httpsComponents(_ string: String) -> URLComponents? {
  guard let parts = URLComponents(string: string), parts.scheme == "https",
    let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
    parts.port.map({ (1...65535).contains($0) }) ?? true
  else { return nil }
  return parts
}

private func directoryOrigin(_ string: String) -> URL? {
  guard var parts = httpsComponents(string), parts.query == nil, parts.fragment == nil,
    parts.path.isEmpty || parts.path == "/"
  else { return nil }
  parts.path = ""
  if parts.port == 443 { parts.port = nil }
  return parts.url
}

private final class NexDeskWebFactory: NSObject, FlutterPlatformViewFactory {
  private let messenger: FlutterBinaryMessenger

  init(messenger: FlutterBinaryMessenger) {
    self.messenger = messenger
  }

  func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
    FlutterStandardMessageCodec.sharedInstance()
  }

  func create(
    withFrame frame: CGRect, viewIdentifier viewId: Int64, arguments args: Any?
  ) -> FlutterPlatformView {
    let settings = args as? [String: Any]
    let origin = (settings?["origin"] as? String).flatMap(directoryOrigin)
    return NexDeskWebView(frame: frame, id: viewId, origin: origin, messenger: messenger)
  }
}

private final class NexDeskWebView: NSObject, FlutterPlatformView, WKNavigationDelegate {
  private let container: UIView
  private let web: WKWebView
  private let errorLabel = UILabel()
  private let retryButton = UIButton(type: .system)
  private let errorPanel = UIStackView()
  private let origin: URL?
  private let exporter: DocumentExport
  private let events: FlutterMethodChannel
  private var foreground = true
  private var observingLoad = false
  private var progress: Int?
  private var progressObservation: NSKeyValueObservation?
  private var loadingNavigation: WKNavigation?

  init(frame: CGRect, id: Int64, origin: URL?, messenger: FlutterBinaryMessenger) {
    self.origin = origin
    self.container = UIView(frame: frame)
    let exporter = DocumentExport(origin: origin)
    self.exporter = exporter
    let settings = WKWebViewConfiguration()
    settings.allowsInlineMediaPlayback = true
    settings.mediaTypesRequiringUserActionForPlayback = .audio
    settings.preferences.javaScriptCanOpenWindowsAutomatically = false
    settings.userContentController.addScriptMessageHandler(
      exporter, contentWorld: .page, name: "twinsillSave"
    )
    self.web = WKWebView(frame: .zero, configuration: settings)
    self.events = FlutterMethodChannel(
      name: "dev.nexdesk/mobile_web/\(id)", binaryMessenger: messenger
    )
    super.init()

    let canvas = UIColor { traits in
      if traits.userInterfaceStyle == .dark {
        return UIColor(red: 18 / 255, green: 22 / 255, blue: 32 / 255, alpha: 1)
      }
      return UIColor(red: 243 / 255, green: 245 / 255, blue: 250 / 255, alpha: 1)
    }
    container.backgroundColor = canvas
    web.isOpaque = false
    web.backgroundColor = canvas
    web.scrollView.backgroundColor = canvas
    web.underPageBackgroundColor = canvas
    web.navigationDelegate = self
    web.translatesAutoresizingMaskIntoConstraints = false
    container.addSubview(web)
    NSLayoutConstraint.activate([
      web.leadingAnchor.constraint(equalTo: container.leadingAnchor),
      web.trailingAnchor.constraint(equalTo: container.trailingAnchor),
      web.topAnchor.constraint(equalTo: container.topAnchor),
      web.bottomAnchor.constraint(equalTo: container.bottomAnchor),
    ])
    errorPanel.translatesAutoresizingMaskIntoConstraints = false
    errorPanel.axis = .vertical
    errorPanel.alignment = .center
    errorPanel.spacing = 12
    errorPanel.isHidden = true
    errorLabel.textAlignment = .center
    errorLabel.textColor = .label
    errorLabel.numberOfLines = 0
    errorLabel.font = .preferredFont(forTextStyle: .body)
    errorLabel.adjustsFontForContentSizeCategory = true
    errorPanel.addArrangedSubview(errorLabel)
    if origin != nil {
      retryButton.setTitle("重试", for: .normal)
      retryButton.addTarget(self, action: #selector(loadEntry), for: .touchUpInside)
      errorPanel.addArrangedSubview(retryButton)
      NSLayoutConstraint.activate([
        retryButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 44),
        retryButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
      ])
    }
    container.addSubview(errorPanel)
    NSLayoutConstraint.activate([
      errorPanel.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 24),
      errorPanel.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -24),
      errorPanel.centerYAnchor.constraint(equalTo: container.centerYAnchor),
    ])

    progressObservation = web.observe(\.estimatedProgress, options: [.new]) { [weak self] view, _ in
      guard let self, self.progress != nil else { return }
      self.setProgress(min(99, Int(view.estimatedProgress * 100)))
    }
    events.setMethodCallHandler { [weak self] call, reply in
      guard let self else { reply(nil); return }
      switch call.method {
      case "foreground":
        self.foreground = call.arguments as? Bool ?? false
        self.notifyActivity()
        reply(nil)
      case "observeLoad":
        self.observingLoad = true
        self.events.invokeMethod("loadProgress", arguments: self.progress)
        reply(nil)
      default:
        reply(FlutterMethodNotImplemented)
      }
    }
    loadEntry()
  }

  func view() -> UIView { container }

  @objc private func loadEntry() {
    guard let origin, var entry = URLComponents(url: origin, resolvingAgainstBaseURL: false)
    else {
      showError("目录地址无效。")
      return
    }
    entry.path = "/"
    entry.queryItems = [URLQueryItem(name: "client", value: "mobile")]
    guard let url = entry.url else {
      showError("目录地址无效。")
      return
    }
    loadingNavigation = nil
    web.stopLoading()
    errorPanel.isHidden = true
    web.isHidden = false
    setProgress(0)
    loadingNavigation = web.load(URLRequest(url: url))
    if loadingNavigation == nil {
      showError("无法访问目录服务。请检查网络和 HTTPS 证书。")
    }
  }

  private func notifyActivity() {
    let event = foreground ? "nexdesk:resume" : "nexdesk:suspend"
    web.evaluateJavaScript("window.dispatchEvent(new Event('\(event)'));")
  }

  private func showError(_ text: String) {
    exporter.reset()
    loadingNavigation = nil
    setProgress(nil)
    web.isHidden = true
    errorLabel.text = text
    errorPanel.isHidden = false
    UIAccessibility.post(notification: .layoutChanged, argument: errorLabel)
  }

  private func setProgress(_ value: Int?) {
    guard progress != value else { return }
    progress = value
    if observingLoad { events.invokeMethod("loadProgress", arguments: value) }
  }

  @available(iOS 13.0, *)
  func webView(
    _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
    decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
  ) {
    guard navigationAction.targetFrame != nil,
      let request = navigationAction.request.url,
      let url = httpsComponents(request.absoluteString),
      let origin = origin,
      url.host?.lowercased() == origin.host?.lowercased(),
      (url.port ?? 443) == (origin.port ?? 443)
    else { decisionHandler(.cancel); return }
    decisionHandler(.allow)
  }

  func webView(
    _ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
    decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
  ) {
    if navigationResponse.isForMainFrame,
      let response = navigationResponse.response as? HTTPURLResponse,
      response.statusCode >= 400
    {
      showError("目录服务返回错误（HTTP \(response.statusCode)）。")
      decisionHandler(.cancel)
      return
    }
    decisionHandler(.allow)
  }

  func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
    exporter.reset()
    guard errorPanel.isHidden else { return }
    loadingNavigation = navigation
    setProgress(0)
  }

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    guard let navigation, navigation === loadingNavigation else { return }
    loadingNavigation = nil
    setProgress(nil)
    notifyActivity()
  }

  func webView(
    _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
    withError error: Error
  ) {
    navigationFailed(navigation, error)
  }

  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
    navigationFailed(navigation, error)
  }

  private func navigationFailed(_ navigation: WKNavigation?, _ error: Error) {
    guard let navigation, navigation === loadingNavigation else { return }
    let reason = error as NSError
    if reason.domain == NSURLErrorDomain && reason.code == NSURLErrorCancelled {
      loadingNavigation = nil
      setProgress(nil)
      return
    }
    showError("无法访问目录服务。请检查网络和 HTTPS 证书。")
  }

  func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
    showError("页面已停止运行，请重试。")
  }

  deinit {
    exporter.reset()
    progressObservation?.invalidate()
    events.setMethodCallHandler(nil)
    web.navigationDelegate = nil
    web.stopLoading()
  }
}

// The message handler never returns a path and only accepts a verified file
// from the configured main frame. iOS always asks for a destination.
private final class DocumentExport: NSObject, WKScriptMessageHandlerWithReply, UIDocumentPickerDelegate {
  private let origin: URL?
  private var folder: URL?
  private var file: URL?
  private var writer: FileHandle?
  private var remaining = 0
  private var result: ((Any?, String?) -> Void)?
  private weak var picker: UIDocumentPickerViewController?

  init(origin: URL?) {
    self.origin = origin
    super.init()
  }

  func reset() {
    let reply = result
    result = nil
    picker?.delegate = nil
    picker?.dismiss(animated: false)
    picker = nil
    try? writer?.close()
    writer = nil
    if let folder { try? FileManager.default.removeItem(at: folder) }
    folder = nil
    file = nil
    remaining = 0
    reply?("canceled", nil)
  }

  func userContentController(
    _ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
    replyHandler: @escaping (Any?, String?) -> Void
  ) {
    let sender = message.frameInfo.securityOrigin
    guard let origin, message.name == "twinsillSave", message.frameInfo.isMainFrame,
      sender.protocol == "https", sender.host.lowercased() == origin.host?.lowercased(),
      (sender.port == 0 ? 443 : sender.port) == (origin.port ?? 443),
      let request = message.body as? [String: Any], result == nil
    else { replyHandler("failed", nil); return }

    do {
      if let name = request["start"] as? String, let size = request["size"] as? Int {
        reset()
        guard (0 ... 64 * 1024 * 1024).contains(size), !name.isEmpty, name != ".", name != "..",
          name.utf8.count <= 255, !name.contains("/"), !name.contains("\\"), !name.contains(":"),
          name.rangeOfCharacter(from: .controlCharacters) == nil
        else { replyHandler("failed", nil); return }
        let manager = FileManager.default
        let folder = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        self.folder = folder
        let file = folder.appendingPathComponent(name, isDirectory: false)
        try Data().write(to: file, options: .withoutOverwriting)
        self.file = file
        writer = try FileHandle(forWritingTo: file)
        remaining = size
      } else if let text = request["chunk"] as? String, let writer,
        text.utf8.count <= 65_536, let bytes = Data(base64Encoded: text),
        !bytes.isEmpty, bytes.count <= remaining
      {
        try writer.write(contentsOf: bytes)
        remaining -= bytes.count
      } else if request["finish"] as? Bool == true, remaining == 0, let writer, let file,
        let presenter = message.webView?.window?.rootViewController,
        presenter.presentedViewController == nil
      {
        try writer.close()
        self.writer = nil
        let picker = UIDocumentPickerViewController(forExporting: [file], asCopy: true)
        picker.delegate = self
        self.picker = picker
        result = replyHandler
        presenter.present(picker, animated: true)
        return
      } else if request["cancel"] as? Bool == true {
        reset()
      } else {
        reset()
        replyHandler("failed", nil)
        return
      }
      replyHandler("ok", nil)
    } catch {
      reset()
      replyHandler("failed", nil)
    }
  }

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    guard picker === controller else { return }
    let reply = result
    result = nil
    picker = nil
    reset()
    reply?(urls.isEmpty ? "canceled" : "ok", nil)
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    guard picker === controller else { return }
    picker = nil
    reset()
  }
}
