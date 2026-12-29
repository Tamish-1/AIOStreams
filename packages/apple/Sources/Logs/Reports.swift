import Foundation

final class Reports: Channel {
  private static let logLines = 80

  private let bridge: Bridge

  init(bridge: Bridge) {
    self.bridge = bridge
  }

  func take(_ type: String, _ message: Message) -> Bool {
    switch type {
    case "log":
      AppLog.write("page \(message.text("level") ?? "info"): \(message.text("message") ?? "")")
    case "web-error":
      AppLog.write("page error: \(message.text("message") ?? "")")
    case "diagnostics":
      var sections = [AppInfo.about]
      #if os(tvOS)
        // Wizaard includes its Top Shelf diagnosis in the page's problem report.
        sections.append(TopShelf.report.joined(separator: "\n"))
      #endif
      let logs = ["host.log", "renderer.log"].map { AppLog.tail($0, lines: Self.logLines) }
      sections += logs
      bridge.send(["type": "diagnostics", "text": sections.joined(separator: "\n\n")])
    case "crash-report":
      bridge.send(Crashes.answer())
    case "crash-seen":
      if let at = message.number("at") { Crashes.seen(at: at) }
    case "licenses":
      bridge.send(Licences.message())
    default:
      return false
    }
    return true
  }
}
