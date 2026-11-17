import CoreGraphics
import Foundation

/// 色阶 as Photoshop's Levels has it, on the picture as shown, before the curves: for the composite
/// RGB and for each of red, green and blue, an input black, midtone and white and an output black
/// and white. Each channel goes through its own levels and then the composite's, as GIMP, built to
/// Photoshop's, does it. Values 0–1 (the panel shows them 0–255); the midtone is Photoshop's gamma,
/// 0.10–9.99, over 1 lighter. Nil leaves the picture as it is.
struct Levels: Codable, Equatable {
  struct Channel: Codable, Equatable {
    var black = 0.0
    var white = 1.0
    var gamma = 1.0
    var outBlack = 0.0
    var outWhite = 1.0
    var isIdentity: Bool { black == 0 && white == 1 && gamma == 1 && outBlack == 0 && outWhite == 1 }
    /// `x` through the input ends, the midtone and the output ends.
    func value(_ x: Double) -> Double {
      let t = min(1, max(0, (x - black) / max(white - black, 1e-6)))
      return outBlack + pow(t, 1 / gamma) * (outWhite - outBlack)
    }
    /// What gives `y`: past the output ends, the input end it was cut at.
    func input(_ y: Double) -> Double {
      let span = outWhite - outBlack
      let t = abs(span) < 1e-6 ? 0.5 : min(1, max(0, (y - outBlack) / span))
      return black + pow(t, gamma) * (white - black)
    }
    /// Where the midtone puts the middle of the output: Photoshop's grey slider,
    /// `black + 0.5^gamma · (white − black)`.
    var midPoint: Double { black + pow(0.5, gamma) * (white - black) }
    /// The midtone that puts the middle of the output at `x`.
    func gamma(at x: Double) -> Double {
      let t = min(0.999, max(0.001, (x - black) / max(white - black, 1e-6)))
      return Levels.clampGamma(log(t) / log(0.5))
    }
    /// `x` as 色阶 in the conversion takes it (`Kernels.levelled`): nothing cut, past the white
    /// point on past white, under the black point on straight.
    func extended(_ x: Double) -> Double {
      let t = (x - black) / max(white - black, 1e-4)
      return outBlack + (t > 0 ? pow(t, 1 / gamma) : t) * (outWhite - outBlack)
    }
    /// What gives `y` in the conversion's levels.
    func extendedInput(_ y: Double) -> Double {
      let span = outWhite - outBlack
      let t = abs(span) < 1e-6 ? 0.5 : (y - outBlack) / span
      return black + (t > 0 ? pow(t, gamma) : t) * (white - black)
    }
  }
  var rgb = Channel()
  var red = Channel()
  var green = Channel()
  var blue = Channel()
  var isIdentity: Bool { rgb.isIdentity && red.isIdentity && green.isIdentity && blue.isIdentity }
  /// 0 the composite, 1 red, 2 green, 3 blue, as the panel's keys are.
  subscript(_ i: Int) -> Channel {
    get { [rgb, red, green, blue][max(0, min(3, i))] }
    set {
      switch i {
      case 1: red = newValue
      case 2: green = newValue
      case 3: blue = newValue
      default: rgb = newValue
      }
    }
  }
  /// Channel `c` (0 red, 1 green, 2 blue) of `x`: its own levels, then the composite's.
  func value(_ x: Double, _ c: Int) -> Double { rgb.value(self[c + 1].value(x)) }
  /// What gives `y` in channel `c`.
  func input(_ y: Double, _ c: Int) -> Double { self[c + 1].input(rgb.input(y)) }
  static func clampGamma(_ g: Double) -> Double { min(9.99, max(0.10, g)) }
  /// Channel `c` of `x` through 色阶 in the conversion: its own levels, then the composite's.
  func printValue(_ x: Double, _ c: Int) -> Double { rgb.extended(self[c + 1].extended(x)) }
  /// What gives `y` in channel `c` there.
  func printInput(_ y: Double, _ c: Int) -> Double { self[c + 1].extendedInput(rgb.extendedInput(y)) }
  /// How far 色阶 in the conversion reaches, on the print's scale: under the automatic black to
  /// what the negative holds below it, past the automatic white to three times as far again.
  static let printDomain = -0.5...3.0
  /// Nil for no change, as the frame keeps it.
  var normalized: Levels? { isIdentity ? nil : self }
}

