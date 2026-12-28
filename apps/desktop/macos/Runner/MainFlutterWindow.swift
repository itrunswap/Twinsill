import ApplicationServices
import Cocoa
import CoreGraphics
import CoreVideo
import FlutterMacOS
import ServiceManagement

private final class WindowPlacement {
  private let role: DesktopWindowRole
  private var normal = NSRect.zero
  private var key: String { "nexdesk.window.\(role.rawValue)" }

  init(_ role: DesktopWindowRole) { self.role = role }

  func restore(_ window: NSWindow, controller: NSViewController, screen: NSScreen?) {
    let data = UserDefaults.standard.dictionary(forKey: key)
    let stored = (data?["normal"] as? String).map { NSRectFromString($0) }
    var work = (screen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
    var saved: NSRect?
    if let stored, !stored.isEmpty, stored.minX.isFinite, stored.minY.isFinite,
       stored.maxX.isFinite, stored.maxY.isFinite {
      var overlap: CGFloat = 0
      work = NSScreen.screens.first?.visibleFrame
      for candidate in NSScreen.screens {
        let intersection = candidate.frame.intersection(stored)
        let area = intersection.width * intersection.height
        if !intersection.isNull && area > overlap {
          saved = stored
          work = candidate.visibleFrame
          overlap = area
        }
      }
    }
    configureWindowContent(window, controller: controller, role: role,
                           visibleFrame: work, saved: saved)
    normal = window.frame
    if role != .main, saved != nil, data?["maximized"] as? Bool == true, !window.isZoomed {
      window.zoom(nil)
    }
  }

  func save(_ window: NSWindow) {
    // An earlier instance may cause termination before restore() ran.
    guard !normal.isEmpty, !window.inLiveResize, !window.isMiniaturized,
          !window.styleMask.contains(.fullScreen)
    else { return }
    let zoomed = role != .main && window.isZoomed
    if !zoomed { normal = window.frame }
    guard !normal.isEmpty else { return }
    var data: [String: Any] = ["normal": NSStringFromRect(normal)]
    if role != .main { data["maximized"] = zoomed }
    UserDefaults.standard.set(data, forKey: key)
  }
}

class MainFlutterWindow: NSWindow {
  private let placement = WindowPlacement(.main)
  private var macPermissions: MacPermissionsChannel?
  private var fileOffers: SessionFileOfferChannel?
  private var remoteTexture: RemoteTextureChannel?
  private var background: NexDeskBackground?
  private var sessions: SessionWindows?
  private var hostNotices: HostNoticeWindows?

  func startFlutter() {
    let flutterViewController = FlutterViewController()
    placement.restore(self, controller: flutterViewController, screen: screen)
    self.tabbingMode = .disallowed

    RegisterGeneratedPlugins(registry: flutterViewController)
    remoteTexture = RemoteTextureChannel(flutterViewController.registrar(forPlugin: "NexDeskTexture"), window: self)
    let messenger = flutterViewController.engine.binaryMessenger
    macPermissions = MacPermissionsChannel(messenger: messenger)
    fileOffers = SessionFileOfferChannel(window: self, messenger: messenger)
    let sessions = SessionWindows(messenger: messenger, homeWindow: self)
    self.sessions = sessions
    hostNotices = HostNoticeWindows(messenger: messenger)
    background = NexDeskBackground(
      window: self, messenger: messenger,
      hasSessions: { [weak sessions] in sessions?.hasWindows == true },
      remoteTexture: remoteTexture)
  }

  func savePlacement() { placement.save(self) }

  func windowWillClose() {
    savePlacement()
    macPermissions = nil
    closeHostNotices()
  }

  func confirmWallExit(_ reply: @escaping (Bool) -> Void) -> Bool {
    sessions?.confirmWallExit(reply) ?? false
  }

  func closeHostNotices() {
    let notices = hostNotices
    hostNotices = nil
    notices?.close()
  }
}

// Only the home engine requests permission. Flutter's platform handler and
// activation notifications both run on the main thread with the app's identity.
private final class MacPermissionsChannel {
  private enum Permission: String {
    case recording, accessibility

    func request() -> Bool {
      switch self {
      case .recording:
        return CGRequestScreenCaptureAccess()
      case .accessibility:
        let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        return AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary)
      }
    }

    func openSettings() -> Bool {
      let pane = self == .recording ? "Privacy_ScreenCapture" : "Privacy_Accessibility"
      guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")
      else { return false }
      return NSWorkspace.shared.open(url)
    }
  }

  private let channel: FlutterMethodChannel
  private var activeObserver: NSObjectProtocol?

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "dev.nexdesk/mac_permissions", binaryMessenger: messenger)
    channel.setMethodCallHandler { call, reply in
      switch call.method {
      case "status":
        reply(Self.status())
      case "request", "openSettings":
        guard let args = call.arguments as? [String: Any],
              let name = args["permission"] as? String,
              let permission = Permission(rawValue: name) else {
          reply(FlutterError(code: "argument", message: nil, details: nil))
          return
        }
        if call.method == "openSettings" {
          reply(permission.openSettings())
          return
        }
        if !permission.request(), args["openSettings"] as? Bool == true {
          _ = permission.openSettings()
        }
        reply(Self.status())
      default:
        reply(FlutterMethodNotImplemented)
      }
    }
    activeObserver = NotificationCenter.default.addObserver(
      forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
    ) { [weak self] _ in
      self?.channel.invokeMethod("becameActive", arguments: nil)
    }
  }

  private static func status() -> [String: Bool] {
    ["recording": CGPreflightScreenCaptureAccess(), "accessibility": AXIsProcessTrusted()]
  }

  deinit {
    if let activeObserver { NotificationCenter.default.removeObserver(activeObserver) }
    channel.setMethodCallHandler(nil)
  }
}

private final class HostNoticePanel: NSPanel {
  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }
}

private final class HostNoticeWindows {
  private static let channelName = "dev.nexdesk/host_notice_window"
  private let home: FlutterMethodChannel
  private var channel: FlutterMethodChannel?
  private var panel: HostNoticePanel?
  private var controller: FlutterViewController?
  private var snapshot: [String: Any] = [:]
  private var revision = 0
  private var lastSizedRevision = 0
  private var requestedHeight: CGFloat = 0
  private var screenObserver: NSObjectProtocol?
  private var ready = false
  private var visible = false

  init(messenger: FlutterBinaryMessenger) {
    home = FlutterMethodChannel(name: Self.channelName, binaryMessenger: messenger)
    screenObserver = NotificationCenter.default.addObserver(
      forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
    ) { [weak self] _ in
      guard let self, self.visible, self.lastSizedRevision > 0 else { return }
      self.layout(height: self.requestedHeight)
    }
    home.setMethodCallHandler { [weak self] call, reply in
      guard call.method == "present" else {
        reply(FlutterMethodNotImplemented)
        return
      }
      guard let self,
            let snapshot = call.arguments as? [String: Any],
            let revision = snapshot["revision"] as? Int else {
        reply(false)
        return
      }
      self.present(snapshot, revision: revision)
      reply(true)
    }
  }

  private func present(_ snapshot: [String: Any], revision: Int) {
    guard revision >= self.revision else { return }
    self.revision = revision
    self.snapshot = snapshot
    visible = snapshot["notices"] is [String: Any]
    if visible && panel == nil { createPanel() }
    if !visible { hide() }
    sendSnapshot()
  }

