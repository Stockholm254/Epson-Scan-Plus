import CoreGraphics
import Foundation

struct RGB: Codable, Equatable {
  var r: Double
  var g: Double
  var b: Double
  static let one = RGB(r: 1, g: 1, b: 1)
  static let zero = RGB(r: 0, g: 0, b: 0)
  var values: [Double] { [r, g, b] }
  init(r: Double, g: Double, b: Double) {
    self.r = r
    self.g = g
    self.b = b
  }
  init(_ v: [Double]) { self.init(r: v[0], g: v[1], b: v[2]) }
}

/// How a copy stand's light falls off across the frame, light by light: each of its red, green and
/// blue lights alone on a blank frame, the crosstalk taken out, as a coarse grid over the picture
/// normalised to its brightest cell. Dividing a picture read with the same crosstalk out by it
/// lights every part of the frame as its brightest was.
struct FlatField: Codable, Equatable {
  var width: Int
  var height: Int
  /// Row by row from the top left, the red, green and blue light's share in each cell.
  var values: [Float]
  /// The share at `p` (normalised to the picture, from the top left), between the cells' centres.
  func value(at p: CGPoint) -> RGB {
    let x = min(max(p.x * Double(width) - 0.5, 0), Double(width - 1)), y = min(max(p.y * Double(height) - 0.5, 0), Double(height - 1))
    let x0 = Int(x), y0 = Int(y), x1 = min(x0 + 1, width - 1), y1 = min(y0 + 1, height - 1)
    let fx = x - Double(x0), fy = y - Double(y0)
    func at(_ cx: Int, _ cy: Int, _ c: Int) -> Double { Double(values[(cy * width + cx) * 3 + c]) }
    return RGB((0..<3).map { c in
      (at(x0, y0, c) * (1 - fx) + at(x1, y0, c) * fx) * (1 - fy) + (at(x0, y1, c) * (1 - fx) + at(x1, y1, c) * fx) * fy
    })
  }
  /// Each light's weakest cell against its brightest: how far it falls off across the frame.
  var falloff: RGB {
    RGB((0..<3).map { c in Double(stride(from: c, to: values.count, by: 3).map { values[$0] }.min() ?? 1) })
  }
  /// A reading at `p` lit as `from` lit it (nil: as read), put as `to` lights it instead.
  static func moved(_ v: RGB, at p: CGPoint, from: FlatField?, to: FlatField?) -> RGB {
    guard from != to else { return v }
    let back = from.map { f in RGB((0..<3).map { v.values[$0] * f.value(at: p).values[$0] }) } ?? v
    return to.map { f in RGB((0..<3).map { back.values[$0] / max(0.05, f.value(at: p).values[$0]) }) } ?? back
  }
}

/// A flat field made from a blank frame: no film, shot with the copies' macro lens, aperture,
/// magnification and light, so how it falls off across the picture is the lens's vignetting and the
/// light's unevenness together, each channel's own. It keeps the blank's own readings, cell by cell,
/// and gives the field for a picture read either way (`variant`), with the crosstalk out or as the
/// sensor read it, so the grid never changes under its id. Several make a library; a roll keeps a
/// copy of each its frames use.
struct FlatProfile: Codable, Identifiable, Equatable {
  var id: String
  var name: String
  /// When the blank was taken (its file's capture time), else when it was measured.
  var date: Date
  /// Where it was measured: the roll, the frame and the original file, as words.
  var source: String
  /// The blank frame, in the roll it was made on.
  var sourceFrame: UUID
  /// The blank's picture, as decoded.
  var width: Int
  var height: Int
  /// The aperture the blank was taken at, when its file says (an f-number).
  var aperture: Double?
  var notes: String = ""
  /// Each cell's median reading per channel, linear and as the sensor read it, row by row from the
  /// top left: `gridWidth` × `gridHeight` cells of red, green and blue.
  var gridWidth: Int
  var gridHeight: Int
  var cells: [Float]

  /// The field a picture read through `crosstalk` (nil: as the sensor read it) is divided by: each
  /// cell's reading unmixed alike, every channel against its brightest cell; cells under a quarter
  /// of it (a holder's mask) are left alone.
  func variant(_ crosstalk: Crosstalk?) -> FlatField {
    let n = gridWidth * gridHeight
    var read = [RGB]()
    read.reserveCapacity(n)
    for i in 0..<n {
      let v = RGB(r: Double(cells[i * 3]), g: Double(cells[i * 3 + 1]), b: Double(cells[i * 3 + 2]))
      read.append(crosstalk.map { $0.unmixed(v) } ?? v)
    }
    var values = [Float](repeating: 1, count: n * 3)
    for c in 0..<3 {
      let top = read.map { $0.values[c] }.max() ?? 0
      guard top > 0 else { continue }
      for i in 0..<n {
        let share = read[i].values[c] / top
        values[i * 3 + c] = Float(share >= 0.25 ? share : 1)
      }
    }
    return FlatField(width: gridWidth, height: gridHeight, values: values)
  }
  /// Whether a picture of `width` × `height` was taken as the blank was: the same size, or twice it
  /// each way (a 16-shot pixel-shift composite), within a hundredth. A crop mode, a picture turned
  /// or another camera does not fit.
  func fits(width w: Int, height h: Int) -> Bool {
    guard width > 0, height > 0 else { return false }
    func near(_ a: Int, _ b: Int, _ k: Double) -> Bool { abs(Double(a) / (Double(b) * k) - 1) < 0.01 }
    let same = near(w, width, 1) && near(h, height, 1)
    return same || near(w, width, 2) && near(h, height, 2)
  }
  /// Each channel's darkest share, as the sensor read it: how far it falls off.
  var falloff: RGB { variant(nil).falloff }
  /// The light itself, as a picture divided by this flat (read through `crosstalk`) reads it where
  /// no film lies, up to the exposure: each channel's brightest cell, unmixed alike.
  func bareLight(_ crosstalk: Crosstalk?) -> RGB? {
    let n = gridWidth * gridHeight
    guard n > 0, cells.count == n * 3 else { return nil }
    var top = [0.0, 0.0, 0.0]
    for i in 0..<n {
      let v = RGB(r: Double(cells[i * 3]), g: Double(cells[i * 3 + 1]), b: Double(cells[i * 3 + 2]))
      let u = crosstalk.map { $0.unmixed(v) } ?? v
      for c in 0..<3 { top[c] = max(top[c], u.values[c]) }
    }
    return top.allSatisfy { $0 > 0 } ? RGB(top) : nil
  }

  private enum CodingKeys: String, CodingKey {
    case id, name, date, source, sourceFrame, width, height, aperture, notes, gridWidth, gridHeight, cells
  }
  init(
    id: String = UUID().uuidString, name: String, date: Date, source: String, sourceFrame: UUID, width: Int, height: Int,
    aperture: Double? = nil, notes: String = "", gridWidth: Int, gridHeight: Int, cells: [Float]
  ) {
    (self.id, self.name, self.date, self.source, self.sourceFrame) = (id, name, date, source, sourceFrame)
    (self.width, self.height, self.aperture, self.notes) = (width, height, aperture, notes)
    (self.gridWidth, self.gridHeight, self.cells) = (gridWidth, gridHeight, cells)
  }
  // The cells as little-endian Float32 in base64: a fifth of the JSON numbers, and read back bit for bit.
  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decode(String.self, forKey: .id)
    name = try c.decode(String.self, forKey: .name)
    date = try c.decode(Date.self, forKey: .date)
    source = try c.decode(String.self, forKey: .source)
    sourceFrame = try c.decode(UUID.self, forKey: .sourceFrame)
    width = try c.decode(Int.self, forKey: .width)
    height = try c.decode(Int.self, forKey: .height)
    aperture = try c.decodeIfPresent(Double.self, forKey: .aperture)
    notes = try c.decodeIfPresent(String.self, forKey: .notes) ?? ""
    gridWidth = try c.decode(Int.self, forKey: .gridWidth)
    gridHeight = try c.decode(Int.self, forKey: .gridHeight)
    let data = Data(base64Encoded: try c.decode(String.self, forKey: .cells)) ?? Data()
    cells = data.withUnsafeBytes { raw in (0..<(data.count / 4)).map { Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self))) } }
    guard cells.count == gridWidth * gridHeight * 3 else {
      throw DecodingError.dataCorruptedError(forKey: .cells, in: c, debugDescription: "flat field cells do not fill the grid")
    }
  }
  func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(id, forKey: .id)
    try c.encode(name, forKey: .name)
    try c.encode(date, forKey: .date)
    try c.encode(source, forKey: .source)
    try c.encode(sourceFrame, forKey: .sourceFrame)
    try c.encode(width, forKey: .width)
    try c.encode(height, forKey: .height)
    try c.encodeIfPresent(aperture, forKey: .aperture)
    if !notes.isEmpty { try c.encode(notes, forKey: .notes) }
    try c.encode(gridWidth, forKey: .gridWidth)
    try c.encode(gridHeight, forKey: .gridHeight)
    var data = Data(capacity: cells.count * 4)
    for v in cells { withUnsafeBytes(of: v.bitPattern.littleEndian) { data.append(contentsOf: $0) } }
    try c.encode(data.base64EncodedString(), forKey: .cells)
  }
}

/// A copy stand's light, measured from its red, green and blue lights each alone on a blank frame:
/// how the camera's channels mix them. How the light falls off across the frame is the blank-frame
/// flats' (`FlatProfile`), measured the same way under all three lights at once.
struct LightCalibration: Codable, Equatable {
  var date: Date
  var crosstalk: Crosstalk
  /// The red, green and blue light's frames it was measured from (`LightWizard`), in that order;
  /// nil for a calibration from before the wizard kept them.
  var sources: [String]? = nil
}

