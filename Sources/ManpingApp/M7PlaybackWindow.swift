import AppKit

@MainActor private final class PlaybackWindow: NSWindow {
  var beforeFullScreenToggle: (() -> Void)?
  override func toggleFullScreen(_ sender: Any?) {
    beforeFullScreenToggle?()
    super.toggleFullScreen(sender)
  }
}

/// Hosts one playback page after the root removes its previous SwiftUI owner.
/// It never creates a PlayerModel or a second render surface.
@MainActor final class M7PlaybackWindowCoordinator: NSObject, NSWindowDelegate {
  private(set) var window: NSWindow?
  private weak var mainWindow: NSWindow?
  private var restoreMain = false
  private var onClose: (@MainActor () -> Void)?
  /// The window's own full-screen button moved the picture; a pending open placement must yield.
  var onUserPlaced: (@MainActor () -> Void)?
  /// The window enters (true) or leaves (false) full screen; its page turns immersive.
  var onFullScreen: (@MainActor (Bool) -> Void)?
  private var closing = false
  private var changingFullScreen = false
  private var pendingDisplayMode: String?
  private var compactFrame: NSRect?
  /// This window only shows the player, so its full screen is always immersive.
  private lazy var fullScreen = PlayerFullScreenTransition { [weak self] in self?.onFullScreen?($0) }
  /// Shows `content` in the window. `displayMode` (default, fullscreen or compact) is applied
  /// when the caller opens something there; nil keeps the window's current state.
  func present(content: @autoclosure () -> NSView, mainWindow: NSWindow?, hideMain: Bool, displayMode: String?,
    onClose: @escaping @MainActor () -> Void) {
    self.mainWindow = mainWindow
    self.onClose = onClose
    if window == nil {
      let window = PlaybackWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 760),
        styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
        backing: .buffered, defer: false)
      window.collectionBehavior.insert(.primary)
      window.beforeFullScreenToggle = { [weak self, weak window] in
        guard let self, let window, !window.styleMask.contains(.fullScreen) else { return }
        self.prepareForFullScreen(window)
      }
      window.title = "满屏 · 播放"
      window.titlebarAppearsTransparent = true
      window.titleVisibility = .hidden
      window.backgroundColor = Theme.backdropNSColor
      window.isReleasedWhenClosed = false
      window.isRestorable = false
      window.minSize = NSSize(width: 760, height: 480)
      window.delegate = self
      window.center()
      // Reopens where the user last left it (center() is only the first-run default).
      if !DebugUIFixtures.usesLiveSceneMemory { window.setFrameAutosaveName("PlaybackWindow") }
      self.window = window
      // DetachedPlaybackContent observes AppModel. A media load completing during a Space
      // transition must not replace its hosting view and tear down the live video surface.
      window.contentView = content()
      window.makeKeyAndOrderFront(nil)
    } else if displayMode != nil {
      window?.makeKeyAndOrderFront(nil)
    }
    if hideMain, mainWindow?.isVisible == true {
      restoreMain = true
      mainWindow?.orderOut(nil)
    }
    if let displayMode { applyDisplayMode(displayMode) }
  }
  func applyDisplayMode(_ displayMode: String) {
    guard let window else { return }
    if displayMode != "fullscreen" { compactFrame = nil }
    if changingFullScreen {
      pendingDisplayMode = displayMode
      return
    }
    let isFullScreen = window.styleMask.contains(.fullScreen)
    if displayMode == "fullscreen" {
      if !isFullScreen {
        toggleFullScreen()
      }
    } else if isFullScreen {
      // Applying a floating level/auxiliary role during the Space handoff can shelve the
      // window. Apply the requested windowed mode once AppKit is back on the desktop.
      pendingDisplayMode = displayMode
      window.toggleFullScreen(nil)
    } else {
      window.level = displayMode == "compact" ? .floating : .normal
      window.collectionBehavior = displayMode == "compact" ? [.canJoinAllSpaces, .fullScreenAuxiliary] : [.primary]
      if displayMode == "compact" {
        window.setContentSize(NSSize(width: 800, height: 500))
      }
    }
  }
  /// The player button and menu must leave the compact auxiliary role before entering a Space.
  func toggleFullScreen() {
    guard let window, !changingFullScreen else { return }
    window.toggleFullScreen(nil)
  }
  private func prepareForFullScreen(_ window: NSWindow) {
    if window.collectionBehavior.contains(.fullScreenAuxiliary) { compactFrame = window.frame }
    preparePlaybackWindowForFullScreen(window)
  }
  private func restoreCompactRole(_ window: NSWindow) {
    guard compactFrame != nil else { return }
    compactFrame = nil
    window.level = .floating
    window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
  }
  func close(showMain: Bool = true) {
    guard let window, !closing else { return }
    closing = true
    let callback = onClose
    onClose = nil
    window.delegate = nil
    window.contentView = nil
    window.close()
    self.window = nil
    changingFullScreen = false
    pendingDisplayMode = nil
    compactFrame = nil
    fullScreen.reset()
    if showMain || restoreMain { mainWindow?.makeKeyAndOrderFront(nil) }
    restoreMain = false
    closing = false
    callback?()
  }
  func windowWillClose(_ notification: Notification) { close(showMain: true) }
  func customWindowsToEnterFullScreen(for window: NSWindow) -> [NSWindow]? { fullScreen.windowsToEnter(window, playing: true) }
  func customWindowsToExitFullScreen(for window: NSWindow) -> [NSWindow]? { fullScreen.windowsToExit(window, playing: true) }
  func window(_ window: NSWindow, startCustomAnimationToEnterFullScreenWithDuration duration: TimeInterval) {
    fullScreen.enter(window)
  }
  func window(_ window: NSWindow, startCustomAnimationToExitFullScreenWithDuration duration: TimeInterval) {
    // Keep drawing at playback size until the window is back on its desktop.
  }
  func windowWillEnterFullScreen(_ notification: Notification) {
    if let window, window.collectionBehavior.contains(.fullScreenAuxiliary) { prepareForFullScreen(window) }
    changingFullScreen = true
    onUserPlaced?()
    fullScreen.willEnter()
  }
  func windowWillExitFullScreen(_ notification: Notification) {
    changingFullScreen = true
    onUserPlaced?()
    fullScreen.willExit(playerDisplayID: window?.screen?.cgDirectDisplayID,
      frontmost: window?.isKeyWindow == true && NSApp.isActive)
  }
  func windowDidEnterFullScreen(_ notification: Notification) { finishDisplayModeChange() }
  func windowDidExitFullScreen(_ notification: Notification) {
    if let window {
      fullScreen.didExit(window, fittingPlayer: true, restoring: compactFrame)
      restoreCompactRole(window)
    }
    finishDisplayModeChange()
  }
  private func finishDisplayModeChange() {
    changingFullScreen = false
    if let mode = pendingDisplayMode {
      pendingDisplayMode = nil
      applyDisplayMode(mode)
    }
  }
  func windowDidFailToEnterFullScreen(_ window: NSWindow) {
    changingFullScreen = false
    pendingDisplayMode = nil
    fullScreen.didExit(window, fittingPlayer: true, restoring: compactFrame)
    restoreCompactRole(window)
  }
  func windowDidFailToExitFullScreen(_ window: NSWindow) {
    changingFullScreen = false
    pendingDisplayMode = nil
    fullScreen.willEnter()
  }
}

@MainActor func preparePlaybackWindowForFullScreen(_ window: NSWindow) {
  window.level = .normal
  window.collectionBehavior = [.primary]
}
