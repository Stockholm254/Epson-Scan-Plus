import CoreGraphics
import Foundation

/// The lines a camera's RAW pads along an edge with copies (`SensorMargin`): found on whichever
/// side they lie, a flat edge left alone, and kept out of the frame's crop.
enum SensorMarginTests {
  static func run(folder: URL) throws {
    func check(_ value: Bool, _ label: String) throws {
      guard value else { throw DeskError.message("FAIL: " + label) }; print("PASS: " + label)
    }
    // Grainy film 400 × 300 whose last 28 columns repeat the one before them a few levels off, as
    // the A7R IV's ARW does from its 9572nd photosite.
    let w = 400, h = 300, padded = 28
    var seed: UInt32 = 0x5EED
    func noise(_ n: Int) -> Int { seed = seed &* 1_664_525 &+ 1_013_904_223; return Int(seed >> 8) % n }
    var grain = [UInt16](repeating: 0, count: w * h * 3)
    for y in 0..<h { for x in 0..<w { for c in 0..<3 { grain[(y * w + x) * 3 + c] = UInt16(18000 + 4000 * c + noise(6000)) } } }
    func padding(_ px: [UInt16]) -> [UInt16] {
      var p = px
      let last = w - padded - 1
      for y in 0..<h { for x in (w - padded)..<w { for c in 0..<3 { p[(y * w + x) * 3 + c] = UInt16(max(0, Int(px[(y * w + last) * 3 + c]) + noise(7) - 3)) } } }
      return p
    }
    let copy = padding(grain)
    func area(_ p: [UInt16], width: Int = w, height: Int = h, at: @escaping (Int, Int) -> Int = { x, y in y * w + x }) -> NormalRect {
      SensorMargin.pictureArea(width: width, height: height) { x, y in
        let i = at(x, y) * 3
        return SIMD3(Int32(p[i]), Int32(p[i + 1]), Int32(p[i + 2]))
      }
    }
    let found = area(copy)
    let cut = Int(((1 - found.width) * Double(w)).rounded())
    try check(area(grain) == .full && found.x == 0 && found.y == 0 && found.height == 1 && (padded...padded + SensorMargin.bleed).contains(cut),
      "a copy's padded columns are found at its edge (\(cut) of \(w) left out), a picture without them kept whole")
    // The same picture mirrored, and turned a quarter (as one upright on another side): the
    // padding on the left, then along the top.
    let left = area(copy, at: { x, y in y * w + (w - 1 - x) })
    let top = area(copy, width: h, height: w, at: { x, y in (h - 1 - x) * w + (w - 1 - y) })
    try check(abs(left.x - (1 - found.width)) < 1e-9 && abs(left.width - found.width) < 1e-9
      && abs(top.y - (1 - found.width)) < 1e-9 && top.x == 0 && top.width == 1,
      "the padding is found on whichever side the picture was turned upright with it")
    // A flat edge, black past the film, copies itself too and shows nothing: left as it is.
    var dark = grain
    for y in 0..<h { for x in (w - 40)..<w { for c in 0..<3 { dark[(y * w + x) * 3 + c] = UInt16(noise(3)) } } }
    try check(area(dark) == .full && area(padding(dark)) == .full,
      "a flat dark edge is not taken for padding: nothing there to draw out into dashes")

    // Read from the file as a RAW is decoded into one, without decoding the picture.
    let decoded = folder.appendingPathComponent("sensor-margin/Decoded", isDirectory: true)
    try FileManager.default.createDirectory(at: decoded, withIntermediateDirectories: true)
    let tiff = decoded.appendingPathComponent("EPS00001.tif")
    let data = copy.withUnsafeBufferPointer { Data(buffer: $0) }
    let picture = CGImage(width: w, height: h, bitsPerComponent: 16, bitsPerPixel: 48, bytesPerRow: w * 6,
      space: CGColorSpace(name: CGColorSpace.linearSRGB)!,
      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue | CGBitmapInfo.byteOrder16Little.rawValue),
      provider: CGDataProvider(data: data as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    try ImagePipeline.shared.saveTIFF(picture, to: tiff, dpi: 300)
    let png = decoded.appendingPathComponent("other.png")
    try ImagePipeline.shared.savePNG(picture, to: png)
    try check(SensorMargin.pictureArea(ofTIFF: tiff) == found && SensorMargin.pictureArea(ofTIFF: png) == nil,
      "the padding is read straight from a decoded TIFF, the same as from its pixels; another file is not read")

    // The frame's crop stays inside its picture; the de-masking region stays where it lay on the film.
    var frame = FilmFrame(name: "01", rect: .full, format: "翻拍")
    frame.adjustments.analysisRegion = NormalRect(x: 0.1, y: 0.1, width: 0.5, height: 0.8)
    frame.pictureArea = found
    let onFilm = frame.adjustments.analysisRegion.map { $0.mapped(into: frame.rect) }
    let inside = frame.rect == found
    frame.rect = .full
    let kept = frame.rect == found
    let chosen = NormalRect(x: 0.2, y: 0.25, width: 0.5, height: 0.5)
    frame.rect = chosen
    try check(inside && kept && frame.rect == chosen && onFilm.map { abs($0.x - 0.1) < 1e-9 && abs($0.width - 0.5) < 1e-9 } == true,
      "a frame's crop never takes in its padded columns, a crop inside them is kept, the de-masking region stays put")

    // A roll's frames from before it was known have their padding looked for as the roll is read.
    var old = FilmFrame(name: "01", rect: .full, format: "翻拍")
    old.sourcePath = tiff.path
    old.sensorRead = true
    old.adjustments.inputGamma = 1
    let project = DeskProject(
      overviewPath: tiff.path, overviewDPI: 300, physicalWidthMM: 36, physicalHeightMM: 27,
      filmName: "Kodak Portra 400", profile: FilmProfile.builtins[0], scanDPI: 300, frames: [old])
    let url = decoded.deletingLastPathComponent().appendingPathComponent("Session.epscan")
    try JSONEncoder().encode(project).write(to: url)
    let suite = "EpsonScanPlus.tests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let model = AppModel(libraryURL: decoded.deletingLastPathComponent(), preferences: Preferences(defaults: defaults))
    model.loadProject(url)
    let opened = model.frames.first?.rect == .full
    let deadline = Date().addingTimeInterval(10)
    while model.frames.first?.pictureArea == nil && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
    let saved = try JSONDecoder().decode(DeskProject.self, from: Data(contentsOf: url)).frames.first
    try check(opened && model.frames.first?.pictureArea == found && model.frames.first?.rect == found && saved?.pictureArea == found,
      "an older roll's frame read from the sensor opens at once, then has its padding found off the main thread, its crop left inside and the roll saved")

    // Picking the base shows the frame among its surroundings: the file's picture, its padding not.
    if let frame = model.frames.first {
      let context = try model.contextSource(for: frame)
      let wide = Double(context.image.width) / Double(context.image.height)
      let shape = Double(w) * found.width / (Double(h) * found.height)
      try check(context.region == found && abs(wide - shape) < 0.02,
        "picking the base shows the file's picture round the frame, its padded columns left out (\(context.image.width) × \(context.image.height))")
    }
  }
}