  private func hide() {
    visible = false
    lastSizedRevision = 0
    panel?.orderOut(nil)
  }

  func close() {
    if let screenObserver {
      NotificationCenter.default.removeObserver(screenObserver)
      self.screenObserver = nil
    }
    home.setMethodCallHandler(nil)
    hide()
    ready = false
    channel?.setMethodCallHandler(nil)
    channel = nil
    panel?.close()
    panel?.contentViewController = nil
    panel = nil
    controller = nil
  }

  private func createPanel() {
    let project = FlutterDartProject()
    project.dartEntrypointArguments = ["--nexdesk-host-transfer-notice"]
    let controller = FlutterViewController(project: project)
    let panel = HostNoticePanel(
      contentRect: NSRect(x: 0, y: 0, width: 356, height: 1),
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered, defer: false)
    panel.isFloatingPanel = true
    panel.level = .floating
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    panel.hidesOnDeactivate = false
    panel.isExcludedFromWindowsMenu = true
    panel.isReleasedWhenClosed = false
    panel.isMovable = false
    panel.becomesKeyOnlyIfNeeded = true
    panel.acceptsMouseMovedEvents = true
    panel.backgroundColor = .clear
    panel.isOpaque = false
    panel.hasShadow = true
    panel.contentViewController = controller
    controller.view.wantsLayer = true
    controller.view.layer?.cornerRadius = 12
    controller.view.layer?.masksToBounds = true
    self.panel = panel
    self.controller = controller

    let channel = FlutterMethodChannel(
      name: Self.channelName, binaryMessenger: controller.engine.binaryMessenger)
    self.channel = channel
    channel.setMethodCallHandler { [weak self] call, reply in
      guard let self else { reply(nil); return }
      switch call.method {
      case "ready":
        self.ready = true
        self.sendSnapshot()
      case "size":
        if self.visible,
           let arguments = call.arguments as? [String: Any],
           let revision = arguments["revision"] as? Int,
           revision > 0, revision <= self.revision, revision >= self.lastSizedRevision,
           let height = arguments["height"] as? Int, (1...8192).contains(height) {
          self.lastSizedRevision = revision
          self.layout(height: CGFloat(height))
        }
      case "action":
        if self.visible { self.home.invokeMethod("action", arguments: call.arguments) }
      default:
        reply(FlutterMethodNotImplemented)
        return
      }
      reply(nil)
    }
  }

  private func sendSnapshot() {
    if ready { channel?.invokeMethod("snapshot", arguments: snapshot) }
  }

  private func layout(height: CGFloat) {
    requestedHeight = height
    guard let panel, let work = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame else {
      return
    }
    let margin: CGFloat = 16
    let width = min(356, work.width - margin * 2)
    let fittedHeight = min(height, work.height - margin * 2)
    let frame = NSRect(x: work.maxX - width - margin, y: work.minY + margin,
                       width: width, height: fittedHeight)
    if panel.frame != frame { panel.setFrame(frame, display: true) }
    if !panel.isVisible { panel.orderFrontRegardless() }
  }

  deinit { close() }
}

private final class SessionWindows {
  private let channel: FlutterMethodChannel
  private let fileChannel: FlutterMethodChannel
  private let wallChannel: FlutterMethodChannel
  private weak var homeWindow: NSWindow?
  private var sessionDeck: SessionFlutterWindow?
  private var fileDeck: SessionFlutterWindow?
  private var wallWindow: SessionFlutterWindow?
  private var standaloneWindows: [Int64: SessionFlutterWindow] = [:]
  private var themeMode: String?
  private var tabShowDeviceCode = false

  var hasWindows: Bool {
    wallWindow != nil || sessionDeck != nil || fileDeck != nil || !standaloneWindows.isEmpty
  }

  func confirmWallExit(_ reply: @escaping (Bool) -> Void) -> Bool {
    guard let wallWindow, !wallWindow.closingWall else { return false }
    wallWindow.show()
    wallWindow.send("requestCloseWindow", arguments: true) { approved in
      reply(approved as? Bool == true)
    }
    return true
  }

  init(messenger: FlutterBinaryMessenger, homeWindow: NSWindow) {
    self.homeWindow = homeWindow
    channel = FlutterMethodChannel(name: "dev.nexdesk/session_window", binaryMessenger: messenger)
    fileChannel = FlutterMethodChannel(name: "dev.nexdesk/file_transfer_window", binaryMessenger: messenger)
    wallChannel = FlutterMethodChannel(name: "dev.nexdesk/wall_window", binaryMessenger: messenger)
    wallChannel.setMethodCallHandler { [weak self] call, reply in
      guard let self else { reply(call.method == "requestFiles" ? nil : false); return }
      self.handleWall(call, reply: reply)
    }
    channel.setMethodCallHandler { [weak self] call, reply in
      guard let self else { reply(false); return }
      self.handle(call, files: false, reply: reply)
    }
    fileChannel.setMethodCallHandler { [weak self] call, reply in
      guard let self else { reply(false); return }
      self.handle(call, files: true, reply: reply)
    }
  }