/// How a camera's channels mix the red, green and blue lights of a copy stand: `m` row by row, a
/// row each camera channel and a column each light, each light read as 1 in its own channel.
/// Light adds up, so the mix is undone exactly in the linear readings, before the film base
/// divides them out; a density mix only comes near it. Under white light, whose spectrum is
/// continuous, no such matrix holds; a slide copied under one is read through its camera's colour
/// instead (`camera`), the one other way a sensor's pixels are read, and so taken the same way.
struct Crosstalk: Codable, Equatable {
  var m: [Double]
  /// A slide under a white light (from 0.26.2): not a mix of lights but the camera's colour, the
  /// sensor read into linear sRGB with the copy light as white (`CameraColour.reading`); the camera
  /// and where its white came from, in words. Nil for an RGB light's crosstalk.
  var camera: String? = nil
  /// With `camera`: each channel of the sensor held, before the matrix, where the first of them
  /// clips at the light's balance, so a part past the sensor's white comes out white.
  var ceiling: [Double]? = nil
  /// The A7R IV under the author's copy light, from an IT8.7/1 target lit by each light alone
  /// (2026-10-29): the blue light reads 34% in green, the green 12% and 11% in red and blue.
  static let measured = Crosstalk(m: [
    1, 0.11926, 0.04549,
    0.14866, 1, 0.33603,
    0.02556, 0.10633, 1,
  ])
  /// The rows of the matrix that takes the mix out.
  var inverse: [Double] {
    let a = m
    let c0 = a[4] * a[8] - a[5] * a[7], c1 = a[5] * a[6] - a[3] * a[8], c2 = a[3] * a[7] - a[4] * a[6]
    let det = a[0] * c0 + a[1] * c1 + a[2] * c2
    return [
      c0, a[2] * a[7] - a[1] * a[8], a[1] * a[5] - a[2] * a[4],
      c1, a[0] * a[8] - a[2] * a[6], a[2] * a[3] - a[0] * a[5],
      c2, a[1] * a[6] - a[0] * a[7], a[0] * a[4] - a[1] * a[3],
    ].map { $0 / det }
  }
  /// A reading with the mix taken out: what each light alone gave. Never quite nothing, so that a
  /// density can still be taken of it.
  func unmixed(_ v: RGB) -> RGB {
    guard let c = ceiling, c.count == 3 else { return Self.times(inverse, v) }
    return Self.times(inverse, RGB(r: min(v.r, c[0]), g: min(v.g, c[1]), b: min(v.b, c[2])))
  }
  /// A reading with the mix put back, as the camera read it.
  func mixed(_ v: RGB) -> RGB { Self.times(m, v) }
  private static func times(_ a: [Double], _ v: RGB) -> RGB {
    RGB((0..<3).map { (c: Int) -> Double in max(1e-6, a[3 * c] * v.r + a[3 * c + 1] * v.g + a[3 * c + 2] * v.b) })
  }
  /// The leak of each light into the other channels, as percentages, the largest first: for saying
  /// what a calibration found.
  var largestLeak: (light: Int, channel: Int, share: Double) {
    var best = (light: 0, channel: 0, share: 0.0)
    for c in 0..<3 { for j in 0..<3 where c != j && m[3 * c + j] > best.share { best = (j, c, m[3 * c + j]) } }
    return best
  }
  /// A reading taken with `from` out of it (nil: as read) put as it reads with `to` out instead.
  static func moved(_ v: RGB, from: Crosstalk?, to: Crosstalk?) -> RGB {
    guard from != to else { return v }
    let read = from?.mixed(v) ?? v
    return to?.unmixed(read) ?? read
  }
}

struct NormalRect: Codable, Equatable {
  var x: Double
  var y: Double
  var width: Double
  var height: Double
  static let full = NormalRect(x: 0, y: 0, width: 1, height: 1)
  var cg: CGRect { CGRect(x: x, y: y, width: width, height: height) }
  /// Holds `other` whole, to within a ten-thousandth.
  func covers(_ other: NormalRect) -> Bool {
    let e = 1e-4
    return other.x >= x - e && other.y >= y - e && other.x + other.width <= x + width + e && other.y + other.height <= y + height + e
  }
  init(x: Double, y: Double, width: Double, height: Double) {
    self.x = x
    self.y = y
    self.width = width
    self.height = height
  }
  init(_ rect: CGRect) {
    let r = rect.standardized.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
    self.init(
      x: r.isNull ? 0 : r.minX, y: r.isNull ? 0 : r.minY, width: r.isNull ? 0 : r.width,
      height: r.isNull ? 0 : r.height)
  }
  func pixels(_ size: CGSize) -> CGRect {
    let requested = CGRect(
      x: x * size.width, y: y * size.height, width: width * size.width, height: height * size.height
    ).intersection(CGRect(origin: .zero, size: size))
    guard !requested.isNull else { return .zero }
    // Outward integral rounding could put a bright seam pixel back into a crop.
    // Tolerance preserves exact integer edges after normalized-coordinate math.
    let left = ceil(requested.minX - 1e-7)
    let top = ceil(requested.minY - 1e-7)
    return CGRect(
      x: left, y: top, width: max(0, floor(requested.maxX + 1e-7) - left),
      height: max(0, floor(requested.maxY + 1e-7) - top))
  }
  func relative(to parent: NormalRect) -> NormalRect {
    NormalRect(
      x: (x - parent.x) / parent.width, y: (y - parent.y) / parent.height,
      width: width / parent.width, height: height / parent.height)
  }
  func mapped(into parent: NormalRect) -> NormalRect {
    NormalRect(
      x: parent.x + x * parent.width, y: parent.y + y * parent.height, width: width * parent.width,
      height: height * parent.height)
  }
  func contains(_ other: NormalRect, tolerance: Double = 0.000001) -> Bool {
    other.x >= x - tolerance && other.y >= y - tolerance
      && other.x + other.width <= x + width + tolerance
      && other.y + other.height <= y + height + tolerance
  }
  func expanded(by fraction: Double) -> NormalRect {
    NormalRect(cg.insetBy(dx: -width * fraction, dy: -height * fraction))
  }
}

