import AppKit
import CoreGraphics
import Foundation

/// The values under the pointer written in one place at the canvas's lower left (I), and ①'s
/// histogram of the single frame's film.
enum PointerReadoutTests {
  static func run(folder: URL) throws {
    func check(_ value: Bool, _ label: String) throws {
      guard value else { throw DeskError.message("FAIL: " + label) }; print("PASS: " + label)
    }
    let pipe = ImagePipeline.shared
    func linear(_ w: Int, _ h: Int, _ value: (Int, Int) -> RGB) -> CGImage {
      var px = [UInt16](repeating: 0, count: w * h * 3)
      for y in 0..<h {
        for x in 0..<w {
          let v = value(x, y)
          for c in 0..<3 { px[(y * w + x) * 3 + c] = UInt16((min(1, max(0, v.values[c])) * 65535).rounded()) }
        }
      }
      let data = px.withUnsafeBufferPointer { Data(buffer: $0) }
      return CGImage(
        width: w, height: h, bitsPerComponent: 16, bitsPerPixel: 48, bytesPerRow: w * 6,
        space: CGColorSpace(name: CGColorSpace.linearSRGB)!,
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue | CGBitmapInfo.byteOrder16Little.rawValue),
        provider: CGDataProvider(data: data as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    }
    // A negative as the copy stand reads it: the base in a band along the top, the picture denser
    // below, and on either side the light box, every channel at the top.
    let base = RGB(r: 0.5, g: 0.23, b: 0.14)
    func negative(clipRed: Bool = false, bare: Bool = false) -> CGImage {
      linear(200, 150) { x, y in
        if bare && (x < 20 || x >= 180) { return RGB(r: 1, g: 1, b: 1) }
        if clipRed && y < 20 && x < 60 { return RGB(r: 1, g: base.g, b: base.b) }
        let d = y < 30 ? 0 : 0.2 + 0.8 * Double(x % 50) / 50
        return RGB((0..<3).map { base.values[$0] * pow(10, -d) })
      }
    }

    // How a reading is written: a positive 0–255, the film a share of full, at the top said so.
    let screen = PointerReading(kind: .screen, values: RGB(r: 1, g: 0.5, b: 0))
    let film = PointerReading(kind: .linear, values: RGB(r: 0.412, g: 0.99, b: 0.05))
    try check(screen.parts == ["255", "128", "  0"] && film.parts == [" 41.2%", " 99.0%", "  5.0%"] && film.atTop && !screen.atTop
      && film.line.hasSuffix("到顶") && PointerLabel.text(film).string.contains("到顶"),
      "a positive reads 0–255 and the film a share of full, all the same width, a channel at the top said so: \(screen.line) · \(film.line)")

    // ①'s histogram: the film as the exposure verdict judges it, bare light left out, a channel at
    // the top counted there.
    let good = pipe.exposure(negative()), boxed = pipe.exposure(negative(bare: true)), over = pipe.exposure(negative(clipRed: true))
    func total(_ e: ExposureReading?) -> Int { e?.histogram?.counts[0].reduce(0, +) ?? 0 }
    let goodTop = good?.histogram?.top
    try check(goodTop.map { abs($0.r - 0.5) < 0.01 && abs($0.g - 0.23) < 0.01 && abs($0.b - 0.14) < 0.01 } == true
      && good?.histogram?.linear == true && good?.histogram?.clipped.r == 0
      && abs(Double(total(boxed)) / Double(max(1, total(good))) - 0.8) < 0.02
      && (over?.histogram?.clipped.r ?? 0) > 0.02 && over?.histogram?.clipped.g == 0,
      String(format: "①'s histogram is the film's: its brightest R %.2f G %.2f B %.2f, the light box left out (%d of %d), a clipped red at the top (%.1f%%)",
        goodTop?.r ?? 0, goodTop?.g ?? 0, goodTop?.b ?? 0, total(boxed), total(good), (over?.histogram?.clipped.r ?? 0) * 100))

    // In the app: over ①'s raw picture the pointer reads the film as read, a share of full; over
    // ②'s positive the picture as shown.
    let suite = "EpsonScanPlus.tests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let model = AppModel(libraryURL: folder.appendingPathComponent("pointer-library"), preferences: Preferences(defaults: defaults))
    let decoded = folder.appendingPathComponent("pointer-library/Decoded", isDirectory: true)
    try FileManager.default.createDirectory(at: decoded, withIntermediateDirectories: true)
    let url = decoded.appendingPathComponent("COPY0001.tif")
    try pipe.saveTIFF(negative(), to: url, dpi: 2400)
    model.addCapturedFrame(url, original: url, linear: true)
    func settle(_ done: () -> Bool) {
      let deadline = Date().addingTimeInterval(20)
      while !done() && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }
    model.select(model.frames[0].id)
    model.page = .capture
    model.singleView = true
    model.refresh()
    settle { !model.rendering && model.exposureReading != nil && model.shownFrameID == model.selectedID }
    let canvas = FilmCanvasView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
    let window = NSWindow(contentRect: NSRect(x: -9000, y: -9000, width: 900, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = canvas
    canvas.model = model
    model.preferences.showLoupe = false
    canvas.modelChanged()
    let rect = canvas.imageRect
    // On the base band along the top, and off the picture.
    let onBase = CGPoint(x: rect.midX, y: rect.minY + rect.height * 0.1)
    func read(at p: CGPoint?) -> PointerReading? {
      canvas.hover = p
      canvas.updatePointerLabel()
      settle { p == nil || canvas.pointerLabel.reading != nil }
      return canvas.pointerLabel.isHidden ? nil : canvas.pointerLabel.reading
    }
    let raw = read(at: onBase)
    let label = canvas.pointerLabel.frame
    // Elsewhere on the picture the figures change, the place they are written in does not.
    let elsewhere = CGPoint(x: rect.minX + rect.width * 0.8, y: rect.minY + rect.height * 0.7)
    let there = read(at: elsewhere), labelThere = canvas.pointerLabel.frame
    let inset = FilmCanvasView.pointerLabelInset
    let fixed = there != nil && there != raw && labelThere == label && abs(label.minX - inset.width) < 1
      && abs(label.maxY - (canvas.openRect.maxY - inset.height)) < 1 && label.width > 100 && canvas.bounds.contains(label)
    let rawRight = raw.map { r in r.kind == .linear && zip(r.values.values, base.values).allSatisfy { abs($0 - $1) < 0.005 } } == true
    let histogramShown = model.exposureReading?.histogram.map { abs($0.top.r - 0.5) < 0.01 } == true
    try check(rawRight && fixed && histogramShown,
      "over ①'s raw picture the pointer reads the film as read (\(raw?.line ?? "-")), at the lower left wherever the pointer is (\(there?.line ?? "-") in the same place), and the frame's exposure histogram is there")
    let off = read(at: CGPoint(x: rect.minX - 10, y: rect.midY))
    model.preferences.pointerReadout = false
    let switchedOff = read(at: onBase)
    model.preferences.pointerReadout = true
    let backOn = read(at: onBase)
    try check(off == nil && switchedOff == nil && backOn != nil && canvas.pointerLabel.hitTest(CGPoint(x: 5, y: 5)) == nil,
      "off the picture, or switched off (I), nothing is written; back on it is again, and it takes no clicks")

    // ②: the positive as shown, 0–255 in sRGB; the negative as read.
    model.page = .convert
    model.showNegative = false
    model.refresh()
    settle { !model.rendering && !model.showsNegative && model.shownFrameID == model.selectedID }
    canvas.modelChanged()
    let positive = read(at: onBase)
    let shownThere = canvas.shown.flatMap { FilmCanvasView.colour(in: $0, at: canvas.shownNormal(onBase), space: pipe.outputSpace) }
    let positiveRight = positive.flatMap { p in shownThere.map { s in p.kind == .screen && zip(p.values.values, s.values).allSatisfy { abs($0 - $1) < 1e-9 } } } == true
    model.showNegative = true
    model.refresh()
    settle { !model.rendering && model.showsNegative && model.shownFrameID == model.selectedID }
    canvas.modelChanged()
    let negativeRead = read(at: onBase)
    let negativeRight = negativeRead.map { r in r.kind == .linear && zip(r.values.values, base.values).allSatisfy { abs($0 - $1) < 0.005 } } == true
    model.showNegative = false
    try check(positiveRight && negativeRight,
      "over ②'s positive the pointer reads it as shown (\(positive?.line ?? "-")), over the negative the film as read (\(negativeRead?.line ?? "-"))")
    canvas.model = nil
    window.contentView = nil
  }
}