  private func handleWall(_ call: FlutterMethodCall, reply: @escaping FlutterResult) {
    switch call.method {
    case "open":
      guard let values = call.arguments as? [String: Any],
            let launch = values["launch"] as? String, !launch.isEmpty,
            launch.utf8.count <= 16384 * 17, let sessions = values["sessions"] as? [String],
            sessions.count <= 16, sessions.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 16384 })
      else { reply(false); return }
      if let wallWindow {
        guard !wallWindow.closingWall else { reply(false); return }
        for session in sessions { wallWindow.send("addSession", arguments: session) }
        wallWindow.show()
      } else {
        openWall(launch).show()
      }
      reply(true)
    case "addSession":
      guard let launch = call.arguments as? String, !launch.isEmpty,
            launch.utf8.count <= 16384 else { reply(false); return }
      let wall = wallWindow ?? openWall(launch)
      guard !wall.closingWall else { reply(false); return }
      wall.show()
      wall.send(call.method, arguments: launch, reply: reply)
    case "selectSession", "snapshotSession", "removeSession", "deckState":
      guard let wallWindow, !wallWindow.closingWall else { reply(false); return }
      if call.method == "selectSession" { wallWindow.show() }
      wallWindow.send(call.method, arguments: call.arguments, reply: reply)
    case "close":
      guard let wallWindow, !wallWindow.closingWall else { reply(false); return }
      wallWindow.send("requestCloseWindow")
      reply(true)
    default:
      reply(FlutterMethodNotImplemented)
    }
  }

  private func openWall(_ launch: String) -> SessionFlutterWindow {
    let wall = SessionFlutterWindow(
      initialTab: nil, title: "邻窗 Twinsill · 屏幕墙", launch: launch, screen: homeWindow?.screen,
      homeChannel: channel, files: false, fileChannel: fileChannel, homeWall: wallChannel,
      showHome: { [weak self] in self?.showHome() },
      onClosed: { [weak self] in
        self?.wallWindow = nil
        self?.wallChannel.invokeMethod("wallClosed", arguments: nil)
      })
    wallWindow = wall
    if let themeMode { wall.updateSetting("themeMode", value: themeMode) }
    wall.updateSetting("tabShowDeviceCode", value: tabShowDeviceCode)
    return wall
  }

  private func handle(_ call: FlutterMethodCall, files: Bool, reply: @escaping FlutterResult) {
    switch call.method {
    case "connectionPrompt" where !files:
      guard let args = call.arguments as? [Any], args.count == 3,
            let id = (args[0] as? NSNumber)?.int64Value, let isFile = args[1] as? Bool,
            let deck = id == 0 ? wallWindow : (isFile ? fileDeck : sessionFor(id)),
            id == 0 ? (!isFile && !deck.closingWall) : deck.containsTab(id)
      else { reply(false); return }
      deck.send(call.method, arguments: args[2], reply: reply)
    case "open":
      guard let values = call.arguments as? [String: Any],
            let id = (values["id"] as? NSNumber)?.int64Value, id > 0,
            let title = values["title"] as? String, !title.isEmpty, title.utf8.count <= 1024,
            let launch = values["launch"] as? String, !launch.isEmpty,
            launch.utf8.count <= 16384, sessionFor(id) == nil,
            fileDeck?.containsTab(id) != true else { reply(false); return }
      let multiTab: Bool
      if let value = values["multiTab"] {
        guard let enabled = value as? Bool, !files || enabled else { reply(false); return }
        multiTab = enabled
      } else {
        multiTab = true
      }
      if let source = (values["inDeck"] as? NSNumber)?.int64Value {
        guard !files, let deck = sessionFor(source) else { reply(false); return }
        reply(deck.addTab(id, launch: launch))
        return
      }
      if multiTab, let deck = files ? fileDeck : sessionDeck {
        reply(deck.addTab(id, launch: launch))
        return
      }
      var windowKey = id
      let deck = SessionFlutterWindow(
        initialTab: id, title: title, launch: launch, screen: homeWindow?.screen,
        homeChannel: files ? fileChannel : channel, files: files,
        fileChannel: fileChannel, showHome: { [weak self] in self?.showHome() },
        replaceViewer: { [weak self] previous, viewer in
          guard let self, self.sessionFor(viewer) == nil,
                self.fileDeck?.containsTab(viewer) != true,
                self.standaloneWindows[viewer] == nil else { return false }
          if !multiTab && windowKey == previous {
            guard let window = self.standaloneWindows.removeValue(forKey: previous)
            else { return false }
            self.standaloneWindows[viewer] = window
            windowKey = viewer
          }
          return true
        },
        onClosed: { [weak self] in
          if files { self?.fileDeck = nil }
          else if multiTab { self?.sessionDeck = nil }
          else { self?.standaloneWindows.removeValue(forKey: windowKey) }
        })
      if files { fileDeck = deck }
      else if multiTab { sessionDeck = deck }
      else { standaloneWindows[id] = deck }
      if let themeMode { deck.updateSetting("themeMode", value: themeMode) }
      deck.updateSetting("tabShowDeviceCode", value: tabShowDeviceCode)
      deck.show()
      reply(true)
    case "removeTab" where !files:
      guard let id = (call.arguments as? NSNumber)?.int64Value,
            let deck = sessionFor(id), deck.containsTab(id) else { reply(false); return }
      deck.send("removeTab", arguments: id)
      reply(true)
    case "focus", "requestClose":
      guard let id = (call.arguments as? NSNumber)?.int64Value,
            let deck = files ? fileDeck : sessionFor(id) else { reply(false); return }
      reply(deck.focusTab(id, close: call.method == "requestClose"))
    case "imeSettings" where !files:
      guard let settings = call.arguments as? [String: Any] else { reply(false); return }
      broadcastSetting(call.method, value: settings)
      reply(true)
    case "tabShowDeviceCode" where !files, "savePasswords" where !files:
      guard let enabled = call.arguments as? Bool else { reply(false); return }
      if call.method == "tabShowDeviceCode" { tabShowDeviceCode = enabled }
      broadcastSetting(call.method, value: enabled)
      reply(true)
    case "themeMode" where !files:
      guard let mode = call.arguments as? String,
            ["system", "light", "dark"].contains(mode) else { reply(false); return }
      themeMode = mode
      broadcastSetting(call.method, value: mode)
      reply(true)
    default:
      reply(FlutterMethodNotImplemented)
    }
  }

  private func broadcastSetting(_ method: String, value: Any) {
    sessionDeck?.updateSetting(method, value: value)
    fileDeck?.updateSetting(method, value: value)
    wallWindow?.updateSetting(method, value: value)
    for window in standaloneWindows.values { window.updateSetting(method, value: value) }
  }

  private func sessionFor(_ id: Int64) -> SessionFlutterWindow? {
    if let window = standaloneWindows.values.first(where: { $0.containsTab(id) }) { return window }
    if let deck = sessionDeck, deck.containsTab(id) { return deck }
    return nil
  }

  private func showHome() {
    guard let homeWindow else { return }
    if homeWindow.isMiniaturized { homeWindow.deminiaturize(nil) }
    homeWindow.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
  }

  deinit {
    channel.setMethodCallHandler(nil)
    fileChannel.setMethodCallHandler(nil)
    wallChannel.setMethodCallHandler(nil)
  }
}

private final class SessionDeckWindow: NSWindow {
  private var mouseDown: NSEvent?

  override func sendEvent(_ event: NSEvent) {
    if event.type == .leftMouseDown { mouseDown = event }
    if event.type == .leftMouseUp { mouseDown = nil }
    super.sendEvent(event)
  }

  func startTitleDrag() -> Bool {
    // Flutter recognizes the drag after the initial press. AppKit needs that
    // original mouse-down event to hand the drag to the window server.
    guard !styleMask.contains(.fullScreen), NSEvent.pressedMouseButtons & 1 != 0,
          let event = mouseDown else { return false }
    mouseDown = nil
    performDrag(with: event)
    return true
  }
}

private final class SessionFileOfferChannel {
  private let channel: FlutterMethodChannel
  private let banner: SessionFileOfferBanner

  init(window: NSWindow, messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "dev.nexdesk/paste", binaryMessenger: messenger)
    self.channel = channel
    banner = SessionFileOfferBanner(window: window) { id, path, complete in
      // The existing transfer service handles authorization, progress, conflict
      // resolution and cancellation. This is a user destination, never a cache.
      channel.invokeMethod("saveOffer", arguments: ["id": id, "directory": path]) { value in
        complete(value as? Bool == true)
      }
    }
    channel.setMethodCallHandler { [weak self, weak window] call, reply in
      guard let self, let window else { reply(FlutterMethodNotImplemented); return }
      switch call.method {
      case "installFileOffer":
        guard let offer = RemoteFileSelection(call.arguments, clipboardStamp: NSPasteboard.general.changeCount),
              offer.canPresent(key: window.isKeyWindow, active: NSApp.isActive,
                               visible: window.isVisible && !window.isMiniaturized),
              self.banner.show(offer) else { reply(-1); return }
        reply(offer.stamp)
      case "revokeFileOffer":
        guard let id = call.arguments as? String else { reply(false); return }
        reply(self.banner.revoke(id))
      default:
        reply(FlutterMethodNotImplemented)
      }
    }
  }

  func close() {
    channel.setMethodCallHandler(nil)
    banner.dismiss()
  }
}

