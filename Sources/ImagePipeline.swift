import AppKit
import CryptoKit
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct Raster {
  let width: Int
  let height: Int
  var bytes: [UInt8]
  func pixel(_ x: Int, _ y: Int) -> RGB {
    let p = (min(height - 1, max(0, y)) * width + min(width - 1, max(0, x))) * 4
    return RGB(
      r: Double(bytes[p]) / 255, g: Double(bytes[p + 1]) / 255, b: Double(bytes[p + 2]) / 255)
  }
}

/// Float RGBA samples, top row first; see `ImagePipeline.samples`.
struct Samples {
  let width: Int
  let height: Int
  var values: [Float]
  func pixel(_ x: Int, _ y: Int) -> RGB {
    let p = (min(height - 1, max(0, y)) * width + min(width - 1, max(0, x))) * 4
    return RGB(r: Double(values[p]), g: Double(values[p + 1]), b: Double(values[p + 2]))
  }
}

/// The `k`th smallest of `a` (0 the smallest), the value `a.sorted()[k]` holds, picked out by
/// Hoare's selection instead of sorting: a million values took some 80 ms to sort. One for each
/// kind, made here from the generic one: called from other files, the generic one is not made for
/// the kind and ran at half the speed.
func selectKth(_ a: [Double], _ k: Int) -> Double { selectKthOf(a, k) }
func selectKth(_ a: [Float], _ k: Int) -> Float { selectKthOf(a, k) }
@inline(__always) private func selectKthOf<T: FloatingPoint>(_ a: [T], _ k: Int) -> T {
  // NaN orders nothing: sorted, as before.
  if a.contains(where: { $0.isNaN }) { return a.sorted()[k] }
  var v = a
  return v.withUnsafeMutableBufferPointer { v -> T in
    var lo = 0, hi = v.count - 1
    while lo < hi {
      // The median of three as the pivot.
      let mid = lo + (hi - lo) / 2
      if v[mid] < v[lo] { v.swapAt(mid, lo) }
      if v[hi] < v[lo] { v.swapAt(hi, lo) }
      if v[hi] < v[mid] { v.swapAt(hi, mid) }
      let pivot = v[mid]
      var i = lo, j = hi
      while i <= j {
        while v[i] < pivot { i += 1 }
        while pivot < v[j] { j -= 1 }
        if i <= j {
          v.swapAt(i, j)
          i += 1
          j -= 1
        }
      }
      if k <= j { hi = j } else if k >= i { lo = i } else { return v[k] }
    }
    return v[k]
  }
}

struct ToneAnalysis: Equatable {
  var base: RGB
  var balance: RGB
  var low: Double
  var high: Double
  var gain: RGB = .one
  /// Over how much log exposure above the base the balance fades in (0: applied evenly), and how
  /// far it has faded in at a picked grey, which keeps it in full, as everything lighter does.
  var fade = 0.0, fadeAtGrey = 1.0
  /// How far the highlights run past `high`: where the frame's brightest 0.1% lie, in the same log
  /// exposure, in their brightest channel once saturated (`ImagePipeline.reach`); nil where the
  /// white is set by hand (a picked highlight, levels off).
  var reach: Double? = nil
  /// Where the statistics read while the de-masking region follows the picture and the film's edge
  /// lies inside the crop (`ImagePipeline.followedRegion`): in the picture as cropped, normalised
  /// from its top left, unturned. Nil where the crop is read less its outer 5%, or a region is set.
  var followed: NormalRect? = nil
  /// The crop (裁切与拉直) read while the region follows it (`ImagePipeline.followedCrop`): in the
  /// picture, 0–1 from its top left, unturned. Nil where the region follows the whole picture.
  var followedCrop: NormalRect? = nil
  /// Where the statistics read while the region follows: inside the film's edge (`followed`), else
  /// the crop less its outer 5%; nil where that is the whole picture less 5%, or a region is set.
  var followedPart: NormalRect? {
    followed ?? followedCrop.map { NormalRect(x: $0.x + 0.05 * $0.width, y: $0.y + 0.05 * $0.height, width: 0.9 * $0.width, height: 0.9 * $0.height) }
  }
  /// The share of the picture read clearer than its base by more than 0.05 D in a channel: unexposed
  /// film is the clearest there is, so a base denser than that was read off fogged rebate, edge
  /// print or a darker edge (`AppModel.baseNotes`). Nil where it was not counted.
  var clearerThanBase: Double? = nil
}

final class ImagePipeline {
  // The input and kernel operate on encoded scanner values, without implicit ICC transforms.
  // inputGamma is explicit because a 16-bit TIFF is not necessarily linear sensor data.
  let context = CIContext(options: [
    .workingColorSpace: NSNull(), .outputColorSpace: NSNull(), .cacheIntermediates: false,
  ])
  let outputSpace = CGColorSpace(name: CGColorSpace.sRGB)!
  static let shared = ImagePipeline()
  /// The presets the app holds, where a calibrated preset's film is looked up (`analyze`); the
  /// built-in ones are always there.
  var films: [FilmProfile] {
    get { filmsLock.withLock { knownFilms } }
    set { filmsLock.withLock { knownFilms = newValue } }
  }
  private var knownFilms = [FilmProfile]()
  private let filmsLock = NSLock()
  /// The ends run out as on paper (`Adjustments.softEnds`): under `softToe` the blacks fall smoothly
  /// towards nothing instead of being cut, the darkest 0.5% of a frame coming out a little above
  /// black (t/e), so their channels still differ and keep their colour; over `softShoulder` the
  /// highlights roll off towards white, never quite reaching it; and the shadows get up to
  /// `shadowColour` more saturation, less as they lighten, as colour runs out there on a screen.
  /// `highlightColour` is how much of a bright colour the shoulder keeps: at 1 the brightest channel
  /// rolls off and the others stay as far below it, so a white lit by the sky and one lit by the sun
  /// still differ near white; at 0 each channel rolls off by itself and they close up into one white.
  /// In the kernel's output values (encoded, 0-1).
  /// Keeping the colour brings every channel down as far as the brightest, so a sky far past white
  /// in its blue comes out darker than the per-channel roll-off had it; `highlightLightness` lifts
  /// it that share of the way back, its hue kept, its colour a little paler.
  static var softToe = 0.05, softShoulder = 0.9, shadowColour = 0.3, highlightColour = 1.0, highlightLightness = 0.5
  /// That shoulder holds what lies up to about half a stop past white; a frame's highlights often
  /// run further, and the negative still has them. So the shoulder reaches as far as the frame's
  /// brightest 0.1% (`ToneAnalysis.reach`), up to `reachStops` past its white, as a print's paper
  /// eases its highlights into white (`shoulder`); highlights and whites pulled down bring the top
  /// in before it (`Kernels.graded`), so the shoulder starts from there.
  /// That brightest 0.1% is counted with the frame `reachDimension` pixels across (`pixelReach`),
  /// not on the analysis' 300-pixel samples, which average a white sign or a lit edge away with
  /// what lies round it; 0 counts it on those samples only.
  static var reachStops = 2.0, reachDimension = 1500
  /// The shoulder rolls off the light, not the detail in it (`lightBase`, `Kernels.ended`): each
  /// pixel's fine detail, its brightest channel's distance from its surroundings', up to
  /// `detailReach` either way, goes on again after the shoulder at full contrast. The surroundings
  /// are smoothed over `detailRadius` of the frame's longer side, but not across a step of more than
  /// about the square root of `detailEdge`, 0.2 (a guided filter on the lightness itself), so a sign
  /// against dark leaves keeps its texture and the shading of a lit metal pole, and the step from
  /// one to the other is rolled off whole. 0 for `detailReach` leaves the shoulder as it was.
  static var detailReach = 0.15, detailRadius = 0.005, detailEdge = 0.04
  /// The longer shoulder for `s` and `a`, as the kernel takes it: from `x` up along a log curve
  /// that leaves the straight line at slope 1 and brings `x + y` to 0.98, `z` its bend, then out
  /// to white; `w` how far it replaces the short one, nothing for highlights within its reach.
  static func shoulder(_ s: Adjustments, _ a: ToneAnalysis) -> CIVector {
    guard s.softEndsOn && s.inputIsNegative else { return CIVector(x: 0, y: 0, z: 0, w: 0) }
    let stop = log10(2.0)
    let top = min(max(a.reach ?? a.high, a.high), a.high + reachStops * stop)
    // Where the kernel's levels, colour and contrast put it, in its warmest or coolest channel.
    var q = (top + s.exposure * stop - a.low) / max(a.high - a.low, 0.001)
    q += max(s.warmth * 0.12 + s.tint * 0.05, -s.tint * 0.10, -s.warmth * 0.12 + s.tint * 0.05)
    q = (q - 0.5) * s.contrast + 0.5
    // Then 色阶 in the conversion (`Kernels.printLevelled`), in the channel it leaves highest.
    if let l = s.printLevels, !l.isIdentity { q = (0..<3).map { l.printValue(q, $0) }.max() ?? q }
    // The highlights and whites move the top before the ends (`Kernels.graded`), all of each there.
    q += 0.15 * (s.highlightsAmount + s.whitesAmount)
    // The short shoulder brings 1.1 within 0.015 of white; from there to 1.25 the longer takes over.
    let t = min(1, max(0, (q - 1.1) / 0.15))
    guard t > 0 else { return CIVector(x: 0, y: 0, z: 0, w: 0) }
    let knee = 0.8, span = q - knee, room = 0.98 - knee
    // Slope 1 where it leaves the straight line: room · c / ln(1 + c · span) = 1.
    var lo = 1e-6, hi = 1e6
    for _ in 0..<100 {
      let c = (lo * hi).squareRoot()
      if room * c / log1p(c * span) > 1 { hi = c } else { lo = c }
    }
    return CIVector(x: knee, y: span, z: (lo * hi).squareRoot(), w: t * t * (3 - 2 * t))
  }
  /// A balance that makes the greys grey (a calibrated preset's neutral, a picked grey) is
  /// worked out on the straight part of the film's curve. Film that took no light is black in every
  /// layer, and black is neutral; there the balance would only lift red and blue into a purple
  /// black. So, where no fitted toe bends the curve down to the base, the balance fades in over
  /// about a toe's width of log exposure above it (the Kodak sheets' toes are 0.10–0.165): 95% of
  /// it by 0.36, 1.2 stops up. Warmth and tint, white balance too, fade in with it in the kernel.
  /// How far above it is the most exposed layer's (`fadeExposure`), not the three's mean: a neutral
  /// shadow on a film whose layers differ much in speed (Harman Phoenix II, no mask) has its green at
  /// the base while red and blue are 0.08–0.17 D up; by the mean it lost half its balance and came
  /// out purple-blue (2026-11-14), the black taken down by hand to hide it.
  static var unexposedFade = 0.12
  /// The exposure the balance fades in by: the most exposed layer's, above the base.
  @inline(__always) static func fadeExposure(_ r: Double, _ g: Double, _ b: Double) -> Double { max(0, r, g, b) }
  /// `image` with its colour smoothed over `radius` pixels and its lightness kept exactly: colour
  /// noise (the sensor's, and what taking the crosstalk out adds to it) goes, the grain stays. The
  /// colour has no lightness of its own, so its blur leaves the luma as it was. Scaled with the
  /// picture, as a smaller one has its noise averaged away already.
  func colourSmoothed(_ image: CIImage, radius: Double) -> CIImage {
    guard radius >= 0.3, let split = Kernels.colourOf, let join = Kernels.withColour,
      let colour = split.apply(extent: image.extent, arguments: [image])
    else { return image }
    let smooth = colour.clampedToExtent().applyingGaussianBlur(sigma: radius).cropped(to: image.extent)
    return join.apply(extent: image.extent, arguments: [image, smooth]) ?? image
  }
  /// Tone curves as a lookup (`Kernels.curves`), from a 1024-entry table.
  /// 色阶 (`levels`) and the curves on the picture as shown, one table for the two.
  func applyCurves(_ curves: ToneCurves?, levels: Levels? = nil, to image: CIImage) -> CIImage {
    let curves = curves ?? ToneCurves(), levels = levels?.normalized
    guard !curves.isIdentity || levels != nil, let curveKernel = Kernels.curves else { return image }
    let n = 1024
    let entries = curves.table(n, levels: levels)
    let table = CIImage(
      bitmapData: entries.withUnsafeBufferPointer { Data(buffer: $0) }, bytesPerRow: n * 16,
      size: CGSize(width: n, height: 1), format: .RGBAf, colorSpace: nil)
    return curveKernel.apply(
      extent: image.extent, roiCallback: { index, rect in index == 0 ? rect : table.extent },
      arguments: [image, table, Float(n)]) ?? image
  }

