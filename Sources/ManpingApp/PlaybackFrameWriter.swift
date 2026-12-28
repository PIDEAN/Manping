import Foundation
import ImageIO

/// Serialize high-resolution screenshot compression away from the UI and mpv's render queue.
actor PlaybackFrameWriter {
  static let shared = PlaybackFrameWriter()

  func save(_ image: CGImage, to url: URL, jpeg: Bool) -> Bool {
    guard url.isFileURL, !Task.isCancelled else { return false }
    let type = (jpeg ? "public.jpeg" : "public.png") as CFString
    let data = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(data, type, 1, nil) else {
      return false
    }
    let options = jpeg ? [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary : nil
    CGImageDestinationAddImage(destination, image, options)
    guard CGImageDestinationFinalize(destination), !Task.isCancelled else { return false }
    do {
      try data.write(to: url, options: .atomic)
      return true
    } catch {
      return false
    }
  }
}
