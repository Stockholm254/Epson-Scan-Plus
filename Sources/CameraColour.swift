import CoreGraphics
import Foundation
import ImageIO

/// A camera's own colour, for slides copied under a white light. A slide is the picture itself, so
/// the camera's sensor must be read as a RAW developer reads it: white balanced to the light that
/// shines through the slide, then its channels, which overlap widely under a continuous spectrum,
/// turned into a display's red, green and blue by the camera's colour matrix. Read as the sensor
/// read it, a copy under a 5600 K light shows red at a third of green (the sensor's own response,
/// not the light's) and colours flat and muddy (roll 83A8, 2026-11-17). An RGB light's narrow lines
/// need none of it: their crosstalk is undone instead (`Crosstalk.measured`), and negatives keep the
/// sensor's channels, which their film base divides out.
enum CameraColour {
  /// Each camera's colour matrix as Adobe's DNG Converter has it, from XYZ under D65 to the camera's
  /// channels, times 10 000: the cameras whose uncompressed ARW this app reads from the sensor
  /// (`SensorRaw`), from LibRaw's table (src/tables/colordata.cpp, as of 2026-11).
  static let adobeD65: [String: [Double]] = [
    "ILCE-1": [8161, -2947, -739, -4811, 12668, 2389, -437, 1229, 6524],
    "ILCE-7RM5": [8200, -2976, -719, -4296, 12053, 2532, -429, 1282, 5774],
    "ILCE-7RM4": [7662, -2686, -660, -5240, 12965, 2530, -796, 1508, 6167],
    "ILCE-7RM3": [6640, -1847, -503, -5238, 13010, 2474, -993, 1673, 6527],
    "ILCE-7RM2": [6629, -1900, -483, -4618, 12349, 2550, -622, 1381, 6514],
    "ILCE-7M4": [7460, -2365, -588, -5687, 13442, 2474, -624, 1156, 6584],
    "ILCE-7M3": [7374, -2389, -551, -5435, 13162, 2519, -1006, 1795, 6552],
  ]
  /// The table's entry for `model` as a file names it: the A versions of the 7R III and IV share
  /// their camera's.
  static func adobeMatrix(_ model: String) -> [Double]? {
    let name = model.trimmingCharacters(in: .whitespacesAndNewlines)
    if let m = adobeD65[name] { return m }
    if name.hasSuffix("A"), let m = adobeD65[String(name.dropLast())] { return m }
    return nil
  }
  /// sRGB's red, green and blue in XYZ, white D65.
  static let xyzFromSRGB: [Double] = [
    0.412453, 0.357580, 0.180423,
    0.212671, 0.715160, 0.072169,
    0.019334, 0.119193, 0.950227,
  ]
  /// `model`'s channels to linear sRGB, as dcraw takes them: the camera's response to sRGB's
  /// primaries, each row scaled to add up to 1 (white balanced, a white reads 1 in every channel),
  /// inverted; and D65's white as the sensor reads it, green 1. Nil for a camera not in the table.
  static func toSRGB(_ model: String) -> (matrix: [Double], d65: RGB)? {
    guard let table = adobeMatrix(model) else { return nil }
    let camFromXYZ = table.map { $0 / 10_000 }
    var camFromSRGB = times(camFromXYZ, xyzFromSRGB)
    var sums = [0.0, 0.0, 0.0]
    for r in 0..<3 { for c in 0..<3 { sums[r] += camFromSRGB[3 * r + c] } }
    guard sums.allSatisfy({ $0 > 0 }) else { return nil }
    for r in 0..<3 { for c in 0..<3 { camFromSRGB[3 * r + c] /= sums[r] } }
    return (Crosstalk(m: camFromSRGB).inverse, RGB(r: sums[0] / sums[1], g: 1, b: sums[2] / sums[1]))
  }
  /// How a slide copied with `model` under a white light is read from the sensor (as `Crosstalk`,
  /// which every reading goes through): balanced so that `white`, the light as the sensor reads it
  /// (a blank frame's), comes out grey at its green's level; then into linear sRGB. Each channel is
  /// first held where the first of them clips at that balance, so the light through the sprocket
  /// holes, past the sensor's white in green and blue but not in red, comes out white rather than
  /// pink. Without `white`, D65's. Nil for a camera not in the table.
  static func reading(model: String, white: RGB?, whiteName: String) -> Crosstalk? {
    guard let (matrix, d65) = toSRGB(model) else { return nil }
    let w = white.flatMap { $0.values.allSatisfy { $0 > 0 } ? $0 : nil } ?? d65
    let v = w.values, top = v.max()!
    // The light through the matrix: each channel by its share of the light's green.
    var t = matrix
    for r in 0..<3 { for c in 0..<3 { t[3 * r + c] *= v[1] / v[c] } }
    var read = Crosstalk(m: Crosstalk(m: t).inverse)
    read.camera = "\(model) · 白点：\(whiteName)"
    read.ceiling = v.map { $0 / top }
    return read
  }
  /// The light as a blank frame reads it, `cells` its medians (`FlatProfile.cells`): each channel's
  /// brightest cell, as the flat field divides every part of the frame up to; green 1.
  static func white(cells: [Float]) -> RGB? {
    guard cells.count >= 3, cells.count % 3 == 0 else { return nil }
    let top = (0..<3).map { c in stride(from: c, to: cells.count, by: 3).map { Double(cells[$0]) }.max() ?? 0 }
    guard top.allSatisfy({ $0 > 0 }) else { return nil }
    return RGB(r: top[0] / top[1], g: 1, b: top[2] / top[1])
  }
  /// The camera a file says it was taken with (its TIFF model), e.g. ILCE-7RM4.
  static func model(of url: URL?) -> String? {
    guard let url, let source = CGImageSourceCreateWithURL(url as CFURL, nil),
      let p = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let tiff = p[kCGImagePropertyTIFFDictionary] as? [CFString: Any], let model = tiff[kCGImagePropertyTIFFModel] as? String
    else { return nil }
    let name = model.trimmingCharacters(in: .whitespacesAndNewlines)
    return name.isEmpty ? nil : name
  }
  private static func times(_ a: [Double], _ b: [Double]) -> [Double] {
    var out = [Double](repeating: 0, count: 9)
    for r in 0..<3 { for c in 0..<3 { for k in 0..<3 { out[3 * r + c] += a[3 * r + k] * b[3 * k + c] } } }
    return out
  }
}