/// All crop, pick and orientation coordinates use a top-left origin, independent of CI's axes.
/// A frame is shown straightened first (turned by its angle and cut to the largest rectangle of
/// its own shape inside), then turned by quarters and mirrored. The straightening needs the
/// frame's shape (its width over its height); without one it is left out, as for the crop tool,
/// which shows the frame's surroundings as they lie.
enum ImageGeometry {
  /// How much of a frame `aspect` wide to one high is kept across, turned by `degrees`.
  static func keep(_ degrees: Double, aspect: Double) -> Double {
    let t = abs(degrees) * .pi / 180, w = aspect
    return min(w / (w * cos(t) + sin(t)), 1 / (w * sin(t) + cos(t)))
  }
  /// The box kept of a frame `aspect` wide to one high turned by `degrees`, in its turned box
  /// (`Adjustments.composition`): the largest of its own shape, about the middle.
  static func keptBox(_ degrees: Double, aspect: Double) -> NormalRect {
    let k = abs(degrees) > 0.0001 ? keep(degrees, aspect: aspect) : 1
    return NormalRect(x: 0.5 - k / 2, y: 0.5 - k / 2, width: k, height: k)
  }
  /// A point of the frame, unturned (0–1 from its top left), to where it lies in its box turned
  /// clockwise on screen by `degrees` about the middle, or back.
  static func turned(_ p: CGPoint, degrees: Double, aspect: Double, inverse: Bool = false) -> CGPoint {
    guard abs(degrees) > 0.0001, aspect > 0 else { return p }
    let t = (inverse ? -degrees : degrees) * .pi / 180, c = cos(t), s = sin(t)
    let u = (Double(p.x) - 0.5) * aspect, v = Double(p.y) - 0.5
    return CGPoint(x: (u * c - v * s) / aspect + 0.5, y: u * s + v * c + 0.5)
  }
  /// Whether a point of the turned box lies on the frame turned by `degrees` (within `slack`).
  static func onPicture(_ p: CGPoint, degrees: Double, aspect: Double, slack: Double = 1e-6) -> Bool {
    let q = turned(p, degrees: degrees, aspect: aspect, inverse: true)
    return q.x >= -slack && q.x <= 1 + slack && q.y >= -slack && q.y <= 1 + slack
  }
  /// Whether a box of the turned frame (`Adjustments.composition`) lies wholly on the picture and
  /// inside the box, so no corner of it is empty.
  static func fits(_ o: NormalRect, degrees: Double, aspect: Double) -> Bool {
    guard o.width > 0, o.height > 0, o.x >= -1e-6, o.y >= -1e-6, o.x + o.width <= 1 + 1e-6, o.y + o.height <= 1 + 1e-6 else { return false }
    return [CGPoint(x: o.x, y: o.y), CGPoint(x: o.x + o.width, y: o.y), CGPoint(x: o.x, y: o.y + o.height),
      CGPoint(x: o.x + o.width, y: o.y + o.height)].allSatisfy { onPicture($0, degrees: degrees, aspect: aspect) }
  }
  /// `o` made to fit as Lightroom keeps its crop on the picture as it turns: of its own shape,
  /// about its middle, as large as fits; its middle first brought in towards the picture's where
  /// even a small box there would not.
  static func shrunk(_ o: NormalRect, degrees: Double, aspect: Double) -> NormalRect {
    if fits(o, degrees: degrees, aspect: aspect) { return o }
    func box(_ cx: Double, _ cy: Double, _ k: Double) -> NormalRect {
      NormalRect(x: cx - o.width * k / 2, y: cy - o.height * k / 2, width: o.width * k, height: o.height * k)
    }
    var (cx, cy) = (o.x + o.width / 2, o.y + o.height / 2)
    if !fits(box(cx, cy, 0.02), degrees: degrees, aspect: aspect) {
      var (lo, hi) = (0.0, 1.0)
      for _ in 0..<30 {
        let m = (lo + hi) / 2
        if fits(box(0.5 + (cx - 0.5) * m, 0.5 + (cy - 0.5) * m, 0.02), degrees: degrees, aspect: aspect) { lo = m } else { hi = m }
      }
      (cx, cy) = (0.5 + (cx - 0.5) * lo, 0.5 + (cy - 0.5) * lo)
    }
    var (lo, hi) = (0.0, 1.0)
    for _ in 0..<30 {
      let m = (lo + hi) / 2
      if fits(box(cx, cy, m), degrees: degrees, aspect: aspect) { lo = m } else { hi = m }
    }
    return box(cx, cy, max(lo, 0.001))
  }
  /// The furthest of `to` along the way from `from` (which fits) that fits: a box dragged stops at
  /// the picture's edge.
  static func fitted(_ to: NormalRect, from: NormalRect, degrees: Double, aspect: Double) -> NormalRect {
    if fits(to, degrees: degrees, aspect: aspect) { return to }
    func mix(_ t: Double) -> NormalRect {
      NormalRect(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t,
        width: from.width + (to.width - from.width) * t, height: from.height + (to.height - from.height) * t)
    }
    var (lo, hi) = (0.0, 1.0)
    for _ in 0..<30 {
      let m = (lo + hi) / 2
      if fits(mix(m), degrees: degrees, aspect: aspect) { lo = m } else { hi = m }
    }
    return mix(lo)
  }
  /// The box a frame shows of its turned picture: its composition where it has one, made to fit;
  /// else the largest of its own shape. Nil, the whole picture unturned.
  static func composed(_ composition: NormalRect?, degrees: Double, aspect: Double) -> NormalRect? {
    if let o = composition { return shrunk(o, degrees: degrees, aspect: aspect) }
    return abs(degrees) > 0.0001 ? keptBox(degrees, aspect: aspect) : nil
  }
  /// A point of the frame to where it shows straightened and cropped by ③, or back: turned
  /// clockwise on screen by `degrees` about the middle, then the box kept (`composed`) spread over
  /// the picture shown.
  static func straightened(_ p: CGPoint, degrees: Double, aspect: Double, inverse: Bool = false, composition: NormalRect? = nil) -> CGPoint {
    guard aspect > 0, let o = composed(composition, degrees: degrees, aspect: aspect) else { return p }
    if inverse {
      let q = CGPoint(x: o.x + Double(p.x) * o.width, y: o.y + Double(p.y) * o.height)
      return turned(q, degrees: degrees, aspect: aspect, inverse: true)
    }
    let q = turned(p, degrees: degrees, aspect: aspect)
    return CGPoint(x: (Double(q.x) - o.x) / o.width, y: (Double(q.y) - o.y) / o.height)
  }
  static func display(_ p: CGPoint, settings: Adjustments, aspect: Double? = nil) -> CGPoint {
    let p = aspect.map { straightened(p, degrees: settings.angle ?? 0, aspect: $0, composition: settings.composition) } ?? p
    var q: CGPoint
    switch ((settings.rotation % 4) + 4) % 4 {
    case 1: q = CGPoint(x: 1 - p.y, y: p.x)
    case 2: q = CGPoint(x: 1 - p.x, y: 1 - p.y)
    case 3: q = CGPoint(x: p.y, y: 1 - p.x)
    default: q = p
    }
    if settings.flipHorizontal == true { q.x = 1 - q.x }
    return q
  }
  static func raw(_ p: CGPoint, settings: Adjustments, aspect: Double? = nil) -> CGPoint {
    var q = p
    if settings.flipHorizontal == true { q.x = 1 - q.x }
    let r: CGPoint
    switch ((settings.rotation % 4) + 4) % 4 {
    case 1: r = CGPoint(x: q.y, y: 1 - q.x)
    case 2: r = CGPoint(x: 1 - q.x, y: 1 - q.y)
    case 3: r = CGPoint(x: 1 - q.y, y: q.x)
    default: r = q
    }
    return aspect.map { straightened(r, degrees: settings.angle ?? 0, aspect: $0, inverse: true, composition: settings.composition) } ?? r
  }
  static func transform(_ rect: NormalRect, settings: Adjustments, inverse: Bool = false)
    -> NormalRect
  {
    let corners = [
      CGPoint(x: rect.x, y: rect.y), CGPoint(x: rect.x + rect.width, y: rect.y),
      CGPoint(x: rect.x, y: rect.y + rect.height),
      CGPoint(x: rect.x + rect.width, y: rect.y + rect.height),
    ].map { inverse ? raw($0, settings: settings) : display($0, settings: settings) }
    let xs = corners.map(\.x)
    let ys = corners.map(\.y)
    return NormalRect(
      x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
  }
}

/// A roll's print: the balance (and per-channel gain) and the black and white ends, in the
/// conversion's log exposure, as `ToneAnalysis` holds them for one frame; and how far its brightest
/// frame's highlights run past the white (nil in prints made before it was kept).
struct RollPrint: Codable, Equatable {
  var balance: RGB
  var gain: RGB
  var low: Double
  var high: Double
  var reach: Double? = nil
}

struct Adjustments: Codable, Equatable {
  var autoWhiteBalance = true
  /// 原片 chosen by hand on a colour negative with no calibrated neutral in use: the film base
  /// alone taken out, nothing balanced, the film's and the copy light's cast kept. Kept as chosen:
  /// a 原片 that came some other way there (the calibration switched off, an old roll opened) is
  /// balanced as 自动 (`AppModel.balanceUncalibrated`). Nil otherwise.
  var bareAsShot: Bool? = nil
  var autoLevels = true
  /// How the automatic ends are found (`ImagePipeline.measure`). 2: the white by the frame's
  /// lightest luminance, so a blue sky's blue or a warm light's red past it no longer darkens the
  /// frame, and the black at the film base, where the film took no light (the darkroom's least
  /// time for the paper's full black). 1 or nil, as until 0.23.14: the white by each pixel's
  /// brightest channel, the black by each channel's darkest. A new frame has 2 (`newFrame`); a
  /// project from before gives 2 to its frames whose exposure and ends were left as they came, 1 to
  /// those set by hand, so they keep how they look (`AppModel.endsForSaved`).
  var ends: Int? = nil
  var endsByLight: Bool { ends == 2 }
  /// The two ways as 色阶's 两端定法 and 选择性粘贴 name them.
  static let endsNames = (new: "白点按亮度、黑点按片基", old: "按最亮、最暗的通道")
  /// 色阶's 两端定法 as one choice (from 0.24.1, the 自动两端 switch folded into it): the automatic
  /// ends found the new way, the old way, or none (`autoLevels` off: a negative over a fixed range,
  /// a slide as it lies on a light box).
  enum EndsWay: Int { case byLight, old, none }
  var endsWay: EndsWay {
    get { !autoLevels ? .none : endsByLight ? .byLight : .old }
    set {
      switch newValue {
      case .none: autoLevels = false
      case .byLight: (autoLevels, ends) = (true, 2)
      case .old: (autoLevels, ends) = (true, 1)
      }
    }
  }
  /// A new frame's settings: the automatic ends as they are now found.
  static var newFrame: Adjustments { var a = Adjustments(); a.ends = 2; a.regionFollowsCrop = true; return a }
  var exposure = 0.0
  var warmth = 0.0
  var tint = 0.0
  /// The dark tones made warmer (positive) or cooler, the light ones as they are: shade lit by a
  /// blue sky warmed without warming the sunlit greys. −1 to 1, nil as it is.
  var shadowWarmth: Double? = nil
  var shadowWarmthAmount: Double {
    get { shadowWarmth ?? 0 }
    set { shadowWarmth = newValue == 0 ? nil : newValue }
  }
  /// The same dark tones made greener (negative) or more magenta, as shadow warmth moves them
  /// between red and blue: the two together take a shade to neutral whichever way it leans, such
  /// as haze in shadow that only the blue layer took, coming out violet. It only takes out the
  /// opposite cast: green where the shadow is violet, never on grass already green. −1 to 1, nil as it is.
  var shadowTint: Double? = nil
  var shadowTintAmount: Double {
    get { shadowTint ?? 0 }
    set { shadowTint = newValue == 0 ? nil : newValue }
  }
  // 色阶's manual black point, white point and midtone, gone (2026-11-12): 白色/黑色, exposure,
  // contrast and the curves do their work. Still written, at 0, 1 and 1, so projects saved now open
  // in versions up to 0.22.2, which need them; nothing reads them.
  var black = 0.0
  var white = 1.0
  var midtone = 1.0
  var contrast = 1.0
  var saturation = 1.0
  /// Black and white run out softly, as on paper: a toe under the darkest tones and a shoulder over
  /// the brightest, and the shadows' colour kept. Nil is on; false is the straight cut.
  var softEnds: Bool? = nil
  var softEndsOn: Bool {
    get { softEnds != false }
    set { softEnds = newValue ? nil : false }
  }
  /// Highlights, shadows, whites and blacks, as Lightroom has them (`Kernels.graded`): the bright
  /// areas, the dark areas (both by the light round each pixel, their texture kept), the top end and
  /// the bottom end made lighter (positive) or darker, before the clip, so pulling them in brings
  /// back what lay past white or under black: −1 to 1, nil as it is.
  var shadows: Double? = nil
  var shadowsAmount: Double {
    get { shadows ?? 0 }
    set { shadows = newValue == 0 ? nil : newValue }
  }
  var highlights: Double? = nil
  var highlightsAmount: Double {
    get { highlights ?? 0 }
    set { highlights = newValue == 0 ? nil : newValue }
  }
  var whites: Double? = nil
  var whitesAmount: Double {
    // 压高光, saved before whites were, brought the white down by 0.15 at 1: whites −1 does.
    // 0 − press, not −press: with nothing saved that is +0, which reads 「+0.00」, not 「-0.00」.
    get { whites ?? 0 - (pressHighlights ?? 0) }
    set { (whites, pressHighlights) = (newValue == 0 ? nil : newValue, nil) }
  }
  var blacks: Double? = nil
  var blacksAmount: Double {
    get { blacks ?? 0 }
    set { blacks = newValue == 0 ? nil : newValue }
  }
  /// 压高光, saved before whites took its place (0 to 1, the white brought down by 0.15 at 1): read
  /// as whites at minus it (`whitesAmount`), never set.
  var pressHighlights: Double? = nil
  /// Lightroom's presence (`ImagePipeline.looks`, `Kernels.presence`): texture, clarity, dehaze;
  /// and vibrance (`Kernels.saturated`): −1 to 1, nil as it is.
  var texture: Double? = nil
  var textureAmount: Double {
    get { texture ?? 0 }
    set { texture = newValue == 0 ? nil : newValue }
  }
  var clarity: Double? = nil
  var clarityAmount: Double {
    get { clarity ?? 0 }
    set { clarity = newValue == 0 ? nil : newValue }
  }
  var dehaze: Double? = nil
  var dehazeAmount: Double {
    get { dehaze ?? 0 }
    set { dehaze = newValue == 0 ? nil : newValue }
  }
  var vibrance: Double? = nil
  var vibranceAmount: Double {
    get { vibrance ?? 0 }
    set { vibrance = newValue == 0 ? nil : newValue }
  }
  /// The colour mixer (`ColourMixer`), nil as it is; band `band`'s hue, saturation or luminance
  /// (`kind` 0, 1, 2), for a slider.
  var mixer: ColourMixer? = nil
  subscript(mixer band: Int, kind kind: Int) -> Double {
    get { mixer?.values[band * 3 + kind] ?? 0 }
    set {
      var m = mixer ?? ColourMixer()
      m.values[band * 3 + kind] = newValue
      mixer = m.isIdentity ? nil : m
    }
  }
  /// Colour grading (`ColourGrading`), nil as it is.
  var grading: ColourGrading? = nil
  subscript(grading key: WritableKeyPath<ColourGrading, Double>) -> Double {
    get { (grading ?? ColourGrading())[keyPath: key] }
    set {
      var g = grading ?? ColourGrading()
      g[keyPath: key] = newValue
      grading = g == ColourGrading() ? nil : g
    }
  }
  /// Colour noise smoothed away, the grain's lightness left as it is: 0 (or nil) off, 1 as a copy
  /// shot comes in with.
  var colourNoise: Double? = nil
  var colourNoiseAmount: Double {
    get { colourNoise ?? 0 }
    set { colourNoise = newValue }
  }
  var inputGamma = 2.2
  var inputIsNegative = true
  /// The film is reversal film, a slide: its reading is the picture already, not a negative, read
  /// raw (linear off the scanner), so it is shown through its own white balance and ends and
  /// encoded for the screen. Nil for a negative, or a file already made positive, shown as it is.
  var reversal: Bool? = nil
  /// The roll's copies take in the film's edge or not (`PictureEdges`); nil, 自动: it is looked for.
  var filmEdges: PictureEdges? = nil
  /// With the film's whole width taken in (`filmEdges` .rebate) by a picture a file each, the roll's
  /// format (`FilmFormat`'s raw value), whose sizes say how much of the crop the rebate and its edge
  /// print take across the film: the de-masking region starts inside them while it follows the
  /// picture (`ImagePipeline.followedRegion`). Nil otherwise.
  var filmFormat: String? = nil
  /// A slide's reading, converted as `reversal` says; never a negative's.
  var isSlide: Bool { reversal == true && !inputIsNegative }
  /// A black and white negative (Tri-X, HP5, T-Max…): one layer of silver, so its three readings
  /// are taken as one (`ImagePipeline.monochrome`) and it converts to neutral grey, whatever colour
  /// its base or the light gave it. Nil for colour film.
  var monochrome: Bool? = nil
  var isMonochrome: Bool { monochrome == true && inputIsNegative }
  /// A slide's channels' contrast, as two neutrals picked set it (`AppModel.setShadowNeutral`): the
  /// power each channel's light is raised to, green 1, before its balance and levels. A cross-processed
  /// or faded slide's cast that changes with brightness (red 1.8 times green's contrast on a C-41 roll
  /// in E-6) comes out of it; gain and offset alone could not. Nil, as the slide is.
  var slideContrast: RGB? = nil
  /// A black and white negative's settings with nothing that would colour it (warmth, tint, the
  /// shadows' two, a grey picked): carried over from a preset or a paste, they would tint the grey
  /// with no control to show it. Its toning is the colour grading's.
  var colourless: Adjustments {
    var a = self
    (a.warmth, a.tint, a.shadowWarmth, a.shadowTint, a.neutralSample, a.neutralPicked) = (0, 0, nil, nil, nil, nil)
    return a
  }
  /// Read as a black and white negative, or as colour again.
  /// Read as a black and white negative, or as colour again. The colour settings stay as they were
  /// (`colourless` leaves them out of the conversion), so colour, black and white and colour again
  /// is as it was; from a slide, a negative's auto white balance as `setReversal(false)` gives.
  mutating func setMonochrome(_ on: Bool) {
    if on && isSlide { autoWhiteBalance = true }
    monochrome = on ? true : nil
    if on { (inputIsNegative, reversal) = (true, nil) }
  }
  /// Read as a slide, or as a negative again. A slide's own colour is its picture, so it starts
  /// with auto white balance off; a negative with it on, as it always does.
  mutating func setReversal(_ on: Bool) {
    (inputIsNegative, reversal, autoWhiteBalance) = on ? (false, true, false) : (true, nil, true)
    // Gray pixels found on the negative are no slide's grey, nor the other way round.
    if autoNeutral?.reading != nil { autoNeutral = .pending }
    if on { monochrome = nil }
  }
  var base: RGB? = nil
  /// Where `base` was picked on the frame, normalised in the frame as cropped; nil when it came
  /// from elsewhere (the light table, an assistant).
  var basePicked: NormalRect? = nil
  /// The roll's film base, measured by the app between the frames; used when `base` is nil.
  var rollBase: RGB? = nil
  /// The roll base was picked by hand once, on the leader or a frame's edge, and shared with the
  /// roll, rather than measured between the frames: the gaps do not replace it.
  var rollBasePicked: Bool? = nil
  /// The frame a base picked for the roll was picked on, so it is read again where it was picked.
  var rollBaseFrom: UUID? = nil
  /// The roll's channel slopes, estimated by the app across all its frames; used unless the
  /// preset is calibrated for this scanner.
  var rollSlopes: RGB? = nil
  /// The roll printed as a lab prints one, worked out from all its frames together (`rollPrint`):
  /// with `sharedBalance` its frames share one white balance, so each comes out in the same colour;
  /// with `sharedLevels` one pair of black and white ends, so a dark scene stays dark, each frame
  /// its own exposure. Nil each frame its own.
  var sharedBalance: Bool? = nil
  var sharedLevels: Bool? = nil
  var printsWithRoll: Bool { sharedBalance == true || sharedLevels == true }
  /// The roll's print, measured by the app across its frames; used while either is on.
  var rollPrint: RollPrint? = nil
  var rotation = 0
  var flipHorizontal: Bool? = nil
  /// The de-masking region: the part of the picture the base estimate, white balance, levels and
  /// highlight reach are read from (`ImagePipeline.analysisPart`), in the picture's own crop
  /// normalised from its top left, unturned. Nil follows the picture, less its outer 5%. Where the
  /// picture is shown and exported is the crop's alone; a base picked or found at the film's edges
  /// still comes from where it was read.
  var analysisRegion: NormalRect? = nil
  /// While no region is set, whether it follows the crop (裁切与拉直, `composition` and `angle`):
  /// the base estimate, white balance, levels and reach then read the crop, less its outer 5% or
  /// inside the film's edge where the crop takes some in (`ImagePipeline.followedCrop`). A new
  /// frame's, and set whenever the crop is changed or 跟随画面 is pressed (from 0.26.25). Nil, a
  /// frame cropped before: it reads its whole picture still, so its colours stay as they were.
  var regionFollowsCrop: Bool? = nil
  var neutralSample: RGB? = nil  // Encoded negative values, recalculated if the film/base changes.
  /// Where `neutralSample` was picked, normalised in the frame's picture (not its crop); nil when
  /// not known.
  var neutralPicked: NormalRect? = nil
  /// 自动's neutral on a colour negative: where the picture's gray pixels put it
  /// (`GrayPixelNeutral`), a reading as a grey picked is, found once and kept. `.pending` until it
  /// is looked for (`AppModel.resolveAutoNeutrals`), `.none` where none was found, 自动 then as
  /// before. Nil on frames from before 0.23.3 (the key not saved), whose 自动 stays as it was, each
  /// channel's black aligned or the calibrated neutral, until 自动 is chosen again.
  var autoNeutral: AutoNeutral? = .pending
  enum AutoNeutral: Codable, Equatable {
    case pending, found(RGB), none
    var reading: RGB? { if case .found(let r) = self { return r } else { return nil } }
  }
  /// Whether 自动 is the gray pixels' here: a colour negative of 0.23.3 on, or a slide (from 0.26.3,
  /// near the copy light's white; until then each channel stretched to its own ends, which took
  /// a sunset's warmth and a red cloth's red out with any cast).
  var balancesByGrays: Bool { autoNeutral != nil && !isMonochrome && (inputIsNegative || isSlide) }
  /// A slide's 自动 as it was before 0.26.3: each channel stretched to its own darkest and lightest
  /// half percent, for a frame from before 0.23.3 (its 自动 kept as it was graded).
  var slideStretches: Bool { isSlide && autoWhiteBalance && !balancesByGrays }
  /// The neutral the balance is set by: the grey picked, else, on 自动, the gray pixels' found.
  var balancingNeutral: RGB? {
    neutralSample ?? (autoWhiteBalance && balancesByGrays ? autoNeutral?.reading : nil)
  }
  /// What `o`'s 自动 neutral gives another frame: the kind, to be looked for in its own picture.
  static func carried(_ o: AutoNeutral?) -> AutoNeutral? { o == nil ? nil : .pending }
  /// Whether the white balance leaves how light the frame prints as 自动 has it, a grey picked,
  /// the gray pixels or 原片 changing its colour alone (`ImagePipeline.analyze`): frames of 0.23.3
  /// on, and an older one once its white balance is set again. An older frame keeps the lightness
  /// its balance gave it, graded as it was.
  var balanceKeepsLightness: Bool { autoNeutral != nil }
  // The white picked as the densest highlight (`highlightSample`, Dmax) is gone (2026-11-07): it
  // fitted each channel's contrast to a point on the film's shoulder in place of the roll's or the
  // calibration's slopes. A project saved with one opens without it, the key not read.
  /// Deconvolution strength 0...1 from the scanner profile; nil uses the frame's default.
  var sharpening: Double? = nil
  /// RGB and per-channel tone curves, applied after conversion; nil leaves tones as they are.
  var curves: ToneCurves? = nil
  /// 色阶 as 0.23.14–0.23.18 had it, on the picture as shown, before the curves (`Levels`); nil
  /// none. From 0.24 色阶 is in the conversion (`printLevels`): a frame set this way keeps it, as
  /// it looked, until it is cleared (色阶's 「旧的色阶」 line).
  var levels: Levels? = nil
  /// 色阶 from 0.24: Photoshop's Levels in the conversion, after the white balance, contrast and
  /// saturation and before the highlights and shadows, the toe, the shoulder and the clip
  /// (`Kernels.graded`), on the print's scale as shown, 0 the automatic ends' black and 1 their
  /// white; past them as far as the negative goes, so a white point over 1 brings back what ran
  /// past white and what goes past a white point under 1 rolls off through the shoulder. It took in
  /// 影调's 白色 and 黑色 (`whites`, `blacks`, kept on frames set by them before). Nil none.
  var printLevels: Levels? = nil
  /// Straightening, in degrees clockwise on screen, before the quarter turns: the frame turned
  /// about its middle and cut to the largest rectangle of its own shape inside. Nil is level.
  var angle: Double? = nil
  /// ③'s crop (裁切, as Lightroom's in its Develop module): the part of the straightened picture
  /// kept, an upright box in the picture's own box turned by `angle` about its middle (before the
  /// quarter turns and the mirror), 0–1 from its top left. Nil, the largest box of the picture's own
  /// shape inside, centred, as straightening always kept. Kept inside the turned picture: one that
  /// does not fit, after the frame's crop or angle changed, is taken as the largest of its shape
  /// about its middle that does (`ImageGeometry.composed`). While the de-masking region follows the
  /// crop (`regionFollowsCrop`, no region drawn), the base estimate, white balance and levels read
  /// inside it; a frame cropped before 0.26.25 reads its whole picture (`FilmFrame.rect`) still.
  var composition: NormalRect? = nil
  /// A light-leak repair from 去漏光, applied in the conversion before ③'s grading (`LeakFix`);
  /// each frame's own, never synced, pasted or reset with the rest.
  var leakFix: LeakFix? = nil
  /// Turns the displayed picture 90°. Rotation is applied before the mirror, so a
  /// mirrored frame needs the opposite raw step to turn the same way on screen.
  /// How the frame faces: its quarter turns and mirror, the last the pipeline gives its picture.
  var facing: Facing { Facing(rotation: ((rotation % 4) + 4) % 4, mirrored: flipHorizontal == true) }
  /// The same, facing as read: what a picture of it is made from but for how it faces.
  var unfaced: Adjustments {
    var s = self
    (s.rotation, s.flipHorizontal) = (0, nil)
    return s
  }
  mutating func turn(clockwise: Bool) {
    let step = clockwise == (flipHorizontal != true) ? 1 : 3
    rotation = ((rotation + step) % 4 + 4) % 4
  }
}

/// How a frame faces on the screen: turned `rotation` quarter turns clockwise, then mirrored.
struct Facing: Equatable, Hashable {
  var rotation: Int
  var mirrored: Bool
}

/// Where a calibrated preset's neutral point was picked: the frame (and its name then), and the
/// spot in its source, as `NeutralPoint.at`; and what was read there, so the calibration can be
/// taken up again and points added to it (presets from 0.11.1 and before kept only the spot).
struct CalibrationSpot: Codable, Equatable {
  var frame: UUID
  var name: String
  var x: Double
  var y: Double
  var value: RGB? = nil
  var base: RGB? = nil
  var gamma: Double? = nil
  /// How the frame was read when it was picked (`NeutralPoint.reading`).
  var reading: PointReading? = nil
}

struct FilmProfile: Codable, Identifiable, Equatable {
  var id: String
  var name: String
  var aliases: [String]
  var iso: Int
  var process: String
  var sourceURL: String
  var publication: String
  var slopes: RGB
  var notes: String
  /// Calibrated presets only: each channel's neutral offset from green in log exposure, so a
  /// neutral reads the same in all channels. Used when auto white balance is off.
  var offsets: RGB? = nil
  /// Each channel's toe width in log exposure, where the density curve bends towards the base:
  /// D = D-min + slope · w · ln(1 + e^(x / w)), undone in the conversion. Only presets calibrated
  /// on this scanner from neutrals reaching into the shadows have one; nil keeps the straight line.
  var toe: RGB? = nil
  /// Calibrated presets only: where their neutral points were picked, so the frames can show them.
  var spots: [CalibrationSpot]? = nil
  /// A built-in preset whose slopes were measured off a chart shot on the film, not read off a data
  /// sheet (the sheet prints no curve): said so where the slopes' source is named.
  var chartMeasured: Bool? = nil
  /// A film's own colour, fitted from a chart shot on it: a 3×3 matrix, row by row (red, green and
  /// blue out, each from the film's red, green and blue), on each pixel's light once the slopes, the
  /// base and the white balance have put a neutral at one exposure in the three channels, before
  /// the print's tones (`Kernels.filmColoured`). Its rows add up to 1, so a grey stays the grey the
  /// white balance made it and only colours move. Used only where the roll chooses it
  /// (`DeskProject.chartColour`, `colourInUse`).
  var colorMatrix: [Double]? = nil
  /// The roll chose its chart's slopes (`DeskProject.chartSlopes`): they come before the roll's own
  /// estimate, as a calibration's do. Set on the profile a roll converts with, never saved in a preset.
  var chartFirst: Bool? = nil
  /// The roll chose its chart's colour (`DeskProject.chartColour`): the matrix a conversion uses.
  var colourInUse: [Double]? = nil
  /// Where the slopes of a preset that is not calibrated here come from, in a word.
  var slopesSource: String { chartMeasured == true ? "色卡实测" : "数据表" }
  /// The preset without what calibrated it for colour film (its neutral, its toes), as a black and
  /// white negative converts with it.
  var uncalibrated: FilmProfile {
    var p = self
    (p.offsets, p.toe) = (nil, nil)
    return p
  }
  /// A copy preset's: whether its points were read with the copy light's crosstalk taken out, which
  /// its slopes and neutral hold for (nil: not known, or both). Presets made before 0.22.6 said so
  /// only in their notes (`readsUnmixed`).
  var unmixed: Bool? = nil
  /// Whether the preset's slopes hold for pictures read with the crosstalk taken out: its own
  /// record, else what its notes say.
  var readsUnmixed: Bool? {
    if let unmixed { return unmixed }
    if notes.contains("标定时去串色是开着的") { return true }
    if notes.contains("标定时没有去串色") { return false }
    return nil
  }
  /// The toes of the Kodak data sheets' Status M curves, traced from their vector drawings (RMS
  /// under 0.03 D). Not applied as they are: on a V850 roll of Portra 160 the edges' channel ratios
  /// near the base did not follow them, and converting with them tinted the roll pink. Calibration
  /// takes green's from here and fits red's and blue's to the user's own neutrals.
  static let dataSheetToes: [String: RGB] = [
    "portra160": RGB(r: 0.160, g: 0.110, b: 0.150), "portra400": RGB(r: 0.165, g: 0.115, b: 0.145),
    "ektar100": RGB(r: 0.130, g: 0.100, b: 0.075),
  ]
  /// This film's data-sheet toe, also for a preset calibrated from it ("portra160-v850-…", or
  /// "portra160-copy-…" on the copy stand).
  var dataSheetToe: RGB? {
    Self.dataSheetToes[id] ?? Self.dataSheetToes.first { id.hasPrefix($0.key + "-v850-") || id.hasPrefix($0.key + "-copy-") }?.value
  }
  static let approximation = "使用官方特性曲线中段的人工读图近似；不是扫描仪 ICC 标定。片基与色阶由当前扫描估计。"
  static let builtins: [FilmProfile] = [
    FilmProfile(
      id: "portra160", name: "Kodak Portra 160", aliases: ["portra160", "portra 160", "柯达160"],
      iso: 160, process: "C-41 · 日光",
      sourceURL:
        "https://business.kodakmoments.com/sites/default/files/files/products/e4051_portra_160.pdf",
      publication: "Kodak E-4051 · 2016 · p.4", slopes: RGB(r: 0.52, g: 0.55, b: 0.62),
      notes: approximation),
    FilmProfile(
      id: "portra400", name: "Kodak Portra 400", aliases: ["portra400", "portra 400", "柯达400"],
      iso: 400, process: "C-41 · 日光",
      sourceURL:
        "https://imaging.kodakalaris.com/sites/default/files/files/resources/e4050_portra_400.pdf",
      publication: "Kodak E-4050 · 2016 · p.4", slopes: RGB(r: 0.55, g: 0.56, b: 0.64),
      notes: approximation),
    FilmProfile(
      id: "ektar100", name: "Kodak Ektar 100", aliases: ["ektar100", "ektar 100"], iso: 100,
      process: "C-41 · 日光",
      sourceURL:
        "https://www.kodakprofessional.com/sites/default/files/wysiwyg/pro/resources/e4046_ektar_100.pdf",
      publication: "Kodak E-4046 · 2016 · p.4", slopes: RGB(r: 0.56, g: 0.57, b: 0.65),
      notes: approximation),
  ] + FilmDataSheets.presets + [
    // Its sheet prints no characteristic curve: the slopes are an IT8.7/2 chart's grey scale shot on
    // the film (2026-11-14, MONR2022.05.03, copied under the narrowband RGB light, crosstalk out),
    // each channel's density against the steps' known reflectance over GS01–GS13. Green is far
    // flatter than red and blue (0.365 against the 0.55 a generic film borrows), so the exposures
    // read by green had been a third too short.
    FilmProfile(
      id: "phoenix2-200", name: "Harman Phoenix II 200", aliases: ["phoenix2-200", "harman phoenix ii 200", "phoenix ii"], iso: 200,
      process: "C-41 · 日光", sourceURL: "https://www.harmanphoto.co.uk/amfile/file/download/file/1968/product/2208/",
      publication: "IT8.7/2 色卡灰阶实测 · 2026-11-14 · 翻拍（RGB 灯，去串色）", slopes: RGB(r: 0.60, g: 0.40, b: 0.59),
      notes: "数据表没有特性曲线：斜率是在这种胶片上拍的 IT8.7/2 色卡（MONR2022.05.03），翻拍后按灰阶 GS01–GS13 的已知反射率量出的每个通道的密度斜率。绿层比红、蓝平得多（0.365，通用的是 0.55）。没有橙色色罩，黄色、橙色转出来偏绿，饱和度偏低，按需要在调色里补。",
      chartMeasured: true,
      // Fitted 2026-11-16 on the chart's 187 colour patches over L* 24, straight on their ΔE76, with
      // the slopes above and the grey scale balanced: mean ΔE 20.5 without, 16.6 with (the first
      // matrix, fitted on the older slopes, 17.3; it turned the Golden Gate pink). Chosen per roll.
      colorMatrix: [0.8224, 0.2910, -0.1133, -0.2461, 1.2104, 0.0357, 0.0529, -0.1515, 1.0985]),
    FilmProfile(
      id: "generic", name: "通用彩色负片", aliases: ["generic", "通用"], iso: 0, process: "彩色负片",
      sourceURL: "", publication: "通用起点 · 未匹配文档", slopes: RGB(r: 0.55, g: 0.55, b: 0.55),
      notes: "未匹配到技术文档，使用相同通道斜率。可导入带来源链接的 JSON 胶片配置。"),
  ]
  /// A film's own slopes set each channel's contrast; only the generic preset, which has no film
  /// data, lets auto white balance stretch the channels to the scene instead.
  var setsChannelContrast: Bool { id != "generic" }
  func validate() throws {
    guard id.range(of: "^[A-Za-z0-9_-]{1,64}$", options: .regularExpression) != nil, !name.isEmpty,
      slopes.values.allSatisfy({ $0.isFinite && $0 >= 0.1 && $0 <= 2.0 }),
      toe?.values.allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= 0.6 }) ?? true
    else { throw DeskError.message("胶片配置无效：ID 须为字母、数字、短横线或下划线，通道斜率须在 0.1–2.0，趾部宽度须在 0–0.6。") }
    if !sourceURL.isEmpty {
      guard let u = URL(string: sourceURL), ["https", "http"].contains(u.scheme ?? "") else {
        throw DeskError.message("技术文档链接必须为 http/https。")
      }
    }
  }
}

