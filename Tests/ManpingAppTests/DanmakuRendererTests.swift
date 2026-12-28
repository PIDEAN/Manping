import XCTest
import ManpingCore
@testable import ManpingApp

final class DanmakuRendererTests: XCTestCase {
  @MainActor func testAudioOnlySuppressesDanmakuWithoutChangingSessionPreference() {
    let audioOnly = PlayerModel.sessionAudioOnly
    let comments = PlayerModel.sessionComments
    defer {
      PlayerModel.sessionAudioOnly = audioOnly
      PlayerModel.sessionComments = comments
    }
    let player = PlayerModel()
    player.suspendAudioOnly()
    for enabled in [true, false] {
      player.commentsEnabled = enabled
      XCTAssertEqual(player.danmakuEnabled, enabled)
      player.setAudioOnly(true)
      XCTAssertFalse(player.danmakuEnabled)
      XCTAssertEqual(player.commentsEnabled, enabled)
      player.setAudioOnly(false)
      XCTAssertEqual(player.danmakuEnabled, enabled)
      player.setAudioOnly(true)
      player.suspendAudioOnly()
      XCTAssertEqual(player.danmakuEnabled, enabled)
    }
  }

  func testCoverAndRestoreForcesPausedRedrawAndTransparentClearUntilSubmitted() {
    var state = DanmakuPresentation()
    let initial = state.revision
    XCTAssertFalse(
      state.action(drawnRevision: initial).needsDraw(
        onScreen: true, drawnEmpty: false, unchanged: false))
    state.setExposed(true)
    XCTAssertFalse(
      state.action(drawnRevision: initial).needsDraw(
        onScreen: false, drawnEmpty: true, unchanged: true))
    state.setExposed(false)
    XCTAssertEqual(state.action(drawnRevision: initial), .hidden)
    state.setExposed(true)
    state.setExposed(true)
    let restore = state.action(drawnRevision: initial)
    XCTAssertTrue(restore.needsDraw(onScreen: true, drawnEmpty: false, unchanged: true))
    XCTAssertTrue(restore.needsDraw(onScreen: false, drawnEmpty: true, unchanged: true))
    XCTAssertEqual(state.action(drawnRevision: initial), .restore)
    let submitted = state.action(drawnRevision: state.revision)
    XCTAssertFalse(submitted.needsDraw(onScreen: true, drawnEmpty: false, unchanged: true))
    XCTAssertFalse(submitted.needsDraw(onScreen: false, drawnEmpty: true, unchanged: false))
    XCTAssertTrue(submitted.needsDraw(onScreen: false, drawnEmpty: false, unchanged: false))
    XCTAssertTrue(submitted.needsDraw(onScreen: true, drawnEmpty: true, unchanged: false))
    let unconfirmed = state.revision
    state.retryRestore(unconfirmed)
    XCTAssertEqual(state.action(drawnRevision: unconfirmed), .restore)
    let retried = state.revision
    state.retryRestore(unconfirmed)
    XCTAssertEqual(state.action(drawnRevision: retried), .normal)
    state.setExposed(false)
    state.retryRestore(retried)
    XCTAssertEqual(state.action(drawnRevision: retried), .hidden)
    state.setExposed(true)
    let newWindow = state.revision
    state.retryRestore(retried)
    XCTAssertEqual(state.action(drawnRevision: newWindow), .normal)
  }

  func testOneXBackingSupersamplesWithoutChangingPointGeometry() {
    let one = GlyphRaster(fontSize: 24, scale: 1, atlasSize: 1024, style: .outline)
    let two = GlyphRaster(fontSize: 24, scale: 2, atlasSize: 1024, style: .outline)
    XCTAssertEqual(one, two)
    XCTAssertEqual(Double(one.pixelFontSize) / one.scale, 24)
    XCTAssertEqual(one.pixelFontSize, 48)
    let shadow = GlyphRaster(fontSize: 24, scale: 2, atlasSize: 1024, style: .shadow)
    XCTAssertGreaterThan(shadow.pad, one.pad)
  }
  func testGlyphWorkshopReusePreservesBitmapsAcrossSizesAndStyles() {
    let workshop = GlyphWorkshop()
    let rasters = [
      GlyphRaster(fontSize: 24, scale: 2, atlasSize: 1024, style: .outline),
      GlyphRaster(fontSize: 24, scale: 2, atlasSize: 1024, style: .shadow),
      GlyphRaster(fontSize: 18, scale: 3, atlasSize: 1024, style: .outline),
      GlyphRaster(fontSize: 24, scale: 2, atlasSize: 1024, style: .outline),
    ]
    for raster in rasters {
      for character in [Character("弹"), "A", "🎉", "é", " "] {
        let expected = GlyphWorkshop().render(character, raster: raster)
        let actual = workshop.render(character, raster: raster)
        XCTAssertEqual(actual.advance, expected.advance)
        XCTAssertEqual(actual.pixels, expected.pixels)
      }
    }
  }
  func testMotionProbeOnlyCountsPresentedFramesAndExposesSkippedSlots() {
    DanmakuMotionProbe.enable()
    DanmakuMotionProbe.record(host: 1, clock: 1, speed: 1, playing: true, presentedHost: 1.001)
    DanmakuMotionProbe.skipped(.inFlight)
    DanmakuMotionProbe.skipped(.render)
    DanmakuMotionProbe.skipped(.unconfirmedPresent)
    DanmakuMotionProbe.record(host: 1 + 2.0 / 60, clock: 1 + 2.0 / 60, speed: 1, playing: true,
      presentedHost: 1.001 + 2.0 / 60)
    let result = DanmakuMotionProbe.drain()
    XCTAssertEqual(result["frames"], 1)
    XCTAssertEqual(result["fps"], 30)
    XCTAssertEqual(result["maxInterval"], 33.3)
    XCTAssertEqual(result["skippedInFlight"], 1)
    XCTAssertEqual(result["skippedRender"], 1)
    XCTAssertEqual(result["unconfirmedPresents"], 1)
    XCTAssertEqual(DanmakuMotionProbe.drain()["skippedInFlight"], 0)
  }
  func testFullscreenBlackDoesNotAffectWindowedAmbientChoice() {
    XCTAssertTrue(PlayerStageBackdrop.usesBlack(immersive: true, selection: "black"))
    XCTAssertFalse(PlayerStageBackdrop.usesBlack(immersive: true, selection: "ambient"))
    XCTAssertFalse(PlayerStageBackdrop.usesBlack(immersive: false, selection: "black"))
    XCTAssertFalse(PlayerStageBackdrop.usesBlack(immersive: false, selection: "ambient"))
  }
}