private final class SessionFlutterWindow: NSObject, NSWindowDelegate, NSDraggingDestination {
  private let window: SessionDeckWindow
  private let placement: WindowPlacement
  private let channel: FlutterMethodChannel
  private let windowChannel: FlutterMethodChannel
  private let fileOffers: SessionFileOfferChannel
  private let homeChannel: FlutterMethodChannel
  private let fileChannel: FlutterMethodChannel
  private let wallChannel: FlutterMethodChannel?
  private(set) var closingWall = false
  private let files: Bool
  private let showHome: () -> Void
  private let replaceViewer: ((Int64, Int64) -> Bool)?
  private let onClosed: () -> Void
  private var remoteTexture: RemoteTextureChannel?
  private var tabs: Set<Int64>
  private var pending: [(method: String, arguments: Any?, reply: FlutterResult?)] = []
  private var ready = false
  private var transitioningFullscreen = false
  private var transitioningZoom: (frame: NSRect, toZoomed: Bool)?

  init(initialTab: Int64?, title: String, launch: String, screen: NSScreen?,
       homeChannel: FlutterMethodChannel, files: Bool, fileChannel: FlutterMethodChannel,
       homeWall: FlutterMethodChannel? = nil,
       showHome: @escaping () -> Void,
       replaceViewer: ((Int64, Int64) -> Bool)? = nil,
       onClosed: @escaping () -> Void) {
    let project = FlutterDartProject()
    let deckArgument = files ? "--nexdesk-file-transfer-deck" : "--nexdesk-session-deck"
    project.dartEntrypointArguments = [homeWall == nil ? deckArgument : "--nexdesk-wall-window", launch]
    let controller = FlutterViewController(project: project)
    let role: DesktopWindowRole = homeWall != nil ? .wall : (files ? .fileDeck : .sessionDeck)
    placement = WindowPlacement(role)
    let window = SessionDeckWindow(
      contentRect: NSRect(origin: .zero, size: role.initialSize),
      styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
      backing: .buffered, defer: false)
    self.window = window
    self.homeChannel = homeChannel
    self.fileChannel = fileChannel
    self.files = files
    self.showHome = showHome
    self.replaceViewer = replaceViewer
    self.onClosed = onClosed
    tabs = initialTab.map { Set([$0]) } ?? []
    let messenger = controller.engine.binaryMessenger
    wallChannel = homeWall == nil ? nil : FlutterMethodChannel(
      name: "dev.nexdesk/wall_window", binaryMessenger: messenger)
    channel = FlutterMethodChannel(
      name: files ? "dev.nexdesk/file_transfer_window" : "dev.nexdesk/session_window",
      binaryMessenger: messenger)
    windowChannel = FlutterMethodChannel(name: "dev.nexdesk/window", binaryMessenger: messenger)
    fileOffers = SessionFileOfferChannel(window: window, messenger: messenger)
    super.init()
    window.title = title
    window.titlebarAppearsTransparent = true
    window.titleVisibility = .hidden
    window.isMovableByWindowBackground = false
    window.tabbingMode = .disallowed
    window.isReleasedWhenClosed = false
    if role == .wall { window.collectionBehavior.insert(.fullScreenPrimary) }
    window.delegate = self
    placement.restore(window, controller: controller, screen: screen)
    RegisterGeneratedPlugins(registry: controller)
    remoteTexture = RemoteTextureChannel(controller.registrar(forPlugin: "NexDeskTexture"), window: window)
    channel.setMethodCallHandler { [weak self] call, reply in
      guard let self else { reply(false); return }
      self.handleSessionCall(call, reply: reply)
    }
    if let homeWall {
      wallChannel?.setMethodCallHandler { [weak self] call, reply in
        guard let self else { reply(call.method == "requestFiles" ? nil : false); return }
        switch call.method {
        case "wallReady":
          self.flushPending()
          reply(true)
        case "close":
          guard !self.closingWall else { reply(true); return }
          self.closingWall = true
          reply(true)
          self.scheduleClose()
        case "wallCountChanged", "focusDeckTab", "requestConnect", "connectTargets", "popOutSession", "requestFiles", "openSender", "sessionEnded":
          if call.method == "requestConnect" || call.method == "openSender" { self.showHome() }
          homeWall.invokeMethod(call.method, arguments: call.arguments, result: reply)
        default:
          reply(FlutterMethodNotImplemented)
        }
      }
    }
    windowChannel.setMethodCallHandler { [weak self] call, reply in
      guard let self else { reply(false); return }
      switch call.method {
      case "clipboardStamp":
        reply(self.window.isKeyWindow && NSApp.isActive ? NSPasteboard.general.changeCount : -1)
      case "startDrag":
        reply(self.window.startTitleDrag())
      case "minimize":
        self.window.miniaturize(nil)
        reply(true)
      case "toggleMaximize":
        self.window.zoom(nil)
        reply(true)
      case "isMaximized":
        reply(self.window.isZoomed)
      case "close":
        self.window.performClose(nil)
        reply(true)
      default:
        reply(FlutterMethodNotImplemented)
      }
    }
  }

  private func handleSessionCall(_ call: FlutterMethodCall, reply: @escaping FlutterResult) {
    switch call.method {
    case "displayPreferences":
      homeChannel.invokeMethod(call.method, arguments: call.arguments, result: reply)
    case "fileTransfer" where !files:
      guard let args = call.arguments as? [Any], args.count == 3,
            let id = (args[0] as? NSNumber)?.int64Value, tabs.contains(id) else {
        reply(nil)
        return
      }
      if args[2] as? String == "send" { showHome() }
      fileChannel.invokeMethod("fromRemote", arguments: args, result: reply)
    case "minimize":
      window.miniaturize(nil)
      reply(true)
    case "deckReady":
      flushPending()
      reply(true)
    case "quickConnect":
      if let target = call.arguments as? [Any] {
        guard target.count == (files ? 4 : 2),
              let id = (target.first as? NSNumber)?.int64Value, tabs.contains(id)
        else { reply(false); return }
        homeChannel.invokeMethod(call.method, arguments: target, result: reply)
        return
      }
      let tab = files ? nil : call.arguments
      guard let id = (tab as? NSNumber)?.int64Value, tabs.contains(id)
      else { reply(false); return }
      showHome()
      homeChannel.invokeMethod(call.method, arguments: call.arguments)
      reply(true)
    case "replaceViewer" where !files:
      guard let ids = call.arguments as? [NSNumber], ids.count == 2,
            ids.allSatisfy({ ["i", "q"].contains(String(cString: $0.objCType)) })
      else { reply(false); return }
      let previous = ids[0].int64Value, viewer = ids[1].int64Value
      guard previous > 0, viewer > 0, previous != viewer,
            tabs.contains(previous), !tabs.contains(viewer),
            replaceViewer?(previous, viewer) == true else { reply(false); return }
      tabs.remove(previous)
      tabs.insert(viewer)
      homeChannel.invokeMethod(call.method, arguments: ids)
      reply(true)
    case "pinToWall" where !files, "viewerEnded" where !files:
      guard let id = (call.arguments as? NSNumber)?.int64Value, tabs.contains(id)
      else { reply(false); return }
      homeChannel.invokeMethod(call.method, arguments: id, result: reply)
    case "tabClosed":
      let state = files ? nil : call.arguments as? [Any]
      let viewer = state?.count == 2 ? state?.first : call.arguments
      guard let id = (viewer as? NSNumber)?.int64Value,
            tabs.remove(id) != nil
      else { reply(false); return }
      homeChannel.invokeMethod("closed", arguments: call.arguments)
      reply(true)
      scheduleClose()
    default:
      reply(FlutterMethodNotImplemented)
    }
  }