/// A frame's colour label, as Lightroom's (keys 6 to 9 for the first four).
enum FrameLabel: Int, CaseIterable {
  case red, yellow, green, blue, purple
  var name: String { ["红", "黄", "绿", "蓝", "紫"][rawValue] }
  var colour: (r: Double, g: Double, b: Double) {
    [(0.92, 0.26, 0.24), (0.96, 0.78, 0.2), (0.3, 0.75, 0.35), (0.25, 0.5, 0.95), (0.62, 0.38, 0.85)][rawValue]
  }
}

struct FilmFrame: Identifiable, Codable {
  var id = UUID()
  var name: String
  var rect: NormalRect {
    // The de-masking region stays where it lay on the film as the crop changes, cut to the new
    // crop; it follows the picture again once less than 2% of it is left inside.
    didSet {
      // Never past the file's picture: the lines a camera's RAW pads are no part of it.
      if let area = pictureArea, !area.covers(rect) {
        let inside = NormalRect(rect.cg.intersection(area.cg))
        if inside.width > 0, inside.height > 0 { rect = inside }
      }
      guard rect != oldValue, let region = adjustments.analysisRegion, rect.width > 0, rect.height > 0 else { return }
      let onFilm = region.mapped(into: oldValue).cg.intersection(rect.cg)
      guard !onFilm.isNull, onFilm.width > rect.width * 0.02, onFilm.height > rect.height * 0.02 else {
        adjustments.analysisRegion = nil
        return
      }
      adjustments.analysisRegion = NormalRect(onFilm).relative(to: rect)
    }
  }
  var format: String
  var enabled = true
  /// Lightroom's marks for sorting a roll: stars 1 to 5, a flag (1 picked, −1 rejected) and a
  /// colour label (`FrameLabel`); nil none.
  var rating: Int? = nil
  var flag: Int? = nil
  var label: Int? = nil
  var adjustments = Adjustments.newFrame
  var scanPath: String? = nil
  var scanRect: NormalRect? = nil  // Physical footprint of the immutable original scan.
  var initialRect: NormalRect? = nil
  // Imported full source; rect is applied non-destructively. scanPath is already cropped.
  var sourcePath: String? = nil
  var scanDPI: Int? = nil
  var sourceBits: Int? = nil
  /// `scanPath` and `sourcePath` relative to the project folder, written only in saved projects.
  var scanFile: String? = nil
  var sourceFile: String? = nil
  /// The scan's levels against the preview, measured when it arrives (or when a project from
  /// before 0.4.9 is opened); conversion puts the scan on the preview's scale with it.
  var levels: LevelRegistration? = nil
  /// A camera RAW read straight from its sensor, in the camera's own channels (not through the
  /// system's RAW engine, which applies the camera's colour matrix). Nil in projects from before
  /// it was recorded, until the file is looked at.
  var sensorRead: Bool? = nil
  /// The part of the file (`sourcePath`) that is picture, 0–1 from its top left, for a frame read
  /// from a camera's sensor: its RAW pads lines along an edge with copies (`SensorMargin`), kept
  /// out of the crop and so out of the picture shown, measured and exported. `.full` where none
  /// is padded; nil not looked for.
  var pictureArea: NormalRect? = nil {
    didSet {
      guard let area = pictureArea, !area.covers(rect) else { return }
      let inside = NormalRect(rect.cg.intersection(area.cg))
      if inside.width > 0, inside.height > 0 { rect = inside }
    }
  }
  /// Which of its roll's previews a scanned frame lies on (`DeskProject.previews`), each holder
  /// load its own: nil or 0 the first, the project's own overview; 1 the next, and so on.
  var preview: Int? = nil
  /// The copy light's crosstalk taken out of the picture as read, before anything is measured on
  /// it, or for a slide under a white light its camera's colour (`Crosstalk.camera`); nil keeps it
  /// as the sensor read it.
  var crosstalk: Crosstalk? = nil
  /// The camera the picture was taken with, as its file says (e.g. ILCE-7RM4), for its colour
  /// matrix; nil where the file says none, or from before 0.26.2 (looked up in the file then).
  var camera: String? = nil
  /// The unexposed film at the picture's edges, for a picture a file each; nil until looked for.
  var edgeBase: EdgeBase? = nil
  /// The copy light's flat field divided out of the picture after its crosstalk, so every part of
  /// the frame reads as if lit as its brightest; nil leaves it as lit.
  var flatField: FlatField? = nil
  /// The flat field from a blank frame the picture is divided by (`FlatProfile.id`, kept with the
  /// roll); nil for the copy light's, or none.
  var flatID: String? = nil
  /// Dust found on the film or marked by hand, filled as the frame is read; nil until looked for.
  var dust: DustState? = nil
  /// Spots painted out with 修复 (heal or clone), repaired as the frame is read after its dust, in
  /// the order they were made; nil for none.
  var heals: [HealSpot]? = nil
  /// Stitched from several copies of one film (接片), their files; nil for any other frame.
  var stitch: StitchInfo? = nil
  /// Shot by 接片拍 as one of a row of tiles of one film, to be stitched; nil for any other frame.
  var tile: TileMark? = nil
  var captureRect: NormalRect { scanRect ?? rect }
  var hasFullResolution: Bool {
    sourcePath != nil || (scanPath != nil && captureRect.contains(rect))
  }
  var needsRescan: Bool { scanPath != nil && sourcePath == nil && !captureRect.contains(rect) }
}