extension Levels {
  /// The channels' midtones set so `v`, a colour after these levels, comes out a grey of its own
  /// lightness (灰场吸管): each channel's own midtone moved to put it there.
  mutating func setNeutral(_ v: RGB) {
    let target = ToneCurves.brightness(v)
    for c in 0..<3 {
      // In the channel's own levels: what it reads before them, and what the composite needs out of them.
      let before = self[c + 1].input(rgb.input(v.values[c]))
      let wanted = rgb.input(target)
      var ch = self[c + 1]
      let t = (before - ch.black) / max(ch.white - ch.black, 1e-6)
      let out = (wanted - ch.outBlack) / max(ch.outWhite - ch.outBlack, 1e-6)
      guard t > 0.001, t < 0.999, out > 0.001, out < 0.999 else { continue }
      ch.gamma = Levels.clampGamma(log(t) / log(out))
      self[c + 1] = ch
    }
  }
}

/// 色阶's input in the conversion (`Adjustments.printLevels`): the frame through the conversion up
/// to the levels (`ImagePipeline.levelsInput`), as shown, small, on the print's scale, 0 the
/// automatic ends' black and 1 their white. Each channel counted over `Levels.printDomain` in steps
/// of 1/256 (the panel's 0–255 inside), each pixel's brightest and darkest channel too; its values
/// kept for the eyedroppers, which read what lies under them here.
struct PrintLevelsInput: Equatable {
  static let stepsPerUnit = 256.0
  static var bins: Int { Int(((Levels.printDomain.upperBound - Levels.printDomain.lowerBound) * stepsPerUnit).rounded()) }
  /// Red, green, blue, each pixel's brightest channel, its darkest.
  var counts: [[Double]]
  var width: Int, height: Int
  var values: [Float]
  static func bin(_ v: Double) -> Int { min(bins - 1, max(0, Int(((v - Levels.printDomain.lowerBound) * stepsPerUnit).rounded(.down)))) }
  static func value(_ i: Int) -> Double { Levels.printDomain.lowerBound + (Double(i) + 0.5) / stepsPerUnit }
  init(_ s: Samples) {
    (width, height, values) = (s.width, s.height, s.values)
    var counts = [[Double]](repeating: [Double](repeating: 0, count: Self.bins), count: 5)
    for i in stride(from: 0, to: s.values.count - 3, by: 4) {
      let r = Double(s.values[i]), g = Double(s.values[i + 1]), b = Double(s.values[i + 2])
      guard r.isFinite, g.isFinite, b.isFinite else { continue }
      counts[0][Self.bin(r)] += 1
      counts[1][Self.bin(g)] += 1
      counts[2][Self.bin(b)] += 1
      counts[3][Self.bin(max(r, g, b))] += 1
      counts[4][Self.bin(min(r, g, b))] += 1
    }
    self.counts = counts
  }
  static let empty = PrintLevelsInput(Samples(width: 1, height: 1, values: [0, 0, 0, 1]))
  /// Of the composite (channel 0): the three summed; of a channel (1–3): its own.
  func shown(_ channel: Int) -> [Double] {
    guard channel == 0 else { return counts[max(0, min(2, channel - 1))] }
    return (0..<Self.bins).map { counts[0][$0] + counts[1][$0] + counts[2][$0] }
  }
  /// Where `p` of `counts` lies (0–1 of them), the first step holding any where it reaches it.
  static func quantile(_ counts: [Double], _ p: Double) -> Double {
    let total = counts.reduce(0, +)
    guard total > 0 else { return p < 0.5 ? 0 : 1 }
    var run = 0.0
    for (i, v) in counts.enumerated() where v > 0 {
      run += v
      if run >= total * p { return value(i) }
    }
    return 1
  }
  /// The stretch of the print's scale the panel draws: 0–1 (0–255), and past it as far as the
  /// frame goes, its darkest 0.05 % and brightest 0.05 %.
  var shownDomain: ClosedRange<Double> {
    let lo = min(0, Self.quantile(counts[4], 0.0005)), hi = max(1, Self.quantile(counts[3], 0.9995))
    return max(Levels.printDomain.lowerBound, lo - (lo < 0 ? 0.02 : 0))...min(Levels.printDomain.upperBound, hi + (hi > 1 ? 0.03 : 0))
  }
  /// What lies at `p` (0–1 of the picture as shown, top left at 0).
  func reading(at p: CGPoint) -> RGB? {
    guard width > 1, height > 1 else { return nil }
    let x = min(width - 1, max(0, Int(p.x * CGFloat(width)))), y = min(height - 1, max(0, Int(p.y * CGFloat(height))))
    let i = (y * width + x) * 4
    return RGB(r: Double(values[i]), g: Double(values[i + 1]), b: Double(values[i + 2]))
  }
}

