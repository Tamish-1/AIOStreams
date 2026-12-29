import Foundation

/// Receives the page's Watch Next payload and hands it to the shared Top Shelf publisher.
final class TopShelfChannel: Channel {
  func take(_ type: String, _ message: Message) -> Bool {
    guard type == "watch-next" else { return false }
    TopShelf.publish(message)
    return true
  }

  func clear() {
    TopShelf.publish(["items": [Message]()])
  }
}