/// Which of a frame's settings: ③ 调色's (how the positive is graded), ② 去色罩's (how the
/// negative becomes it: the film, its base, the frame's geometry and region, a leak repair), or all.
/// 重置, 同步 and 粘贴 in the window act on the step's own, so neither step reaches into the other's.
enum SettingsScope { case all, demasking, grading }

extension Adjustments {
  /// `other`'s ③ 调色 settings in place of these, ② 去色罩's kept: the one list of what grading is.
  /// Every setting not named here is ②'s.
  mutating func takeGrading(from o: Adjustments) {
    (autoWhiteBalance, neutralSample, neutralPicked, bareAsShot) = (o.autoWhiteBalance, o.neutralSample, o.neutralPicked, o.bareAsShot)
    // The same frame's own found neutral kept (a snapshot, a frame's own grading back); another's looked for anew.
    autoNeutral = o.autoNeutral == autoNeutral ? autoNeutral : Self.carried(o.autoNeutral)
    (warmth, tint, shadowWarmth, shadowTint) = (o.warmth, o.tint, o.shadowWarmth, o.shadowTint)
    slideContrast = o.slideContrast
    (sharedBalance, sharedLevels, rollPrint) = (o.sharedBalance, o.sharedLevels, o.rollPrint)
    (exposure, contrast, highlights, pressHighlights, shadows) = (o.exposure, o.contrast, o.highlights, o.pressHighlights, o.shadows)
    (whites, blacks) = (o.whites, o.blacks)
    (texture, clarity, dehaze, vibrance, mixer, grading) = (o.texture, o.clarity, o.dehaze, o.vibrance, o.mixer, o.grading)
    autoLevels = o.autoLevels
    (saturation, colourNoise, softEnds) = (o.saturation, o.colourNoise, o.softEnds)
    (curves, sharpening, levels) = (o.curves, o.sharpening, o.levels)
    (ends, printLevels) = (o.ends, o.printLevels)
  }
  /// `other`'s ② 去色罩 settings in place of these, ③ 调色's kept.
  mutating func takeDemasking(from o: Adjustments) {
    let grading = self
    self = o
    takeGrading(from: grading)
    autoNeutral = grading.autoNeutral
  }
  /// `other`'s settings of `scope` in place of these.
  mutating func take(_ scope: SettingsScope, from o: Adjustments) {
    switch scope {
    case .all: self = o
    case .grading: takeGrading(from: o)
    case .demasking: takeDemasking(from: o)
    }
  }
}

