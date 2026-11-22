import CoreGraphics
import CoreImage
import Foundation

/// 色阶 as Photoshop's Levels: input ends, midtone and output ends per channel and for the
/// composite after them; before the curves, in the table they share; its histogram, its 自动
/// options, its grey eyedropper, what ⌥ shows it cuts; given by 粘贴 and 同步 with 色阶; and
/// projects from before it open without it.
enum LevelsTests {
  static func run(folder: URL) throws {
    func check(_ value: Bool, _ label: String) throws {
      guard value else { throw DeskError.message("FAIL: " + label) }; print("PASS: " + label)
    }
    func close(_ a: Double, _ b: Double, _ e: Double = 1e-6) -> Bool { abs(a - b) <= e }
    // One channel: ends, midtone, output, and back.
    var c = Levels.Channel(black: 0.2, white: 0.8, gamma: 1, outBlack: 0, outWhite: 1)
    try check(Levels.Channel().isIdentity && close(Levels.Channel().value(0.37), 0.37)
      && close(c.value(0.2), 0) && close(c.value(0.8), 1) && close(c.value(0.5), 0.5) && close(c.value(0.1), 0) && close(c.value(0.95), 1),
      "a channel's input ends go to black and white, what lies past them cut, between them straight")
    c.gamma = 2
    try check(close(c.value(c.midPoint), 0.5) && c.value(0.5) > 0.5 && close(c.input(c.value(0.43)), 0.43, 1e-9)
      && close(c.gamma(at: c.midPoint), 2, 1e-9) && Levels.clampGamma(20) == 9.99 && Levels.clampGamma(0.01) == 0.10,
      "the midtone is Photoshop's gamma: over 1 lighter, its grey point where the output's middle falls; 0.10 to 9.99")
    c.outBlack = 0.1
    c.outWhite = 0.9
    try check(close(c.value(0), 0.1) && close(c.value(1), 0.9) && close(c.input(c.value(0.6)), 0.6, 1e-9),
      "the output ends set what black and white print as")
    // Each channel through its own levels, then the composite's.
    var l = Levels()
    l.red.white = 0.5
    l.rgb.outWhite = 0.8
    try check(close(l.value(0.25, 0), 0.4) && close(l.value(0.25, 1), 0.2) && close(l.input(0.4, 0), 0.25, 1e-9)
      && l.normalized != nil && Levels().normalized == nil,
      "red's own levels first, then the composite's (red 0.25 → 0.5 → 0.4; green straight to 0.2), as Photoshop and GIMP do")
    // In the curves' table: the levels, then the curves.
    var curves = ToneCurves()
    curves.rgb = ToneCurve(points: [CurvePoint(x: 0, y: 0), CurvePoint(x: 0.4, y: 0.6), CurvePoint(x: 1, y: 1)])
    let n = 1025, table = curves.table(n, levels: l), plain = ToneCurves().table(n, levels: l)
    let at = 256  // x = 0.25
    try check(close(Double(plain[at * 4]), 0.4, 1e-4) && close(Double(plain[at * 4 + 1]), 0.2, 1e-4)
      && close(Double(table[at * 4]), curves.rgb.value(0.4), 1e-4) && close(Double(table[at * 4 + 1]), curves.rgb.value(0.2), 1e-4),
      "in the curves' table the levels come first, the curves after them on what they give")
    // On a picture: a grey through the kernels with the composite's black point raised.
    let pipe = ImagePipeline.shared
    let grey = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)!)
      .cropped(to: CGRect(x: 0, y: 0, width: 4, height: 4))
    var raised = Levels()
    raised.rgb.black = 0.25
    func pixel(_ image: CIImage) -> [Float] {
      var px = [Float](repeating: 0, count: 4)
      px.withUnsafeMutableBytes {
        pipe.context.render(image, toBitmap: $0.baseAddress!, rowBytes: 16 * 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBAf, colorSpace: nil)
      }
      return px
    }
    let before = pixel(grey), after = pixel(pipe.applyCurves(nil, levels: raised, to: grey))
    try check(close(Double(after[0]), raised.value(Double(before[0]), 0), 2e-3) && after[0] < before[0] - 0.05
      && pixel(pipe.applyCurves(nil, levels: Levels(), to: grey)) == before,
      String(format: "on the picture the black point raised to 64 takes a grey from %.3f to %.3f; no levels leave it as it was", before[0], after[0]))

    // 灰场: a warm grey made neutral, its lightness kept.
    var neutral = Levels()
    let warm = RGB(r: 0.62, g: 0.5, b: 0.38)
    neutral.setNeutral(warm)
    let made = (0..<3).map { neutral.value(warm.values[$0], $0) }
    try check(close(made[0], made[1], 2e-3) && close(made[1], made[2], 2e-3) && close(made[1], ToneCurves.brightness(warm), 3e-3) && neutral.rgb.isIdentity,
      String(format: "the grey eyedropper makes a warm grey neutral by each channel's midtone, its lightness kept (%.3f/%.3f/%.3f)", made[0], made[1], made[2]))
    // What ⌥ shows on the black point: white where nothing is cut, black where all is.
    var cut = Levels()
    cut.rgb.black = 0.3
    var bytes = [UInt8](repeating: 255, count: 2 * 1 * 4)
    (bytes[0], bytes[1], bytes[2]) = (20, 20, 20)       // cut in every channel
    (bytes[4], bytes[5], bytes[6]) = (200, 200, 200)    // not cut
    let tiny = CGImage(width: 2, height: 1, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 8, space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: CGDataProvider(data: Data(bytes) as CFData)!,
      decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    // The picture as printed with the levels: what they made of those two.
    let shown = pipe.raster(tiny, maxDimension: 2)
    let printed = (0..<2).map { x -> RGB in let p = shown.pixel(x, 0); return RGB(r: cut.value(p.r, 0), g: cut.value(p.g, 1), b: cut.value(p.b, 2)) }
    var out = [UInt8](repeating: 255, count: 8)
    for x in 0..<2 { for ch in 0..<3 { out[x * 4 + ch] = UInt8((printed[x].values[ch] * 255).rounded()) } }
    let printedImage = CGImage(width: 2, height: 1, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 8, space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: CGDataProvider(data: Data(out) as CFData)!,
      decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    let map = pipe.raster(pipe.levelsClipping(printedImage, curves: nil, levels: cut, .black(0)), maxDimension: 2)
    let whiteMap = pipe.raster(pipe.levelsClipping(printedImage, curves: nil, levels: cut, .white(0)), maxDimension: 2)
    try check(map.pixel(0, 0).r == 0 && map.pixel(1, 0).r == 1 && whiteMap.pixel(0, 0).g == 0 && whiteMap.pixel(1, 0).g == 0,
      "with ⌥ on the black point, what it cuts shows black and the rest white; on the white point, black where nothing is cut")
    // 粘贴 and 同步 with 色阶 give it; a frame with none has none.
    var a = Adjustments(), b = Adjustments()
    b.levels = raised
    SettingsGroup.levels.take(&a, from: b)
    var graded = Adjustments()
    graded.takeGrading(from: b)
    var unset = Adjustments()
    unset.levels = Levels()
    var inPrint = Adjustments(), given = Adjustments()
    inPrint.printLevels = raised
    SettingsGroup.levels.take(&given, from: inPrint)
    try check(a.levels == raised && graded.levels == raised && SettingsGroup.levels.isSet(in: b) && !SettingsGroup.levels.isSet(in: unset)
      && SettingsGroup.levels.summary(of: b).contains("旧的色阶") && given.printLevels == raised && SettingsGroup.levels.isSet(in: inPrint)
      && SettingsGroup.levels.summary(of: inPrint).contains("色阶调过"),
      "粘贴 / 同步 with 色阶 chosen give the levels, those of the conversion and the old ones; levels that change nothing count as none")
    // A project from before: no levels.
    var saved = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Adjustments())) as! [String: Any]
    saved["levels"] = nil
    let old = try JSONDecoder().decode(Adjustments.self, from: JSONSerialization.data(withJSONObject: saved))
    let kept = try JSONDecoder().decode(Adjustments.self, from: JSONEncoder().encode(b))
    try check(old.levels == nil && kept.levels == raised, "a project from before 色阶 opens without levels; one with them keeps them")

    // 色阶 in the conversion (0.24): nothing cut at its ends, past them on.
    var past = Levels()
    past.rgb.white = 1.5
    past.red.black = -0.1
    try check(close(past.rgb.extended(1.5), 1) && past.rgb.extended(2.25) > 1.4 && close(past.rgb.extendedInput(past.rgb.extended(1.8)), 1.8, 1e-9)
      && close(past.printValue(1.5, 1), 1) && past.printValue(-0.2, 0) < 0 && close(past.printInput(past.printValue(1.2, 0), 0), 1.2, 1e-9)
      && Levels.Channel().extended(1.7) == 1.7,
      "色阶 in the conversion goes on past its white point and under its black point, and back")
    // A negative on Portra 160 whose sky runs a stop and a half past the automatic white.
    let portra = FilmProfile.builtins.first { $0.id == "portra160" }!
    let base = RGB(r: 0.85, g: 0.57, b: 0.38)
    func reading(_ e: Double) -> [Double] { (0..<3).map { base.values[$0] * pow(10, -portra.slopes.values[$0] * e / 2.2) } }
    let rampW = 200, rampH = 40
    var samples = [UInt16](repeating: 65535, count: rampW * rampH * 4)
    for y in 0..<rampH {
      for x in 0..<rampW {
        // A ramp 0.2–1.2 over most of it, the last fifth a sky at 1.7 log exposure.
        let e = x >= rampW * 4 / 5 ? 1.7 : 0.2 + Double(x) / Double(rampW * 4 / 5)
        let v = reading(e)
        for c in 0..<3 { samples[(y * rampW + x) * 4 + c] = UInt16(min(1, v[c]) * 65535) }
      }
    }
    let negative = CGImage(width: rampW, height: rampH, bitsPerComponent: 16, bitsPerPixel: 64, bytesPerRow: rampW * 8, space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue),
      provider: CGDataProvider(data: Data(bytes: samples, count: samples.count * 2) as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    var skyFrame = Adjustments.newFrame
    skyFrame.base = base
    skyFrame.neutralSample = RGB(reading(0.7))
    // A stop brighter: the sky, which the automatic white sits at, runs past it.
    skyFrame.exposure = 1
    let analysed = pipe.analyze(negative, settings: skyFrame, profile: portra)
    guard let input = pipe.levelsInput(negative, settings: skyFrame, profile: portra, analysis: analysed, maxDimension: 200).map(PrintLevelsInput.init) else {
      throw DeskError.message("FAIL: 色阶's input could not be read")
    }
    let sky = input.reading(at: CGPoint(x: 0.95, y: 0.5)), ramp = input.reading(at: CGPoint(x: 0.3, y: 0.5))
    try check(input.shownDomain.upperBound > 1.1 && (sky.map { $0.g > 1.05 } ?? false) && (ramp.map { $0.g < 0.6 } ?? false),
      String(format: "色阶's input is the picture before it, unclipped: its histogram runs past 255 to %.2f, the sky reads %.2f", input.shownDomain.upperBound, sky?.g ?? 0))
    // 色阶's 自动 set to 按最亮、最暗的通道 (near what its 自动 button did until 0.24.3): on a frame
    // with a deep blue sky (blue a stop and a half over red, the luminance at the ramp's top), the
    // white at the sky's blue: its blue stays under white either way (the shoulder keeps colour),
    // but its red and green come down, the sky deeper and more saturated than by luminance.
    var bluePx = [UInt16](repeating: 65535, count: rampW * rampH * 4)
    for y in 0..<rampH {
      for x in 0..<rampW {
        let e: [Double] = x >= rampW * 4 / 5 ? [0.75, 0.95, 1.6] : Array(repeating: 0.2 + Double(x) / Double(rampW * 4 / 5), count: 3)
        for c in 0..<3 { bluePx[(y * rampW + x) * 4 + c] = UInt16(min(1, base.values[c] * pow(10, -portra.slopes.values[c] * e[c] / 2.2)) * 65535) }
      }
    }
    let blueSky = CGImage(width: rampW, height: rampH, bitsPerComponent: 16, bitsPerPixel: 64, bytesPerRow: rampW * 8, space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue),
      provider: CGDataProvider(data: Data(bytes: bluePx, count: bluePx.count * 2) as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    var byLight = skyFrame
    byLight.exposure = 0
    var byChannels = byLight
    byChannels.endsWay = .old
    let lightWay = pipe.analyze(blueSky, settings: byLight, profile: portra), channelWay = pipe.analyze(blueSky, settings: byChannels, profile: portra)
    func skyBlue(_ s: Adjustments, _ a: ToneAnalysis) -> Double {
      guard let out = pipe.render(blueSky, settings: s, profile: portra, analysis: a, negative: false) else { return -1 }
      let r = pipe.raster(out, maxDimension: 200)
      var sum = 0.0, n = 0
      for y in 0..<r.height { for x in (r.width * 17 / 20)..<r.width { let p = r.pixel(x, y); sum += (p.r + p.g) / 2; n += 1 } }
      return sum / Double(max(1, n))
    }
    let blueByLight = skyBlue(byLight, lightWay), blueByChannels = skyBlue(byChannels, channelWay)
    try check(byChannels.endsWay == .old && channelWay.high > lightWay.high + 0.1 && blueByChannels < blueByLight - 8 / 255,
      String(format: "色阶's 自动 by the brightest and darkest channels puts the white at a deep blue sky's blue (%.2f, by luminance %.2f): its red and green come down, the sky deeper (%.0f, by luminance %.0f)",
        channelWay.high, lightWay.high, blueByChannels * 255, blueByLight * 255))
    // As a new frame has them, none: the picture as it was, to the bit.
    var identity = skyFrame
    identity.printLevels = Levels()
    let o1 = pipe.render(negative, settings: skyFrame, profile: portra, analysis: analysed, negative: false)
    let o2 = pipe.render(negative, settings: identity, profile: portra, analysis: analysed, negative: false)
    try check(o1 != nil && o2 != nil && pipe.raster(o1!, maxDimension: 200).bytes == pipe.raster(o2!, maxDimension: 200).bytes,
      "色阶 as a new frame has it leaves the conversion as it was, to the bit")
    // One thing takes the picture's clicks: the eyedropper and the tool bar's tools put each other down.
    let suite = "local.epscan.levels-tests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let model = AppModel(libraryURL: folder.appendingPathComponent("levels", isDirectory: true), preferences: Preferences(defaults: defaults))
    model.levelsPicker = .white
    model.tool = .neutral
    let toolWins = model.levelsPicker == nil && model.tool == .neutral
    model.levelsPicker = .grey
    let pickerWins = model.levelsPicker == .grey && model.tool == .select
    model.tool = .select
    try check(toolWins && pickerWins && model.levelsPicker == .grey,
      "中性灰 taken up puts 色阶's white eyedropper down, so the click goes to it; an eyedropper picked up puts the tool down; 选择 leaves the eyedropper held")
    model.levelsPicker = nil
    // The panel sees the model through the window's gate, as the window does, and its own edits at
    // once: observing the whole model, it was drawn again at every step of any drag (some 19 ms).
    let editsBefore = model.levelsState.edits
    model.changeLevels("色阶输入白点") { $0[0].white = 0.9 }
    let fields = Mirror(reflecting: LevelsPanel(m: model)).children.map { String(describing: type(of: $0.value)) }
    try check(model.levelsState.edits == editsBefore + 1 && !fields.contains { $0.contains("ObservedObject<AppModel>") }
      && fields.contains { $0.contains("Gated") } && fields.contains { $0.contains("ObservedObject<LevelsState>") },
      "色阶's panel follows its own edits at once and the rest of the model through the window's gate (\(fields.joined(separator: ", ")))")

  }
}