  func load(_ url: URL, maxDimension: Int? = nil) throws -> CGImage {
    // A big file read small comes from its small copy (`Proxies`), made the first time.
    if let maxDimension, maxDimension <= Proxies.side, let image = Proxies.image(of: url, maxDimension: maxDimension, reading: readSmall) {
      return image
    }
    return try readSmall(url, maxDimension: maxDimension)
  }
  /// `url` read whole, or as ImageIO makes it no larger than `maxDimension`, turned upright.
  private func readSmall(_ url: URL, maxDimension: Int?) throws -> CGImage {
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else {
      throw DeskError.message("无法读取图像：\(url.lastPathComponent)")
    }
    if let maxDimension {
      let opts: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceThumbnailMaxPixelSize: maxDimension,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceShouldCacheImmediately: true,
      ]
      if let image = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) {
        return image
      }
    }
    guard
      let image = CGImageSourceCreateImageAtIndex(
        src, 0, [kCGImageSourceShouldCache: false] as CFDictionary)
    else { throw DeskError.message("不支持的图像格式。") }
    if let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
      let orientation = props[kCGImagePropertyOrientation] as? Int, orientation != 1
    {
      let ci = CIImage(cgImage: image, options: [.colorSpace: NSNull()]).oriented(
        forExifOrientation: Int32(orientation))
      if let upright = context.createCGImage(
        ci, from: ci.extent, format: image.bitsPerComponent > 8 ? .RGBA16 : .RGBA8,
        colorSpace: image.colorSpace ?? outputSpace)
      {
        return upright
      }
    }
    return image
  }
  func info(_ url: URL) -> (width: Int, height: Int, bits: Int, dpi: Double) {
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
      let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
    else { return (0, 0, 0, 0) }
    return (
      (p[kCGImagePropertyPixelWidth] as? Int) ?? 0, (p[kCGImagePropertyPixelHeight] as? Int) ?? 0,
      (p[kCGImagePropertyDepth] as? Int) ?? 0, (p[kCGImagePropertyDPIWidth] as? Double) ?? 0
    )
  }
  /// The size `load(url)` gives the picture in a TIFF, PNG or JPEG, turned by its orientation,
  /// read from the file's header: no pixels. Nil for other files (a camera's raw, whose decoded
  /// size the header does not promise) or one that cannot be read.
  func headerSize(_ url: URL) -> CGSize? {
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
      let type = CGImageSourceGetType(src) as String?,
      [UTType.tiff.identifier, UTType.png.identifier, UTType.jpeg.identifier].contains(type),
      let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
      let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int, w > 0, h > 0
    else { return nil }
    let orientation = p[kCGImagePropertyOrientation] as? Int ?? 1
    return (5...8).contains(orientation) ? CGSize(width: h, height: w) : CGSize(width: w, height: h)
  }
  func crop(_ image: CGImage, rect: NormalRect) throws -> CGImage {
    let r = rect.pixels(CGSize(width: image.width, height: image.height))
    guard r.width >= 2, r.height >= 2, let result = image.cropping(to: r) else {
      throw DeskError.message("裁切范围太小。")
    }
    return result
  }
  func raster(_ image: CGImage, maxDimension: Int = 600) -> Raster {
    let scale = min(1, Double(maxDimension) / Double(max(image.width, image.height)))
    let w = max(1, Int(Double(image.width) * scale))
    let h = max(1, Int(Double(image.height) * scale))
    var bytes = [UInt8](repeating: 0, count: w * h * 4)
    let ci = CIImage(cgImage: image, options: [.colorSpace: NSNull()]).transformed(
      by: CGAffineTransform(scaleX: scale, y: scale))
    bytes.withUnsafeMutableBytes { p in
      context.render(
        ci, toBitmap: p.baseAddress!, rowBytes: w * 4,
        bounds: CGRect(x: 0, y: 0, width: w, height: h), format: .RGBA8, colorSpace: nil)
    }
    // CIContext render(toBitmap:) preserves CGImage's top-row-first byte order.
    return Raster(width: w, height: h, bytes: bytes)
  }
  /// Float samples for statistics and picking: a linear scan keeps only a few 8-bit codes in a
  /// negative's dense areas, which would quantize film base, end points and neutral samples.
  func samples(_ image: CGImage, maxDimension: Int) -> Samples {
    let scale = min(1, Double(maxDimension) / Double(max(image.width, image.height)))
    let w = max(1, Int(Double(image.width) * scale))
    let h = max(1, Int(Double(image.height) * scale))
    var values = [Float](repeating: 0, count: w * h * 4)
    let ci = CIImage(cgImage: image, options: [.colorSpace: NSNull()]).transformed(
      by: CGAffineTransform(scaleX: scale, y: scale))
    values.withUnsafeMutableBytes { p in
      context.render(
        ci, toBitmap: p.baseAddress!, rowBytes: w * 16,
        bounds: CGRect(x: 0, y: 0, width: w, height: h), format: .RGBAf, colorSpace: nil)
    }
    return Samples(width: w, height: h, values: values)
  }
  /// The roll's film base: unexposed film between neighbouring frames on the overview, shared by
  /// every frame of the strip. Nil unless the gaps are even and no denser than the frames' thinnest film.
  func rollBase(_ overview: CGImage, frames: [FilmFrame]) -> RGB? {
    let s = samples(overview, maxDimension: max(overview.width, overview.height))
    let size = CGSize(width: s.width, height: s.height)
    var gap = [[Double](), [Double](), [Double]()], inside = [[Double](), [Double](), [Double]()]
    func collect(_ r: CGRect, into values: inout [[Double]], step: Int = 1) {
      guard r.width >= 1, r.height >= 1 else { return }
      for y in stride(from: Int(r.minY), to: Int(r.maxY), by: step) {
        for x in stride(from: Int(r.minX), to: Int(r.maxX), by: step) {
          let p = s.pixel(x, y).values
          for c in 0..<3 { values[c].append(p[c]) }
        }
      }
    }
    let rects = frames.map { $0.rect.pixels(size) }
    for (i, a) in rects.enumerated() {
      collect(a.insetBy(dx: a.width * 0.1, dy: a.height * 0.1), into: &inside, step: 3)
      for b in rects[(i + 1)...] {
        // Neighbours side by side or one above the other, with a narrow gap between them.
        let (l, r) = a.minX <= b.minX ? (a, b) : (b, a), (t, u) = a.minY <= b.minY ? (a, b) : (b, a)
        let gapX = r.minX - l.maxX, overlapY = min(a.maxY, b.maxY) - max(a.minY, b.minY)
        let gapY = u.minY - t.maxY, overlapX = min(a.maxX, b.maxX) - max(a.minX, b.minX)
        if gapX >= 2, gapX < 0.12 * min(l.width, r.width), overlapY > 0.6 * min(a.height, b.height) {
          collect(CGRect(x: l.maxX + gapX * 0.3, y: max(a.minY, b.minY) + overlapY * 0.15,
            width: gapX * 0.4, height: overlapY * 0.7), into: &gap)
        } else if gapY >= 2, gapY < 0.12 * min(t.height, u.height), overlapX > 0.6 * min(a.width, b.width) {
          collect(CGRect(x: max(a.minX, b.minX) + overlapX * 0.15, y: t.maxY + gapY * 0.3,
            width: overlapX * 0.7, height: gapY * 0.4), into: &gap)
        }
      }
    }
    guard gap[0].count >= 30, !inside[0].isEmpty else { return nil }
    let base = RGB(gap.map { quantile($0, 0.5) })
    // Unexposed film is the thinnest film on the roll, and it is even.
    let thinnest = inside.map { quantile($0, 0.99) }
    let even = (0..<3).allSatisfy { (quantile(gap[$0], 0.9) - quantile(gap[$0], 0.1)) / max(1e-6, base.values[$0]) < 0.25 }
    guard even, (0..<3).allSatisfy({ base.values[$0] > thinnest[$0] * 0.97 }) else { return nil }
    return base
  }
  /// The value sorting `a` would put at `p` of the way along, picked out rather than sorted
  /// (`selectKth`): the roll's estimate takes two medians of some 200 000 edges.
  func quantile(_ a: [Double], _ p: Double) -> Double {
    guard !a.isEmpty else { return 0 }
    return selectKth(a, min(a.count - 1, Int(Double(a.count - 1) * p)))
  }
  /// Several quantiles of `a` from one sort.
  func quantiles(_ a: [Double], _ ps: [Double]) -> [Double] {
    let v = a.sorted()
    return ps.map { p in v.isEmpty ? 0 : v[min(v.count - 1, Int(Double(v.count - 1) * p))] }
  }

  /// The part of a frame's picture the de-masking statistics read (`analysisPart`), and the share
  /// of each side of it they leave out.
  struct AnalysisPart {
    var image: CGImage
    /// 5% of a picture read whole, against film base and holder at its edges; none of a de-masking
    /// region or of the part inside the film's edge, which are where they are meant to read.
    var margin: Double
    /// Where that part lies in the picture, while the region follows it and the film's edge was
    /// found inside the crop (`followedRegion`).
    var followed: NormalRect?
    /// Where the part lies in the picture, 0–1 from its top left.
    var rect = NormalRect.full
    /// The crop it was read in, while the region follows the crop (`followedCrop`).
    var crop: NormalRect? = nil
  }
  /// The part of a frame's picture the de-masking statistics read: its de-masking region where one
  /// is set (`Adjustments.analysisRegion`); else, while it follows the crop (裁切与拉直), the crop
  /// read as the picture is below (`followedCrop`); else, where the picture takes in the film's edge
  /// (rebate, sprocket holes, edge print), the part inside it (`followedRegion`); else the whole
  /// picture, its outer 5% left out. Every caller hands over the picture as cropped (`FilmFrame.rect`)
  /// and its settings, so the single view, the film strip, exports and the light table all read the
  /// same part.
  func analysisPart(_ image: CGImage, _ settings: Adjustments) -> AnalysisPart {
    if let region = settings.analysisRegion {
      guard region.width > 0, region.height > 0, let part = try? crop(image, rect: region) else {
        return AnalysisPart(image: image, margin: 0, followed: nil)
      }
      return AnalysisPart(image: part, margin: 0, followed: nil, rect: region)
    }
    if let box = Self.followedCrop(settings, aspect: Double(image.width) / Double(max(1, image.height))),
      let within = try? crop(image, rect: box)
    {
      // The film's edge looked for in the crop as cropped, not as the film's whole width: a crop
      // made to the picture keeps little of the rebate, or none.
      if let f = followedRegion(within, settings: settings, wholeFilm: false) {
        let r = f.mapped(into: box)
        if let part = try? crop(image, rect: r) { return AnalysisPart(image: part, margin: 0, followed: r, rect: r, crop: box) }
      }
      return AnalysisPart(image: within, margin: 0.05, followed: nil, rect: box, crop: box)
    }
    if let followed = followedRegion(image, settings: settings), let part = try? crop(image, rect: followed) {
      return AnalysisPart(image: part, margin: 0, followed: followed, rect: followed)
    }
    return AnalysisPart(image: image, margin: 0.05, followed: nil)
  }
  /// The base a part read inside the film's edge (`AnalysisPart.followed`) is taken against where
  /// none is picked or known for the roll: the thinnest film of `image`, the whole picture as
  /// cropped, less its outer 5%, read at `maxDimension`, as it was before the film's edge was looked
  /// for. The rebate the crop takes in is unexposed film, the base itself, where the picture's own
  /// thinnest film is a shadow already up the toe. Nil otherwise: the base is then the known one,
  /// or the part's own thinnest film.
  /// A black and white negative's reading as one: the geometric mean of the three, green weighted
  /// twice (`Kernels.monochrome`), in each channel.
  static func monochrome(_ c: RGB) -> RGB {
    let m = exp(0.25 * log(max(1e-6, c.r)) + 0.5 * log(max(1e-6, c.g)) + 0.25 * log(max(1e-6, c.b)))
    return RGB(r: m, g: m, b: m)
  }
  static func monochrome(_ s: Samples) -> Samples {
    var out = s
    for i in stride(from: 0, to: s.values.count - 3, by: 4) {
      let m = Float(exp(0.25 * log(max(1e-6, Double(s.values[i]))) + 0.5 * log(max(1e-6, Double(s.values[i + 1]))) + 0.25 * log(max(1e-6, Double(s.values[i + 2])))))
      (out.values[i], out.values[i + 1], out.values[i + 2]) = (m, m, m)
    }
    return out
  }
  static func monochrome(_ ci: CIImage) -> CIImage { Kernels.monochrome?.apply(extent: ci.extent, arguments: [ci]) ?? ci }
  func thinnestOfCrop(_ image: CGImage, _ part: AnalysisPart, _ settings: Adjustments, maxDimension: Int) -> RGB? {
    guard part.followed != nil, settings.inputIsNegative, settings.base == nil, settings.rollBase == nil else { return nil }
    // Following the crop, the crop's: the rebate it takes in.
    let whole = part.crop.flatMap { try? crop(image, rect: $0) } ?? image
    return densities(samples(whole, maxDimension: maxDimension), settings: settings, margin: 0.05).base
  }
  /// The crop (裁切与拉直) the de-masking reads while its region follows it
  /// (`Adjustments.regionFollowsCrop`, no region drawn): the upright box inside the crop turned back
  /// onto the picture, whose shape is `aspect` (its width over its height), 0–1 of it from its top
  /// left, unturned, rounded to a thousandth so that a picture read at another size lands on the
  /// same part. Nil where the region follows the whole picture, or the crop is all of it.
  static func followedCrop(_ s: Adjustments, aspect: Double) -> NormalRect? {
    guard s.analysisRegion == nil, s.regionFollowsCrop == true, aspect > 0 else { return nil }
    let degrees = s.angle ?? 0
    guard ImageGeometry.composed(s.composition, degrees: degrees, aspect: aspect) != nil else { return nil }
    let corners = [CGPoint(x: 0, y: 0), CGPoint(x: 1, y: 0), CGPoint(x: 0, y: 1), CGPoint(x: 1, y: 1)].map {
      ImageGeometry.straightened($0, degrees: degrees, aspect: aspect, inverse: true, composition: s.composition)
    }
    // Turned, the crop's corners stand off an upright box: its sides at the inner two of each way.
    let xs = corners.map { Double($0.x) }.sorted(), ys = corners.map { Double($0.y) }.sorted()
    let edge = { (v: Double) in (min(1, max(0, v)) * 1000).rounded() / 1000 }
    let (x0, x1, y0, y1) = (edge(xs[1]), edge(xs[2]), edge(ys[1]), edge(ys[2]))
    guard x1 - x0 >= 0.05, y1 - y0 >= 0.05 else { return nil }
    let box = NormalRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    return box == .full ? nil : box
  }
  /// The pixels colour statistics use, as density above the film base, with the base found.
  func densities(_ image: CGImage, settings: Adjustments, maxDimension: Int = 300) -> (base: RGB, density: [[Double]]) {
    let part = analysisPart(image, settings)
    return densities(samples(part.image, maxDimension: maxDimension), settings: settings, margin: part.margin,
      base: thinnestOfCrop(image, part, settings, maxDimension: maxDimension))
  }
  /// `r` is the part read (`analysisPart`), `margin` the share of each side of it left out; `base`
  /// the base to take its film against where none is picked or known for the roll.
  /// `correct` gives a sample's densities as a light-leak repair leaves them (`leakCorrection`), by
  /// where it lies in the part.
  func densities(_ read: Samples, settings: Adjustments, margin: Double, base fallback: RGB? = nil,
    correct: ((Int, Int, [Double]) -> [Double])? = nil) -> (base: RGB, density: [[Double]])
  {
    // A black and white negative read as one layer: its pixels and its base alike.
    let r = settings.isMonochrome ? Self.monochrome(read) : read
    // The samples kept three to a pixel in one array, not an array each: the same figures, in the
    // same order and by the same sums, a sixth of a frame's analysis spent allocating them.
    var pixels = [Double](), places = [(Int, Int)]()
    // Statistics are deliberately separate from the export crop. Never feed the expanded
    // crop/film-base editing context into these statistics.
    let marginX = margin > 0 ? max(1, Int(ceil(Double(r.width) * margin))) : 0
    let marginY = margin > 0 ? max(1, Int(ceil(Double(r.height) * margin))) : 0
    pixels.reserveCapacity(max(0, r.width * r.height * 3))
    for y in marginY..<max(marginY + 1, r.height - marginY) {
      for x in marginX..<max(marginX + 1, r.width - marginX) {
        let p = r.pixel(x, y)
        // Clipped light (leaks, clear film) carries no density.
        if min(p.r, p.g, p.b) < 0.995 && max(p.r, p.g, p.b) > 0 {
          pixels.append(max(1e-6, p.r))
          pixels.append(max(1e-6, p.g))
          pixels.append(max(1e-6, p.b))
          places.append((x, y))
        }
      }
    }
    let n = places.count
    // A picked base wins, then the roll's base from between the frames, then this frame's thinnest film.
    let found = settings.base ?? settings.rollBase ?? fallback
      ?? RGB((0..<3).map { c in max(0.001, quantile((0..<n).map { pixels[$0 * 3 + c] }, 0.995)) })
    let base = settings.isMonochrome ? Self.monochrome(found) : found
    let b = (0..<3).map { max(0.0001, base.values[$0]) }, gamma = settings.inputGamma
    // Only near-opaque areas, over 3.0 D above the base in every channel (holder, frame lines),
    // are left out, so a linear scan's densest highlights stay in the statistics.
    var density = [[Double](), [Double](), [Double]()]
    for c in 0..<3 { density[c].reserveCapacity(n) }
    for k in 0..<n {
      let d0 = log10(b[0] / pixels[k * 3]) * gamma, d1 = log10(b[1] / pixels[k * 3 + 1]) * gamma
      let d2 = log10(b[2] / pixels[k * 3 + 2]) * gamma
      guard d0 < 3 || d1 < 3 || d2 < 3 else { continue }
      if let correct {
        let d = correct(places[k].0, places[k].1, [d0, d1, d2])
        for c in 0..<3 { density[c].append(d[c]) }
      } else {
        density[0].append(d0)
        density[1].append(d1)
        density[2].append(d2)
      }
    }
    if density[0].isEmpty {
      density = (0..<3).map { c in (0..<n).map { log10(b[c] / pixels[$0 * 3 + c]) * gamma } }
    }
    return (base, density)
  }

  /// A sample's densities as a frame's light-leak repair leaves them (`LeakFix`), for the statistics
  /// ③ reads (auto white balance and levels, the roll's print), so a leak no longer pulls them as
  /// the picture shows it repaired: each channel to the film's exposure through its slope and toe,
  /// corrected there as the kernel corrects it, and back. The sample by its place on the part's
  /// grid, `width` × `height`; nil without a repair, or for a positive.
  func leakCorrection(_ s: Adjustments, profile: FilmProfile, part: AnalysisPart, width: Int, height: Int) -> ((Int, Int, [Double]) -> [Double])? {
    guard s.inputIsNegative, let fix = s.leakFix, let field = LeakFixStore.shared.field(fix), width > 0, height > 0 else { return nil }
    let slopes = Self.slopes(s, profile).slopes.values, toe = Self.toe(s, profile).values, r = part.rect
    return { x, y, d in
      let at = field.sample(r.x + (Double(x) + 0.5) / Double(width) * r.width, r.y + (Double(y) + 0.5) / Double(height) * r.height)
      return (0..<3).map { c in
        let e = FilmToe.exposure(d[c] / slopes[c], width: toe[c])
        return FilmToe.density(at.a[c] * e + at.d[c], width: toe[c]) * slopes[c]
      }
    }
  }
  /// The slopes a frame converts with, and whether they fix each channel's contrast: a calibrated
  /// preset first, then the roll's own estimate, then the preset's data-sheet slopes. Only the
  /// generic preset without a roll estimate leaves channel contrast to per-frame stretching.
  /// The preset's toe, when the frame's film base is measured (between the frames, or picked). A
  /// base guessed from the frame's own thinnest area is already up the toe, and bending from there
  /// would tint the shadows, so then the straight line is kept.
  static func toe(_ s: Adjustments, _ p: FilmProfile) -> RGB {
    let t = (s.base ?? s.rollBase) != nil ? p.toe ?? .zero : .zero
    return s.isMonochrome ? RGB(r: t.g, g: t.g, b: t.g) : t
  }
  static func slopes(_ s: Adjustments, _ p: FilmProfile) -> (slopes: RGB, fixed: Bool) {
    // One layer: one slope, green's, for the three alike.
    if s.isMonochrome { let g = p.slopes.g; return (RGB(r: g, g: g, b: g), true) }
    // A positive's light has no layers' slopes: its channels' own contrast, set by two neutrals on a
    // slide, else 1 (`Kernels.straight` raises each channel's light by it).
    if !s.inputIsNegative { return (s.isSlide ? s.slideContrast ?? RGB(r: 1, g: 1, b: 1) : RGB(r: 1, g: 1, b: 1), true) }
    // A calibration's slopes, or a chart's the roll chose (色卡), before the roll's estimate.
    if p.offsets != nil || p.chartFirst == true { return (p.slopes, true) }
    if let roll = s.rollSlopes { return (roll, true) }
    return (p.slopes, p.setsChannelContrast)
  }

  /// Channel slopes for a whole roll from local density gradients, after the gray-edge idea in
  /// colour constancy: shading (light falling off across a surface, texture, folds, waves) changes
  /// every channel's log exposure alike, so where green density changes, red and blue change in
  /// the ratio of their slopes. Scene colour that goes with brightness, such as a blue sky over
  /// darker ground, does not enter as it does in global statistics, and the median over every edge
  /// of the roll keeps colour edges from pulling it. Green keeps the preset's slope. Nil for fewer
  /// than two frames, too few edges, or an implausible result.
  /// With a `toe`, density steps near the base are smaller than the exposure steps behind them, by a
  /// different amount per channel; a second pass weighs each edge by the toe's stretch there.
  func rollSlopes(_ frames: [(image: CGImage, settings: Adjustments)], greenSlope: Double, toe: RGB? = nil) -> RGB? {
    rollSlopeEstimate(frames, greenSlope: greenSlope, toe: toe).slopes
  }
  /// The roll's slopes, or why there are none, as the 胶片 tab says it (until 0.22.6 every failure
  /// was 「画面太少」).
  func rollSlopeEstimate(_ frames: [(image: CGImage, settings: Adjustments)], greenSlope: Double, toe: RGB? = nil) -> (slopes: RGB?, why: String?) {
    rollSlopeEstimate(frames.map { edgeRatios($0.image, settings: $0.settings) }, greenSlope: greenSlope, toe: toe)
  }
  /// The same from each frame's edges as read before (`edgeRatios`), kept by frame, so that a base
  /// picked or a region drawn on one frame reads only that frame again.
  func rollSlopeEstimate(_ frames: [EdgeRatios], greenSlope: Double, toe: RGB? = nil) -> (slopes: RGB?, why: String?) {
    let first = rollSlopes(frames, greenSlope: greenSlope, stretchedBy: nil)
    guard let found = first.slopes else { return first }
    guard let toe, toe.values.contains(where: { $0 > 0 }) else { return first }
    return (rollSlopes(frames, greenSlope: greenSlope, stretchedBy: (found, toe)).slopes ?? found, nil)
  }
  /// One frame's part of the roll's slope estimate: at each edge of its picture, red's and blue's
  /// density steps against green's, and the three densities there, for the toe's stretch, which is
  /// weighed only once the roll's first slopes are known.
  struct EdgeRatios {
    var red = [Double](), blue = [Double]()
    /// Red, green and blue density at each edge, three to an edge.
    var density = [Double]()
    var count: Int { red.count }
    /// What the roll's check reads of the frame (`RollCheck`): its darkest film above the base, per
    /// channel (the 0.5% quantile), the share of it clearer than the base, and its own ratios of
    /// red's and blue's steps to green's (the median of its edges).
    var darkest: RGB? = nil
    var clearer = 0.0
    var own: (r: Double, b: Double)? = nil
  }
  func edgeRatios(_ image: CGImage, settings: Adjustments) -> EdgeRatios {
    var out = EdgeRatios()
    let part = analysisPart(image, settings)
    let s = samples(part.image, maxDimension: 240), w = s.width, h = s.height
    let base = densities(s, settings: settings, margin: part.margin, base: thinnestOfCrop(image, part, settings, maxDimension: 240)).base
    // Density per channel, smoothed by a 3×3 box against grain and noise.
    var b = [[Double]](repeating: [Double](repeating: 0, count: w * h), count: 3)
    for c in 0..<3 {
      let lit = max(0.0001, base.values[c]), gamma = settings.inputGamma
      var d = [Double](repeating: 0, count: w * h), row = [Double](repeating: 0, count: w * h)
      for i in 0..<(w * h) { d[i] = log10(lit / max(1e-6, Double(s.values[i * 4 + c]))) * gamma }
      for y in 0..<h {
        for x in 0..<w {
          let l = max(0, x - 1), r = min(w - 1, x + 1)
          row[y * w + x] = (d[y * w + l] + d[y * w + x] + d[y * w + r]) / 3
        }
      }
      for y in 0..<h {
        let u = max(0, y - 1), v = min(h - 1, y + 1)
        for x in 0..<w { b[c][y * w + x] = (row[u * w + x] + row[y * w + x] + row[v * w + x]) / 3 }
      }
    }
    // Gradients over 2 px each way, inside the same margins as the colour statistics.
    let margin = part.margin
    let mx = Int(ceil(Double(w) * margin)) + 3, my = Int(ceil(Double(h) * margin)) + 3
    guard w > 2 * mx, h > 2 * my else { return out }
    let (red, green, blue) = (b[0], b[1], b[2])
    // The film's darkest, and how much lies clearer than the base, inside the same margins.
    var inner = [[Double](), [Double](), [Double]()], clearer = 0
    for y in my..<(h - my) {
      for x in mx..<(w - mx) {
        let i = y * w + x
        if red[i] < -0.05 || green[i] < -0.05 || blue[i] < -0.05 { clearer += 1 }
        inner[0].append(red[i])
        inner[1].append(green[i])
        inner[2].append(blue[i])
      }
    }
    if !inner[0].isEmpty {
      out.darkest = RGB(inner.map { quantile($0, 0.005) })
      out.clearer = Double(clearer) / Double(inner[0].count)
    }
    for y in my..<(h - my) {
      for x in mx..<(w - mx) {
        let i = y * w + x
        // Near the base the film's toe flattens; near opaque only noise is left.
        guard min(red[i], green[i], blue[i]) > 0.05, max(red[i], green[i], blue[i]) < 2.6 else { continue }
        let gx = green[i + 2] - green[i - 2], gy = green[i + 2 * w] - green[i - 2 * w]
        let m = gx * gx + gy * gy
        guard m > 0.03 * 0.03 else { continue }
        // Where shading changes every exposure alike, each channel's density step is its slope (over
        // the toe's stretch there, `rollSlopes`); their ratio is the ratio of slopes.
        out.red.append(((red[i + 2] - red[i - 2]) * gx + (red[i + 2 * w] - red[i - 2 * w]) * gy) / m)
        out.blue.append(((blue[i + 2] - blue[i - 2]) * gx + (blue[i + 2 * w] - blue[i - 2 * w]) * gy) / m)
        out.density.append(red[i])
        out.density.append(green[i])
        out.density.append(blue[i])
      }
    }
    if out.count >= 200 { out.own = (quantile(out.red, 0.5), quantile(out.blue, 0.5)) }
    return out
  }
  private func rollSlopes(
    _ frames: [EdgeRatios], greenSlope: Double, stretchedBy toe: (slopes: RGB, widths: RGB)?
  ) -> (slopes: RGB?, why: String?) {
    guard frames.count >= 2 else { return (nil, "能用来估计的画面不到 2 张") }
    var ratios = [[Double](), [Double]()]
    let total = frames.reduce(0) { $0 + $1.count }
    ratios[0].reserveCapacity(total)
    ratios[1].reserveCapacity(total)
    for f in frames {
      guard let toe else {
        ratios[0].append(contentsOf: f.red)
        ratios[1].append(contentsOf: f.blue)
        continue
      }
      // Each channel's density step is its slope over the toe's stretch there; dividing that out
      // leaves the ratio of slopes.
      for k in 0..<f.count {
        let r = f.density[k * 3], g = f.density[k * 3 + 1], b = f.density[k * 3 + 2]
        let stretch = FilmToe.stretch(g / toe.slopes.g, width: toe.widths.g)
        ratios[0].append(f.red[k] * (FilmToe.stretch(r / toe.slopes.r, width: toe.widths.r) / stretch))
        ratios[1].append(f.blue[k] * (FilmToe.stretch(b / toe.slopes.b, width: toe.widths.b) / stretch))
      }
    }
    guard ratios[0].count >= 500 else {
      return (nil, "画面里的明暗过渡太少（\(ratios[0].count) 处，要 500 处以上），多半是平的天空、雾或空白")
    }
    let k = ratios.map { quantile($0, 0.5) }
    guard k.allSatisfy({ $0 > 0.5 && $0 < 2 }) else {
      return (nil, String(format: "估出来的通道比例不合理（红是绿的 %.2f 倍、蓝 %.2f 倍，应在 0.5–2 之间）", k[0], k[1]))
    }
    return (RGB(r: greenSlope * k[0], g: greenSlope, b: greenSlope * k[1]), nil)
  }

  func analyze(_ image: CGImage, settings given: Adjustments, profile film: FilmProfile) -> ToneAnalysis {
    // A black and white negative has no colour calibration: its neutral and toe are colour film's.
    // Nor any colour of its own to balance: a grey picked while it was read as colour is a colour
    // reading, and balanced the one layer by it (a green picture, until this was so).
    let settings = given.isMonochrome ? given.colourless : given
    let profile = settings.isMonochrome ? film.uncalibrated : film
    // Only the de-masking region, or inside the film's edge: the base estimate, balance, ends and
    // reach alike.
    let part = analysisPart(image, settings)
    // A positive has no density to read: a slide its own light, a file already positive nothing.
    if !settings.inputIsNegative {
      guard settings.isSlide else { return ToneAnalysis(base: .one, balance: .zero, low: 0, high: 1) }
      var a = slideAnalysis(part.image, settings: settings, margin: part.margin)
      (a.followed, a.followedCrop) = (part.followed, part.crop)
      return a
    }
    let read = samples(part.image, maxDimension: 300)
    let (base, density) = densities(read, settings: settings, margin: part.margin,
      base: thinnestOfCrop(image, part, settings, maxDimension: 300),
      correct: leakCorrection(settings, profile: profile, part: part, width: read.width, height: read.height))
    var a = analyze(base: base, density: density, settings: settings, profile: profile)
    (a.followed, a.followedCrop) = (part.followed, part.crop)
    if let n = density.first?.count, n > 0 {
      var clearer = 0
      for i in 0..<n where density[0][i] < -0.05 || density[1][i] < -0.05 || density[2][i] < -0.05 { clearer += 1 }
      a.clearerThanBase = Double(clearer) / Double(n)
    }
    if let sampled = a.reach, let counted = pixelReach(part.image, settings: settings, profile: profile, analysis: a) {
      a.reach = max(sampled, counted)
    }
    // The roll's print: its balance, or its ends, in place of this frame's own, where they are left
    // to the app (no grey or balance of the frame's own, no calibrated neutral).
    if let print = settings.rollPrint {
      if settings.sharedBalance == true, settings.autoWhiteBalance, settings.neutralSample == nil, profile.offsets == nil, !settings.isMonochrome {
        // The frame's ends move with the balance, so it is lit as before, only its colour the roll's.
        let shift = (0..<3).map { print.balance.values[$0] - a.balance.values[$0] }.reduce(0, +) / 3
        a.balance = print.balance
        a.gain = print.gain
        a.low += shift
        a.high += shift
        a.reach = a.reach.map { $0 + shift }
      }
      if settings.sharedLevels == true, settings.autoLevels {
        // The roll's ends were measured in its own balance; a frame balanced its own way (its own
        // automatic black, a grey picked, 原片) has them where its balance puts the same exposure,
        // so a light scene's darkest is not pulled to black (until 0.22.4 they were taken as they
        // were, the frame's black lifted or crushed by how far its balance lay from the roll's).
        let shift = (0..<3).map { a.balance.values[$0] - print.balance.values[$0] }.reduce(0, +) / 3
        a.low = print.low + shift
        a.high = print.high + shift
        a.reach = print.reach.map { $0 + shift } ?? a.reach
      }
    }
    return a
  }
  /// One print for a roll from its frames' densities together, each above its own base, as one
  /// frame's statistics are worked out; nil without frames. Its highlights reach as far as the
  /// brightest frame's: the roll's shoulder holds every frame's.
  func rollPrint(_ frames: [(image: CGImage, settings: Adjustments)], profile: FilmProfile) -> RollPrint? {
    guard let first = frames.first else { return nil }
    // A black and white roll's one layer: no colour calibration (`analyze`).
    let profile = first.settings.isMonochrome ? profile.uncalibrated : profile
    // Each frame's part read (`analysisPart`), its highlight reach too.
    let each = frames.map { f -> (image: CGImage, base: RGB, density: [[Double]], settings: Adjustments) in
      let part = analysisPart(f.image, f.settings)
      let read = samples(part.image, maxDimension: 300)
      let d = densities(read, settings: f.settings, margin: part.margin,
        base: thinnestOfCrop(f.image, part, f.settings, maxDimension: 300),
        correct: leakCorrection(f.settings, profile: profile, part: part, width: read.width, height: read.height))
      return (part.image, d.base, d.density, f.settings)
    }.filter { !$0.density[0].isEmpty }
    var pooled = [[Double](), [Double](), [Double]()]
    for f in each { for c in 0..<3 { pooled[c] += f.density[c] } }
    guard !pooled[0].isEmpty else { return nil }
    var s = first.settings.isMonochrome ? first.settings.colourless : first.settings
    // The roll's own balance, as 自动 before gray pixels (no frame's neutral is the roll's).
    (s.neutralSample, s.autoNeutral) = (nil, nil)
    (s.autoWhiteBalance, s.autoLevels) = (true, true)
    let a = analyze(base: .one, density: pooled, settings: s, profile: profile)
    let reach = each.map { f -> Double in
      let sampled = self.reach(exposures(f.density, settings: s, profile: profile), gain: a.gain, balance: a.balance, weight: nil, saturation: f.settings.saturation)
      var own = a
      (own.base, own.fade, own.fadeAtGrey) = (f.base, 0, 1)
      return max(sampled, pixelReach(f.image, settings: f.settings, profile: profile, analysis: own) ?? sampled)
    }.max()
    return RollPrint(balance: a.balance, gain: a.gain, low: a.low, high: a.high, reach: reach)
  }
  /// Each channel's log exposure from its density above the base, through the film's slopes and toe.
  func exposures(_ density: [[Double]], settings: Adjustments, profile: FilmProfile) -> [[Double]] {
    let (slopes, _) = Self.slopes(settings, profile)
    let toe = Self.toe(settings, profile)
    return Self.perChannel { c in density[c].map { FilmToe.exposure($0 / slopes.values[c], width: toe.values[c]) } }
  }
  /// A frame's samples as exposures through a preset's slopes and toe, and each channel of them
  /// sorted, kept for one analysis by the slopes and toe: 自动's reference for how light it prints
  /// (`analyze`) read them again as the frame's own balance had, and a calibrated preset's both
  /// again without the calibration, up to five times over (some 20 ms on a copy).
  final class ExposureMemo {
    private var kept = [[Double]: (e: [[Double]], sorted: [[Double]])]()
    func exposed(_ density: [[Double]], settings: Adjustments, profile: FilmProfile, by pipe: ImagePipeline) -> (e: [[Double]], sorted: [[Double]]) {
      let key = ImagePipeline.slopes(settings, profile).slopes.values + ImagePipeline.toe(settings, profile).values
      if let known = kept[key] { return known }
      let e = pipe.exposures(density, settings: settings, profile: profile)
      let made = (e: e, sorted: ImagePipeline.perChannel { e[$0].sorted() })
      kept[key] = made
      return made
    }
  }
  /// `work` for the three channels at once, each on a core of its own, in channel order: the
  /// statistics' sorts and exposures of a frame, a third of its analysis each, side by side.
  static func perChannel<T>(_ work: (Int) -> T) -> [T] {
    var out = [T?](repeating: nil, count: 3)
    out.withUnsafeMutableBufferPointer { kept in
      DispatchQueue.concurrentPerform(iterations: 3) { c in kept[c] = work(c) }
    }
    return out.map { $0! }
  }
  /// How far highlights run: where the brightest 0.1% of `e` lie through `gain` and `balance`, in
  /// their brightest channel once saturated, as the kernel saturates them ahead of the shoulder.
  func reach(_ e: [[Double]], gain: RGB, balance: RGB, weight: [Double]?, saturation: Double) -> Double {
    // The same sums as channel by channel, without an array for every sample.
    let n = e[0].count
    let (g0, g1, g2) = (gain.values[0], gain.values[1], gain.values[2])
    let (b0, b1, b2) = (balance.values[0], balance.values[1], balance.values[2])
    var peaks = [Double](repeating: 0, count: n)
    e[0].withUnsafeBufferPointer { r in
      e[1].withUnsafeBufferPointer { g in
        e[2].withUnsafeBufferPointer { b in
          for i in 0..<n {
            let w = weight?[i] ?? 1
            let x0 = r[i] * g0 + b0 * w, x1 = g[i] * g1 + b1 * w, x2 = b[i] * g2 + b2 * w
            let l = 0.2126 * x0 + 0.7152 * x1 + 0.0722 * x2
            peaks[i] = max(l + saturation * (x0 - l), l + saturation * (x1 - l), l + saturation * (x2 - l))
          }
        }
      }
    }
    return quantile(peaks, 0.999)
  }
  /// The same, counted on the GPU over `image` brought to `reachDimension` pixels across, through
  /// the frame's conversion up to its saturation and with none of the user's print exposure,
  /// contrast, colour or levels, as `reach` has it. At 300 pixels a white sign or a lit edge is a
  /// sample or two wide and averaged with what lies round it: a sunlit copy read 0.4 stop past
  /// white there and 1.4 per pixel, so its shoulder stayed short and crushed the sign. At 1500
  /// they keep their light while the grain is still averaged away, and a preview and a full export,
  /// both brought to that size, read alike. Nil for a positive.
  func pixelReach(_ image: CGImage, settings s: Adjustments, profile: FilmProfile, analysis a: ToneAnalysis) -> Double? {
    guard Self.reachDimension > 0, s.inputIsNegative, Kernels.negativeRange != nil else { return nil }
    let scale = min(1, Double(Self.reachDimension) / Double(max(image.width, image.height)))
    let ci = CIImage(cgImage: image, options: [.colorSpace: NSNull()]).transformed(by: CGAffineTransform(scaleX: scale, y: scale))
    var plain = s
    (plain.exposure, plain.contrast, plain.warmth, plain.tint, plain.shadowWarmth, plain.shadowTint) = (0, 1, 0, 0, nil, nil)
    guard let tones = converted(.range, ci, plain, profile, a) else { return nil }
    // Each pixel's brightest channel, counted in `n` steps from `lo` to `lo + span`, past them in the end steps.
    let n = 2048, lo = -1.0, span = 4.0
    let peaks = tones.applyingFilter("CIMaximumComponent").applyingFilter("CIColorMatrix", parameters: [
      "inputRVector": CIVector(x: 1 / span, y: 0, z: 0, w: 0), "inputBiasVector": CIVector(x: -lo / span, y: 0, z: 0, w: 0),
    ])
    let counts = peaks.applyingFilter("CIAreaHistogram", parameters: [
      kCIInputExtentKey: CIVector(cgRect: peaks.extent), "inputCount": n, kCIInputScaleKey: 1,
    ])
    var out = [Float](repeating: 0, count: n * 4)
    out.withUnsafeMutableBytes {
      context.render(counts, toBitmap: $0.baseAddress!, rowBytes: n * 16, bounds: CGRect(x: 0, y: 0, width: n, height: 1), format: .RGBAf, colorSpace: nil)
    }
    let steps = (0..<n).map { Double(out[$0 * 4]) }, total = steps.reduce(0, +)
    guard total > 0 else { return nil }
    var run = 0.0
    for (i, v) in steps.enumerated() {
      run += v
      if run >= total * 0.999 { return a.low + (lo + (Double(i) + 0.5) * span / Double(n)) * (a.high - a.low) }
    }
    return nil
  }
  /// The least a scene's automatic ends span, in log exposure: 4 stops. A shorter one (fog, haze,
  /// flat light) keeps its shortness rather than being pulled out to a full black and white.
  /// Measured on the author's library, the flattest of 262 frames spans 1.25 and the middle 1.6,
  /// so none of them changes; NexFilm's 0.8 D would have reached into ordinary overcast frames.
  static let shortestEnds = 1.2
  /// The shortest span with the black at the base (`Adjustments.ends`): 2 stops.
  static let shortestEndsAtBase = 0.6
  /// A frame's balance and ends from its densities above `base`; `shortestEnds` as above.
  ///
  /// With a calibrated preset the automatic ends are set so the frame prints as light as it does
  /// with the calibration off. Calibrating sets how the channels meet, so a grey stays grey from
  /// dark to light; it does not set how light the frame prints. Left to itself it would: a fitted
  /// toe takes the thinnest densities further down and the black with them (a roll of Portra on
  /// the copy stand printed 20/255 lighter), and a steeper blue slope brings blue's brightest down
  /// and the white with it.
  ///
  /// Set by green, sample by sample (`matched`): where each lies between black and white without
  /// the calibration, it lies with it, as near as two ends can put it.
  ///
  /// The white balance sets the colour, not how light the frame prints: a grey picked, the gray
  /// pixels' neutral or 原片 moves the channels apart from where 自动 puts them, and the ends, the
  /// darkest and lightest of the three, moved with them, a frame printing from 17/255 darker to 62/255
  /// lighter with a grey picked than on 自动 (20 of the author's frames with one, 17 apart in the
  /// middle). So the ends are those that put how light each sample is (`lightness`) where 自动 puts
  /// it (`matched`), the balance's colour about that. A negative's with the auto levels off too,
  /// where 自动's ends are the fixed ones (until 0.23.5 a grey picked there printed as its balance
  /// put it); a slide's ends left alone show it as on a light box (`slideAnalysis`).
  func analyze(
    base: RGB, density: [[Double]], settings: Adjustments, profile: FilmProfile, shortestEnds: Double = ImagePipeline.shortestEnds
  ) -> ToneAnalysis {
    let memo = ExposureMemo()
    var a = balanced(base: base, density: density, settings: settings, profile: profile, shortestEnds: shortestEnds, memo: memo)
    guard settings.balanceKeepsLightness, settings.balancingNeutral != nil || !settings.autoWhiteBalance
    else { return a }
    var auto = settings
    (auto.neutralSample, auto.neutralPicked, auto.autoNeutral, auto.autoWhiteBalance) = (nil, nil, nil, true)
    let reference = balanced(base: base, density: density, settings: auto, profile: profile, shortestEnds: shortestEnds, memo: memo)
    let e = memo.exposed(density, settings: settings, profile: profile, by: self).e
    if let ends = Self.matched(Self.lightness(e, a), to: Self.lightness(e, reference), low: reference.low, high: reference.high) {
      (a.low, a.high) = ends
    }
    return a
  }
  /// Each sample's three channels through `a`'s gain and balance, the balance faded in as the
  /// kernel fades it, weighted as the eye weighs them (`lightWeights`): how light it prints,
  /// whatever its colour.
  static func lightness(_ e: [[Double]], _ a: ToneAnalysis) -> [Double] {
    let k = lightWeights, g = a.gain.values, bv = a.balance.values
    let b = k[0] * bv[0] + k[1] * bv[1] + k[2] * bv[2]
    return (0..<e[0].count).map { i in
      let w = a.fade > 0 ? min(1, (1 - exp(-Self.fadeExposure(e[0][i], e[1][i], e[2][i]) / a.fade)) / a.fadeAtGrey) : 1
      return k[0] * e[0][i] * g[0] + k[1] * e[1][i] * g[1] + k[2] * e[2][i] * g[2] + b * w
    }
  }
  /// Red, green and blue's shares of how light a colour looks (Rec. 709's luminance). Kept with
  /// the channels' plain mean instead, a grey picked still moved a frame by 3/255 in the middle and
  /// 12 at most, mostly by how much green it took out or put in; kept so, 1.3 and 7.
  static let lightWeights = [0.2126, 0.7152, 0.0722]
  /// `analyze` with the ends as the balance alone puts them.
  private func balanced(
    base: RGB, density: [[Double]], settings: Adjustments, profile: FilmProfile, shortestEnds: Double, memo: ExposureMemo? = nil
  ) -> ToneAnalysis {
    let calibrated = settings.autoLevels && profile.offsets != nil
    var (a, green) = measure(base: base, density: density, settings: settings, profile: profile, shortestEnds: shortestEnds, green: calibrated, memo: memo)
    guard calibrated, let green else { return a }
    let film = AppModel.uncalibrated(profile, among: films)
    var plain = settings
    // The roll's estimate, made on the preset's green slope, as it is made on the film's.
    plain.rollSlopes = settings.rollSlopes.map { s in RGB(s.values.map { $0 * film.slopes.g / max(1e-6, s.g) }) }
    let (without, plainGreen) = measure(base: base, density: density, settings: plain, profile: film, shortestEnds: shortestEnds, green: true, memo: memo)
    if let plainGreen, let ends = Self.matched(green, to: plainGreen, low: without.low, high: without.high) {
      (a.low, a.high) = ends
    }
    return a
  }
  /// The ends that put the samples `green` where `plain`, the same samples read another way,
  /// lies between `low` and `high`: a straight line through the pairs by least squares, over the
  /// samples that show between black and white, past the darkest tenth. There a fitted toe and the
  /// fade of the balance towards the base (`unexposedFade`) bend the two readings apart, and the
  /// print's soft toe holds those tones close to black anyway; taken in, they lift the frame's
  /// middle by up to 7/255 to make up for them (12 frames of a roll on the copy stand). Nil for too
  /// few samples.
  static func matched(_ green: [Double], to plain: [Double], low: Double, high: Double) -> (low: Double, high: Double)? {
    guard green.count == plain.count, high > low else { return nil }
    var n = 0.0, st = 0.0, sx = 0.0, stt = 0.0, stx = 0.0
    for i in 0..<green.count {
      let t = (plain[i] - low) / (high - low)
      guard t >= 0.1, t <= 1 else { continue }
      n += 1; st += t; sx += green[i]; stt += t * t; stx += t * green[i]
    }
    let spread = n * stt - st * st
    guard n >= 100, spread > 1e-9 else { return nil }
    let span = (n * stx - st * sx) / spread, black = (sx - span * st) / n
    guard span > 0.05 else { return nil }
    return (black, black + span)
  }
  /// `analyze` as the preset alone has it, and, asked for, green's readings through the balance,
  /// sample by sample, which the ends are read from.
  private func measure(
    base: RGB, density: [[Double]], settings: Adjustments, profile: FilmProfile, shortestEnds: Double, green wanted: Bool,
    memo: ExposureMemo? = nil
  ) -> (ToneAnalysis, [Double]?) {
    let (slopes, fixed) = Self.slopes(settings, profile)
    let toe = Self.toe(settings, profile)
    func exposure(_ density: Double, _ c: Int) -> Double { FilmToe.exposure(density / slopes.values[c], width: toe.values[c]) }
    // Independent robust endpoints correct color crossover, not just a single median offset.
    // They are scene statistics, not an ICC calibration; manual neutral/temperature remain available.
    // Each channel sorted once; every quantile of it below is read from that one sort.
    let (e, sorted) = (memo ?? ExposureMemo()).exposed(density, settings: settings, profile: profile, by: self)
    func at(_ v: [Double], _ p: Double) -> Double { v.isEmpty ? 0 : v[min(v.count - 1, Int(Double(v.count - 1) * p))] }
    let channelLow = sorted.map { at($0, 0.01) }
    let channelHigh = sorted.map { at($0, 0.99) }
    let spans = (0..<3).map { max(0.05, channelHigh[$0] - channelLow[$0]) }
    let commonSpan = quantile(spans, 0.5)
    var gain = RGB.one
    var balance = RGB.zero
    func pointExposure(_ v: RGB) -> [Double] {
      (0..<3).map { exposure(log10(max(0.0001, base.values[$0]) / max(0.0001, v.values[$0])) * settings.inputGamma, $0) }
    }
    // A grey picked, else 自动's gray pixels' (`Adjustments.balancingNeutral`).
    let grey = settings.balancingNeutral.map(pointExposure)
    if let grey {
      // With auto white balance on, the generic preset still fits each channel's contrast to the
      // scene; the picked grey then sets where the channels meet.
      if settings.autoWhiteBalance && !fixed {
        gain = RGB(spans.map { clamp(commonSpan / $0, 0.5, 2) })
      }
      let d = (0..<3).map { grey[$0] * gain.values[$0] }
      let mean = d.reduce(0, +) / 3
      balance = RGB(d.map { mean - $0 })
    } else if let offsets = profile.offsets {
      // A calibrated preset knows where this film, on this scanner or copy stand, puts a neutral in
      // the light it was calibrated in, so that sets the balance, auto or not. The scene's darkest
      // corner often lies on the base, unexposed: aligning it would take the layers' differing
      // speeds for a cast.
      balance = RGB(offsets.values.map { -$0 })
    } else if settings.autoWhiteBalance {
      // Fixed slopes (roll estimate or a film's data sheet) supply each channel's contrast, so auto
      // white balance only aligns the channels' black points. The generic preset without a roll
      // estimate stretches each channel to the scene's own contrast instead.
      if !fixed {
        gain = RGB(spans.map { clamp(commonSpan / $0, 0.5, 2) })
      }
      balance = RGB((0..<3).map { -channelLow[$0] * gain.values[$0] })
    }
    // Unexposed film comes out a neutral black (`unexposedFade`), unless the balance already starts
    // from the scene's black or a fitted toe takes the curve down to the base.
    let fromBlack = grey == nil && profile.offsets == nil
      && settings.autoWhiteBalance
    let fade = fromBlack || toe.values.contains { $0 > 0 } ? 0 : Self.unexposedFade
    func fadedIn(_ e: [Double]) -> Double { 1 - exp(-Self.fadeExposure(e[0], e[1], e[2]) / fade) }
    let fadeAtGrey = fade > 0 ? max(0.001, grey.map(fadedIn) ?? 1) : 1
    // The same sums as `fadedIn`, without an array for every sample.
    let weight = fade > 0
      ? (0..<e[0].count).map { i in min(1, (1 - exp(-Self.fadeExposure(e[0][i], e[1][i], e[2][i]) / fade)) / fadeAtGrey) } : nil
    var lows = [Double]()
    var highs = [Double]()
    var green: [Double]?
    // With the black faded in, each channel's ends from its own sort, the three at once.
    let faded = weight.map { weight in
      Self.perChannel { c -> (q: [Double], x: [Double]) in
        let x = (0..<e[c].count).map { e[c][$0] * gain.values[c] + balance.values[c] * weight[$0] }
        return ([quantile(x, 0.005), quantile(x, 0.995)], x)
      }
    }
    for c in 0..<3 {
      if let faded {
        let q = faded[c].q
        lows.append(q[0])
        highs.append(q[1])
        if wanted, c == 1 { green = faded[c].x }
      } else {
        if wanted, c == 1 { green = e[c].map { $0 * gain.values[c] + balance.values[c] } }
        let q = [at(sorted[c], 0.005), at(sorted[c], 0.995)].map { $0 * gain.values[c] + balance.values[c] }
        lows.append(q[0])
        highs.append(q[1])
      }
    }
    var low = settings.autoLevels ? (lows.min() ?? 0) : 0
    var high = settings.autoLevels ? max(low + 0.05, highs.max() ?? 2) : 3.6
    // The ends as found from 0.23.15 (`Adjustments.ends`): the white by luminance, the channels as
    // light added up, so a saturated colour past the lightest white goes on into the shoulder; the
    // black at the film base, the balance as far as it has faded in where no channel took light,
    // but never over the frame's darkest channel (its 0.5 %): a base read denser than the film
    // that took no light (picked on a fogged rebate, or where the flat field runs off at the edge:
    // on a Phoenix II roll up to 0.07 D in green) would cut the picture's own darks to black.
    if settings.autoLevels, settings.endsByLight {
      let darkest = low
      let k = Self.lightWeights, (b0, b1, b2) = (balance.values[0], balance.values[1], balance.values[2])
      let (g0, g1, g2) = (gain.values[0], gain.values[1], gain.values[2])
      func luminance(_ r: Double, _ g: Double, _ b: Double) -> Double {
        log10(max(1e-12, k[0] * pow(10, r) + k[1] * pow(10, g) + k[2] * pow(10, b)))
      }
      let n = e[0].count
      var v = [Double](repeating: 0, count: n)
      for i in 0..<n {
        let w = weight?[i] ?? 1
        v[i] = luminance(e[0][i] * g0 + b0 * w, e[1][i] * g1 + b1 * w, e[2][i] * g2 + b2 * w)
      }
      let atBase = fade > 0 ? 0.0 : 1.0
      low = min(luminance(b0 * atBase, b1 * atBase, b2 * atBase), darkest)
      high = max(low + 0.05, quantile(v, 0.995))
      // A short scene's white is its own lightest, not lifted to `shortestEnds` (with the black
      // at the base that darkened 51 of 81 frames of six rolls, the two Phoenix II rolls most,
      // against the user's own exposures 19 levels darker on average, 3 without); only a frame
      // whose lightest lies within `shortestEndsAtBase` of the base, near blank, is not
      // stretched to white.
      if high - low < Self.shortestEndsAtBase { high = low + Self.shortestEndsAtBase }
    } else if settings.autoLevels, high - low < shortestEnds {
      // A short scene opened about its middle to `shortestEnds`: its middle tones stay where they
      // were, so it prints grey and soft as the film saw it, not darker (NexFilm found a floor kept
      // from the black end darkened such frames).
      let middle = (low + high) / 2
      (low, high) = (middle - shortestEnds / 2, middle + shortestEnds / 2)
    }
    let reach = settings.autoLevels
      ? self.reach(e, gain: gain, balance: balance, weight: weight, saturation: settings.saturation) : nil
    return (ToneAnalysis(
      base: base, balance: balance, low: low, high: high, gain: gain, fade: fade, fadeAtGrey: fadeAtGrey, reach: reach), green)
  }

  /// `sharpener` deconvolves the scan in linear light first; tone statistics use the scan as is.
  func output(
    _ image: CGImage, settings s: Adjustments, profile: FilmProfile, analysis: ToneAnalysis? = nil,
    sharpener: Sharpener? = nil, extendedRange: Bool = false
  ) throws -> CIImage {
    let a = analysis ?? analyze(image, settings: s, profile: profile)
    guard (extendedRange ? Kernels.negativeUnclipped : Kernels.negative) != nil else { throw DeskError.message("图像处理内核初始化失败。") }
    let source = try sharpener.map { try sharpen(image, with: $0) } ?? image
    let ci = CIImage(cgImage: source, options: [.colorSpace: NSNull()])
    guard var result = converted(extendedRange ? .unclipped : .clipped, ci, s, profile, a) else {
      throw DeskError.message("图像处理失败。")
    }
    if let amount = s.colourNoise, amount > 0 {
      result = colourSmoothed(result, radius: amount * 0.0002 * Double(max(ci.extent.width, ci.extent.height)))
    }
    result = looks(result, s)
    if s.curves != nil || s.levels != nil { result = applyCurves(s.curves, levels: s.levels, to: result) }
    result = Self.straightened(result, degrees: s.angle ?? 0, composition: s.composition)
    if s.rotation % 4 != 0 {
      let orientation: Int32 = [1, 6, 3, 8][((s.rotation % 4) + 4) % 4]
      result = result.oriented(forExifOrientation: orientation)
    }
    if s.flipHorizontal == true {
      result = result.transformed(by: CGAffineTransform(scaleX: -1, y: 1))
    }
    return result.transformed(
      by: CGAffineTransform(translationX: -result.extent.minX, y: -result.extent.minY))
  }
  /// 色阶's input in the conversion (`PrintLevelsInput`): `image` through the conversion up to the
  /// levels (`Conversion.range`, unclipped, on the print's scale), straightened, cut, turned and
  /// mirrored as `output` shows it, no larger than `maxDimension`.
  func levelsInput(_ image: CGImage, settings given: Adjustments, profile: FilmProfile, analysis a: ToneAnalysis, maxDimension: Int) -> Samples? {
    let s = given.isMonochrome ? given.colourless : given
    let ci = CIImage(cgImage: image, options: [.colorSpace: NSNull()])
    guard var result = converted(.range, ci, s, s.isMonochrome ? profile.uncalibrated : profile, a) else { return nil }
    result = Self.straightened(result, degrees: s.angle ?? 0, composition: s.composition)
    if s.rotation % 4 != 0 { result = result.oriented(forExifOrientation: [1, 6, 3, 8][((s.rotation % 4) + 4) % 4]) }
    if s.flipHorizontal == true { result = result.transformed(by: CGAffineTransform(scaleX: -1, y: 1)) }
    result = result.transformed(by: CGAffineTransform(translationX: -result.extent.minX, y: -result.extent.minY))
    let e = result.extent
    guard e.width >= 1, e.height >= 1 else { return nil }
    let scale = min(1, Double(maxDimension) / Double(max(e.width, e.height)))
    let w = max(1, Int(e.width * scale)), h = max(1, Int(e.height * scale))
    let small = result.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
    var values = [Float](repeating: 0, count: w * h * 4)
    values.withUnsafeMutableBytes { p in
      context.render(small, toBitmap: p.baseAddress!, rowBytes: w * 16, bounds: CGRect(x: 0, y: 0, width: w, height: h), format: .RGBAf, colorSpace: nil)
    }
    return Samples(width: w, height: h, values: values)
  }
  /// Which of the conversion's kernels: the picture clipped, unclipped for a wide export, or its
  /// tones on the straight line up to the ends (`toneRange`, `pixelReach`).
  enum Conversion { case clipped, unclipped, range }
  /// The conversion `kind` of `ci` with `s` and `a`: with the frame's light-leak repair spread
  /// over it when it has one (`LeakFix`), else exactly as without.
  func converted(_ kind: Conversion, _ read: CIImage, _ settings: Adjustments, _ film: FilmProfile, _ a: ToneAnalysis) -> CIImage? {
    // A black and white negative as one layer, with no colour calibration of its own and nothing
    // that would colour it.
    let mono = settings.isMonochrome, s = mono ? settings.colourless : settings
    let ci = mono ? Self.monochrome(read) : read, profile = mono ? film.uncalibrated : film
    var args = Self.arguments(ci, s, profile, a)
    // The picture's local lightness, for the shoulder's detail (`lightBase`) and the highlights
    // and shadows; the range has neither.
    if kind != .range {
      let needed = s.softEndsOn && s.inputIsNegative && Self.detailReach > 0 || s.highlightsAmount != 0 || s.shadowsAmount != 0
      guard let lit = needed ? lightBase(ci, s, profile, a) : ci else { return nil }
      if needed { args[args.count - 1] = CIVector(x: Self.highlightLightness, y: 1, z: s.vibranceAmount, w: 0) }
      args.insert(lit, at: 1)
    }
    if let fix = s.leakFix, let planes = LeakFixStore.shared.planes(fix, over: ci.extent) {
      let fixed: CIColorKernel? = switch kind {
      case .clipped: Kernels.negativeFixed
      case .unclipped: Kernels.negativeUnclippedFixed
      case .range: Kernels.negativeRangeFixed
      }
      args.insert(contentsOf: [planes.a, planes.d], at: 1)
      return fixed?.apply(extent: ci.extent, arguments: args)
    }
    let plain: CIColorKernel? = switch kind {
    case .clipped: Kernels.negative
    case .unclipped: Kernels.negativeUnclipped
    case .range: Kernels.negativeRange
    }
    return plain?.apply(extent: ci.extent, arguments: args)
  }
  /// The frame's local lightness, which the shoulder leaves the detail above or below alone
  /// (`detailReach`) and the highlights and shadows go by: each pixel's brightest channel on the
  /// print's straight line, as `negative` takes it into its ends, smoothed over `detailRadius` of
  /// the frame's longer side by a guided filter on itself (`Kernels.guideSquare`), which keeps steps
  /// of more than about √`detailEdge` as they are. Worked out over the whole frame however little of
  /// it is rendered, so a zoomed part matches the whole.
  func lightBase(_ ci: CIImage, _ s: Adjustments, _ profile: FilmProfile, _ a: ToneAnalysis) -> CIImage? {
    guard let tones = converted(.range, ci, s, profile, a) else { return nil }
    let radius = max(2, Self.detailRadius * Double(max(ci.extent.width, ci.extent.height)))
    return Self.guided(tones.applyingFilter("CIMaximumComponent"), radius: radius, eps: Self.detailEdge)
  }
  /// `light` (its red) smoothed by a guided filter on itself over `radius` pixels: within `eps` of
  /// variance, the local mean; across a step larger than that, the step kept. The local means are
  /// Gaussian, σ half the radius: CIBoxBlur leaves a picture as it was at a radius of 2 or less and
  /// gives one result from 2.5 to 4.
  static func guided(_ light: CIImage, radius: Double, eps: Double) -> CIImage? {
    let extent = light.extent
    func box(_ image: CIImage) -> CIImage {
      image.clampedToExtent().applyingGaussianBlur(sigma: radius / 2).cropped(to: extent)
    }
    guard let square = Kernels.guideSquare, let coefficients = Kernels.guideCoefficients, let apply = Kernels.guideApply,
      let paired = square.apply(extent: extent, arguments: [light]),
      let ab = coefficients.apply(extent: extent, arguments: [box(paired), eps])
    else { return nil }
    return apply.apply(extent: extent, arguments: [light, box(ab)])
  }
  /// 去漏光's picture of a frame (`Kernels.negativeNeutral`): taken off its mask and put on the
  /// print's scale with none of ③'s grading, straightened, turned and mirrored as the frame shows,
  /// unclipped colours kept as they are; with the scale it is on, for `LeakFix.measure`.
  func neutral(_ image: CGImage, settings s: Adjustments, profile: FilmProfile) throws -> (image: CIImage, scale: LeakNeutralScale) {
    var plain = s.isMonochrome ? s.colourless : s
    plain.leakFix = nil
    plain.exposure = 0
    let a = analyze(image, settings: plain, profile: profile)
    guard let kernel = Kernels.negativeNeutral else { throw DeskError.message("图像处理内核初始化失败。") }
    let read = CIImage(cgImage: image, options: [.colorSpace: NSNull()])
    let ci = plain.isMonochrome ? Self.monochrome(read) : read
    guard var result = kernel.apply(extent: ci.extent, arguments: Self.arguments(ci, plain, plain.isMonochrome ? profile.uncalibrated : profile, a)) else {
      throw DeskError.message("图像处理失败。")
    }
    result = Self.straightened(result, degrees: s.angle ?? 0, composition: s.composition)
    if s.rotation % 4 != 0 { result = result.oriented(forExifOrientation: [1, 6, 3, 8][((s.rotation % 4) + 4) % 4]) }
    if s.flipHorizontal == true { result = result.transformed(by: CGAffineTransform(scaleX: -1, y: 1)) }
    result = result.transformed(by: CGAffineTransform(translationX: -result.extent.minX, y: -result.extent.minY))
    let scale = LeakNeutralScale(
      negative: plain.inputIsNegative, low: a.low, high: a.high,
      encode: plain.inputIsNegative ? 1 : 1 / (plain.isSlide ? Self.slideEncoding : max(plain.inputGamma, 0.1)),
      gain: a.gain.values, balance: a.balance.values)
    return (result, scale)
  }
  /// The `negative` kernels' arguments for `ci`.
  static func arguments(_ ci: CIImage, _ s: Adjustments, _ profile: FilmProfile, _ a: ToneAnalysis) -> [Any] {
    func v(_ c: RGB) -> CIVector { CIVector(x: c.r, y: c.g, z: c.b) }
    let effectiveBase = RGB(a.base.values.map { max(0.0001, $0) })
    return [
      ci, v(effectiveBase), v(Self.slopes(s, profile).slopes), v(Self.toe(s, profile)), v(a.gain), v(a.balance),
      CIVector(x: a.low, y: a.high, z: 0, w: 1),
      CIVector(x: s.exposure, y: 1, z: s.contrast, w: s.saturation),
      CIVector(x: s.warmth, y: s.tint, z: s.shadowWarmthAmount, w: s.inputGamma),
      s.softEndsOn && s.inputIsNegative
        ? CIVector(x: Self.softToe, y: Self.softShoulder, z: Self.shadowColour, w: Self.highlightColour) : CIVector(x: 0, y: 2, z: 0, w: 0),
      s.inputIsNegative ? 1.0 : 0.0,
      CIVector(x: a.fade, y: a.fadeAtGrey, z: s.shadowTintAmount, w: s.softEndsOn && s.inputIsNegative ? Self.detailReach : 0),
      CIVector(x: s.shadowsAmount, y: s.highlightsAmount, z: s.whitesAmount, w: s.blacksAmount),
      Self.shoulder(s, a),
      s.inputIsNegative ? 1.0 : 1 / (s.isSlide ? Self.slideEncoding : max(s.inputGamma, 0.1)),
    ] + Self.filmColourRows(s, profile) + Self.levelsArguments(s.printLevels) + [
      // The lift of a colour past white (`highlightLightness`); 1 in y once `converted` puts the
      // frame's local lightness in as `lit`, 0 for highlights and shadows to go by the pixel's own.
      CIVector(x: Self.highlightLightness, y: 0, z: s.vibranceAmount, w: 0),
    ]
  }
  /// The film's colour matrix a conversion of `s` uses (`FilmProfile.colourInUse`), its three rows
  /// for the kernels, each scaled to add up to exactly 1 so a grey comes through to the last digit;
  /// the identity without one, for a positive and for black and white.
  static func filmColourRows(_ s: Adjustments, _ profile: FilmProfile) -> [CIVector] {
    var m: [Double] = [1, 0, 0, 0, 1, 0, 0, 0, 1]
    if s.inputIsNegative, !s.isMonochrome, let own = profile.colourInUse, own.count == 9 {
      m = (0..<3).flatMap { r -> [Double] in
        let row = Array(own[3 * r..<3 * r + 3]), sum = row.reduce(0, +)
        return abs(sum) > 0.5 ? row.map { $0 / sum } : row
      }
    }
    return (0..<3).map { r in CIVector(x: m[3 * r], y: m[3 * r + 1], z: m[3 * r + 2]) }
  }
  /// 色阶 in the conversion for the kernel (`Kernels.printLevelled`): input black, input white,
  /// the midtone's power (1 / gamma), output black, output white, red, green and blue in x, y, z
  /// and the composite in w; as a new frame has them where there are none.
  static func levelsArguments(_ l: Levels?) -> [CIVector] {
    let l = l ?? Levels()
    func v(_ f: (Levels.Channel) -> Double) -> CIVector { CIVector(x: f(l.red), y: f(l.green), z: f(l.blue), w: f(l.rgb)) }
    return [v(\.black), v(\.white), v { 1 / $0.gamma }, v(\.outBlack), v(\.outWhite)]
  }
  /// The power a slide's linear light is encoded with for the screen: its picture as it lies on a
  /// light box, in the output's gamma.
  static let slideEncoding = 2.2
  /// The shadow warmth and shadow tint that make `reading`, a point of `s`'s film as read (the
  /// neutral picker's reading), come out grey: the kernel's tones up to its dark-tone controls,
  /// worked out here for the one point, then the two solved so red, green and blue meet there.
  /// Contrast and saturation after them keep a grey grey. Nil where the dark tones' weight there is
  /// under 0.15, too dark or too light for the controls to reach; each clamped to −1…1, `reached`
  /// false when one had to be.
  static func shadowBalance(_ reading: RGB, settings s: Adjustments, profile: FilmProfile, analysis a: ToneAnalysis)
    -> (warmth: Double, tint: Double, reached: Bool)?
  {
    let span = max(a.high - a.low, 0.000001)
    var q = [Double](repeating: 0, count: 3)
    var faded = 1.0
    if s.inputIsNegative {
      let (slopes, toe) = (Self.slopes(s, profile).slopes, Self.toe(s, profile))
      let e = (0..<3).map { c -> Double in
        let base = max(0.0001, a.base.values[c])
        let u = log(max(base, 0.000001) / max(reading.values[c], 0.000001)) * (s.inputGamma / 2.302585093) / slopes.values[c]
        return FilmToe.exposure(u, width: toe.values[c])
      }
      if a.fade > 0 { faded = min((1 - exp(-Self.fadeExposure(e[0], e[1], e[2]) / a.fade)) / a.fadeAtGrey, 1) }
      q = (0..<3).map { (e[$0] * a.gain.values[$0] + a.balance.values[$0] * faded + s.exposure * 0.30103 - a.low) / max(span, 0.001) }
    } else {
      let encode = 1 / (s.isSlide ? Self.slideEncoding : max(s.inputGamma, 0.1))
      q = (0..<3).map { c in
        let t = (pow(max(reading.values[c], 0.000001), s.inputGamma) * a.gain.values[c] + a.balance.values[c] - a.low) / span * pow(2, s.exposure)
        return (t < 0 ? -1 : 1) * pow(abs(t), encode)
      }
    }
    func smooth(_ from: Double, _ to: Double, _ x: Double) -> Double { let t = clamp((x - from) / (to - from)); return t * t * (3 - 2 * t) }
    let l = 0.2126 * q[0] + 0.7152 * q[1] + 0.0722 * q[2]
    let dark = smooth(0.03, 0.2, l) * (1 - smooth(0.2, 0.55, l))
    guard dark >= 0.15 else { return nil }
    // Warmth and tint come after the dark-tone controls, all of them added, so where they leave it.
    let c = [q[0] + faded * (s.warmth * 0.12 + s.tint * 0.05), q[1] - faded * s.tint * 0.10, q[2] + faded * (-s.warmth * 0.12 + s.tint * 0.05)]
    // Warmth moves red and blue apart by 0.4 per unit of `dark`; tint green from their mean by 0.3,
    // as far as the point's own cast lets it (the kernel's `opposite`): green only where green is
    // under red and blue's mean, magenta only where it is over.
    let violet = (c[0] + c[2]) / 2 - c[1]
    let opposite = smooth(0, 0.05, abs(violet))
    // Within a level of grey in green already, it is left: the gate there would ask for any amount.
    let warmth = (c[2] - c[0]) / (0.4 * dark), tint = abs(violet) < 0.004 ? 0 : -violet / (0.3 * dark * max(opposite, 0.001))
    return (clamp(warmth, -1, 1), clamp(tint, -1, 1), abs(warmth) <= 1 && abs(tint) <= 1)
  }
  /// A slide's white balance and ends, in its linear light, as the kernel's positive path takes them
  /// (each channel's gain and black, then the ends; `Adjustments.reversal`). The slide's colour is
  /// its picture, so with nothing picked and auto white balance off it stays as it is, the light
  /// through clear film white. A grey picked comes out grey, each channel scaled. Auto white
  /// balance takes each channel from its own darkest 0.5% to its own brightest, as a faded slide's
  /// dyes need.
  /// Auto levels put the darkest 0.5% at black and the brightest 0.5% at white, one pair for every
  /// channel, so the colour stays. Bare light is left out, and `margin` of each side.
  /// `image` is the part read (`analysisPart`).
  /// Where `s` reads bare light, light that passed no film: every channel at once in the pile at its
  /// own top (a clipped sky's one channel is not), with three pixels round it, and that pile above
  /// everything else by a tenth in every channel. The lamp reads brighter than the clearest film (a
  /// slide's least density keeps back a fifth of it or more); a flat clear sky, the picture's own
  /// white, piles up as well but runs on into the picture's tones, and stays.
  static func bareInAll(_ s: Samples) -> [Bool] {
    let w = s.width, h = s.height
    let clip = (0..<3).map { c -> Double in
      var top = 0.0
      for i in stride(from: c, to: s.values.count, by: 4) { top = max(top, Double(s.values[i])) }
      var piled = 0
      for i in stride(from: c, to: s.values.count, by: 4) where Double(s.values[i]) >= top - 0.002 { piled += 1 }
      return top > 0.3 && piled >= w * h / 500 ? top - 0.004 : 2
    }
    var bare = [Bool](repeating: false, count: w * h)
    for y in 0..<h {
      for x in 0..<w {
        let p = s.pixel(x, y)
        guard p.r >= clip[0] && p.g >= clip[1] && p.b >= clip[2] else { continue }
        for yy in max(0, y - 3)...min(h - 1, y + 3) { for xx in max(0, x - 3)...min(w - 1, x + 3) { bare[yy * w + xx] = true } }
      }
    }
    guard bare.contains(true) else { return bare }
    for c in 0..<3 {
      var rest = [Float]()
      rest.reserveCapacity(w * h)
      for i in 0..<(w * h) where !bare[i] { rest.append(s.values[i * 4 + c]) }
      guard !rest.isEmpty else { return bare }
      rest.sort()
      let next = Double(rest[min(rest.count - 1, Int(Double(rest.count) * 0.999))])
      if clip[c] + 0.004 < next * 1.1 { return [Bool](repeating: false, count: w * h) }
    }
    return bare
  }
  func slideAnalysis(_ image: CGImage, settings s: Adjustments, margin: Double) -> ToneAnalysis {
    let r = samples(image, maxDimension: 300), gamma = max(0.1, s.inputGamma)
    let k = (s.slideContrast ?? RGB(r: 1, g: 1, b: 1)).values
    func linear(_ v: Double, _ c: Int) -> Double { pow(max(0, v), gamma * k[c]) }
    // Bare light through sprocket holes or past the film's edge, and round it, is no part of the
    // slide: left out of its white balance and levels, the crop kept as it is (until 0.22.9 a copy
    // cropped with its holes on took their light for the slide's white).
    let bare = Self.bareInAll(r)
    var light = [[Double](), [Double](), [Double]()]
    let marginX = margin > 0 ? max(1, Int(ceil(Double(r.width) * margin))) : 0
    let marginY = margin > 0 ? max(1, Int(ceil(Double(r.height) * margin))) : 0
    for y in marginY..<max(marginY + 1, r.height - marginY) {
      for x in marginX..<max(marginX + 1, r.width - marginX) {
        let p = r.pixel(x, y).values
        guard p.min()! < 0.995, !bare[y * r.width + x] else { continue }
        for c in 0..<3 { light[c].append(linear(p[c], c)) }
      }
    }
    // The grey picked, else on 自动 the gray pixels' (`GrayPixelNeutral.findOnSlide`): none found,
    // or not yet looked for, the slide as it is.
    let grey = s.balancingNeutral.map { g in (0..<3).map { max(1e-6, linear(g.values[$0], $0)) } }
    // Each channel's gain and black: by the grey, else, on a frame's old 自动, each stretched to
    // its own ends; with the ends, the darkest and lightest of the three.
    func balanced(grey: [Double]?, auto: Bool) -> (gain: [Double], balance: [Double], low: Double, high: Double) {
      var gain = [1.0, 1.0, 1.0], balance = [0.0, 0.0, 0.0]
      if let grey {
        let mean = grey.reduce(0, +) / 3
        gain = grey.map { mean / $0 }
      } else if auto, !light[0].isEmpty {
        for c in 0..<3 {
          let q = quantiles(light[c], [0.005, 0.995]), span = max(1e-4, q[1] - q[0])
          (gain[c], balance[c]) = (1 / span, -q[0] / span)
        }
      }
      var low = 0.0, high = 1.0
      if s.autoLevels, !light[0].isEmpty {
        let ends = (0..<3).map { c in quantiles(light[c].map { $0 * gain[c] + balance[c] }, [0.005, 0.995]) }
        low = ends.map { $0[0] }.min()!
        high = max(low + 0.01, ends.map { $0[1] }.max()!)
      }
      return (gain, balance, low, high)
    }
    var (gain, balance, low, high) = balanced(grey: grey, auto: s.slideStretches)
    // A grey picked or 原片 prints as light as 自动 (`analyze`): the ends that put how light each
    // sample is where 自动 puts it. Not with the ends left alone, where a slide shows as on a light
    // box, the bare lamp white.
    if s.autoLevels, s.balanceKeepsLightness, grey != nil || !s.slideStretches, !light[0].isEmpty {
      let auto = balanced(grey: nil, auto: true)
      let k = Self.lightWeights
      func lightness(_ gain: [Double], _ balance: [Double]) -> [Double] {
        (0..<light[0].count).map { i in (0..<3).map { k[$0] * (light[$0][i] * gain[$0] + balance[$0]) }.reduce(0, +) }
      }
      if let ends = Self.matched(lightness(gain, balance), to: lightness(auto.gain, auto.balance), low: auto.low, high: auto.high) {
        (low, high) = ends
      }
    }
    return ToneAnalysis(base: .one, balance: RGB(balance), low: low, high: high, gain: RGB(gain))
  }
  /// Where `image`'s tones lie against what a screen shows of them (`ToneRange`), as `negative`
  /// takes them into its ends: counted over every pixel, as grain and fine highlights are what
  /// reach furthest and a smaller copy averages them away (the brightest 0.1% of a sunlit frame
  /// read a stop lower at 300 pixels across than at 3000). The screen's black and white are found
  /// by sending a grey ramp over that scale through the frame's ends, midtone and curves.
  func toneRange(_ image: CGImage, settings given: Adjustments, profile: FilmProfile, analysis a: ToneAnalysis) -> ToneRange? {
    let s = given.isMonochrome ? given.colourless : given
    guard Kernels.negativeRange != nil, let ended = Kernels.negative else { return nil }
    let ci = CIImage(cgImage: image, options: [.colorSpace: NSNull()])
    guard let tones = converted(.range, ci, s, profile, a) else { return nil }
    // Counted on the GPU in `n` steps from `lo` to `lo + span`, past them in the end steps: each
    // channel, and each pixel's brightest and darkest channel; shares of the frame.
    let n = 2048, lo = -1.0, span = 4.0, width = span / Double(n)
    let onto = tones.applyingFilter("CIColorMatrix", parameters: [
      "inputRVector": CIVector(x: 1 / span, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: 1 / span, z: 0, w: 0),
      "inputBVector": CIVector(x: 0, y: 0, z: 1 / span, w: 0), "inputBiasVector": CIVector(x: -lo / span, y: -lo / span, z: -lo / span, w: 0),
    ])
    func counted(_ image: CIImage) -> [Float] {
      let counts = image.applyingFilter("CIAreaHistogram", parameters: [
        kCIInputExtentKey: CIVector(cgRect: image.extent), "inputCount": n, kCIInputScaleKey: 1,
      ])
      var out = [Float](repeating: 0, count: n * 4)
      out.withUnsafeMutableBytes {
        context.render(counts, toBitmap: $0.baseAddress!, rowBytes: n * 16, bounds: CGRect(x: 0, y: 0, width: n, height: 1), format: .RGBAf, colorSpace: nil)
      }
      return out
    }
    let each = counted(onto), tops = counted(onto.applyingFilter("CIMaximumComponent")), bottoms = counted(onto.applyingFilter("CIMinimumComponent"))
    let channels = (0..<3).map { c in (0..<n).map { Double(each[$0 * 4 + c]) } }
    let top = (0..<n).map { Double(tops[$0 * 4]) }, bottom = (0..<n).map { Double(bottoms[$0 * 4]) }
    func at(_ i: Int) -> Double { lo + (Double(i) + 0.5) * width }
    func step(_ q: Double) -> Int { min(n - 1, max(0, Int((q - lo) / width))) }
    func above(_ h: [Double], _ q: Double) -> Double { h[step(q)...].reduce(0, +) / max(1e-12, h.reduce(0, +)) }
    func below(_ h: [Double], _ q: Double) -> Double { h[...step(q)].reduce(0, +) / max(1e-12, h.reduce(0, +)) }
    func quantile(_ h: [Double], _ p: Double) -> Double {
      let want = h.reduce(0, +) * p
      var run = 0.0
      for (i, v) in h.enumerated() {
        run += v
        if run >= want { return at(i) }
      }
      return at(n - 1)
    }
    // The ramp from −1 to 3 on that scale, passed in 2 higher, as a positive is, and levelled from 2
    // to 3 with nothing else in front, so the kernel's ends are all that acts on it.
    let m = 1601, rampStep = span / Double(m - 1)
    let grey = (0..<m).flatMap { (i: Int) -> [Float] in let v = Float(lo + Double(i) * rampStep + 2); return [v, v, v, 1] }
    let line = CIImage(bitmapData: Data(bytes: grey, count: grey.count * 4), bytesPerRow: m * 16,
      size: CGSize(width: m, height: 1), format: .RGBAf, colorSpace: nil)
    var flat = Self.arguments(line, s, profile, a)
    // Straight through as a positive: no channel raised by a slope (a positive's light is, by a
    // slide's channel contrast, since it was given one).
    flat[2] = CIVector(x: 1, y: 1, z: 1)
    flat[4] = CIVector(x: 1, y: 1, z: 1)
    flat[5] = CIVector(x: 0, y: 0, z: 0)
    flat[6] = CIVector(x: 0, y: 1, z: 2, w: 3)
    flat[7] = CIVector(x: 0, y: 1, z: 1, w: 1)
    flat[8] = CIVector(x: 0, y: 0, z: 0, w: 1)
    flat[10] = 0.0
    flat[11] = CIVector(x: a.fade, y: a.fadeAtGrey, z: s.shadowTintAmount, w: 0)
    flat[14] = 1.0
    // A ramp has no detail of its own: the shoulder as it takes the light.
    flat.insert(line, at: 1)
    guard var shown = ended.apply(extent: line.extent, arguments: flat) else { return nil }
    if s.curves != nil || s.levels != nil { shown = applyCurves(s.curves, levels: s.levels, to: shown) }
    var screen = [Float](repeating: 0, count: m * 4)
    screen.withUnsafeMutableBytes {
      context.render(shown, toBitmap: $0.baseAddress!, rowBytes: m * 16, bounds: line.extent, format: .RGBAf, colorSpace: nil)
    }
    // A channel shows black up to the last step at 0 in 8 bits, white from the first at 255; the
    // band is where every channel still has gradation.
    let blackSteps = (0..<3).map { c in (0..<m).last { screen[$0 * 4 + c] < 0.5 / 255 } }
    let whiteSteps = (0..<3).map { c in (0..<m).first { screen[$0 * 4 + c] >= 254.5 / 255 } }
    let black = blackSteps.compactMap { $0 }.max().map { lo + Double($0) * rampStep }
    let white = whiteSteps.compactMap { $0 }.min().map { lo + Double($0) * rampStep }
    let stop = s.inputIsNegative
      ? log10(2.0) * s.contrast / max(a.high - a.low, 0.001) : nil
    // Shown from a little below the darkest 0.1% (the holder's black left to the first step) to a
    // little past the brightest 0.05%, the screen's ends and two stops past white.
    let from = max(-0.35, min(-0.1, (black ?? 0) - 0.05, quantile(bottom, 0.001) - 0.05))
    let to = min(lo + span, max(1.3, (white ?? 1) + 0.1, quantile(top, 0.9995) + 0.05, 1 + 2 * (stop ?? 0) + 0.05))
    let bins = 120
    var counts = [[Double]](repeating: [Double](repeating: 0, count: bins), count: 3)
    for c in 0..<3 {
      for i in 0..<n where channels[c][i] > 0 {
        counts[c][min(bins - 1, max(0, Int((at(i) - from) / (to - from) * Double(bins))))] += channels[c][i]
      }
    }
    return ToneRange(
      counts: counts, domain: from...to, black: black, white: white, stop: stop,
      pastWhite: above(top, 1 + width / 2), atWhite: white.map { above(top, $0) } ?? 0,
      atBlack: black.map { below(bottom, $0) } ?? 0, brightest: quantile(top, 0.999), darkest: quantile(bottom, 0.001))
  }
  /// The shares of `image`, a picture as shown, with a channel at white and with one at black: what
  /// comes after the ends included, as the colour smoothing, which can take a channel of a bright
  /// edge over white.
  func screenShares(_ image: CGImage) -> (white: Double, black: Double) {
    let ci = CIImage(cgImage: image, options: [.colorSpace: NSNull()])
    func counted(_ filter: String) -> [Float] {
      let counts = ci.applyingFilter(filter).applyingFilter("CIAreaHistogram", parameters: [
        kCIInputExtentKey: CIVector(cgRect: ci.extent), "inputCount": 256, kCIInputScaleKey: 1,
      ])
      var out = [Float](repeating: 0, count: 256 * 4)
      out.withUnsafeMutableBytes {
        context.render(counts, toBitmap: $0.baseAddress!, rowBytes: 256 * 16, bounds: CGRect(x: 0, y: 0, width: 256, height: 1), format: .RGBAf, colorSpace: nil)
      }
      return out
    }
    let tops = counted("CIMaximumComponent"), bottoms = counted("CIMinimumComponent")
    return (Double(tops[255 * 4]), Double(bottoms[0]))
  }
  /// 自动白色 / 黑色, as Lightroom's Shift and double click on them: the whites and blacks that put
  /// the frame's brightest 0.1% (its brightest channel) just at white and its darkest 0.1% (its
  /// darkest channel) just at black, as `Kernels.graded` moves them, after the highlights and
  /// shadows have moved theirs; −1 to 1, so a frame further out than they reach is brought as far
  /// as they go. `range` is the frame's tones on the print's straight line (`toneRange`).
  static func autoEnds(_ range: ToneRange, _ s: Adjustments) -> (whites: Double, blacks: Double) {
    func smooth(_ a: Double, _ b: Double, _ x: Double) -> Double { let t = min(1, max(0, (x - a) / (b - a))); return t * t * (3 - 2 * t) }
    let top = range.brightest + s.highlightsAmount * 0.15 * smooth(0.45, 0.85, range.brightest)
    let bottom = range.darkest + s.shadowsAmount * 0.12 * smooth(0, 0.25, range.darkest) * (1 - smooth(0.3, 0.65, range.darkest))
    // Each weighed, as the kernel weighs it, by the pixel's own value before anything moved it.
    let whites = (1 - top) / (0.15 * max(smooth(0.5, 1, range.brightest), 0.05))
    let blacks = -bottom / (0.15 * max(1 - smooth(0, 0.5, range.darkest), 0.05))
    return (min(1, max(-1, whites)), min(1, max(-1, blacks)))
  }
  /// `image` with what shows white red and what shows black blue (`Kernels.clipMark`), as it is
  /// encoded: for the single view's clipping (J), never exported.
  func markClipping(_ image: CGImage) -> CGImage {
    let ci = CIImage(cgImage: image, options: [.colorSpace: NSNull()])
    guard let marked = Kernels.clipMark?.apply(extent: ci.extent, arguments: [ci]),
      let cg = context.createCGImage(marked, from: ci.extent, format: .RGBA8, colorSpace: image.colorSpace ?? outputSpace)
    else { return image }
    return cg
  }
  /// `image` as shown, each channel counted in 256 steps from black to white, as shares of it.
  func screenCounts(_ image: CGImage) -> [[Double]] {
    let ci = CIImage(cgImage: image, options: [.colorSpace: NSNull()])
    let counts = ci.applyingFilter("CIAreaHistogram", parameters: [
      kCIInputExtentKey: CIVector(cgRect: ci.extent), "inputCount": 256, kCIInputScaleKey: 1,
    ])
    var out = [Float](repeating: 0, count: 256 * 4)
    out.withUnsafeMutableBytes {
      context.render(counts, toBitmap: $0.baseAddress!, rowBytes: 256 * 16, bounds: CGRect(x: 0, y: 0, width: 256, height: 1), format: .RGBAf, colorSpace: nil)
    }
    return (0..<3).map { c in (0..<256).map { Double(out[$0 * 4 + c]) } }
  }
  /// `image` turned clockwise on screen by `degrees` about its middle and cut to the box ③ keeps of
  /// it (`ImageGeometry.composed`: its composition, made to fit; else the largest rectangle of its
  /// own shape inside), so no corner is left empty; as ImageGeometry maps it. `composition` the
  /// whole turned box (`NormalRect.full`) is the picture as ③'s crop shows it to be cropped: turned,
  /// its corners outside it filled from its edges, for the canvas to cover.
  static func straightened(_ image: CIImage, degrees: Double, composition: NormalRect? = nil) -> CIImage {
    let e = image.extent, aspect = Double(e.width / max(1, e.height))
    let o: NormalRect
    if composition == .full {
      o = .full
    } else if let box = ImageGeometry.composed(composition, degrees: degrees, aspect: aspect) {
      o = box
    } else {
      return image
    }
    let c = CGPoint(x: e.midX, y: e.midY)
    // Core Image counts up: clockwise on screen is a negative angle here.
    let turn = CGAffineTransform(translationX: -c.x, y: -c.y)
      .concatenating(CGAffineTransform(rotationAngle: -CGFloat(degrees * .pi / 180)))
      .concatenating(CGAffineTransform(translationX: c.x, y: c.y))
    // The box from the top left, in Core Image's coordinates from the bottom left.
    let kept = CGRect(x: e.minX + CGFloat(o.x) * e.width, y: e.maxY - CGFloat(o.y + o.height) * e.height,
      width: CGFloat(o.width) * e.width, height: CGFloat(o.height) * e.height)
    // Whole pixels inside the kept rectangle, so no edge pixel is one stretched from beyond the frame.
    let inside = CGRect(
      x: kept.minX.rounded(.up), y: kept.minY.rounded(.up),
      width: kept.maxX.rounded(.down) - kept.minX.rounded(.up), height: kept.maxY.rounded(.down) - kept.minY.rounded(.up))
    return image.clampedToExtent().transformed(by: turn).cropped(to: inside)
  }
  func preview(_ image: CGImage, settings: Adjustments, profile: FilmProfile) throws -> CGImage {
    let ci = try output(image, settings: settings, profile: profile)
    guard
      let cg = context.createCGImage(ci, from: ci.extent, format: .RGBA8, colorSpace: outputSpace)
    else { throw DeskError.message("无法生成预览。") }
    return cg
  }
  /// `image` as the screen takes it, made off the main thread, on the GPU: in the window's colour
  /// space (`space`) and the byte order the window server keeps. In sRGB the picture was matched to
  /// the screen on the main thread as each one went up, by the CPU, some 8 ms a picture on a copy
  /// and twenty pictures a second while a slider is dragged. Nil without a space to match to.
  func screenReady(_ image: CGImage, space: CGColorSpace?) -> CGImage? {
    guard let space, let from = image.colorSpace, from != space else { return nil }
    let ci = CIImage(cgImage: image)
    return screenContext.createCGImage(ci, from: ci.extent, format: .BGRA8, colorSpace: space)
  }
  /// Colour-managed, as the window server matches pictures, for `screenReady`.
  private lazy var screenContext = CIContext(options: [.cacheIntermediates: false])
  func render(
    _ image: CGImage, settings: Adjustments, profile: FilmProfile, analysis: ToneAnalysis?,
    negative: Bool, sharpener: Sharpener? = nil
  ) -> CGImage? {
    guard let ci = shown(image, settings: settings, profile: profile, analysis: analysis, negative: negative, sharpener: sharpener) else { return nil }
    return context.createCGImage(ci, from: ci.extent, format: .RGBA8, colorSpace: outputSpace)
  }
  /// Only `region` (normalised to the picture as shown, top left at 0) of `image` rendered: Core
  /// Image works out no more of the frame than that, so a part of a 60-megapixel frame takes a
  /// fraction of the whole. With `across`, the picture as if `across` pixels wide, when that is
  /// fewer than its own: worked out from the frame's own pixels, then filtered down, for a screen
  /// that shows no more; `scale` says how far.
  /// `gains`: a camera's raw picture in ① shown in the white balance the table shows it in (日光),
  /// as `original` does.
  func render(
    _ image: CGImage, region: NormalRect, across: Double? = nil, settings: Adjustments, profile: FilmProfile, analysis: ToneAnalysis?,
    negative: Bool, gains: RGB? = nil
  ) -> (image: CGImage, region: NormalRect, scale: Double)? {
    guard var ci = shown(image, settings: settings, profile: profile, analysis: analysis, negative: negative, gains: gains) else { return nil }
    var scale = 1.0
    if let across, across < ci.extent.width * 0.999, across >= 1 {
      let whole = ci.extent
      scale = across / whole.width
      ci = ci.clampedToExtent()
        .applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: scale, kCIInputAspectRatioKey: 1.0])
        .cropped(to: CGRect(x: whole.minX * scale, y: whole.minY * scale, width: (whole.width * scale).rounded(.down), height: (whole.height * scale).rounded(.down)))
    }
    let e = ci.extent
    let r = CGRect(x: region.x * e.width, y: (1 - region.y - region.height) * e.height, width: region.width * e.width, height: region.height * e.height)
      .integral.intersection(e)
    guard r.width >= 1, r.height >= 1, let cg = context.createCGImage(ci, from: r, format: .RGBA8, colorSpace: outputSpace) else { return nil }
    return (cg, NormalRect(x: r.minX / e.width, y: 1 - r.maxY / e.height, width: r.width / e.width, height: r.height / e.height), scale)
  }
  /// How light the film base shows in a negative, encoded for the screen: a light grey, as on a
  /// light box, with bare light past the film lighter still.
  static let shownBase = 0.8
  /// A negative for the screen. Each channel divided by the film base (picked, the roll's, or the
  /// frame's edges'): the base shows a neutral grey, `shownBase`, neither the mask's orange nor a
  /// copy light's green, and what is left is what the layers made, which also shows whether a pick
  /// was on the base. The values are the file's own, read without colour management. A linear file
  /// (`gamma` 1: the V850's 48-bit scans, the camera's raw files) is its light, encoded here as
  /// sRGB: shown as if it already were, it came out nearly black, its base at 0.1–0.3, and wherever
  /// the view took no colour space from the file (the single frame, so 取片基) it did. A file
  /// encoded for the screen is shown as it is. A power-law encoding keeps neutral neutral. With no
  /// base, the file as it is, encoded if it is linear.
  static func baseNeutral(_ ci: CIImage, base: RGB?, gamma: Double) -> CIImage {
    var out = ci
    let linear = abs(gamma - 1) < 1e-6
    if let b = base, b.values.allSatisfy({ $0 > 1e-4 }) {
      let k = linear ? srgbDecoded(shownBase) : shownBase
      out = out.applyingFilter("CIColorMatrix", parameters: [
        "inputRVector": CIVector(x: k / b.r, y: 0, z: 0, w: 0),
        "inputGVector": CIVector(x: 0, y: k / b.g, z: 0, w: 0),
        "inputBVector": CIVector(x: 0, y: 0, z: k / b.b, w: 0),
      ])
    }
    return linear ? out.applyingFilter("CILinearToSRGBToneCurve") : out
  }
  /// The light an sRGB-encoded value stands for.
  static func srgbDecoded(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
  /// A negative as the light table shows it, as it lies: its base a neutral grey (`baseNeutral`).
  func neutralNegative(_ image: CGImage, settings: Adjustments) -> CGImage {
    let ci = Self.baseNeutral(CIImage(cgImage: image, options: [.colorSpace: NSNull()]), base: settings.base ?? settings.rollBase,
      gamma: settings.inputGamma)
    // A linear file comes out encoded as sRGB; one encoded for the screen keeps its own space.
    let space = abs(settings.inputGamma - 1) < 1e-6 ? outputSpace : image.colorSpace ?? outputSpace
    return context.createCGImage(ci, from: ci.extent, format: .RGBA8, colorSpace: space) ?? image
  }
  /// The picture as shown, positive or negative, straightened, turned and mirrored, from the origin.
  private func shown(
    _ image: CGImage, settings: Adjustments, profile: FilmProfile, analysis: ToneAnalysis?,
    negative: Bool, sharpener: Sharpener? = nil, gains: RGB? = nil
  ) -> CIImage? {
    var ci: CIImage
    if negative {
      var raw = CIImage(cgImage: image, options: [.colorSpace: NSNull()])
      if settings.isMonochrome { raw = Self.monochrome(raw) }
      // The raw picture's white balance, as `original` takes it, before it is encoded for the screen.
      if let g = gains {
        raw = raw.applyingFilter("CIColorMatrix", parameters: [
          "inputRVector": CIVector(x: g.r, y: 0, z: 0, w: 0),
          "inputGVector": CIVector(x: 0, y: g.g, z: 0, w: 0),
          "inputBVector": CIVector(x: 0, y: 0, z: g.b, w: 0),
        ])
      }
      ci = Self.baseNeutral(raw, base: analysis?.base ?? settings.base ?? settings.rollBase, gamma: settings.inputGamma)
      ci = Self.straightened(ci, degrees: settings.angle ?? 0, composition: settings.composition)
      ci = ci.oriented(forExifOrientation: [1, 6, 3, 8][((settings.rotation % 4) + 4) % 4])
      if settings.flipHorizontal == true {
        ci = ci.transformed(by: CGAffineTransform(scaleX: -1, y: 1))
      }
    } else {
      guard
        let output = try? output(
          image, settings: settings, profile: profile, analysis: analysis, sharpener: sharpener)
      else { return nil }
      ci = output
    }
    return ci.transformed(by: CGAffineTransform(translationX: -ci.extent.minX, y: -ci.extent.minY))
  }
  /// `analysis`: the picture measured as the window measured it, on its preview-size copy; nil,
  /// measured here on all its pixels.
  func export(
    _ image: CGImage, settings: Adjustments, profile: FilmProfile, url: URL, format: ExportFormat,
    dpi: Int, quality: Double = 0.97, sharpener: Sharpener? = nil, colorSpace: ExportColorSpace = .sRGB,
    metadata: ExportMetadata? = nil, analysis: ToneAnalysis? = nil, longEdge: Int = 0
  ) throws {
    let wide = colorSpace != .sRGB
    var ci = try output(image, settings: settings, profile: profile, analysis: analysis, sharpener: sharpener, extendedRange: wide)
    // Made smaller to `longEdge` (never larger), after it is printed and sharpened at its own size.
    let k = Self.exportScale(ci.extent.size, longEdge: longEdge)
    var dpi = dpi
    if k < 1 {
      // From its edges outward, and cut to the whole pixels inside: a size that is not whole (9504
      // to 2048 is 1365.3 high) left a last row a third covered, written dark.
      let e = ci.extent
      ci = ci.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY)).clampedToExtent()
        .applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: k, kCIInputAspectRatioKey: 1])
        .cropped(to: CGRect(x: 0, y: 0, width: (e.width * CGFloat(k)).rounded(.down), height: (e.height * CGFloat(k)).rounded(.down)))
      dpi = max(1, Int((Double(dpi) * k).rounded()))
    }
    let cg: CGImage?
    if wide {
      // Rendered unclipped as extended sRGB, then converted by ColorSync into the wider space.
      cg = wideImage(ci, to: colorSpace.space, bitsPerComponent: format.sixteenBit ? 16 : 8)
    } else {
      cg = opaqueImage(ci, sixteenBit: format.sixteenBit, colorSpace: outputSpace)
    }
    guard let cg else { throw DeskError.message("无法创建导出文件。") }
    try write(cg, to: url, format: format, dpi: dpi, quality: quality, metadata: metadata)
  }
  /// How much a picture of `size` is made smaller for its long edge to be `longEdge` (0: as it is).
  static func exportScale(_ size: CGSize, longEdge: Int) -> Double {
    let long = Double(max(size.width, size.height))
    return longEdge > 0 && long > Double(longEdge) ? Double(longEdge) / long : 1
  }
  /// `image` in `space`, with colours outside it clipped there rather than before; without alpha.
  func converted(_ image: CGImage, to space: CGColorSpace, bitsPerComponent: Int) -> CGImage? {
    guard
      let ctx = CGContext(
        data: nil, width: image.width, height: image.height, bitsPerComponent: bitsPerComponent, bytesPerRow: 0,
        space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    else { return nil }
    ctx.interpolationQuality = .none
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    return ctx.makeImage()
  }
  /// `image` turned `turns` quarter turns clockwise and then mirrored left to right, as a frame's
  /// rotation and mirror show it; its pixels copied as they are.
  func turned(_ image: CGImage, quarterTurns turns: Int, mirrored: Bool = false) -> CGImage? {
    let t = ((turns % 4) + 4) % 4
    guard t != 0 || mirrored else { return image }
    let w = image.width, h = image.height
    let size = t == 2 || t == 0 ? (w, h) : (h, w)
    let space = image.colorSpace.flatMap { $0.supportsOutput ? $0 : nil } ?? outputSpace
    guard
      let ctx = CGContext(
        data: nil, width: size.0, height: size.1, bitsPerComponent: image.bitsPerComponent > 8 ? 16 : 8, bytesPerRow: 0,
        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return nil }
    // The transform concatenated last applies first: the turn, then the mirror.
    if mirrored { ctx.concatenate(CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: CGFloat(size.0), ty: 0)) }
    // In the context's upward y: a clockwise turn on screen takes (u, v) to (v, w - u).
    switch t {
    case 0: break
    case 1: ctx.concatenate(CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: CGFloat(w)))
    case 2: ctx.concatenate(CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: CGFloat(w), ty: CGFloat(h)))
    default: ctx.concatenate(CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: CGFloat(h), ty: 0))
    }
    ctx.interpolationQuality = .none
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    return ctx.makeImage()
  }
  /// `ci` rendered straight into a bitmap whose fourth channel is padding, so the file has no
  /// alpha and the picture is not drawn again to drop it (`opaque`): for a 61-megapixel frame that
  /// was a second 490 MB copy and about half a second. The values are the same.
  func opaqueImage(_ ci: CIImage, sixteenBit: Bool, colorSpace: CGColorSpace) -> CGImage? {
    let extent = ci.extent.integral
    let w = Int(extent.width), h = Int(extent.height)
    guard w > 0, h > 0, let data = NSMutableData(length: w * h * (sixteenBit ? 8 : 4)) else { return nil }
    let rowBytes = w * (sixteenBit ? 8 : 4)
    renderInBands(ci, into: data.mutableBytes, rowBytes: rowBytes, extent: extent, format: sixteenBit ? .RGBA16 : .RGBA8, colorSpace: colorSpace)
    guard let provider = CGDataProvider(data: data) else { return nil }
    let info = CGImageAlphaInfo.noneSkipLast.rawValue | (sixteenBit ? CGBitmapInfo.byteOrder16Little.rawValue : 0)
    return CGImage(
      width: w, height: h, bitsPerComponent: sixteenBit ? 16 : 8, bitsPerPixel: sixteenBit ? 64 : 32, bytesPerRow: rowBytes,
      space: colorSpace, bitmapInfo: CGBitmapInfo(rawValue: info), provider: provider, decode: nil, shouldInterpolate: false,
      intent: .defaultIntent)
  }
  /// Rows rendered at a time into one bitmap: Core Image's working buffers are then a band's,
  /// not the whole frame's, which for a 35-megapixel copy came to more than a gigabyte.
  static let renderBand = 768
  /// `ci` over `extent` rendered a band of rows at a time into `data` (its first row the top).
  func renderInBands(_ ci: CIImage, into data: UnsafeMutableRawPointer, rowBytes: Int, extent: CGRect, format: CIFormat, colorSpace: CGColorSpace?) {
    let h = Int(extent.height)
    var top = 0
    while top < h {
      let rows = min(Self.renderBand, h - top)
      let bounds = CGRect(x: extent.minX, y: extent.maxY - CGFloat(top + rows), width: extent.width, height: CGFloat(rows))
      autoreleasepool {
        context.render(ci, toBitmap: data.advanced(by: top * rowBytes), rowBytes: rowBytes, bounds: bounds, format: format, colorSpace: colorSpace)
      }
      top += rows
    }
  }
  /// `ci` as a 16-bit RGBA picture (alpha premultiplied, as Core Image writes it), rendered in bands.
  func image16(_ ci: CIImage, extent: CGRect, colorSpace: CGColorSpace) -> CGImage? {
    let w = Int(extent.width), h = Int(extent.height), rowBytes = w * 8
    guard w > 0, h > 0, let data = NSMutableData(length: rowBytes * h) else { return nil }
    renderInBands(ci, into: data.mutableBytes, rowBytes: rowBytes, extent: extent, format: .RGBA16, colorSpace: colorSpace)
    guard let provider = CGDataProvider(data: data) else { return nil }
    return CGImage(
      width: w, height: h, bitsPerComponent: 16, bitsPerPixel: 64, bytesPerRow: rowBytes, space: colorSpace,
      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue),
      provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
  }
  /// `ci` into a wider colour space, unclipped until there: a band at a time rendered as extended
  /// sRGB floats and drawn into the picture in `space` by ColorSync, rather than the whole frame in
  /// floats first (a gigabyte for 61 megapixels) and then converted. The drawing converts on one
  /// core and was most of an export's time (1.5 of 4 s for 46 megapixels in P3), so the bands are
  /// rendered and drawn on `wideWorkers` cores at once, each into its own rows of the picture: the
  /// same conversion, pixel for pixel, as one drawing of the whole.
  func wideImage(_ ci: CIImage, to space: CGColorSpace, bitsPerComponent: Int) -> CGImage? {
    let extent = ci.extent.integral
    let w = Int(extent.width), h = Int(extent.height)
    let sixteen = bitsPerComponent == 16
    let rowBytes = w * (sixteen ? 8 : 4)
    let info = CGImageAlphaInfo.noneSkipLast.rawValue | (sixteen ? CGBitmapInfo.byteOrder16Little.rawValue : 0)
    guard w > 0, h > 0, bitsPerComponent == 8 || sixteen, let data = NSMutableData(length: rowBytes * h),
      let extended = CGColorSpace(name: CGColorSpace.extendedSRGB)
    else { return nil }
    let base = data.mutableBytes
    // Smaller bands than a plain render's, so the floats of all those under way at once come to
    // about one of those.
    let band = Self.wideBand, bands = (h + band - 1) / band
    let workers = min(Self.wideWorkers, bands)
    let missed = BandMisses()
    DispatchQueue.concurrentPerform(iterations: workers) { worker in
      var b = worker
      while b < bands {
        let top = b * band, rows = min(band, h - top)
        let bounds = CGRect(x: extent.minX, y: extent.maxY - CGFloat(top + rows), width: extent.width, height: CGFloat(rows))
        autoreleasepool {
          guard let floats = context.createCGImage(ci, from: bounds, format: .RGBAf, colorSpace: extended),
            let rowsContext = CGContext(
              data: base.advanced(by: top * rowBytes), width: w, height: rows, bitsPerComponent: bitsPerComponent,
              bytesPerRow: rowBytes, space: space, bitmapInfo: info)
          else { missed.add(); return }
          rowsContext.interpolationQuality = .none
          // A bitmap's first row is its top: this band's rows are the picture's from `top` down.
          rowsContext.draw(floats, in: CGRect(x: 0, y: 0, width: w, height: rows))
        }
        b += workers
      }
    }
    guard missed.count == 0, let provider = CGDataProvider(data: data) else { return nil }
    return CGImage(
      width: w, height: h, bitsPerComponent: bitsPerComponent, bitsPerPixel: bitsPerComponent * 4, bytesPerRow: rowBytes,
      space: space, bitmapInfo: CGBitmapInfo(rawValue: info), provider: provider, decode: nil, shouldInterpolate: false,
      intent: .defaultIntent)
  }
  /// The rows of each band of a wide export, and how many bands are converted at once: on an M4's
  /// ten cores, 46 megapixels took 1.10 s on one, 0.43 on four, 0.36 on six and 0.33 on eight.
  static let wideBand = 256
  static let wideWorkers = max(1, min(6, ProcessInfo.processInfo.activeProcessorCount - 2))
  /// Bands of a wide export that could not be made, counted from the cores making them.
  private final class BandMisses {
    private let lock = NSLock()
    private var n = 0
    func add() { lock.withLock { n += 1 } }
    var count: Int { lock.withLock { n } }
  }
  /// `image` without its alpha channel, the values unchanged. Rendered images are opaque, so the
  /// channel only made TIFF and PNG files a third larger, and some apps took them as transparent.
  func opaque(_ image: CGImage) -> CGImage {
    switch image.alphaInfo {
    case .none, .noneSkipLast, .noneSkipFirst: return image
    default: break
    }
    guard let space = image.colorSpace, space.model == .rgb,
      let opaque = converted(image, to: space, bitsPerComponent: image.bitsPerComponent > 8 ? 16 : 8)
    else { return image }
    return opaque
  }
  func write(
    _ image: CGImage, to url: URL, format: ExportFormat, dpi: Int, quality: Double = 0.97,
    metadata: ExportMetadata? = nil
  ) throws {
    guard
      let dest = CGImageDestinationCreateWithURL(
        url as CFURL, format.type.identifier as CFString, 1, nil)
    else { throw DeskError.message("无法创建导出文件。") }
    var properties: [CFString: Any] = [
      kCGImagePropertyDPIWidth: dpi, kCGImagePropertyDPIHeight: dpi,
      kCGImageDestinationLossyCompressionQuality: quality,
    ]
    if let metadata { properties.merge(metadata.properties) { _, new in new } }
    // LZW roughly halves an 8-bit TIFF; a 16-bit scan only grows with it (a 2400 dpi 35 mm frame
    // 53.5 MB against 44.7 MB), so like the originals it is left uncompressed.
    var tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
    tiff[kCGImagePropertyTIFFCompression] = format == .tiff ? 1 : 5
    properties[kCGImagePropertyTIFFDictionary] = tiff
    // Written as RGB: ImageIO stores an image with a skipped alpha as three samples per pixel.
    CGImageDestinationAddImage(dest, opaque(image), properties as CFDictionary)
    guard CGImageDestinationFinalize(dest) else { throw DeskError.message("图像写入失败。") }
  }
  /// The overview as a contact print: every frame positive with its own settings, kept in scan
  /// orientation so it stays under its frame box, on the overview inverted with the first frame's
  /// base and settings. Unexposed film base prints black and the holder prints as white paper.
  func contactPrint(_ overview: CGImage, frames: [FilmFrame], profile: FilmProfile) -> CGImage? {
    // The light table shows the film as it lies: upright, and not straightened.
    func upright(_ s: Adjustments) -> Adjustments {
      var s = s
      s.rotation = 0
      s.flipHorizontal = nil
      s.angle = nil
      return s
    }
    guard let first = frames.first, let firstCrop = try? crop(overview, rect: first.rect) else {
      return nil
    }
    let s0 = upright(first.adjustments)
    let analysis = analyze(firstCrop, settings: s0, profile: profile)
    let w = overview.width, h = overview.height
    guard let paper = try? output(overview, settings: s0, profile: profile, analysis: analysis),
      let background = context.createCGImage(paper, from: paper.extent, format: .RGBA8, colorSpace: outputSpace),
      let ctx = CGContext(
        data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: outputSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return nil }
    ctx.draw(background, in: CGRect(x: 0, y: 0, width: w, height: h))
    for f in frames {
      guard let frameCrop = try? crop(overview, rect: f.rect),
        let positive = try? preview(frameCrop, settings: upright(f.adjustments), profile: profile)
      else { continue }
      let r = f.rect.pixels(CGSize(width: w, height: h))
      ctx.draw(positive, in: CGRect(x: r.minX, y: CGFloat(h) - r.maxY, width: r.width, height: r.height))
    }
    return ctx.makeImage()
  }
  func savePNG(_ image: CGImage, to url: URL) throws {
    guard
      let dest = CGImageDestinationCreateWithURL(
        url as CFURL, UTType.png.identifier as CFString, 1, nil)
    else { throw DeskError.message("不能保存预览。") }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else { throw DeskError.message("不能保存预览。") }
  }
  /// Uncompressed, like the scans in Originals.
  func saveTIFF(_ image: CGImage, to url: URL, dpi: Int) throws {
    guard
      let dest = CGImageDestinationCreateWithURL(
        url as CFURL, UTType.tiff.identifier as CFString, 1, nil)
    else { throw DeskError.message("不能保存预览。") }
    let properties: [CFString: Any] = [
      kCGImagePropertyDPIWidth: dpi, kCGImagePropertyDPIHeight: dpi,
      kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFCompression: 1],
    ]
    CGImageDestinationAddImage(dest, image, properties as CFDictionary)
    guard CGImageDestinationFinalize(dest) else { throw DeskError.message("不能保存预览。") }
  }
  /// The whole file decoded into memory now, not again on every draw or crop.
  func loadDecoded(_ url: URL) throws -> CGImage {
    let image = try load(url)
    guard let data = image.dataProvider?.data, let provider = CGDataProvider(data: data),
      let space = image.colorSpace,
      let decoded = CGImage(
        width: image.width, height: image.height, bitsPerComponent: image.bitsPerComponent,
        bitsPerPixel: image.bitsPerPixel, bytesPerRow: image.bytesPerRow, space: space,
        bitmapInfo: image.bitmapInfo, provider: provider, decode: nil, shouldInterpolate: false,
        intent: .defaultIntent)
    else { throw DeskError.message("无法读取图像：\(url.lastPathComponent)") }
    return decoded
  }
  /// `image` no larger than `maxDimension`, Lanczos-filtered, in its own depth and colour space.
  /// `image`, a picture as a frame facing `from` shows it, as the frame facing `to` shows it: the
  /// quarter turns and the mirror are the last the pipeline gives a picture (`output`, `original`),
  /// so the one turned is the same picture turned, pixel for pixel. Nil where it cannot be made.
  func refaced(_ image: CGImage, from: Facing, to: Facing) -> CGImage? {
    guard from != to else { return image }
    let exif: [Int32] = [1, 6, 3, 8]
    var ci = CIImage(cgImage: image, options: [.colorSpace: NSNull()])
    // Back to as it was read: the mirror off, then the turn undone.
    if from.mirrored { ci = ci.transformed(by: CGAffineTransform(scaleX: -1, y: 1)) }
    ci = ci.oriented(forExifOrientation: exif[(4 - from.rotation) % 4])
    // Then as it is to be shown.
    ci = ci.oriented(forExifOrientation: exif[to.rotation])
    if to.mirrored { ci = ci.transformed(by: CGAffineTransform(scaleX: -1, y: 1)) }
    ci = ci.transformed(by: CGAffineTransform(translationX: -ci.extent.minX, y: -ci.extent.minY))
    return context.createCGImage(
      ci, from: ci.extent, format: image.bitsPerComponent > 8 ? .RGBA16 : .RGBA8, colorSpace: image.colorSpace ?? outputSpace)
  }
  func scaled(_ image: CGImage, maxDimension: Int) -> CGImage {
    let scale = Double(maxDimension) / Double(max(image.width, image.height))
    guard scale < 1, let filter = CIFilter(name: "CILanczosScaleTransform") else { return image }
    filter.setValue(CIImage(cgImage: image, options: [.colorSpace: NSNull()]), forKey: kCIInputImageKey)
    filter.setValue(scale, forKey: kCIInputScaleKey)
    filter.setValue(1.0, forKey: kCIInputAspectRatioKey)
    let size = CGRect(
      x: 0, y: 0, width: max(1, (Double(image.width) * scale).rounded()),
      height: max(1, (Double(image.height) * scale).rounded()))
    guard let output = filter.outputImage,
      let result = context.createCGImage(
        output, from: size, format: image.bitsPerComponent > 8 ? .RGBA16 : .RGBA8,
        colorSpace: image.colorSpace ?? outputSpace)
    else { return image }
    return result
  }
}