  func show() {
    if window.isMiniaturized { window.deminiaturize(nil) }
    window.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
  }

  func addTab(_ id: Int64, launch: String) -> Bool {
    guard tabs.count < 16, tabs.insert(id).inserted else { return false }
    send("addTab", arguments: launch)
    show()
    return true
  }

  func containsTab(_ id: Int64) -> Bool {
    tabs.contains(id)
  }

  func updateSetting(_ method: String, value: Any) {
    send(method, arguments: value)
  }

  func focusTab(_ id: Int64, close: Bool) -> Bool {
    guard tabs.contains(id) else { return false }
    show()
    send(close ? "requestCloseTab" : "selectTab", arguments: id)
    return true
  }

  private func flushPending() {
    ready = true
    let commands = pending
    pending.removeAll()
    for command in commands {
      send(command.method, arguments: command.arguments, reply: command.reply)
    }
  }

  func send(_ method: String, arguments: Any? = nil, reply: FlutterResult? = nil) {
    if ready {
      let destination = wallChannel ?? channel
      if let reply {
        destination.invokeMethod(method, arguments: arguments, result: reply)
      } else {
        destination.invokeMethod(method, arguments: arguments)
      }
      return
    }
    // The Flutter engine starts before its Dart method handler is installed.
    pending.removeAll { call in
      call.reply == nil && call.method == method &&
        (method == "selectTab" || method == "requestCloseWindow" ||
         method == "tabShowDeviceCode" || method == "themeMode" || method == "imeSettings" ||
         method == "savePasswords" ||
         (method == "requestCloseTab" &&
          (call.arguments as? Int64) == (arguments as? Int64)))
    }
    pending.append((method, arguments, reply))
  }

  // The wall is a permanent workspace even while it has no tiles.
  private var shouldClose: Bool { wallChannel == nil ? tabs.isEmpty : closingWall }

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    if shouldClose { return true }
    send("requestCloseWindow")
    return false
  }

  func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
    remoteTexture?.drag(sender) ?? []
  }

  func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
    remoteTexture?.drag(sender) ?? []
  }

  func draggingExited(_ sender: NSDraggingInfo?) { remoteTexture?.clearDrag() }

  func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
    remoteTexture?.drop(sender) ?? false
  }

  private func scheduleClose() {
    guard shouldClose else { return }
    DispatchQueue.main.async { [weak self] in self?.finishClose() }
    if transitioningFullscreen || window.styleMask.contains(.fullScreen) {
      // A failed Space transition may never deliver its completion callback.
      DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(3)) { [weak self] in
        guard let self, self.shouldClose else { return }
        self.window.close()
      }
    }
  }

  private func finishClose() {
    guard !transitioningFullscreen, shouldClose else { return }
    if window.styleMask.contains(.fullScreen) {
      window.toggleFullScreen(nil)
    } else {
      window.close()
    }
  }

  func windowShouldZoom(_ window: NSWindow, toFrame newFrame: NSRect) -> Bool {
    // Preserve the last user frame across intermediate move/resize callbacks.
    if transitioningZoom == nil { savePlacement() }
    transitioningZoom = (newFrame, !window.isZoomed)
    return true
  }

  private func savePlacement() {
    guard !transitioningFullscreen else { return }
    if let target = transitioningZoom {
      if target.toZoomed {
        guard window.isZoomed else { return }
      } else {
        let frame = window.frame
        guard !window.isZoomed, abs(frame.minX - target.frame.minX) < 1,
              abs(frame.minY - target.frame.minY) < 1,
              abs(frame.width - target.frame.width) < 1,
              abs(frame.height - target.frame.height) < 1 else { return }
      }
      transitioningZoom = nil
    }
    placement.save(window)
  }

  func windowDidEndLiveResize(_ notification: Notification) {
    transitioningZoom = nil
    savePlacement()
  }

  func windowDidMove(_ notification: Notification) { savePlacement() }
  func windowDidResize(_ notification: Notification) { savePlacement() }

  func windowWillEnterFullScreen(_ notification: Notification) {
    savePlacement()
    transitioningFullscreen = true
  }

  func windowWillExitFullScreen(_ notification: Notification) {
    transitioningFullscreen = true
  }

  func windowDidEnterFullScreen(_ notification: Notification) { fullscreenTransitionEnded() }
  func windowDidExitFullScreen(_ notification: Notification) { fullscreenTransitionEnded() }
  func windowDidFailToEnterFullScreen(_ window: NSWindow) { fullscreenTransitionEnded() }

  func windowDidFailToExitFullScreen(_ window: NSWindow) {
    if shouldClose { window.close() }
    else {
      fullscreenTransitionEnded()
    }
  }

  private func fullscreenTransitionEnded() {
    transitioningFullscreen = false
    (wallChannel ?? channel).invokeMethod("fullscreenChanged", arguments: window.styleMask.contains(.fullScreen))
    scheduleClose()
  }

  func windowWillClose(_ notification: Notification) {
    savePlacement()
    for command in pending { command.reply?(false) }
    pending.removeAll()
    wallChannel?.setMethodCallHandler(nil)
    channel.setMethodCallHandler(nil)
    windowChannel.setMethodCallHandler(nil)
    fileOffers.close()
    window.unregisterDraggedTypes()
    remoteTexture = nil
    for id in tabs { homeChannel.invokeMethod("closed", arguments: id) }
    tabs.removeAll()
    onClosed()
  }
}

private final class NexDeskBackground: NSObject, NSWindowDelegate, NSDraggingDestination {
  private weak var window: NSWindow?
  private let channel: FlutterMethodChannel
  private var item: NSStatusItem?
  private let hasSessions: () -> Bool
  private weak var remoteTexture: RemoteTextureChannel?

