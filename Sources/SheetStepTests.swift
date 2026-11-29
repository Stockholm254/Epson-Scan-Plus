import AppKit
import CoreGraphics
import Foundation
import SwiftUI

/// The contact sheet across module ②'s two steps: each step's page laid out once and kept, the
/// other's laid out ahead, so that ② ↔ ③ shows its page at once.
enum SheetStepTests {
  static func run(folder: URL) throws {
    func check(_ value: Bool, _ label: String) throws {
      guard value else { throw DeskError.message("FAIL: " + label) }; print("PASS: " + label)
    }
    let pipe = ImagePipeline.shared
    func negative(_ k: Int) -> CGImage {
      let w = 180, h = 120
      var px = [UInt16](repeating: 0, count: w * h * 3)
      for y in 0..<h {
        for x in 0..<w {
          let d = y < 12 ? 0 : 0.2 + 0.9 * Double((x + 17 * k) % 60) / 60
          for (c, b) in [0.55, 0.26, 0.15].enumerated() { px[(y * w + x) * 3 + c] = UInt16(min(1, b * pow(10, -d)) * 65535) }
        }
      }
      let data = px.withUnsafeBufferPointer { Data(buffer: $0) }
      return CGImage(width: w, height: h, bitsPerComponent: 16, bitsPerPixel: 48, bytesPerRow: w * 6, space: CGColorSpace(name: CGColorSpace.linearSRGB)!,
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue | CGBitmapInfo.byteOrder16Little.rawValue),
        provider: CGDataProvider(data: data as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    }
    let suite = "EpsonScanPlus.tests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let library = folder.appendingPathComponent("sheet-steps", isDirectory: true)
    let model = AppModel(libraryURL: library, preferences: Preferences(defaults: defaults))
    let decoded = library.appendingPathComponent("Decoded", isDirectory: true)
    try FileManager.default.createDirectory(at: decoded, withIntermediateDirectories: true)
    for k in 0..<3 {
      let url = decoded.appendingPathComponent(String(format: "COPY%04d.tif", k + 1))
      try pipe.saveTIFF(negative(k), to: url, dpi: 2400)
      model.addCapturedFrame(url, original: url, linear: true)
    }
    func settle(_ done: () -> Bool) {
      let deadline = Date().addingTimeInterval(30)
      while !done() && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
      RunLoop.current.run(until: Date().addingTimeInterval(0.4))
    }
    model.station = .demask
    model.singleView = false
    model.refresh()
    settle { !model.rendering && model.onSheetPage && model.frames.allSatisfy { model.thumbnails[$0.id] != nil } }
    settle { !model.rendering }
    let demaskPage = model.displayed
    model.station = .grade
    settle { !model.rendering }
    let gradePage = model.displayed
    // Back to ②: its page, kept, shows as the step is taken, not after it is laid out again.
    model.station = .demask
    let backAtOnce = !model.rendering && model.displayed === demaskPage
    settle { !model.rendering }
    // And to ③ again, the same.
    model.station = .grade
    let gradeAtOnce = !model.rendering && model.displayed === gradePage
    try check(demaskPage != nil && gradePage != nil && demaskPage !== gradePage && backAtOnce && gradeAtOnce,
      "on the contact sheet ② ↔ ③ shows each step's page as soon as the step is taken, laid out once and kept")
    // On the canvas the pages cross-fade in the turn after the step's, the one the side panels
    // follow in, on the picture's own layer: the table can glide to its new place meanwhile.
    guard let demaskShown = demaskPage else { return }
    let canvas = FilmCanvasView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
    let window = NSWindow(contentRect: NSRect(x: -9000, y: -9000, width: 900, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = canvas
    canvas.model = model
    canvas.display()
    let gradeContents = canvas.pictureLayer.contents as AnyObject?
    canvas.layer?.removeAllAnimations()
    model.station = .demask
    let askedAt = CACurrentMediaTime()
    canvas.display()
    let held = canvas.holdingPicture && (canvas.pictureLayer.contents as AnyObject?) === gradeContents
      && canvas.layer?.animation(forKey: kCATransition) == nil && model.canvasSettlesAt < askedAt
    RunLoop.current.run(until: Date().addingTimeInterval(0.03))
    canvas.display()
    let faded = !canvas.holdingPicture && canvas.pictureLayer.animation(forKey: "picture.fade") != nil
      && (canvas.pictureLayer.contents as AnyObject?) === ScreenCopy.of(demaskShown)
    try check(gradeContents != nil && held && faded,
      "② ↔ ③ on the sheet: the old page stays a turn, then the two cross-fade on the picture's layer, the panels not kept waiting")

    // Back from a frame to ③'s sheet looked at alone: one motion. The panels go in the turn the
    // close begins (`panelsAtOnce`), and the close waits for the canvas's new size, flying from
    // where the frame was on the screen.
    model.station = .grade
    canvas.display()
    model.select(model.frames[1].id)
    model.singleView = true
    model.refresh()
    settle { !model.rendering && model.displayed != nil }
    canvas.display()
    let faceAt = canvas.convert(canvas.imageRect, to: nil), canvasAt = canvas.convert(canvas.bounds, to: nil)
    canvas.viewWillChange(.close)
    model.singleView = false
    model.refresh()
    let waits = canvas.change?.relayout != nil && model.panelsAtOnce && canvas.change?.started == false
    // The panels gone: the canvas wider, further left.
    canvas.setFrameOrigin(NSPoint(x: -200, y: 0))
    canvas.setFrameSize(NSSize(width: 1100, height: 600))
    var flies = false
    if let flight = canvas.change, case .close(_, _, let faceRect) = flight.kind {
      flies = flight.armed && !flight.started && canvas.convert(faceRect, to: nil) == faceAt && canvas.convert(flight.cover.frame, to: nil) == canvasAt
    }
    let playBy = Date().addingTimeInterval(3)
    while canvas.change?.started != true && Date() < playBy { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
    let played = canvas.change?.started == true && canvas.change?.relayout == nil && canvas.change?.layers.isEmpty == false
    try check(waits && flies && played,
      "back to ③'s sheet looked at alone, the close waits for the panels to go and flies from where the frame was on the screen, in one motion")

    // Changing pages leaves 去漏光 unmade: making it reads the saved API key, and the Keychain
    // asked for it the first time a project was opened after each launch.
    let host = NSHostingController(rootView: ContentView(m: model))
    let shell = NSWindow(contentViewController: host)
    shell.setFrame(NSRect(x: -9000, y: -9000, width: 1200, height: 800), display: false)
    shell.orderFront(nil)
    for station in [AppModel.Station.library, .demask, .grade, .capture, .grade] {
      model.station = station
      RunLoop.current.run(until: Date().addingTimeInterval(0.15))
    }
    let unmade = model.leakIfMade == nil
    shell.orderOut(nil)
    shell.contentViewController = nil
    try check(unmade, "changing pages does not make 去漏光's page, so opening a project never reads the API key from the Keychain")
  }
}