/// What an export says about itself, for Lightroom, Photos and Finder: the film, the frame, the
/// scanner and when it was scanned. The picture's own capture date is not known, so it is not set.
struct ExportMetadata {
  var title: String
  var description: String
  var keywords: [String]
  /// Nil for imported files: the app does not know what scanned them.
  var scanner: (make: String, model: String)?
  var scanned: Date?
  var software: String
  /// Who made the picture, and its copyright notice; nil or blank, none written.
  var artist: String? = nil
  var copyright: String? = nil
  var properties: [CFString: Any] {
    let artist = artist?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    let copyright = copyright?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyy:MM:dd HH:mm:ss"
    let date = scanned.map { f.string(from: $0) }
    var tiff: [CFString: Any] = [
      kCGImagePropertyTIFFSoftware: software, kCGImagePropertyTIFFImageDescription: description,
    ]
    if let scanner { (tiff[kCGImagePropertyTIFFMake], tiff[kCGImagePropertyTIFFModel]) = (scanner.make, scanner.model) }
    if let date { tiff[kCGImagePropertyTIFFDateTime] = date }
    if let artist { tiff[kCGImagePropertyTIFFArtist] = artist }
    if let copyright { tiff[kCGImagePropertyTIFFCopyright] = copyright }
    var exif: [CFString: Any] = [kCGImagePropertyExifUserComment: description]
    if let date { exif[kCGImagePropertyExifDateTimeDigitized] = date }
    var iptc: [CFString: Any] = [
      kCGImagePropertyIPTCObjectName: title, kCGImagePropertyIPTCCaptionAbstract: description,
      kCGImagePropertyIPTCKeywords: keywords, kCGImagePropertyIPTCOriginatingProgram: "Film Through",
      kCGImagePropertyIPTCProgramVersion: software.replacingOccurrences(of: "Film Through ", with: ""),
      kCGImagePropertyIPTCSource: scanner.map { "\($0.make) \($0.model)" } ?? "Film Through",
    ]
    var png: [CFString: Any] = [
      kCGImagePropertyPNGTitle: title, kCGImagePropertyPNGDescription: description,
      kCGImagePropertyPNGSoftware: software,
    ]
    if let artist { (iptc[kCGImagePropertyIPTCByline], png[kCGImagePropertyPNGAuthor]) = ([artist], artist) }
    if let copyright { (iptc[kCGImagePropertyIPTCCopyrightNotice], png[kCGImagePropertyPNGCopyright]) = (copyright, copyright) }
    return [
      kCGImagePropertyTIFFDictionary: tiff, kCGImagePropertyExifDictionary: exif,
      kCGImagePropertyIPTCDictionary: iptc, kCGImagePropertyPNGDictionary: png,
    ]
  }
}