  init(window: NSWindow, messenger: FlutterBinaryMessenger,
       hasSessions: @escaping () -> Bool, remoteTexture: RemoteTextureChannel?) {
    self.window = window
    self.hasSessions = hasSessions
    self.remoteTexture = remoteTexture
    self.channel = FlutterMethodChannel(name: "dev.nexdesk/background", binaryMessenger: messenger)
    super.init()
    window.delegate = self
    configureTray(AppDelegate.trayEnabled)
    channel.setMethodCallHandler { [weak self] call, reply in
      guard let self = self else {
        reply(FlutterMethodNotImplemented)
        return
      }
      switch call.method {
      case "appVersion":
        reply(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
      case "status":
        var supported = false
        var enabled = false
        if #available(macOS 13.0, *) {
          supported = true
          enabled = SMAppService.mainApp.status == .enabled
        }
        reply([
          "traySupported": true, "trayEnabled": self.item != nil,
          "startupSupported": supported, "startupEnabled": enabled,
        ])
      case "setTray":
        guard let enabled = call.arguments as? Bool else {
          reply(FlutterError(code: "argument", message: nil, details: nil))
          return
        }
        self.configureTray(enabled)
        UserDefaults.standard.set(enabled, forKey: AppDelegate.trayPreference)
        reply(nil)
      case "setStartup":
        guard let enabled = call.arguments as? Bool, #available(macOS 13.0, *) else {
          reply(FlutterError(code: "unavailable", message: nil, details: nil))
          return
        }
        do {
          let service = SMAppService.mainApp
          if enabled && service.status != .enabled {
            try service.register()
            if service.status == .requiresApproval {
              SMAppService.openSystemSettingsLoginItems()
            }
          } else if !enabled && service.status != .notRegistered {
            try service.unregister()
          }
          reply(nil)
        } catch {
          reply(FlutterError(code: "startup", message: nil, details: nil))
        }
      default:
        reply(FlutterMethodNotImplemented)
      }
    }
  }

  func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
    remoteTexture?.drag(sender) ?? []
  }

  func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
    remoteTexture?.drag(sender) ?? []
  }

  func draggingExited(_ sender: NSDraggingInfo?) { remoteTexture?.clearDrag() }

  func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
    remoteTexture?.drop(sender) ?? false
  }

  private func configureTray(_ enabled: Bool) {
    if !enabled {
      if let item = item { NSStatusBar.system.removeStatusItem(item) }
      item = nil
      return
    }
    guard item == nil else { return }
    let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    if let mark = NSApp.applicationIconImage.copy() as? NSImage {
      mark.size = NSSize(width: 17, height: 17)
      status.button?.image = mark
    } else {
      status.button?.title = "Twinsill"
    }
    status.button?.toolTip = "邻窗 Twinsill"
    let menu = NSMenu()
    let open = menu.addItem(withTitle: "打开邻窗 Twinsill", action: #selector(showWindow), keyEquivalent: "")
    open.target = self
    let exit = menu.addItem(withTitle: "退出邻窗 Twinsill", action: #selector(exitApp), keyEquivalent: "q")
    exit.target = self
    status.menu = menu
    item = status
  }

  func windowShouldZoom(_ window: NSWindow, toFrame newFrame: NSRect) -> Bool { false }

  func windowDidEndLiveResize(_ notification: Notification) {
    (window as? MainFlutterWindow)?.savePlacement()
  }

  func windowDidMove(_ notification: Notification) {
    (window as? MainFlutterWindow)?.savePlacement()
  }

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    (sender as? MainFlutterWindow)?.savePlacement()
    if item != nil {
      sender.orderOut(nil)
      return false
    }
    if hasSessions() {
      sender.miniaturize(nil)
      return false
    }
    return true
  }

  func windowWillClose(_ notification: Notification) {
    (notification.object as? MainFlutterWindow)?.windowWillClose()
  }

  @objc private func showWindow() {
    showTwinsillWindow(window)
  }

  @objc private func exitApp() { NSApp.terminate(nil) }

  deinit {
    channel.setMethodCallHandler(nil)
    if let item = item { NSStatusBar.system.removeStatusItem(item) }
  }
}

private final class FrameLibrary {
  typealias FrameCallback = @convention(c) (UInt64, UnsafeMutableRawPointer?) -> Void
  typealias SetCallback = @convention(c) (UInt64, FrameCallback?, UnsafeMutableRawPointer?) -> Void
  typealias SubscribeFrames = @convention(c) (UInt64, FrameCallback?, UnsafeMutableRawPointer?) -> UInt64
  typealias UnsubscribeFrames = @convention(c) (UInt64, UInt64) -> Void
  typealias SubscriptionVisible = @convention(c) (UInt64, UInt64, Bool) -> Bool
  typealias Sequence = @convention(c) (UInt64) -> UInt64
  typealias CopyBGRA = @convention(c) (UInt64, UInt32, UInt32, UnsafeMutableRawPointer, UInt32, Int) -> Bool
  typealias AcquireCV = @convention(c) (UInt64, UnsafeMutablePointer<UnsafeMutableRawPointer?>,
    UnsafeMutablePointer<UInt64>, UnsafeMutablePointer<Int32>, UnsafeMutablePointer<UInt32>) -> UnsafeRawPointer?
  typealias AcquireCVV2 = @convention(c) (UInt64, UnsafeMutablePointer<UnsafeMutableRawPointer?>,
    UnsafeMutablePointer<UInt64>, UnsafeMutablePointer<Int32>, UnsafeMutablePointer<UInt32>,
    UnsafeMutablePointer<UInt64>) -> UnsafeRawPointer?
  typealias Release = @convention(c) (UnsafeRawPointer) -> Void
  typealias ReportRender = @convention(c) (UInt64, UnsafeRawPointer, UInt64, UInt32) -> Void

  let handle: UnsafeMutableRawPointer
  let sequence: Sequence
  let dimensions: Sequence
  let setCallback: SetCallback?
  let subscribeFrames: SubscribeFrames?
  let unsubscribeFrames: UnsubscribeFrames?
  let subscriptionVisible: SubscriptionVisible?
  var needsPolling: Bool {
    setCallback == nil && (subscribeFrames == nil || unsubscribeFrames == nil)
  }
  let copyBGRA: CopyBGRA
  let acquireCV: AcquireCV?
  let acquireCVV2: AcquireCVV2?
  let release: Release?
  let reportRender: ReportRender?

  init?(_ path: String) {
    guard path.hasPrefix("/"), URL(fileURLWithPath: path).lastPathComponent == "libnexdesk_ffi.dylib",
          let library = dlopen(path, RTLD_NOW | RTLD_LOCAL) else { return nil }
    guard let sequence = dlsym(library, "nexdesk_m1_frame_sequence"),
          let dimensions = dlsym(library, "nexdesk_m1_frame_size"),
          let copyBGRA = dlsym(library, "nexdesk_m1_copy_bgra") else {
      dlclose(library)
      return nil
    }
    handle = library
    self.sequence = unsafeBitCast(sequence, to: Sequence.self)
    self.dimensions = unsafeBitCast(dimensions, to: Sequence.self)
    setCallback = dlsym(library, "nexdesk_m1_set_frame_callback").map {
      unsafeBitCast($0, to: SetCallback.self)
    }
    subscribeFrames = dlsym(library, "nexdesk_m1_subscribe_frames").map {
      unsafeBitCast($0, to: SubscribeFrames.self)
    }
    unsubscribeFrames = dlsym(library, "nexdesk_m1_unsubscribe_frames").map {
      unsafeBitCast($0, to: UnsubscribeFrames.self)
    }
    subscriptionVisible = dlsym(library, "nexdesk_m2_subscription_visible").map {
      unsafeBitCast($0, to: SubscriptionVisible.self)
    }
    self.copyBGRA = unsafeBitCast(copyBGRA, to: CopyBGRA.self)
    acquireCV = dlsym(library, "nexdesk_m1_acquire_cv_render_frame").map {
      unsafeBitCast($0, to: AcquireCV.self)
    }
    acquireCVV2 = dlsym(library, "nexdesk_m1_acquire_cv_render_frame_v2").map {
      unsafeBitCast($0, to: AcquireCVV2.self)
    }
    release = dlsym(library, "nexdesk_m1_release_frame").map {
      unsafeBitCast($0, to: Release.self)
    }
    reportRender = dlsym(library, "nexdesk_m1_report_gpu_render").map {
      unsafeBitCast($0, to: ReportRender.self)
    }
  }

  deinit { dlclose(handle) }
}

