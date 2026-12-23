import Network
import UIKit
import UserNotifications

/// THROWAWAY TEST, never merged. Shows three notifications whose buttons do nothing except
/// report: did the tap reach this app, was the iPhone locked, and could the host's SSH port
/// be reached. It reads no key, signs in to nothing and sends nothing to the host.
final class WatchButtonTest {
  static let shared = WatchButtonTest()
  private static let category = "RAWTTY_WATCH_TEST"
  private static let approve = "TEST_APPROVE"
  private static let deny = "TEST_DENY"

  func registerCategory() {
    UNUserNotificationCenter.current().setNotificationCategories([
      UNNotificationCategory(
        identifier: Self.category,
        actions: [
          UNNotificationAction(
            identifier: Self.approve, title: "Approve once", options: [.authenticationRequired]),
          UNNotificationAction(identifier: Self.deny, title: "Deny", options: [.destructive]),
        ],
        intentIdentifiers: [])
    ])
  }

  func schedule(routes: [String]) {
    // Exactly 160 characters, numbered so a cut is easy to see on the watch.
    var command = "echo TEST-ONLY-nothing-runs"
    var n = 1
    while command.count < 156 {
      command += String(format: " w%02d", n)
      n += 1
    }
    command += String(repeating: ".", count: 157 - command.count) + "END"
    let steps = [
      "1 of 3: on the WATCH tap Approve",
      "2 of 3: on the WATCH tap Deny",
      "3 of 3: on the locked IPHONE hold this, tap Approve",
    ]
    for (i, title) in steps.enumerated() {
      let content = UNMutableNotificationContent()
      content.title = title
      content.body = command
      content.sound = .default
      content.categoryIdentifier = Self.category
      content.userInfo = ["watch_test_step": i + 1, "watch_test_routes": routes]
      UNUserNotificationCenter.current().add(
        UNNotificationRequest(
          identifier: "watch-test-\(i + 1)",
          content: content,
          trigger: UNTimeIntervalNotificationTrigger(
            timeInterval: TimeInterval(30 + i * 60), repeats: false)))
    }
  }

  /// Returns false when [response] is not one of the test buttons.
  func handle(_ response: UNNotificationResponse, completion: @escaping () -> Void) -> Bool {
    let content = response.notification.request.content
    guard content.categoryIdentifier == Self.category,
          [Self.approve, Self.deny].contains(response.actionIdentifier) else { return false }

    let app = UIApplication.shared
    let started = Date()
    let locked = !app.isProtectedDataAvailable
    let background = app.applicationState == .background
    let left = app.backgroundTimeRemaining
    let step = content.userInfo["watch_test_step"] as? Int ?? 0
    let button = response.actionIdentifier == Self.approve ? "Approve" : "Deny"
    let routes = content.userInfo["watch_test_routes"] as? [String] ?? []

    var task = UIBackgroundTaskIdentifier.invalid
    let endTask = {
      if task != .invalid {
        app.endBackgroundTask(task)
        task = .invalid
      }
    }
    task = app.beginBackgroundTask(withName: "watch-button-test", expirationHandler: endTask)

    probe(routes) { reached in
      let result = UNMutableNotificationContent()
      result.title = "Result \(step): \(button) arrived"
      result.body = [
        "iPhone \(locked ? "locked" : "NOT locked"), app \(background ? "in background" : "open").",
        reached.map { "Reached dex via \($0) in \(String(format: "%.1f", Date().timeIntervalSince(started))) s." }
          ?? "Could NOT reach dex.",
        left < 1000 ? "iOS allowed \(Int(left)) s." : "No time limit reported.",
      ].joined(separator: " ")
      UNUserNotificationCenter.current().add(
        UNNotificationRequest(
          identifier: "watch-test-result-\(step)-\(button)", content: result, trigger: nil)
      ) { _ in
        DispatchQueue.main.async {
          completion()
          endTask()
        }
      }
    }
    return true
  }

  /// Opens a plain TCP connection to every route and reports the first that greets as SSH,
  /// or nil after 15 seconds. Calls [done] once, on the main queue.
  private func probe(_ routes: [String], done: @escaping (String?) -> Void) {
    var finished = false
    var connections: [NWConnection] = []
    let finish: (String?) -> Void = { route in
      if finished { return }
      finished = true
      connections.forEach { $0.cancel() }
      done(route)
    }
    for route in routes {
      let parts = route.split(separator: ":", omittingEmptySubsequences: false)
      let host = parts.count == 2 ? String(parts[0]) : route
      let port = parts.count == 2 ? NWEndpoint.Port(String(parts[1])) ?? 22 : 22
      let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp)
      connections.append(connection)
      connection.receive(minimumIncompleteLength: 4, maximumLength: 255) { data, _, _, _ in
        if let data, data.starts(with: Array("SSH-".utf8)) {
          finish(host.hasPrefix("100.") || host.hasSuffix(".ts.net") ? "Tailscale" : "local network")
        }
      }
      connection.start(queue: .main)
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 15) { finish(nil) }
  }
}