/// What 色阶's points show while dragged with ⌥ held, as Photoshop's Levels does: the black point
/// (or white) of the composite (0) or of red, green or blue (1–3).
enum LevelsClipping: Equatable {
  case black(Int)
  case white(Int)
}

/// 色阶's eyedroppers, as Photoshop's: the black, grey and white point picked off the picture.
enum LevelsPicker: Equatable {
  case black, grey, white
}

extension ImagePipeline {
  /// `shown`, the picture as printed with `levels` and `curves`, as Photoshop's Levels shows it
  /// while its black or white point is dragged with ⌥ held: for the black point white where
  /// nothing is cut, black where every channel is, the colour of the channels left where some are;
  /// for the white point black where nothing is cut, white where all are. On one channel, that
  /// channel alone, in grey. Read back through the curves to what came out of the levels.
  func levelsClipping(_ shown: CGImage, curves: ToneCurves?, levels: Levels?, _ mode: LevelsClipping) -> CGImage {
    let r = raster(shown, maxDimension: max(shown.width, shown.height))
    let inverse = CurveInverse(curves), l = levels ?? Levels(), eps = 0.75 / 255
    let lows = (0..<3).map { l.value(0, $0) }, highs = (0..<3).map { l.value(1, $0) }
    var px = [UInt8](repeating: 255, count: r.width * r.height * 4)
    for y in 0..<r.height {
      for x in 0..<r.width {
        let s = r.pixel(x, y), a = inverse?.input(s) ?? s
        var lit = [Bool](repeating: false, count: 3)
        for c in 0..<3 {
          switch mode {
          case .black: lit[c] = a.values[c] > lows[c] + eps
          case .white: lit[c] = a.values[c] >= highs[c] - eps
          }
        }
        let i = (y * r.width + x) * 4
        switch mode {
        case .black(let ch) where ch > 0, .white(let ch) where ch > 0:
          let v: UInt8 = lit[ch - 1] ? 255 : 0
          (px[i], px[i + 1], px[i + 2]) = (v, v, v)
        default:
          (px[i], px[i + 1], px[i + 2]) = (lit[0] ? 255 : 0, lit[1] ? 255 : 0, lit[2] ? 255 : 0)
        }
      }
    }
    let data = Data(px) as CFData
    guard let provider = CGDataProvider(data: data),
      let image = CGImage(width: r.width, height: r.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: r.width * 4,
        space: shown.colorSpace ?? outputSpace, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
        provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    else { return shown }
    return image
  }
}