private final class RemoteTexture: NSObject, FlutterTexture {
  let backend: FrameLibrary
  let viewer: UInt64
  private let worker = DispatchQueue(label: "dev.nexdesk.video.presentation", qos: .userInitiated)
  private let sourcePool = VideoBufferPool()
  private let renderer = MacVideoRenderer()
  private lazy var nativeRenderer = MacNativeVideoRenderer()  // Presentation worker only.
  private let lock = NSLock()
  private var latest: CVPixelBuffer?
  private var wakeQueued = false  // Protected by lock on the producer and main threads.
  var onWake: (() -> Void)?        // Main thread only.
  // Accessed on the main thread. The raster thread only reads latest under lock.
  private var busy = false
  private var needsAdvance = false
  private var attached = true
  private var subscriptionId: UInt64 = 0
  private var delivered: UInt64 = 0
  private var settings = VideoPresentation.standard
  private var accelerated: Bool

  init(_ backend: FrameLibrary, _ viewer: UInt64, accelerated: Bool) {
    self.backend = backend
    self.viewer = viewer
    self.accelerated = accelerated
  }

  func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
    lock.lock()
    defer { lock.unlock() }
    return latest.map { Unmanaged.passRetained($0) }
  }

  func configure(_ next: VideoPresentation) {
    if settings != next {
      settings = next
      delivered = 0
    }
  }

  func setAcceleration(_ enabled: Bool) -> Bool {
    if enabled && backend.acquireCVV2 == nil && backend.acquireCV == nil { return false }
    if accelerated != enabled {
      accelerated = enabled
      delivered = 0
    }
    return true
  }

  func enqueueWake() {
    lock.lock()
    if wakeQueued { lock.unlock(); return }
    wakeQueued = true
    lock.unlock()
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.lock.lock()
      self.wakeQueued = false
      self.lock.unlock()
      self.onWake?()
    }
  }

  func subscribe() -> Bool {
    let wake: FrameLibrary.FrameCallback = { _, context in
      guard let context else { return }
      Unmanaged<RemoteTexture>.fromOpaque(context).takeUnretainedValue().enqueueWake()
    }
    let context = Unmanaged.passUnretained(self).toOpaque()
    if let subscribe = backend.subscribeFrames, backend.unsubscribeFrames != nil {
      subscriptionId = subscribe(viewer, wake, context)
      return subscriptionId != 0
    }
    backend.setCallback?(viewer, wake, context)
    return true
  }

  func setSubscriptionVisible(_ visible: Bool) -> Bool {
    guard subscriptionId != 0, let update = backend.subscriptionVisible else { return false }
    return update(viewer, subscriptionId, visible)
  }

  func detach() {
    guard attached else { return }
    if subscriptionId != 0 {
      backend.unsubscribeFrames?(viewer, subscriptionId)
      subscriptionId = 0
    } else {
      backend.setCallback?(viewer, nil, nil)
    }
    attached = false
    onWake = nil
    needsAdvance = false
  }

  func advance(onFrame: @escaping () -> Void) {
    guard attached else { return }
    if busy { needsAdvance = true; return }
    let sequence = backend.sequence(viewer)
    guard sequence > 0, sequence != delivered else { return }
    let requested = settings
    let useGPU = accelerated
    busy = true
    worker.async { [self] in
      let rendered = autoreleasepool {
        present(sequence: sequence, settings: requested, accelerated: useGPU)
      }
      DispatchQueue.main.async { [self] in
        busy = false
        guard attached else { return }
        if requested == settings, useGPU == accelerated, let (frame, revision) = rendered {
          lock.lock()
          latest = frame
          lock.unlock()
          delivered = revision
          onFrame()
        }
        if needsAdvance {
          needsAdvance = false
          advance(onFrame: onFrame)
        }
      }
    }
  }

  private func present(sequence: UInt64, settings: VideoPresentation,
                       accelerated: Bool) -> (CVPixelBuffer, UInt64)? {
    if accelerated, let rendered = presentNative(settings) { return rendered }
    guard let original = readFrame(),
          let pixels = renderer.present(original, as: settings, accelerated: accelerated)
    else { return nil }
    return (pixels, sequence)
  }

  private func presentNative(_ settings: VideoPresentation) -> (CVPixelBuffer, UInt64)? {
    guard let release = backend.release,
          let report = backend.reportRender, nativeRenderer.available else { return nil }
    var image: UnsafeMutableRawPointer?
    var sequence: UInt64 = 0
    var color: Int32 = 0
    var sharpness: UInt32 = 100
    var dimensions: UInt64 = 0
    let frame: UnsafeRawPointer?
    if let acquire = backend.acquireCVV2 {
      frame = acquire(viewer, &image, &sequence, &color, &sharpness, &dimensions)
    } else {
      frame = backend.acquireCV?(viewer, &image, &sequence, &color, &sharpness)
    }
    guard let lease = frame else { return nil }
    defer { release(lease) }
    guard let image else { return nil }
    let source = Unmanaged<CVPixelBuffer>.fromOpaque(image).takeRetainedValue()
    let visible: (width: Int, height: Int)? = dimensions == 0 ? nil : (
      width: Int(dimensions >> 32), height: Int(UInt32(truncatingIfNeeded: dimensions)))
    guard let (pixels, renderUS) = nativeRenderer.present(source, color: color, sharpness: sharpness,
                                                          visible: visible,
                                                          as: settings) else { return nil }
    report(viewer, lease, sequence, renderUS)
    return (pixels, sequence)
  }

  private func readFrame() -> CVPixelBuffer? {
    let dimensions = backend.dimensions(viewer)
    let width = UInt32(dimensions >> 32)
    let height = UInt32(truncatingIfNeeded: dimensions)
    guard width > 0, height > 0, width <= 8192, height <= 8192,
          width * height <= 8192 * 4320 else { return nil }
    guard let image = sourcePool.buffer(width: Int(width), height: Int(height)),
          CVPixelBufferLockBaseAddress(image, []) == kCVReturnSuccess else { return nil }
    defer { CVPixelBufferUnlockBaseAddress(image, []) }
    guard let destination = CVPixelBufferGetBaseAddress(image) else { return nil }
    let stride = CVPixelBufferGetBytesPerRow(image)
    guard backend.copyBGRA(viewer, width, height, destination, UInt32(stride), stride * Int(height))
    else { return nil }
    return image
  }
}

private final class RemoteTextureChannel {
  private struct Registration {
    let id: Int64
    let texture: RemoteTexture
  }

  private let registry: FlutterTextureRegistry
  private let channel: FlutterMethodChannel
  private var textures: [UInt64: Registration] = [:]
  private var timer: Timer?
  private weak var window: NSWindow?
  private var acceptsDrops = false
  private var lastDragPoint: [Double]?

  init(_ registrar: FlutterPluginRegistrar, window: NSWindow) {
    self.window = window
    registry = registrar.textures
    channel = FlutterMethodChannel(name: "dev.nexdesk/m1_texture", binaryMessenger: registrar.messenger)
    channel.setMethodCallHandler { [weak self] call, result in self?.handle(call, result) }
  }

  deinit {
    channel.setMethodCallHandler(nil)
    timer?.invalidate()
    for registration in textures.values {
      registration.texture.detach()
      registry.unregisterTexture(registration.id)
    }
  }

