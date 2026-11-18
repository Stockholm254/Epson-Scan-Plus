import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Slides copied under a white light, read in their camera's colour (`CameraColour`): the matrix as
/// dcraw takes it, the light as white, the holes past the sensor's white coming out white; and a
/// roll switched between its lights, given a blank frame's flat, turned to negatives and back.
enum CameraColourTests {
  static func run(folder: URL) throws {
    func check(_ value: Bool, _ label: String) throws {
      guard value else { throw DeskError.message("FAIL: " + label) }; print("PASS: " + label)
    }
    func near(_ a: Double, _ b: Double, _ e: Double) -> Bool { abs(a - b) <= e }
    func grey(_ v: RGB, _ e: Double = 0.003) -> Bool { max(v.r, v.g, v.b) - min(v.r, v.g, v.b) <= e }
    guard let (matrix, d65) = CameraColour.toSRGB("ILCE-7RM4") else { throw DeskError.message("FAIL: no A7R IV colour matrix") }
    var rows = [0.0, 0.0, 0.0]
    for r in 0..<3 { for c in 0..<3 { rows[r] += matrix[3 * r + c] } }
    let whiteKept = rows.allSatisfy { near($0, 1, 1e-9) }, d65Read = near(d65.r, 0.3611, 0.001) && near(d65.b, 0.6952, 0.001)
    let named = CameraColour.adobeMatrix("ILCE-7RM4A") != nil && CameraColour.toSRGB("NIKON Z 8") == nil
    try check(whiteKept && d65Read && named,
      "a camera's colour matrix as dcraw takes it: a white reads white; on the A7R IV D65 reads red 0.36 and blue 0.70 of green; its A version shares it, a camera not in the table has none")

    // The light of roll 83A8's blank frame (2026-11-17, a Ra 98 white LED): as the sensor reads it,
    // red a third of green and blue two thirds.
    let light = RGB(r: 0.3457, g: 1, b: 0.6658)
    guard let read = CameraColour.reading(model: "ILCE-7RM4", white: light, whiteName: "test"),
      let daylight = CameraColour.reading(model: "ILCE-7RM4", white: nil, whiteName: "D65")
    else { throw DeskError.message("FAIL: no reading for the A7R IV") }
    let lit = read.unmixed(RGB(r: light.r * 0.5, g: 0.5, b: light.b * 0.5))
    let holes = read.unmixed(RGB(r: 0.9, g: 1, b: 1))
    let red = read.unmixed(RGB(r: 0.2, g: 0.1, b: 0.06))
    let sun = daylight.unmixed(RGB(r: d65.r * 0.4, g: 0.4, b: d65.b * 0.4))
    try check(grey(lit) && near(lit.g, 0.5, 0.003) && grey(holes) && holes.g > 0.99 && red.r > 2 * red.g && red.r > 2 * red.b && grey(sun)
      && read.camera?.contains("ILCE-7RM4") == true && read.ceiling.map { near($0[0], 0.3457, 1e-6) && $0[1] == 1 } == true,
      "a slide under a white light: the light comes out grey at its green's level; through the holes, past the sensor's white in green and blue but not red, white rather than pink; a red stays red; without a blank, D65 is white")

    let pipe = ImagePipeline.shared
    let w = 240, h = 160
    func picture(_ value: (Int, Int) -> [Double]) -> CGImage {
      var px = [UInt16](repeating: 0, count: w * h * 3)
      for y in 0..<h { for x in 0..<w { for (c, v) in value(x, y).enumerated() { px[(y * w + x) * 3 + c] = UInt16(min(65535, max(0, v * 65535))) } } }
      return CGImage(
        width: w, height: h, bitsPerComponent: 16, bitsPerPixel: 48, bytesPerRow: w * 6,
        space: CGColorSpace(name: CGColorSpace.linearSRGB)!,
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue | CGBitmapInfo.byteOrder16Little.rawValue),
        provider: CGDataProvider(data: px.withUnsafeBufferPointer { Data(buffer: $0) } as CFData)!, decode: nil,
        shouldInterpolate: false, intent: .defaultIntent)!
    }
    // Left a grey on the slide, right the light through a sprocket hole, clipped in green and blue.
    let field = picture { x, _ in x < w / 2 ? [light.r * 0.6, 0.6, light.b * 0.6] : [0.9, 1, 1] }
    let shown = pipe.samples(pipe.corrected(field, crosstalk: read, flat: nil), maxDimension: w)
    let greyShown = shown.pixel(w / 4, h / 2), holeShown = shown.pixel(3 * w / 4, h / 2)
    try check(grey(greyShown, 0.004) && near(greyShown.g, 0.6, 0.004) && grey(holeShown, 0.004) && holeShown.g > 0.99,
      String(format: "a copy read so: the grey on the slide grey (%.3f %.3f %.3f), the hole white (%.3f %.3f %.3f)",
        greyShown.r, greyShown.g, greyShown.b, holeShown.r, holeShown.g, holeShown.b))

