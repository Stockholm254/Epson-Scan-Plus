import AppKit
import CoreGraphics
import Foundation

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
  }
}