  private func handle(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    if call.method == "fullscreen" {
      guard let target = call.arguments as? Bool, let window else {
        result(FlutterError(code: "window_mode_unavailable", message: nil, details: nil))
        return
      }
      if window.styleMask.contains(.fullScreen) != target { window.toggleFullScreen(nil) }
      result(nil)
    } else if call.method == "acceptFileDrops" {
      acceptsDrops = call.arguments as? Bool == true
      if acceptsDrops { window?.registerForDraggedTypes([.fileURL]) }
      else { clearDrag(); window?.unregisterDraggedTypes() }
      result(nil)
    } else if call.method == "fileLocations" {
      let manager = FileManager.default
      var locations: [String: Any] = ["volumes": manager.mountedVolumeURLs(
        includingResourceValuesForKeys: nil, options: [.skipHiddenVolumes])?.map(\.path) ?? ["/"]]
      locations["desktop"] = manager.urls(for: .desktopDirectory, in: .userDomainMask).first?.path
      locations["downloads"] = manager.urls(for: .downloadsDirectory, in: .userDomainMask).first?.path
      locations["documents"] = manager.urls(for: .documentDirectory, in: .userDomainMask).first?.path
      locations["pictures"] = manager.urls(for: .picturesDirectory, in: .userDomainMask).first?.path
      locations["videos"] = manager.urls(for: .moviesDirectory, in: .userDomainMask).first?.path
      locations["music"] = manager.urls(for: .musicDirectory, in: .userDomainMask).first?.path
      result(locations)
    } else if call.method == "defaultDownloadDirectory" {
      result(FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first?.path)
    } else if call.method == "selectDirectory" || call.method == "selectFiles" {
      guard let window else { result(nil); return }
      let folders = call.method == "selectDirectory"
      let panel = NSOpenPanel()
      panel.canChooseFiles = !folders
      panel.canChooseDirectories = folders
      panel.allowsMultipleSelection = !folders
      panel.beginSheetModal(for: window) { response in
        guard response == .OK else { result(nil); return }
        if folders { result(panel.url?.path) }
        else { result(panel.urls.prefix(33).map(\.path)) }
      }
    } else if call.method == "presentation" {
      guard let args = call.arguments as? [String: Any],
            let id = args["texture"] as? NSNumber,
            let registration = textures.values.first(where: { $0.id == id.int64Value }),
            let sw = args["sourceWidth"] as? Int, let sh = args["sourceHeight"] as? Int,
            let tw = args["targetWidth"] as? Int, let th = args["targetHeight"] as? Int,
            let shadows = args["liftShadows"] as? Bool,
            [sw, sh, tw, th].allSatisfy({ (0...8192).contains($0) }),
            sw * sh <= 8192 * 4320, tw * th <= 8192 * 4320 else { result(false); return }
      let settings = VideoPresentation(sourceWidth: sw, sourceHeight: sh, targetWidth: tw,
                                       targetHeight: th, liftShadows: shadows)
      registration.texture.configure(settings)
      advance(registration)
      result(true)
    } else if call.method == "setSubscriptionVisible" {
      guard let args = call.arguments as? [String: Any], let id = args["textureId"] as? NSNumber,
            let visible = args["visible"] as? Bool,
            let registration = textures.values.first(where: { $0.id == id.int64Value })
      else { result(false); return }
      result(registration.texture.setSubscriptionVisible(visible))
    } else if call.method == "renderAcceleration" {
      guard let args = call.arguments as? [String: Any], let viewer = args["viewer"] as? NSNumber,
            let registration = textures[viewer.uint64Value], let enabled = args["accelerated"] as? Bool,
            registration.texture.setAcceleration(enabled) else { result(nil); return }
      advance(registration)
      result(registration.id)
    } else if call.method == "detach" {
      if let viewer = call.arguments as? NSNumber,
         let registration = textures.removeValue(forKey: viewer.uint64Value) {
        registration.texture.detach()
        registry.unregisterTexture(registration.id)
        if !textures.values.contains(where: { $0.texture.backend.needsPolling }) {
          timer?.invalidate()
          timer = nil
        }
      }
      result(nil)
    } else if call.method == "attach" {
      guard let args = call.arguments as? [String: Any], let viewer = args["viewer"] as? NSNumber,
            viewer.int64Value > 0, let library = args["library"] as? String else {
        result(FlutterError(code: "native_library_unavailable", message: nil, details: nil))
        return
      }
      if let existing = textures[viewer.uint64Value] { result(existing.id); return }
      guard textures.count < 16 else {
        result(FlutterError(code: "texture_limit", message: nil, details: nil))
        return
      }
      guard let backend = FrameLibrary(library) else {
        result(FlutterError(code: "native_library_unavailable", message: nil, details: nil))
        return
      }
      let source = RemoteTexture(backend, viewer.uint64Value, accelerated: args["accelerated"] as? Bool ?? true)
      let id = registry.register(source)
      guard id != 0 else {
        result(FlutterError(code: "texture_registration_failed", message: nil, details: nil))
        return
      }
      textures[viewer.uint64Value] = Registration(id: id, texture: source)
      if !backend.needsPolling {
        source.onWake = { [weak self, weak source] in
          guard let self, let source, let registration = self.textures[source.viewer],
                registration.texture === source else { return }
          self.advance(registration)
        }
        guard source.subscribe() else {
          textures.removeValue(forKey: source.viewer)
          registry.unregisterTexture(id)
          result(FlutterError(code: "texture_registration_failed", message: nil, details: nil))
          return
        }
        source.onWake?()
      } else if timer == nil {
        let clock = Timer(timeInterval: 0.016, repeats: true) { [weak self] _ in self?.advanceAll() }
        RunLoop.main.add(clock, forMode: .common)
        timer = clock
      }
      result(id)
    } else {
      result(FlutterMethodNotImplemented)
    }
  }

  private func dropPoint(_ sender: NSDraggingInfo) -> [Double]? {
    guard let view = window?.contentViewController?.view else { return nil }
    let point = view.convert(sender.draggingLocation, from: nil)
    let y = view.isFlipped ? point.y - view.bounds.minY : view.bounds.maxY - point.y
    return [Double(point.x - view.bounds.minX), Double(y)]
  }

  func drag(_ sender: NSDraggingInfo) -> NSDragOperation {
    guard acceptsDrops, sender.draggingSourceOperationMask.contains(.copy),
          sender.draggingPasteboard.availableType(from: [.fileURL]) != nil else {
      clearDrag()
      return []
    }
    let point = dropPoint(sender)
    if point != lastDragPoint {
      lastDragPoint = point
      channel.invokeMethod("fileDrag", arguments: point)
    }
    return .copy
  }

  func clearDrag() {
    if lastDragPoint != nil {
      lastDragPoint = nil
      channel.invokeMethod("fileDrag", arguments: nil)
    }
  }

  func drop(_ sender: NSDraggingInfo) -> Bool {
    defer { clearDrag() }
    guard acceptsDrops, sender.draggingSourceOperationMask.contains(.copy),
          let urls = sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
          !urls.isEmpty else { return false }
    var event: [String: Any] = ["paths": urls.prefix(33).map(\.path)]
    if let point = dropPoint(sender) { event["position"] = point }
    else { event["position"] = NSNull() }
    channel.invokeMethod("filesDropped", arguments: event)
    return true
  }

  private func advanceAll() {
    for registration in textures.values where registration.texture.backend.needsPolling {
      advance(registration)
    }
  }

  private func advance(_ registration: Registration) {
    let texture = registration.texture
    texture.advance { [weak self, weak texture] in
      guard let self, let texture,
            let current = self.textures[texture.viewer], current.texture === texture else { return }
      self.registry.textureFrameAvailable(current.id)
    }
  }
}
