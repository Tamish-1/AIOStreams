import Foundation

/// The page's Top Shelf diagnostics share Viren's app log, with a small in-memory tail for the app menu.
enum EngineLogBook {
  private static let lock = NSLock()
  private static var lines: [String] = []

  static func note(_ line: String) {
    lock.lock()
    lines.append(line)
    if lines.count > 100 { lines.removeFirst(lines.count - 100) }
    lock.unlock()
    AppLog.write(line)
  }

  static var recentTopShelf: [String] {
    lock.lock()
    defer { lock.unlock() }
    return lines.filter { $0.contains("[top-shelf]") }
  }
}
