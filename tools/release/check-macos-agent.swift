// Run against the installed helper, not a second copy of the Flutter app.
// No screen capture, permission prompt, or real user profile is needed.
import AppKit

struct CheckFailure: Error, CustomStringConvertible {
  let description: String
  init(_ message: String) { description = message }
}

func waitFor(_ seconds: TimeInterval, until done: () -> Bool) -> Bool {
  let deadline = ProcessInfo.processInfo.systemUptime + seconds
  while !done() {
    if ProcessInfo.processInfo.systemUptime >= deadline { return false }
    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
  }
  return true
}

func checkReceiver(_ agent: URL, stop: Bool) throws {
  let profile = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: false)
  defer { try? FileManager.default.removeItem(at: profile) }
  let child = Process()
  child.executableURL = agent
  child.arguments = ["host", "--managed", "--volatile", "--codec", "h264"]
  var env = ProcessInfo.processInfo.environment
  env["NEXDESK_DATA_DIR"] = profile.path
  env["NEXDESK_CREDENTIAL_NAMESPACE"] = UUID().uuidString
  child.environment = env
  let input = Pipe(), output = Pipe()
  child.standardInput = input
  child.standardOutput = output
  child.standardError = FileHandle.nullDevice
  try child.run()
  defer {
    if child.isRunning {
      kill(child.processIdentifier, SIGKILL)
      child.waitUntilExit()
    }
  }

  // Keep draining stdout until exit. Never log the ready event (temporary codes).
  let ready = DispatchSemaphore(value: 0)
  let reader = output.fileHandleForReading
  DispatchQueue.global().async {
    var buffer = Data()
    while true {
      let data = reader.availableData
      if data.isEmpty { return }
      buffer.append(data)
      while let end = buffer.firstIndex(of: 10) {
        let line = buffer[..<end]
        buffer.removeSubrange(...end)
        if let event = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
           event["event"] as? String == "ready", event["managed"] as? Bool == true {
          ready.signal()
        }
      }
    }
  }
  guard waitFor(18, until: { !child.isRunning || ready.wait(timeout: .now()) == .success }),
        child.isRunning else { throw CheckFailure("Managed receiver failed before ready") }

  if CGSessionCopyCurrentDictionary() != nil {
    // Both processes can share one bundle identifier. Query this exact PID.
    guard waitFor(3, until: {
      guard let app = NSRunningApplication(processIdentifier: child.processIdentifier) else { return false }
      return app.activationPolicy == .accessory && !app.isActive && !app.isTerminated
    }) else { throw CheckFailure("Receiver did not register as an inactive accessory") }
  } else {
    print("No Quartz session. Skipping the Dock policy check.")
  }

  if stop {
    // Keep stdin open to prove that this path does not depend on EOF.
    try input.fileHandleForWriting.write(contentsOf: Data("{\"command\":\"stop\"}\n".utf8))
  } else {
    try input.fileHandleForWriting.close()
  }
  guard waitFor(8, until: { !child.isRunning }),
        child.terminationReason == .exit, child.terminationStatus == 0 else {
    throw CheckFailure("Receiver failed to exit cleanly after \(stop ? "stop" : "EOF")")
  }
}

do {
  guard CommandLine.arguments.count == 2 else { throw CheckFailure("Expected an agent path") }
  let agent = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL
  let bundle = agent.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
  if bundle.pathExtension == "app" {
    guard let app = Bundle(url: bundle),
          app.object(forInfoDictionaryKey: "LSUIElement") == nil,
          app.object(forInfoDictionaryKey: "LSBackgroundOnly") == nil,
          let main = app.executableURL, main != agent else {
      throw CheckFailure("The desktop app must retain its own foreground executable")
    }
  }
  try checkReceiver(agent, stop: true)
  try checkReceiver(agent, stop: false)
  print("Receiver lifecycle passed for stop and parent EOF")
} catch {
  print("Receiver lifecycle check failed: \(error)")
  exit(1)
}