/// The settings 选择性粘贴 offers one by one, as Lightroom's 拷贝设置 lists them: ③'s by the
/// panel's sections and sliders, ②'s that one frame gives another (how each faces, where its
/// de-masking reads and its leak repair stay its own whatever is chosen).
enum SettingsGroup: String, CaseIterable, Identifiable {
  case whiteBalance, shadowColour, exposure, contrast, highlightsShadows, whitesBlacks, levels
  case saturation, softEnds, colourNoise, curves, sharpening, rollShared, presence, mixer, grading
  /// ③'s settings none of the others names: those a newer version adds before it is listed here.
  case otherGrading
  /// The crop and straightening (`composition`, `angle`), ②'s and ③'s alike.
  case crop
  case base, reading
  /// ②'s 画面 (the frame's crop of its own picture, for a picture a file each, `FilmFrame.rect`) and
  /// 去色罩区域 (`analysisRegion`).
  case frameCrop, region
  /// ②'s film base picked by hand, as a place: each frame's own base read again where it was
  /// picked (`AppModel.baseReading`), not the picked frame's reading.
  case basePoint
  var id: String { rawValue }
  /// Given only when chosen, as Lightroom's 拷贝设置 leaves the crop unticked: not by 粘贴, nor by
  /// 选择性粘贴 / 同步 until ticked there; a frame's crop and where its de-masking reads are its own.
  var optIn: Bool { self == .crop || self == .frameCrop || self == .region || self == .basePoint }
  var name: String {
    switch self {
    case .whiteBalance: return "白平衡"
    case .shadowColour: return "阴影冷暖、阴影色调"
    case .exposure: return "曝光"
    case .contrast: return "对比度"
    case .highlightsShadows: return "高光、阴影"
    case .whitesBlacks: return "白色、黑色"
    case .levels: return "色阶"
    case .saturation: return "饱和度"
    case .softEnds: return "柔和的暗部和高光"
    case .colourNoise: return "色彩降噪"
    case .curves: return "曲线"
    case .sharpening: return "锐化"
    case .rollShared: return "整卷同一白平衡、色阶"
    case .presence: return "纹理、清晰度、去朦胧、自然饱和度"
    case .mixer: return "混色器"
    case .grading: return "色彩分级"
    case .otherGrading: return "其他调色"
    case .crop: return "裁切与拉直"
    case .base: return "片基"
    case .reading: return "负片 / 反转片、输入 Gamma"
    case .frameCrop: return "画面（画面裁切）"
    case .region: return "去色罩区域"
    case .basePoint: return "片基取点（各张在同一处重新取样）"
    }
  }
  var scope: SettingsScope {
    switch self {
    case .base, .reading, .frameCrop, .region, .basePoint: return .demasking
    default: return .grading
    }
  }
  /// The groups pasting `scope` gives: ③'s, ②'s, or both. The crop is both steps' (one since
  /// 0.26.20); ②'s 画面, the frame's extent, is no longer pasted.
  static func of(_ scope: SettingsScope) -> [SettingsGroup] {
    allCases.filter { $0 != .frameCrop && (scope == .all || $0.scope == scope || $0 == .crop) }
  }
  /// `o`'s settings of this group in place of `a`'s.
  func take(_ a: inout Adjustments, from o: Adjustments) {
    switch self {
    case .whiteBalance:
      (a.autoWhiteBalance, a.neutralSample, a.neutralPicked, a.bareAsShot) = (o.autoWhiteBalance, o.neutralSample, o.neutralPicked, o.bareAsShot)
      a.autoNeutral = o.autoNeutral == a.autoNeutral ? a.autoNeutral : Adjustments.carried(o.autoNeutral)
      (a.warmth, a.tint, a.slideContrast) = (o.warmth, o.tint, o.slideContrast)
    case .shadowColour: (a.shadowWarmth, a.shadowTint) = (o.shadowWarmth, o.shadowTint)
    case .exposure: a.exposure = o.exposure
    case .contrast: a.contrast = o.contrast
    case .highlightsShadows: (a.highlights, a.shadows) = (o.highlights, o.shadows)
    case .whitesBlacks: (a.whites, a.blacks, a.pressHighlights) = (o.whites, o.blacks, o.pressHighlights)
    case .levels: (a.autoLevels, a.levels, a.ends, a.printLevels) = (o.autoLevels, o.levels, o.ends, o.printLevels)
    case .saturation: a.saturation = o.saturation
    case .softEnds: a.softEnds = o.softEnds
    case .colourNoise: a.colourNoise = o.colourNoise
    case .curves: a.curves = o.curves
    case .sharpening: a.sharpening = o.sharpening
    case .rollShared: (a.sharedBalance, a.sharedLevels, a.rollPrint) = (o.sharedBalance, o.sharedLevels, o.rollPrint)
    case .presence: (a.texture, a.clarity, a.dehaze, a.vibrance) = (o.texture, o.clarity, o.dehaze, o.vibrance)
    case .mixer: a.mixer = o.mixer
    case .grading: a.grading = o.grading
    case .otherGrading:
      // All of ③'s from `o`, then every named group back as it was.
      let kept = a
      a.takeGrading(from: o)
      for g in Self.allCases where g.scope == .grading && g != .otherGrading { g.take(&a, from: kept) }
    // Whether the region follows the crop goes with it: given back as it was where a group is put
    // back (`otherGrading`), a frame's own.
    case .crop: (a.composition, a.angle, a.regionFollowsCrop) = (o.composition, o.angle, o.regionFollowsCrop)
    case .base: (a.base, a.basePicked) = (o.base, o.basePicked)
    case .reading: (a.inputGamma, a.inputIsNegative, a.reversal) = (o.inputGamma, o.inputIsNegative, o.reversal)
    // The frame's own box, not of its settings: given by `AppModel.give`.
    case .frameCrop, .basePoint: break
    case .region: (a.analysisRegion, a.regionFollowsCrop) = (o.analysisRegion, o.regionFollowsCrop)
    }
  }
  /// Whether `a` has this group otherwise than `plain` (a new frame's); curves that change nothing,
  /// as the frame keeps them, are none.
  func isSet(in a: Adjustments, plain: Adjustments = Adjustments()) -> Bool {
    if self == .curves { return a.curves?.normalized != plain.curves?.normalized }
    if self == .levels {
      return a.autoLevels != plain.autoLevels || a.levels?.normalized != plain.levels?.normalized
        || a.printLevels?.normalized != plain.printLevels?.normalized
    }
    var b = plain
    take(&b, from: a)
    // Whether the region follows the crop is the frame's own bookkeeping, not a setting it has.
    b.regionFollowsCrop = plain.regionFollowsCrop
    return b != plain
  }
  /// What `a` has of this group, in a few words, as the sheet lists it beside its name.
  func summary(of a: Adjustments) -> String {
    func signed(_ v: Double) -> String { (v > 0 ? "+" : v < 0 ? "−" : "") + String(format: "%.2f", abs(v)) }
    func joined(_ parts: [String?], or none: String) -> String {
      let said = parts.compactMap { $0 }
      return said.isEmpty ? none : said.joined(separator: " · ")
    }
    switch self {
    case .whiteBalance:
      let how = a.neutralSample != nil ? "中性灰取样" : a.autoWhiteBalance ? (a.balancesByGrays ? "自动（灰像素）" : "自动") : "不自动"
      return joined([how, a.warmth != 0 ? "冷暖 " + signed(a.warmth) : nil, a.tint != 0 ? "绿 / 洋红 " + signed(a.tint) : nil,
        a.slideContrast.map { String(format: "通道反差 红 %.2f · 蓝 %.2f", $0.r, $0.b) }], or: how)
    case .shadowColour: return joined([a.shadowWarmth.map { "冷暖 " + signed($0) }, a.shadowTint.map { "色调 " + signed($0) }], or: "0")
    case .exposure: return signed(a.exposure) + " EV"
    case .contrast: return String(format: "%.2f", a.contrast)
    case .highlightsShadows: return joined([a.highlights.map { "高光 " + signed($0) }, a.shadows.map { "阴影 " + signed($0) }], or: "0")
    case .whitesBlacks:
      return joined([a.whites.map { "白色 " + signed($0) }, a.blacks.map { "黑色 " + signed($0) },
        a.pressHighlights.map { "压高光 " + String(format: "%.2f", $0) }], or: "0")
    case .levels:
      // A negative's automatic ends, which way they are found (`Adjustments.ends`).
      let ends = a.autoLevels && a.inputIsNegative ? "（" + (a.endsByLight ? Adjustments.endsNames.new : Adjustments.endsNames.old) + "）" : ""
      return (a.autoLevels ? "自动" : "不自动") + ends + (a.printLevels?.isIdentity == false ? "，色阶调过" : "")
        + (a.levels?.isIdentity == false ? "，旧的色阶" : "")
    case .saturation: return String(format: "%.2f", a.saturation)
    case .softEnds: return a.softEndsOn ? "开" : "关"
    case .colourNoise: return String(format: "%.2f", a.colourNoiseAmount)
    case .curves: return a.curves.map { $0.isIdentity ? "直线" : "改过" } ?? "直线"
    case .sharpening: return a.sharpening.map { String(format: "%.2f", $0) } ?? "默认"
    case .rollShared: return joined([a.sharedBalance == true ? "白平衡" : nil, a.sharedLevels == true ? "色阶" : nil], or: "各张自己的")
    case .presence:
      return joined([a.texture.map { "纹理 " + signed($0) }, a.clarity.map { "清晰度 " + signed($0) }, a.dehaze.map { "去朦胧 " + signed($0) },
        a.vibrance.map { "自然饱和度 " + signed($0) }], or: "0")
    case .mixer: return a.mixer.map { $0.isIdentity ? "未改" : "改过" } ?? "未改"
    case .grading: return a.grading.map { $0.isIdentity ? "未改" : "改过" } ?? "未改"
    case .otherGrading: return isSet(in: a) ? "改过" : "默认"
    case .crop:
      return joined([a.composition != nil ? "裁过" : nil, a.angle.flatMap { abs($0) > 0.0001 ? String(format: "拉直 %+.1f°", $0) : nil }], or: "不裁切")
    case .frameCrop: return "这张的画面范围"
    case .region: return a.analysisRegion != nil ? "画过" : "跟随画面"
    case .basePoint:
      return a.basePicked.map { String(format: "在 %.0f%%, %.0f%% 处", ($0.x + $0.width / 2) * 100, ($0.y + $0.height / 2) * 100) } ?? "没有手动取点"
    case .base: return a.basePicked != nil ? "取样" : a.base != nil ? "定过" : "自动"
    case .reading: return (a.isSlide ? "反转片" : a.inputIsNegative ? "负片" : "正片") + String(format: " · Gamma %.2g", a.inputGamma)
    }
  }
}