/// The overview file at full resolution and scaled copies, decoded once and shared by the render
/// queues: a 600 dpi preview takes about half a second to decode, too slow for every refresh.
final class OverviewCache {
  private let lock = NSLock()
  /// The previews read, the one used last first: two, for a roll of several holder loads whose
  /// frames are converted across two of them (a 600 dpi preview of a holder is some 200 MB).
  private var kept = [(url: URL, full: CGImage, scaled: [Int: CGImage])]()
  static let size = 2
  /// A preview just scanned, already in memory.
  func keep(_ image: CGImage, for url: URL) {
    lock.lock()
    defer { lock.unlock() }
    kept.removeAll { $0.url == url }
    kept.insert((url, image, [:]), at: 0)
    if kept.count > Self.size { kept.removeLast(kept.count - Self.size) }
  }
  /// All but the newest `count` let go (`AppModel.relieveMemory`).
  func trim(to count: Int) {
    lock.lock()
    defer { lock.unlock() }
    if kept.count > count { kept.removeLast(kept.count - count) }
  }
  func image(_ url: URL, maxDimension: Int? = nil) throws -> CGImage {
    lock.lock()
    defer { lock.unlock() }
    var entry: (url: URL, full: CGImage, scaled: [Int: CGImage])
    if let i = kept.firstIndex(where: { $0.url == url }) {
      entry = kept.remove(at: i)
    } else {
      entry = (url, try ImagePipeline.shared.loadDecoded(url), [:])
    }
    defer {
      kept.insert(entry, at: 0)
      if kept.count > Self.size { kept.removeLast(kept.count - Self.size) }
    }
    let image = entry.full
    guard let maxDimension, maxDimension < max(image.width, image.height) else { return image }
    if let copy = entry.scaled[maxDimension] { return copy }
    let copy = ImagePipeline.shared.scaled(image, maxDimension: maxDimension)
    entry.scaled[maxDimension] = copy
    return copy
  }
}

