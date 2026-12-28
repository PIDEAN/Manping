import AppKit
import SwiftUI

/// AppKit moves the window between Spaces. Playback draws into the live window at its final
/// size while the desktop animates. AppKit's default window animation scales a still snapshot.
@MainActor final class PlayerFullScreenTransition {
  private let setFullScreen: (Bool) -> Void
  private(set) var exitDisplayID: CGDirectDisplayID?
  private var windowedFrame: NSRect?
  private var wasFrontmost = false

  init(setFullScreen: @escaping (Bool) -> Void) {
    self.setFullScreen = setFullScreen
  }

  func windowsToEnter(_ window: NSWindow, playing: Bool) -> [NSWindow]? {
    windowedFrame = playing ? window.frame : nil
    return playing ? [window] : nil
  }

  func windowsToExit(_ window: NSWindow, playing: Bool) -> [NSWindow]? {
    playing && windowedFrame != nil ? [window] : nil
  }

  func enter(_ window: NSWindow) {
    let screen = window.screen
    window.styleMask.insert(.fullScreen)
    if let screen {
      var frame = screen.frame
      frame.size.height -= screen.safeAreaInsets.top
      if frame != window.frame { window.setFrame(frame, display: false) }
    }
  }

  func willEnter() {
    exitDisplayID = nil
    setFullScreen(true)
  }

  func willExit(playerDisplayID: CGDirectDisplayID?, frontmost: Bool = false) {
    exitDisplayID = playerDisplayID
    wasFrontmost = frontmost
  }

  func didFailToEnter(_ window: NSWindow) {
    didExit(window, fittingPlayer: windowedFrame != nil)
  }

  func didExit(_ window: NSWindow, fittingPlayer: Bool, restoring savedFrame: NSRect? = nil) {
    // Keep the live full-screen window intact while Spaces is moving it. Restoring its
    // desktop role earlier lets Stage Manager shelve it before it lands on the desktop.
    let previous = exitDisplayID.flatMap { id in NSScreen.screens.first { $0.cgDirectDisplayID == id } }
    if windowedFrame != nil && window.styleMask.contains(.fullScreen) { window.styleMask.remove(.fullScreen) }
    if fittingPlayer, let screen = previous ?? window.screen ?? NSScreen.main {
      let frame = window.frame
      let target = playerExitFrame(savedFrame ?? windowedFrame ?? frame, screen: screen.frame, visible: screen.visibleFrame)
      if frame != target { window.setFrame(target, display: false) }
      if wasFrontmost, NSApp.isActive, NSApp.keyWindow == nil || NSApp.keyWindow === window {
        window.makeKeyAndOrderFront(nil)
      }
    }
    reset()
  }

  func reset() {
    windowedFrame = nil
    wasFrontmost = false
    exitDisplayID = nil
    setFullScreen(false)
  }
}

/// Fits a restored window frame to the screen currently hosting full screen.
func playerExitFrame(_ saved: NSRect, screen: NSRect, visible: NSRect) -> NSRect {
  let width = min(max(0, saved.width), visible.width)
  let height = min(max(0, saved.height), visible.height)
  let overlap = saved.intersection(screen)
  let area = saved.width * saved.height
  if overlap.isNull || overlap.width * overlap.height < area / 2 {
    return NSRect(x: visible.midX - width / 2, y: visible.midY - height / 2,
                  width: width, height: height)
  }
  return NSRect(x: min(max(saved.minX, visible.minX), visible.maxX - width),
                y: min(max(saved.minY, visible.minY), visible.maxY - height),
                width: width, height: height)
}

/// Only the synthetic borderless benchmark needs to bypass normal desktop geometry.
final class PlayerHostWindow: NSWindow {
  #if DEBUG
  var usesUnconstrainedFixtureFrame = false
  override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
    usesUnconstrainedFixtureFrame ? frameRect : super.constrainFrameRect(frameRect, to: screen)
  }
  #endif
}

private struct ImmersivePlaybackKey: EnvironmentKey {
  static let defaultValue = false
}

extension EnvironmentValues {
  /// The playback page fills a full-screen window: no right column, no toolbar.
  var immersivePlayback: Bool {
    get { self[ImmersivePlaybackKey.self] }
    set { self[ImmersivePlaybackKey.self] = newValue }
  }
}