struct DeskProject: Codable {
  var version = 1
  var overviewPath: String
  var overviewDPI: Double
  var physicalWidthMM: Double
  var physicalHeightMM: Double
  var filmName: String
  var profile: FilmProfile
  var scanDPI: Int
  var frames: [FilmFrame]
  var scanBackendID: String? = nil
  var overviewInputGamma: Double? = nil
  /// `overviewPath` relative to the project folder.
  var overviewFile: String? = nil
  /// The roll's name and notes in the library; nil until given.
  var rollName: String? = nil
  var notes: String? = nil
  /// Where its pictures came from (`RollSource`); nil for rolls the app tells by their frames.
  var source: String? = nil
  /// 全卷斜率估计 switched on or off for it; nil, as the kind of roll says (`estimatesSlopesByDefault`).
  var estimateSlopes: Bool? = nil
  /// Saved before 全卷斜率估计: its pictures that are a file each were estimated together. Read only.
  var poolPictures: Bool? = nil
  /// False: its calibrated preset converts as the film it was calibrated from; nil, with it.
  var useCalibration: Bool? = nil
  /// The film's slopes measured off a chart shot on it (`FilmProfile.chartMeasured`) before the
  /// roll's estimate, as chosen in 色卡; nil, the estimate first.
  var chartSlopes: Bool? = nil
  /// The film's colour matrix fitted from that chart (`FilmProfile.colorMatrix`), as chosen in 色卡; nil, none.
  var chartColour: Bool? = nil
  /// The flat fields its frames are divided by (`FilmFrame.flatID`), and those made on it.
  var flats: [FlatProfile]? = nil
  /// The roll's film format as chosen (`FilmFormat`'s raw value); nil, 自动.
  var format: String? = nil
  /// Whether its copies take in the film's edge (`PictureEdges`' raw value); nil, 自动.
  var edges: String? = nil
  /// What each frame (by `FilmFrame.id`) was last exported with; nil, none exported.
  var exports: [String: ExportStamp]? = nil
  /// Each frame's 快照 (by `FilmFrame.id`); nil, none.
  var snapshots: [String: [GradeSnapshot]]? = nil
  /// The roll's previews after the first (its overview, above): one for every holder load added to
  /// it (`FilmFrame.preview`); nil, the first only. Older versions open the first only.
  var previews: [RollPreview]? = nil
  /// The roll's checks the user said not to tell again (`RollCheckItem.id`); nil, none.
  var quietChecks: [String]? = nil
}