    // A slide's 自动 (0.26.3): its gray pixels near the light's white. A grey wall under a slight
    // warm cast, light and shade across it, beside an orange one: the wall's cast is found and taken
    // out, the orange stays orange. A frame all orange, a sunset's, has no grey near the white and
    // is left as it is.
    let sw = 480, sh = 320
    func slidePicture(_ value: (Int, Int) -> [Double]) -> CGImage {
      var px = [UInt16](repeating: 0, count: sw * sh * 3)
      for y in 0..<sh { for x in 0..<sw { for (c, v) in value(x, y).enumerated() { px[(y * sw + x) * 3 + c] = UInt16(min(65535, max(0, v * 65535))) } } }
      return CGImage(
        width: sw, height: sh, bitsPerComponent: 16, bitsPerPixel: 48, bytesPerRow: sw * 6,
        space: CGColorSpace(name: CGColorSpace.linearSRGB)!,
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue | CGBitmapInfo.byteOrder16Little.rawValue),
        provider: CGDataProvider(data: px.withUnsafeBufferPointer { Data(buffer: $0) } as CFData)!, decode: nil,
        shouldInterpolate: false, intent: .defaultIntent)!
    }
    func shade(_ x: Int, _ y: Int) -> Double { 1 + 0.5 * sin(Double(x) / 7) * sin(Double(y) / 9) }
    let warmCast = [1.12, 1.0, 0.89], orange = [0.5, 0.25, 0.08]
    let wall = slidePicture { x, y in x < sw / 2 ? warmCast.map { 0.25 * $0 * shade(x, y) } : orange.map { $0 * shade(x, y) } }
    let sunset = slidePicture { x, y in orange.map { $0 * shade(x, y) } }
    var onSlide = Adjustments()
    onSlide.setReversal(true)
    onSlide.inputGamma = 1
    let found = GrayPixelNeutral.find(in: wall, settings: onSlide, profile: FilmProfile.builtins[0])
    let none = GrayPixelNeutral.find(in: sunset, settings: onSlide, profile: FilmProfile.builtins[0])
    var auto = onSlide
    auto.autoWhiteBalance = true
    auto.autoNeutral = found.map { .found($0.reading) }
    let balanced = pipe.slideAnalysis(wall, settings: auto, margin: 0)
    let wallShown = RGB((0..<3).map { warmCast[$0] * balanced.gain.values[$0] }), orangeShown = RGB((0..<3).map { orange[$0] * balanced.gain.values[$0] })
    auto.autoNeutral = Adjustments.AutoNeutral.none
    let asItIs = pipe.slideAnalysis(sunset, settings: auto, margin: 0)
    let wantR = log10(1.12), wantB = log10(0.89)
    try check(found.map { near($0.neutral.r, wantR, 0.01) && near($0.neutral.b, wantB, 0.01) } == true && none == nil
      && max(wallShown.r, wallShown.g, wallShown.b) / min(wallShown.r, wallShown.g, wallShown.b) < 1.01 && orangeShown.r > 1.5 * orangeShown.g && orangeShown.g > 2 * orangeShown.b
      && asItIs.gain.values.allSatisfy { $0 == 1 } && asItIs.balance.values.allSatisfy { $0 == 0 },
      String(format: "a slide's 自动 finds the grey wall's slight cast near the light's white (R−G %+.3f B−G %+.3f, cast %+.3f %+.3f) and takes it out, the orange beside it orange; a frame all orange, a sunset's, finds none and shows as it is",
        found?.neutral.r ?? .nan, found?.neutral.b ?? .nan, wantR, wantB))

    // The copy page's note for a slide: green and blue clipped in the holes, red not, the light's
    // colour read off the blank; a picture short of full; one exposed right.
    func histogram(_ tops: [Double], clipped: [Double]) -> Histogram {
      let n = 1000
      return Histogram(fine: (0..<3).map { c in
        var f = [Int](repeating: 0, count: n)
        let full = Int(clipped[c] * 10_000), lit = 100
        f[n - 1] = full
        f[min(n - 2, Int(tops[c] * Double(n)))] += lit
        f[100] += 10_000 - full - lit
        return f
      }, bins: 64, linear: true)
    }
    let overNote = LastHistogram.slideExposure(histogram([0.9, 1, 1], clipped: [0, 0.03, 0.02]), white: light)
    let darkNote = LastHistogram.slideExposure(histogram([0.2, 0.3, 0.25], clipped: [0, 0, 0]), white: light)
    let rightNote = LastHistogram.slideExposure(histogram([0.3, 0.88, 0.6], clipped: [0, 0, 0]), white: light)
    try check(overNote?.contains("绿、蓝过曝") == true && overNote?.contains("降约 1⅔ 档") == true && darkNote?.contains("可以加约") == true && rightNote == nil,
      "a slide's copy with green and blue clipped in the holes is told to come down by what red and the light's colour say (\(overNote ?? "-")); one short of full, to go up; one exposed right, nothing")

    // A roll copied under a white light: a slide, made a slide; a blank frame of the light made
    // its flat; switched to the RGB light and back; turned to negatives and back.
    let root = folder.appendingPathComponent("camera-colour", isDirectory: true)
    try? FileManager.default.removeItem(at: root)
    let suite = "EpsonScanPlus.tests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let model = AppModel(libraryURL: root.appendingPathComponent("library"), preferences: Preferences(defaults: defaults))
    let edits = UndoManager()
    edits.groupsByEvent = false
    model.undoManager = edits
    model.preferences.removeCrosstalk = false
    try model.startCameraRoll()
    let decoded = model.sessionURL!.appendingPathComponent("Decoded", isDirectory: true)
    let captures = model.sessionURL!.appendingPathComponent("Captures", isDirectory: true)
    for folder in [decoded, captures] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    func capture(_ image: CGImage, _ n: Int) throws {
      let url = decoded.appendingPathComponent(String(format: "DSC%05d.tif", n))
      try pipe.saveTIFF(image, to: url, dpi: 300)
      // The camera's own file, which says what took it.
      let original = captures.appendingPathComponent(String(format: "DSC%05d.tif", n))
      guard let out = CGImageDestinationCreateWithURL(original as CFURL, UTType.tiff.identifier as CFString, 1, nil) else {
        throw DeskError.message("FAIL: no camera file")
      }
      CGImageDestinationAddImage(out, image, [kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFModel: "ILCE-7RM4"]] as CFDictionary)
      guard CGImageDestinationFinalize(out) else { throw DeskError.message("FAIL: camera file not written") }
      model.addCapturedFrame(url, original: original, linear: true, sensor: true)
    }
    let slide = picture { x, _ in x < w / 2 ? [light.r * 0.3, 0.3, light.b * 0.3] : [0.2, 0.1, 0.06] }
    let blank = picture { _, _ in [light.r * 0.7, 0.7, light.b * 0.7] }
    try capture(slide, 1)
    let asNegative = model.frames[0].crosstalk
    model.setRollKind(.slide)
    let first = model.frames[0].crosstalk
    try capture(blank, 2)
    func settleFlat() { for _ in 0..<200 where model.measuringFlat { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) } }
    // Made by the assistant's make_flat, which waits for it.
    let flatTool = MCPTools.call("make_flat", ["frame": model.frames[1].name], model: model)
    settleFlat()
    let flatted = model.frames[0].crosstalk
    let seen = pipe.samples(try model.source(for: model.frames[0], maxDimension: w), maxDimension: w)
    let greyOnSlide = seen.pixel(w / 4, h / 2), redOnSlide = seen.pixel(3 * w / 4, h / 2)
    try check(model.frames[0].camera == "ILCE-7RM4" && asNegative == nil && !model.crosstalkRemoved
      && first?.camera?.contains("D65") == true && flatted?.camera?.contains("平场") == true && model.errorText == nil
      && grey(greyOnSlide, 0.004) && redOnSlide.r > 2 * redOnSlide.g,
      String(format: "under a white light a negative is read as the sensor read it; made a slide, in its camera's colour, white at D65; given its blank's flat, white at that light: the grey on it grey (%.3f %.3f %.3f), the red red",
        greyOnSlide.r, greyOnSlide.g, greyOnSlide.b))
    try capture(slide, 3)
    let next = model.frames[2].crosstalk
    // The assistant's 翻拍灯 does what the panel's does, and says so.
    let toolRGB = MCPTools.call("set_copy_light", ["light": "rgb"], model: model)
    let rgbByTool = model.frames[0].crosstalk == .measured
    edits.undo()
    model.removeCrosstalk(true)
    let rgb = model.frames[0].crosstalk
    edits.undo()
    let back = model.frames[0].crosstalk
    model.setRollKind(.colour)
    let negative = model.frames[0].crosstalk
    edits.undo()
    try check(!flatTool.isError && !toolRGB.isError && rgbByTool && next == flatted && rgb == .measured && model.crosstalkRemoved == false && back == flatted && negative == nil
      && model.frames[0].crosstalk == flatted,
      "a slide copied next is read as the roll's are; switched to the RGB light (by the assistant's set_copy_light too, its flat made by make_flat), its crosstalk is taken out instead, and undo brings the camera's colour back; turned to a negative it is read as the sensor read it, and back")
  }
}
