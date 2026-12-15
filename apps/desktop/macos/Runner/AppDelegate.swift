import Cocoa
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate {
  static let trayPreference = "nexdesk.tray"
  private static let activateNotification = Notification.Name("dev.nexdesk.twinsill.activate")

  static var trayEnabled: Bool {
    UserDefaults.standard.object(forKey: trayPreference) as? Bool ?? true
  }

  private var activationTarget: String {
    String(ProcessInfo.processInfo.processIdentifier)
  }

  override func applicationDidFinishLaunching(_ notification: Notification) {
    if let existing = earlierInstance(), !existing.isTerminated {
      _ = existing.activate(options: [.activateIgnoringOtherApps])
      DistributedNotificationCenter.default().postNotificationName(
        Self.activateNotification, object: String(existing.processIdentifier),
        userInfo: nil, deliverImmediately: true)
      NSApp.terminate(nil)
      return
    }

    DistributedNotificationCenter.default().addObserver(
      self, selector: #selector(activateWindow(_:)),
      name: Self.activateNotification, object: activationTarget)
    // Defer the Flutter engine and managed receiver until the instance check passes.
    if let window = mainFlutterWindow as? MainFlutterWindow {
      window.startFlutter()
      window.makeKeyAndOrderFront(nil)
    }
  }

  private func earlierInstance() -> NSRunningApplication? {
    guard let bundleId = Bundle.main.bundleIdentifier,
          let executable = Bundle.main.executableURL?.lastPathComponent else { return nil }
    let current = NSRunningApplication.current
    let candidates = [current] + NSRunningApplication.runningApplications(withBundleIdentifier: bundleId)
    let ordered = candidates
      // The helper shares the bundle identifier and can outlive the window
      // briefly while it revokes sessions after stdin closes.
      .filter {
        !$0.isTerminated && ($0.processIdentifier == current.processIdentifier ||
          $0.executableURL?.lastPathComponent == executable)
      }
      .min { first, second in
        // Use the same ordering even when two launches are still in progress.
        let firstDate = first.launchDate ?? .distantPast
        let secondDate = second.launchDate ?? .distantPast
        return firstDate == secondDate
          ? first.processIdentifier < second.processIdentifier
          : firstDate < secondDate
      }
    guard let ordered, ordered.processIdentifier != current.processIdentifier else { return nil }
    return ordered
  }

  @objc private func activateWindow(_ notification: Notification) {
    showTwinsillWindow(mainFlutterWindow)
  }

  override func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
    showTwinsillWindow(mainFlutterWindow)
    return false
  }

  override func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    if let home = mainFlutterWindow as? MainFlutterWindow,
       home.confirmWallExit({ approved in
         DispatchQueue.main.async { sender.reply(toApplicationShouldTerminate: approved) }
       }) {
      return .terminateLater
    }
    return super.applicationShouldTerminate(sender)
  }

  override func applicationWillTerminate(_ notification: Notification) {
    (mainFlutterWindow as? MainFlutterWindow)?.savePlacement()
    (mainFlutterWindow as? MainFlutterWindow)?.closeHostNotices()
    DistributedNotificationCenter.default().removeObserver(
      self, name: Self.activateNotification, object: activationTarget)
  }

  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return !Self.trayEnabled
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }
}

func showTwinsillWindow(_ window: NSWindow?) {
  guard let window else { return }
  if window.isMiniaturized { window.deminiaturize(nil) }
  window.makeKeyAndOrderFront(nil)
  NSApp.activate(ignoringOtherApps: true)
}