/// Small copies of the big files frames are read from (a 61-megapixel copy shot is a 370 MB TIFF, a
/// V850 scan more), kept in the app's caches: everything but an export reads a frame at 3000 pixels
/// or less, and reading one from its 370 MB file took 1.8 s, twice a frame as a roll opened (its
/// estimates, then its positives). The copy is the file read at `side` pixels, as `load` read it,
/// kept losslessly in 16 bits, about 36 MB; read at `side` it gives the very same pixels, smaller it
/// is made smaller by ImageIO, as the file itself would be. Each is named by its file's path, size
/// and date, so a file changed is read again; the least recently read go past `budget`.
enum Proxies {
  static let side = 3000
  /// Files smaller than this read fast enough as they are.
  static var from = 96 << 20
  static let budget = 4 << 30
  static var root = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("local.epscan.mac").appendingPathComponent("Proxies")
  private static let lock = NSLock()
  /// One lock a file, so that two queues reading it at once make its copy once.
  nonisolated(unsafe) private static var making = [String: NSLock]()
  /// Where `url`'s copy is kept, or nil for a file too small to need one.
  static func place(of url: URL) -> URL? {
    guard let a = try? FileManager.default.attributesOfItem(atPath: url.path),
      let size = (a[.size] as? NSNumber)?.intValue, size >= from, let date = a[.modificationDate] as? Date
    else { return nil }
    let key = "\(url.standardizedFileURL.path)|\(size)|\(Int(date.timeIntervalSince1970 * 1000))"
    let digest = SHA256.hash(data: Data(key.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    return root.appendingPathComponent(digest + ".tif")
  }
  /// `url` no larger than `maxDimension`, from its copy, made with `reading` if there is none yet;
  /// nil for a file that needs none, or when the copy cannot be made.
  static func image(of url: URL, maxDimension: Int, reading: (URL, Int?) throws -> CGImage) -> CGImage? {
    guard let copy = place(of: url) else { return nil }
    if let image = read(copy, maxDimension: maxDimension) { return image }
    lock.lock()
    let mine = making[copy.path] ?? NSLock()
    making[copy.path] = mine
    lock.unlock()
    mine.lock()
    defer { mine.unlock() }
    if let image = read(copy, maxDimension: maxDimension) { return image }
    guard let whole = try? reading(url, side) else { return nil }
    do {
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      let partial = root.appendingPathComponent(UUID().uuidString + ".part")
      guard let out = CGImageDestinationCreateWithURL(partial as CFURL, UTType.tiff.identifier as CFString, 1, nil) else { return nil }
      CGImageDestinationAddImage(out, whole, [kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFCompression: 1]] as CFDictionary)
      guard CGImageDestinationFinalize(out) else { return nil }
      _ = try? FileManager.default.removeItem(at: copy)
      try FileManager.default.moveItem(at: partial, to: copy)
    } catch { return maxDimension >= side ? whole : nil }
    DispatchQueue.global(qos: .utility).async { trim() }
    return read(copy, maxDimension: maxDimension)
  }
  /// The copy at `url`, at its own size or made smaller; its date set to now, as read last.
  private static func read(_ url: URL, maxDimension: Int) -> CGImage? {
    guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
      let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
      let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int
    else { return nil }
    let image: CGImage?
    if maxDimension >= max(w, h) {
      image = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    } else {
      let opts: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceThumbnailMaxPixelSize: maxDimension,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceShouldCacheImmediately: true,
      ]
      image = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }
    if image != nil { try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path) }
    return image
  }
  /// The copies past `budget` removed, the least recently read first.
  static func trim() {
    let files = FileManager.default
    guard let names = try? files.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]) else { return }
    let all = names.compactMap { u -> (url: URL, date: Date, size: Int)? in
      guard let v = try? u.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]), let d = v.contentModificationDate else { return nil }
      return (u, d, v.fileSize ?? 0)
    }.sorted { $0.date > $1.date }
    var total = 0
    for f in all {
      total += f.size
      // A copy half written by another queue is left to it, unless a day old.
      if f.url.pathExtension == "part" { if f.date < Date().addingTimeInterval(-86400) { try? files.removeItem(at: f.url) }; continue }
      if total > budget { try? files.removeItem(at: f.url) }
    }
  }
}

private extension String {
  var nilIfEmpty: String? { isEmpty ? nil : self }
}