/// One of a scanned roll's previews after the first: its file, named as the project names its
/// other files, and how it was read.
struct RollPreview: Codable, Equatable {
  var path: String
  var file: String? = nil
  var dpi: Double
  var widthMM: Double
  var heightMM: Double
  var backendID: String? = nil
  var inputGamma: Double? = nil
}

/// A project names its files by absolute path, which older versions read, and relative to its
/// folder, so the folder can be moved or renamed.
enum ProjectFiles {
  /// `path` relative to `folder`, when it lies inside it.
  static func relative(_ path: String, to folder: URL) -> String? {
    let base = folder.resolvingSymlinksInPath().standardizedFileURL.path
    let file = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    guard file.hasPrefix(base + "/") else { return nil }
    return String(file.dropFirst(base.count + 1))
  }
  /// The file inside the folder under its relative name, else the saved absolute path, else, for
  /// an older project that was moved, the same trailing path components inside the folder.
  static func resolve(_ path: String, relative: String?, in folder: URL) -> String {
    let files = FileManager.default
    if let relative {
      let inside = folder.appendingPathComponent(relative).path
      if files.fileExists(atPath: inside) { return inside }
    }
    if files.fileExists(atPath: path) { return path }
    let parts = URL(fileURLWithPath: path).pathComponents
    for n in stride(from: min(3, parts.count - 1), through: 1, by: -1) {
      let inside = folder.appendingPathComponent(parts.suffix(n).joined(separator: "/")).path
      if files.fileExists(atPath: inside) { return inside }
    }
    return path
  }
}

enum DeskError: LocalizedError {
  case message(String)
  var errorDescription: String? {
    if case .message(let s) = self { return s }
    return nil
  }
}

extension CanvasTool {
  /// The step of ② 去色罩 and ③ 调色 a tool belongs to: ② takes the mask off (the crops, the base,
  /// dust, calibrating the film), ③ grades (the greys, the curves); nil for both, or neither.
  var step: AppModel.ConvertStep? {
    switch self {
    // The crop is each step's: ②'s crops the frame on the film, ③'s the picture (`AppModel.composing`).
    case .region, .base, .dust, .calibrate, .it8: return .demask
    case .neutral, .shadowNeutral, .curve, .curvePick, .heal: return .grade
    default: return nil
    }
  }
}

enum CanvasTool: String, CaseIterable {
  case select = "选择"
  case crop = "画框"
  case region = "去色罩区域"
  case base = "片基"
  case neutral = "中性灰"
  case shadowNeutral = "阴影中性"
  case calibrate = "标定中性点"
  case it8 = "IT8 色卡"
  case dust = "灰尘"
  /// Lightroom's Remove tool (Q): a click or a stroke painted out from a source nearby, healed or cloned.
  case heal = "修复"
  /// Lightroom's targeted adjustment of the curves: a place on the picture held and dragged up or
  /// down moves the curve taken where that place lies on it. Its key is in the curves section.
  case curve = "曲线目标调整"
  /// Capture One's picker under its curve: a click adds a point on the curve taken, or a neutral
  /// point on red, green and blue (`CurvePick`, the mode last chosen). Its key is in the curves section.
  case curvePick = "曲线取点"

  /// The tools a click reads a point of the picture with.
  var picksPoint: Bool {
    self == .base || self == .neutral || self == .shadowNeutral || self == .calibrate || self == .it8 || self == .dust || self == .curvePick
  }

  /// Each tool's SF Symbol. The two samplers differ in glyph and carry a label as well: the
  /// film base is the orange mask, the neutral a grey in the picture.
  var symbol: String {
    switch self {
    case .select: return "cursorarrow"
    case .crop: return "crop"
    case .region: return "camera.metering.matrix"
    case .base: return "eyedropper.full"
    case .neutral: return "eyedropper"
    case .shadowNeutral: return "eyedropper.halffull"
    case .calibrate: return "target"
    case .it8: return "squareshape.split.3x3"
    case .dust: return "aqi.medium"
    case .heal: return "bandage"
    case .curve: return "scope"
    case .curvePick: return CurvePick.point.symbol
    }
  }
  /// Shown next to the symbol in the toolbar.
  var label: String? {
    switch self {
    case .crop: return "画面"
    case .region: return "去色罩"
    case .base: return "片基"
    case .neutral: return "中性灰"
    case .heal: return "修复"
    default: return nil
    }
  }
  /// The colour each of the two crops is drawn in on the picture, and its key tinted with: the
  /// picture's crop amber, the de-masking region cyan.
  var colour: (red: Double, green: Double, blue: Double)? {
    switch self {
    case .crop: return (0.95, 0.71, 0.38)
    case .region: return (0.36, 0.84, 0.96)
    default: return nil
    }
  }
  /// The key that picks the tool while the canvas has focus, as in other image editors.
  var shortcut: String? {
    switch self {
    case .select: return "v"
    case .crop: return "c"
    case .region: return "m"
    case .base: return "b"
    case .neutral: return "n"
    // As in Capture One.
    case .curvePick: return "u"
    // As Lightroom's Remove tool.
    case .heal: return "q"
    case .shadowNeutral, .calibrate, .it8, .dust, .curve: return nil
    }
  }
  var help: String {
    let what: String
    switch self {
    case .select: what = "选择：点接触表上的画面进入单张；单张放大时拖动平移"
    case .crop: what = "画面裁切（琥珀色）：在接触表上拖出新画框；单张中裁切显示和导出的范围"
    case .region: what = "去色罩区域（青色）：在画面里框出算片基、白平衡和色阶用的地方，显示和导出不变"
    case .base: what = "取片基：点未曝光的橙色片基，作为去色罩的基准"
    case .neutral: what = "取中性灰：点画面中应为灰色的地方，校正白平衡"
    case .shadowNeutral: what = "阴影中性：点阴影里应为灰色的地方，设定阴影冷暖和阴影色调，亮处不变"
    case .calibrate: what = "标定中性点：点选灰卡等中性灰，生成这台扫描仪或这次翻拍的预设"
    case .it8: what = "IT8 色卡：按提示点色卡上的 6 个点"
    case .dust: what = "点选灰尘：在单张上点一处灰尘去掉它，点标出的圆圈改成留下或去掉"
    case .heal: what = "修复：像 Lightroom 的移除工具，在单张上点一下或涂一笔去掉污点、划痕、杂物，从旁边自动找一块来补；拖虚线圈换取样的地方"
    case .curve: what = "曲线目标调整：在单张上按住要调的地方上下拖，调它在曲线上的那一段"
    case .curvePick: what = "曲线取点：取曲线点在当前曲线上加一个点；取中性点让点到的灰在它那个亮度上变灰（R、G、B 曲线各加一点）"
    }
    return what + (shortcut.map { " · \($0.uppercased())" } ?? "")
  }
}
/// A roll's film format: how a scan's frames are found, and a copy's size on the film (the loupe's
/// field and the export's dpi), which the camera's pixels do not say.
enum FilmFormat: String, CaseIterable {
  case auto = "自动"
  case mm135 = "135"
  case medium = "120"
  case six45 = "120 · 6×4.5"
  case six6 = "120 · 6×6"
  case six7 = "120 · 6×7"
  case six9 = "120 · 6×9"
  /// The picture's short side on the film, in millimetres: 24 for 135, 56 for 120 whatever its
  /// length. Nil for 自动.
  var shortMM: Double? {
    switch self {
    case .auto: return nil
    case .mm135: return 24
    case .six45: return 41.5
    case .medium, .six6, .six7, .six9: return 56
    }
  }
  /// The picture's long side, where the format says it.
  var longMM: Double? {
    switch self {
    case .auto, .medium: return nil
    case .mm135: return 36
    case .six45, .six6: return 56
    case .six7: return 69.5
    case .six9: return 84
    }
  }
}

extension FilmFormat {
  /// The film's width across, in millimetres: 35 for 135; 61.5 for 120 (its backing paper a
  /// little wider). Nil for 自动.
  var filmWidthMM: Double? {
    switch self {
    case .auto: return nil
    case .mm135: return 35
    default: return 61.5
    }
  }
  /// The formats a roll can be given: 120 of a length not given (`medium`, 「120 其他」) only where
  /// the roll already has it, as an older one may; it opens as it was.
  static func offered(keeping current: FilmFormat) -> [FilmFormat] {
    allCases.filter { $0 != .medium || current == .medium }
  }
  /// The picture's length along the film, in millimetres: 36 on 135; on 120 41.5 for 6×4.5 (its
  /// short side runs along the film), 56, 69.5 and 84. Nil for 自动 and 120 of a length not given.
  var alongMM: Double? {
    switch self {
    case .auto, .medium: return nil
    case .mm135: return 36
    case .six45: return 41.5
    case .six6: return 56
    case .six7: return 69.5
    case .six9: return 84
    }
  }
  /// The picture's side across the film, in millimetres: 24 on 135, 56 on 120 whatever its length.
  var pictureAcrossMM: Double? {
    switch self {
    case .auto: return nil
    case .mm135: return 24
    default: return 56
    }
  }
}

/// What a roll's copies take in round the picture: the film's edge (the rebate with its edge
/// print and, on 135, the sprocket holes) or not. 自动 looks for it in each crop.
enum PictureEdges: String, Codable, CaseIterable {
  case auto = "自动"
  /// The picture alone: no edge looked for, the crop's sides the picture's.
  case picture = "不带"
  /// The film's whole width: across it the crop is the film's width, 35 mm on 135, 61.5 mm on 120.
  case rebate = "带片边"
  /// As a roll's summary says it: nothing for 自动.
  var summary: String {
    switch self {
    case .auto: return ""
    case .picture: return "不带片边"
    case .rebate: return "带片边"
    }
  }
}

func clamp(_ x: Double, _ a: Double = 0, _ b: Double = 1) -> Double { min(b, max(a, x)) }

extension CGRect {
  var area: CGFloat { isNull || isEmpty ? 0 : width * height }
}
