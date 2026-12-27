import CoreGraphics
import Foundation

/// 接片: a film larger than one copy shot, copied as a row of overlapping shots with the camera and
/// the light kept still and only the film moved, put together into one picture.
///
/// Each tile is first read as its own frame reads it (`ImagePipeline.corrected`): the copy light's
/// crosstalk taken out and its flat field divided out, so the light's fall-off, which stays with the
/// camera while the film moves under it, is gone before the tiles meet. Each tile is then found
/// against the one before on their greens: over the whole of both, small, for which way and how far
/// the film moved; then finer and finer; then at full size with the turn between them and the lens's
/// barrel or pincushion, to a few hundredths of a pixel. Their levels are matched where they overlap
/// (the light can flicker between shots), and they are blended across the middle of each overlap.
/// The picture is put back as the sensor read it, the crosstalk mixed in again, so that the roll reads
/// it through the same crosstalk as its other frames, with no flat field of its own.
enum Stitch {
  // MARK: Pixels

  /// 16-bit RGB, rows from the top, little-endian as the machine keeps it.
  final class Pixels {
    let width: Int, height: Int
    let data: UnsafeMutablePointer<UInt16>
    init(width: Int, height: Int) {
      (self.width, self.height) = (width, height)
      let n = max(1, width * height * 3)
      data = .allocate(capacity: n)
      data.initialize(repeating: 0, count: n)
    }
    deinit { data.deallocate() }
    @inline(__always) func at(_ x: Int, _ y: Int, _ c: Int) -> UInt16 { data[(y * width + x) * 3 + c] }
    /// As a picture over these same pixels: they must outlive it.
    var image: CGImage? {
      SensorRaw.rgb48(Data(bytesNoCopy: data, count: width * height * 6, deallocator: .none), width: width, height: height)
    }
  }

  /// The part `crop` (in pixels; nil, all) of `image`, 16 bits a channel with or without alpha in
  /// either byte order, as 16-bit RGB. Anything else is drawn into that first.
  static func pixels(_ image: CGImage, crop: CGRect? = nil) -> Pixels? {
    let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
    let r = (crop ?? bounds).integral.intersection(bounds)
    guard !r.isNull, r.width >= 1, r.height >= 1 else { return nil }
    var source = image
    let direct = image.bitsPerComponent == 16 && !image.bitmapInfo.contains(.floatComponents)
      && (image.bitsPerPixel == 64 || (image.bitsPerPixel == 48 && image.alphaInfo == .none))
    if !direct {
      let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.linearSRGB)!
      guard let ctx = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 16, bytesPerRow: image.width * 8,
        space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)
      else { return nil }
      ctx.draw(image, in: bounds)
      guard let drawn = ctx.makeImage() else { return nil }
      source = drawn
    }
    guard let data = source.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else { return nil }
    let comps = source.bitsPerPixel / 16
    let first = [.first, .premultipliedFirst, .noneSkipFirst].contains(source.alphaInfo) ? 1 : 0
    let little = source.bitmapInfo.rawValue & CGBitmapInfo.byteOrderMask.rawValue == CGBitmapInfo.byteOrder16Little.rawValue
    let rowBytes = source.bytesPerRow, x0 = Int(r.minX), y0 = Int(r.minY), w = Int(r.width), h = Int(r.height)
    let out = Pixels(width: w, height: h)
    withExtendedLifetime(data) {
      DispatchQueue.concurrentPerform(iterations: h) { j in
        let row = bytes + (y0 + j) * rowBytes
        let dst = out.data + j * w * 3
        for i in 0..<w {
          let p = row + ((x0 + i) * comps + first) * 2
          for c in 0..<3 {
            let a = UInt16(p[2 * c]), b = UInt16(p[2 * c + 1])
            dst[i * 3 + c] = little ? a | b << 8 : b | a << 8
          }
        }
      }
    }
    return out
  }

  /// What a frame's own reading does to its picture before anything is measured on it
  /// (`ImagePipeline.corrected`), on `p`, the pixels at `origin` of a file of `full` size (the size
  /// the flat field's grid spans): the crosstalk taken out (a slide's camera colour holding each
  /// channel at its ceiling first), never quite nothing nor past white; the flat field divided out,
  /// never by less than 0.05. Then each channel times `gain`, and with `remix` the crosstalk mixed
  /// back in, as the sensor read it. In place.
  static func takeOutLight(_ p: Pixels, crosstalk: Crosstalk?, flat: FlatField?, full: (width: Int, height: Int),
                           origin: (x: Int, y: Int) = (0, 0), gain: [Float] = [1, 1, 1], remix: Bool = true) {
    let gained = gain != [1, 1, 1]
    guard crosstalk != nil || flat != nil || gained else { return }
    let unmix = crosstalk?.inverse.map { Float($0) }, mix = remix ? crosstalk?.m.map { Float($0) } : nil
    let cap = crosstalk?.ceiling.flatMap { $0.count == 3 ? $0.map { Float($0) } : nil }
    let least: Float = 1 / 65535, w = p.width
    // Each cell's value at its centre, linear between them, held out to the edges: the column and
    // row of the grid each pixel reads, and how far between.
    func axis(_ n: Int, cells: Int, offset: Int, fullN: Int) -> [(Int, Int, Float)] {
      (0..<n).map { k in
        let g = min(max((Double(offset + k) + 0.5) * Double(cells) / Double(max(1, fullN)) - 0.5, 0), Double(cells - 1))
        let i0 = Int(g)
        return (i0, min(i0 + 1, cells - 1), Float(g - Double(i0)))
      }
    }
    let grid = flat.flatMap { f -> (xs: [(Int, Int, Float)], ys: [(Int, Int, Float)], v: [Float], w: Int)? in
      guard f.width > 0, f.height > 0, f.values.count == f.width * f.height * 3 else { return nil }
      return (axis(p.width, cells: f.width, offset: origin.x, fullN: full.width), axis(p.height, cells: f.height, offset: origin.y, fullN: full.height), f.values, f.width)
    }
    DispatchQueue.concurrentPerform(iterations: p.height) { j in
      // The grid's row for this line, between its two rows of cells.
      var line = [Float]()
      if let grid {
        let (y0, y1, t) = grid.ys[j]
        line = (0..<(grid.w * 3)).map { k in grid.v[y0 * grid.w * 3 + k] * (1 - t) + grid.v[y1 * grid.w * 3 + k] * t }
      }
      let row = p.data + j * w * 3
      for i in 0..<w {
        var v = SIMD3<Float>(Float(row[i * 3]), Float(row[i * 3 + 1]), Float(row[i * 3 + 2])) / 65535
        if let cap { v = SIMD3(min(v.x, cap[0]), min(v.y, cap[1]), min(v.z, cap[2])) }
        if let u = unmix {
          v = SIMD3(u[0] * v.x + u[1] * v.y + u[2] * v.z, u[3] * v.x + u[4] * v.y + u[5] * v.z, u[6] * v.x + u[7] * v.y + u[8] * v.z)
          v = SIMD3(min(max(v.x, least), 1), min(max(v.y, least), 1), min(max(v.z, least), 1))
        }
        if let grid {
          let (x0, x1, t) = grid.xs[i]
          let f = SIMD3((0..<3).map { c in line[x0 * 3 + c] * (1 - t) + line[x1 * 3 + c] * t })
          v /= SIMD3(max(f.x, 0.05), max(f.y, 0.05), max(f.z, 0.05))
        }
        if gained { v *= SIMD3(gain[0], gain[1], gain[2]) }
        if let m = mix {
          v = SIMD3(m[0] * v.x + m[1] * v.y + m[2] * v.z, m[3] * v.x + m[4] * v.y + m[5] * v.z, m[6] * v.x + m[7] * v.y + m[8] * v.z)
        }
        for c in 0..<3 { row[i * 3 + c] = UInt16(min(max(v[c] * 65535, 0), 65535).rounded()) }
      }
    }
  }

  // MARK: Planes

  /// One channel of a picture as floats, rows from the top, `scale` pixels of the picture to each
  /// of its points each way (a point the mean of its square).
  struct Plane {
    let width: Int, height: Int
    var v: [Float]
    var scale = 1
    /// How many points along each edge read their surroundings cut off by the edge (`detail`), so
    /// not as the film is: an edge stays where it is on the sensor as the film moves.
    var border = 0
    @inline(__always) func at(_ x: Int, _ y: Int) -> Float { v[y * width + x] }
    /// Read between points; (x, y) within 0…width − 1, 0…height − 1.
    @inline(__always) static func sample(_ p: UnsafePointer<Float>, _ w: Int, _ x: Double, _ y: Double) -> Float {
      let ix = Int(x), iy = Int(y), tx = Float(x - Double(ix)), ty = Float(y - Double(iy))
      let i = iy * w + ix
      let top = p[i] + (p[i + 1] - p[i]) * tx, bottom = p[i + w] + (p[i + w + 1] - p[i + w]) * tx
      return top + (bottom - top) * ty
    }
  }

  /// A picture's green as a plane, as its logarithm (a dense part of a negative weighs as a thin one
  /// does), less its mean.
  static func greens(_ p: Pixels) -> Plane {
    let w = p.width, h = p.height
    var v = [Float](repeating: 0, count: w * h)
    v.withUnsafeMutableBufferPointer { out in
      let o = out.baseAddress!
      DispatchQueue.concurrentPerform(iterations: h) { j in
        for i in 0..<w { o[j * w + i] = log2(Float(p.data[(j * w + i) * 3 + 1]) + 16) }
      }
    }
    let mean = v.reduce(0, +) / Float(max(1, v.count))
    for i in v.indices { v[i] -= mean }
    return Plane(width: w, height: h, v: v)
  }

  /// `p` (at full size) shrunk by `f` each way, each point the mean of its square.
  static func shrink(_ p: Plane, _ f: Int) -> Plane {
    guard f > 1 else { return p }
    let w = p.width / f, h = p.height / f
    var v = [Float](repeating: 0, count: max(0, w * h))
    guard w > 0, h > 0 else { return Plane(width: 0, height: 0, v: [], scale: f) }
    p.v.withUnsafeBufferPointer { src in
      v.withUnsafeMutableBufferPointer { out in
        let s = src.baseAddress!, o = out.baseAddress!
        DispatchQueue.concurrentPerform(iterations: h) { j in
          for i in 0..<w {
            var sum: Float = 0
            for y in (j * f)..<(j * f + f) { for x in (i * f)..<(i * f + f) { sum += s[y * p.width + x] } }
            o[j * w + i] = sum / Float(f * f)
          }
        }
      }
    }
    return Plane(width: w, height: h, v: v, scale: f)
  }

  /// `p` less its mean over `radius` points about each point: edges and texture, not the slow
  /// changes of light (a sky's gradient matches itself however far it is moved).
  static func detail(_ p: Plane, radius: Int) -> Plane {
    let w = p.width, h = p.height, r = max(1, radius)
    guard w > 0, h > 0 else { return p }
    var across = [Float](repeating: 0, count: w * h), out = p
    p.v.withUnsafeBufferPointer { src in
      across.withUnsafeMutableBufferPointer { mid in
        let s = src.baseAddress!, m = mid.baseAddress!
        DispatchQueue.concurrentPerform(iterations: h) { j in
          var sum: Float = 0, n: Float = 0
          for i in 0..<min(w, r + 1) { sum += s[j * w + i]; n += 1 }
          for i in 0..<w {
            m[j * w + i] = sum / n
            if i + r + 1 < w { sum += s[j * w + i + r + 1]; n += 1 }
            if i - r >= 0 { sum -= s[j * w + i - r]; n -= 1 }
          }
        }
      }
    }
    across.withUnsafeBufferPointer { mid in
      out.v.withUnsafeMutableBufferPointer { dst in
        let m = mid.baseAddress!, d = dst.baseAddress!
        DispatchQueue.concurrentPerform(iterations: w) { i in
          var sum: Float = 0, n: Float = 0
          for j in 0..<min(h, r + 1) { sum += m[j * w + i]; n += 1 }
          for j in 0..<h {
            d[j * w + i] -= sum / n
            if j + r + 1 < h { sum += m[(j + r + 1) * w + i]; n += 1 }
            if j - r >= 0 { sum -= m[(j - r) * w + i]; n -= 1 }
          }
        }
      }
    }
    out.border = p.border + r
    return out
  }

  /// What tiles are fitted on (`fit`): their detail within about 24 pixels of the picture. The
  /// light's fall-off, where no flat field took it out, differs from one side of the picture to the
  /// other, so the two sides of an overlap differ by a slow ramp, which a fit on the planes as they
  /// are moves the tiles to make up for (a pixel and a half on a copy of 6×6 without one).
  static func fitted(_ p: Plane) -> Plane { detail(p, radius: max(2, 24 / p.scale)) }

  /// The correlation of `b` with `a` laid on it so that b's point (x, y) is a's (x + dx, y + dy),
  /// over their overlap, reading every `step`-th point each way; −1 where they barely overlap.
  static func correlation(_ a: Plane, _ b: Plane, dx: Int, dy: Int, step: Int = 1) -> Double {
    let x0 = max(0, -dx), x1 = min(b.width, a.width - dx), y0 = max(0, -dy), y1 = min(b.height, a.height - dy)
    guard x1 - x0 >= 4, y1 - y0 >= 4 else { return -1 }
    var sa = 0.0, sb = 0.0, saa = 0.0, sbb = 0.0, sab = 0.0, n = 0
    a.v.withUnsafeBufferPointer { pa in
      b.v.withUnsafeBufferPointer { pb in
        for y in stride(from: y0, to: y1, by: step) {
          var ra: Float = 0, rb: Float = 0, raa: Float = 0, rbb: Float = 0, rab: Float = 0, rn = 0
          let ia = (y + dy) * a.width + dx, ib = y * b.width
          for x in stride(from: x0, to: x1, by: step) {
            let u = pa[ia + x], v = pb[ib + x]
            ra += u; rb += v; raa += u * u; rbb += v * v; rab += u * v; rn += 1
          }
          sa += Double(ra); sb += Double(rb); saa += Double(raa); sbb += Double(rbb); sab += Double(rab); n += rn
        }
      }
    }
    guard n > 16 else { return -1 }
    let N = Double(n), va = saa - sa * sa / N, vb = sbb - sb * sb / N
    guard va > 1e-9 * N, vb > 1e-9 * N else { return -1 }
    return (sab - sa * sb / N) / (va * vb).squareRoot()
  }

  /// Where `b` may lie on `a`, both shrunk alike: the film moved along one side or the other, by a
  /// tenth to all but a twentieth of the picture, and across by up to an eighth. The best few
  /// places, best first, each a peak of its own (no place next to it agrees better), as near the
  /// best as `within` and above `floor`: shrunk this far, a thin overlap can agree as well as the
  /// true one or a little better (a picture whose top and bottom look alike at a glance, roll 1153's
  /// frames 10 and 11, 0.937 against 0.927), which only the fit in detail tells apart.
  static func coarse(_ a: Plane, _ b: Plane, keep: Int = 3, within: Double = 0.15, floor: Double = 0.4) -> [(dx: Int, dy: Int, r: Double)] {
    let w = min(a.width, b.width), h = min(a.height, b.height)
    guard w >= 16, h >= 16 else { return [] }
    var tried = [(Int, Int)]()
    let alongX = max(2, w / 20)...max(2, w - w / 10), acrossY = -(h / 8)...(h / 8)
    for d in alongX { for s in [-1, 1] { for e in acrossY { tried.append((s * d, e)) } } }
    let alongY = max(2, h / 20)...max(2, h - h / 10), acrossX = -(w / 8)...(w / 8)
    for d in alongY { for s in [-1, 1] { for e in acrossX { tried.append((e, s * d)) } } }
    var scores = [Double](repeating: -1, count: tried.count)
    scores.withUnsafeMutableBufferPointer { out in
      let o = out.baseAddress!
      DispatchQueue.concurrentPerform(iterations: tried.count) { k in o[k] = correlation(a, b, dx: tried[k].0, dy: tried[k].1) }
    }
    // Each place's score, to read its neighbours'; the two kinds of move meet where both are short.
    var at = [Int: Double](minimumCapacity: tried.count)
    func key(_ dx: Int, _ dy: Int) -> Int { (dx + 50_000) * 100_000 + dy + 50_000 }
    for (k, t) in tried.enumerated() { at[key(t.0, t.1)] = scores[k] }
    var peaks = [(dx: Int, dy: Int, r: Double)]()
    for (k, t) in tried.enumerated() where scores[k] > floor {
      var top = true
      for j in -1...1 { for i in -1...1 where i != 0 || j != 0 { if let n = at[key(t.0 + i, t.1 + j)], n > scores[k] { top = false } } }
      // A flat top read once.
      if top && !peaks.contains(where: { abs($0.dx - t.0) <= 1 && abs($0.dy - t.1) <= 1 }) { peaks.append((t.0, t.1, scores[k])) }
    }
    peaks.sort { $0.r > $1.r }
    guard let best = peaks.first?.r else { return [] }
    return Array(peaks.prefix { $0.r >= best - within }.prefix(keep))
  }

  /// The best of the offsets within `radius` of `near`, every point read up to about a million.
  static func refine(_ a: Plane, _ b: Plane, near: (Int, Int), radius: Int) -> (dx: Int, dy: Int, r: Double) {
    let overlap = max(1, (b.width - abs(near.0)) * (b.height - abs(near.1)))
    let step = max(1, Int((Double(overlap) / 1_000_000).squareRoot()))
    var tried = [(Int, Int)]()
    for j in -radius...radius { for i in -radius...radius { tried.append((near.0 + i, near.1 + j)) } }
    var scores = [Double](repeating: -1, count: tried.count)
    scores.withUnsafeMutableBufferPointer { out in
      let o = out.baseAddress!
      DispatchQueue.concurrentPerform(iterations: tried.count) { k in o[k] = correlation(a, b, dx: tried[k].0, dy: tried[k].1, step: step) }
    }
    let best = scores.indices.max { scores[$0] < scores[$1] } ?? 0
    return (tried[best].0, tried[best].1, scores[best])
  }

  // MARK: Fitting

  /// The lens's barrel (k < 0) or pincushion (k > 0) on a tile of `width` × `height`: a point `d`
  /// from the middle lies at `d·(1 + k·ρ²)` where it would lie through a perfect lens, ρ its distance
  /// against half the diagonal.
  struct Lens {
    var k: Double
    let cx: Double, cy: Double, n2: Double
    init(k: Double, width: Int, height: Int) {
      self.k = k
      (cx, cy) = (Double(width - 1) / 2, Double(height - 1) / 2)
      n2 = (Double(width * width + height * height)) / 4
    }
    /// Where the point the lens put at `p` would lie through a perfect one.
    @inline(__always) func straight(_ x: Double, _ y: Double) -> (Double, Double) {
      let dx = x - cx, dy = y - cy, s = 1 + k * (dx * dx + dy * dy) / n2
      return (cx + dx * s, cy + dy * s)
    }
    /// Where the lens puts the point a perfect one would put at `u`.
    @inline(__always) func bent(_ x: Double, _ y: Double) -> (Double, Double) {
      let ex = x - cx, ey = y - cy
      guard k != 0 else { return (x, y) }
      let s0 = 1 - k * (ex * ex + ey * ey) / n2
      let dx = ex * s0, dy = ey * s0
      let s = 1 / (1 + k * (dx * dx + dy * dy) / n2)
      return (cx + ex * s, cy + ey * s)
    }
    /// How far the lens moves a corner, in pixels.
    var reach: Double { abs(k) * n2.squareRoot() }
  }

  /// How a tile lies on another, straightened through the lens: its point u lies at R(angle)·u + (x, y).
  struct Rigid: Codable, Equatable {
    var angle: Double
    var x: Double
    var y: Double
    static let none = Rigid(angle: 0, x: 0, y: 0)
    @inline(__always) func apply(_ u: (Double, Double)) -> (Double, Double) {
      let c = cos(angle), s = sin(angle)
      return (c * u.0 - s * u.1 + x, s * u.0 + c * u.1 + y)
    }
    @inline(__always) func invert(_ v: (Double, Double)) -> (Double, Double) {
      let c = cos(angle), s = sin(angle), dx = v.0 - x, dy = v.1 - y
      return (c * dx + s * dy, -s * dx + c * dy)
    }
    /// This, then `inner` before it: a point of the tile `inner` places on this one's tile.
    func after(_ inner: Rigid) -> Rigid {
      let t = apply((inner.x, inner.y))
      return Rigid(angle: angle + inner.angle, x: t.0, y: t.1)
    }
  }

  /// Two tiles found against each other: where `b` lies on `a`, the lens through which, and how
  /// well their greens agree where they overlap (the correlation, 1 alike) and by how much (the
  /// spread of what is left, in log₂ of the green).
  struct Match {
    var rigid: Rigid
    var lens: Double
    var r: Double
    var residual: Double
    /// How much of b lies on a.
    var overlap: Double
  }

  /// Small symmetric systems by elimination with partial pivoting; nil when singular.
  static func solve(_ m: [[Double]], _ v: [Double]) -> [Double]? {
    let n = v.count
    var a = m, b = v
    for c in 0..<n {
      guard let p = (c..<n).max(by: { abs(a[$0][c]) < abs(a[$1][c]) }), abs(a[p][c]) > 1e-12 else { return nil }
      a.swapAt(c, p); b.swapAt(c, p)
      for r in (c + 1)..<n where r < n {
        let f = a[r][c] / a[c][c]
        for k in c..<n { a[r][k] -= f * a[c][k] }
        b[r] -= f * b[c]
      }
    }
    var x = [Double](repeating: 0, count: n)
    for r in stride(from: n - 1, through: 0, by: -1) {
      var s = b[r]
      for k in (r + 1)..<n where k < n { s -= a[r][k] * x[k] }
      x[r] = s / a[r][r]
    }
    return x
  }

  /// `b` found on `a` to a fraction of a pixel, starting from `start`: the turn and shift between
  /// them, and with `fitLens` the lens's barrel or pincushion, by Gauss–Newton on the greens of
  /// their overlap, a's levels allowed to differ from b's by a gain and an offset, the points that
  /// disagree most (dust on the lens or the sensor, which stays with the camera) weighing less.
  /// `planes` are a's and b's planes at each scale, coarsest first; each refines the last.
  static func fit(_ planes: [(a: Plane, b: Plane)], full: (width: Int, height: Int), start: Rigid, lens k0: Double,
                  fitLens: Bool) -> Match? {
    var rigid = start, lens = Lens(k: k0, width: full.width, height: full.height)
    var gain = 1.0, offset = 0.0
    var last: (r: Double, residual: Double, overlap: Double)?
    // The turn about the middle of the overlap, for a well-posed system: v = R(u − m) + m + t.
    for (level, pair) in planes.enumerated() {
      let a = pair.a, b = pair.b, f = Double(a.scale), half = (f - 1) / 2
      // Points near either tile's edges are left out where they do not read as the film does.
      let aEdge = Double(max(1, a.border + 1)), bEdge = max(0, b.border + 1)
      guard a.width > 4, a.height > 4, b.width > 4, b.height > 4 else { continue }
      let final = level == planes.count - 1
      // b's points that lie on a, on b's own grid at this scale.
      func overlapBox() -> (x0: Int, x1: Int, y0: Int, y1: Int) {
        let corners = [(0.0, 0.0), (Double(full.width - 1), 0), (0, Double(full.height - 1)), (Double(full.width - 1), Double(full.height - 1))]
        // a's corners as b sees them.
        let seen = corners.map { c -> (Double, Double) in
          let u = lens.straight(c.0, c.1), back = rigid.invert(u)
          return lens.bent(back.0, back.1)
        }
        let lx = max(0, seen.map(\.0).min()!), hx = min(Double(full.width - 1), seen.map(\.0).max()!)
        let ly = max(0, seen.map(\.1).min()!), hy = min(Double(full.height - 1), seen.map(\.1).max()!)
        return (max(bEdge, Int(((lx - half) / f).rounded(.down))), min(b.width - 1 - bEdge, Int(((hx - half) / f).rounded(.up))),
                max(bEdge, Int(((ly - half) / f).rounded(.down))), min(b.height - 1 - bEdge, Int(((hy - half) / f).rounded(.up))))
      }
      var box = overlapBox()
      guard box.x1 > box.x0 + 2, box.y1 > box.y0 + 2 else { return nil }
      let pivotFull = (half + f * Double(box.x0 + box.x1) / 2, half + f * Double(box.y0 + box.y1) / 2)
      let mU = lens.straight(pivotFull.0, pivotFull.1)
      // t in the pivot form.
      func pivotT(_ g: Rigid) -> (Double, Double) {
        let rm = Rigid(angle: g.angle, x: 0, y: 0).apply(mU)
        return (g.x - mU.0 + rm.0, g.y - mU.1 + rm.1)
      }
      func standard(angle: Double, t: (Double, Double)) -> Rigid {
        let rm = Rigid(angle: angle, x: 0, y: 0).apply(mU)
        return Rigid(angle: angle, x: mU.0 + t.0 - rm.0, y: mU.1 + t.1 - rm.1)
      }
      var angle = rigid.angle, t = pivotT(rigid)
      var limit: Float = .infinity
      for iteration in 0..<(final ? 40 : 20) {
        if iteration > 0 && iteration % 4 == 0 { box = overlapBox() }
        let area = max(1, (box.x1 - box.x0 + 1) * (box.y1 - box.y0 + 1))
        let step = max(1, Int((Double(area) / (final ? 600_000 : 250_000)).squareRoot()))
        let rows = Array(stride(from: box.y0, through: box.y1, by: step))
        let chunks = min(64, max(1, rows.count))
        let params = fitLens ? 6 : 5
        // Each chunk's normal equations, residuals and agreement.
        struct Part { var h = [Double](repeating: 0, count: 36); var g = [Double](repeating: 0, count: 6)
          var rr = 0.0, n = 0, sa = 0.0, sb = 0.0, saa = 0.0, sbb = 0.0, sab = 0.0, sizes = [Float]() }
        var parts = [Part](repeating: Part(), count: chunks)
        let c = cos(angle), s = sin(angle), kNow = lens.k, cut = limit
        let lensNow = lens, tNow = t, gainNow = gain, offsetNow = offset, boxNow = box
        a.v.withUnsafeBufferPointer { pa in
          b.v.withUnsafeBufferPointer { pb in
            parts.withUnsafeMutableBufferPointer { out in
              DispatchQueue.concurrentPerform(iterations: chunks) { ci in
                var part = Part()
                var J = [Double](repeating: 0, count: 6)
                for ri in stride(from: ci, to: rows.count, by: chunks) {
                  let j = rows[ri]
                  for i in stride(from: boxNow.x0, through: boxNow.x1, by: step) {
                    let px = half + f * Double(i), py = half + f * Double(j)
                    let dX = px - lensNow.cx, dY = py - lensNow.cy, rho2d = (dX * dX + dY * dY) / lensNow.n2
                    let ux = lensNow.cx + dX * (1 + kNow * rho2d), uy = lensNow.cy + dY * (1 + kNow * rho2d)
                    let rx = ux - mU.0, ry = uy - mU.1
                    let vx = c * rx - s * ry + mU.0 + tNow.0, vy = s * rx + c * ry + mU.1 + tNow.1
                    let q = lensNow.bent(vx, vy)
                    let ax = (q.0 - half) / f, ay = (q.1 - half) / f
                    guard ax >= aEdge, ay >= aEdge, ax <= Double(a.width - 3) - aEdge + 1, ay <= Double(a.height - 3) - aEdge + 1 else { continue }
                    let A = Plane.sample(pa.baseAddress!, a.width, ax, ay)
                    let gx = Double(Plane.sample(pa.baseAddress!, a.width, ax + 1, ay) - Plane.sample(pa.baseAddress!, a.width, ax - 1, ay)) / (2 * f)
                    let gy = Double(Plane.sample(pa.baseAddress!, a.width, ax, ay + 1) - Plane.sample(pa.baseAddress!, a.width, ax, ay - 1)) / (2 * f)
                    let B = Double(pb[j * b.width + i])
                    let r = Double(A) - (gainNow * B + offsetNow)
                    let ar = Float(abs(r))
                    part.sizes.append(ar)
                    // Huber: past the cut a point counts by its size, not its square.
                    let w = ar <= cut ? 1.0 : Double(cut / ar)
                    let ex = vx - lensNow.cx, ey = vy - lensNow.cy, rho2e = (ex * ex + ey * ey) / lensNow.n2
                    J[0] = gx * (-s * rx - c * ry) + gy * (c * rx - s * ry)
                    J[1] = gx; J[2] = gy
                    J[3] = -B; J[4] = -1
                    if fitLens {
                      let kx = (c * dX - s * dY) * rho2d - ex * rho2e, ky = (s * dX + c * dY) * rho2d - ey * rho2e
                      J[5] = gx * kx + gy * ky
                    }
                    for m in 0..<params {
                      part.g[m] += w * J[m] * r
                      for n in m..<params { part.h[m * 6 + n] += w * J[m] * J[n] }
                    }
                    part.rr += r * r; part.n += 1
                    part.sa += Double(A); part.sb += B; part.saa += Double(A) * Double(A); part.sbb += B * B; part.sab += Double(A) * B
                  }
                }
                out[ci] = part
              }
            }
          }
        }
        let n = parts.reduce(0) { $0 + $1.n }
        guard n > 64 else { return nil }
        var H = [[Double]](repeating: [Double](repeating: 0, count: params), count: params), g = [Double](repeating: 0, count: params)
        for part in parts {
          for m in 0..<params {
            g[m] += part.g[m]
            for k in m..<params { H[m][k] += part.h[m * 6 + k] }
          }
        }
        for m in 0..<params { for k in 0..<m { H[m][k] = H[k][m] } }
        // The cut for the next round: 1.5× the median size of what is left (about one σ of it).
        var all = parts.flatMap(\.sizes)
        let mid = all.count / 2
        if !all.isEmpty { limit = max(1e-4, 1.5 * quickMedian(&all, mid)) }
        let N = Double(n)
        let sa = parts.reduce(0) { $0 + $1.sa }, sb = parts.reduce(0) { $0 + $1.sb }
        let saa = parts.reduce(0) { $0 + $1.saa }, sbb = parts.reduce(0) { $0 + $1.sbb }, sab = parts.reduce(0) { $0 + $1.sab }
        let va = saa - sa * sa / N, vb = sbb - sb * sb / N
        let r = va > 0 && vb > 0 ? (sab - sa * sb / N) / (va * vb).squareRoot() : 0
        let rr = parts.reduce(0) { $0 + $1.rr }
        let covered = Double(n * step * step) / Double(max(1, b.width * b.height))
        last = (r, (rr / N).squareRoot(), covered)
        guard let delta = solve(H, g.map { -$0 }) else { return nil }
        angle += delta[0]
        t = (t.0 + delta[1], t.1 + delta[2])
        gain += delta[3]
        offset += delta[4]
        if fitLens { lens.k += delta[5] }
        // Steps longer than a point of this scale are those of a start too far off: held to one.
        let moved = (delta[1] * delta[1] + delta[2] * delta[2]).squareRoot()
        if moved > f { t = (t.0 - delta[1] * (1 - f / moved), t.1 - delta[2] * (1 - f / moved)) }
        rigid = standard(angle: angle, t: t)
        let span = Double(max(full.width, full.height))
        let still = moved < 0.002 * f && abs(delta[0]) * span < 0.002 * f && (!fitLens || abs(delta[5]) * lens.n2.squareRoot() < 0.002 * f)
        if still && iteration >= 2 { break }
      }
    }
    guard let last else { return nil }
    return Match(rigid: rigid, lens: lens.k, r: last.r, residual: last.residual, overlap: last.overlap)
  }

  /// The `k`-th smallest of `v` (reordered), in linear time on average.
  static func quickMedian(_ v: inout [Float], _ k: Int) -> Float {
    var lo = 0, hi = v.count - 1
    while lo < hi {
      let pivot = v[(lo + hi) / 2]
      var i = lo, j = hi
      while i <= j {
        while v[i] < pivot { i += 1 }
        while v[j] > pivot { j -= 1 }
        if i <= j { v.swapAt(i, j); i += 1; j -= 1 }
      }
      if k <= j { hi = j } else if k >= i { lo = i } else { return v[k] }
    }
    return v[k]
  }

  /// The scales a tile's plane is looked at, from `coarsest` down to full size, each about half the last.
  static func scales(from coarsest: Int) -> [Int] {
    var out = [coarsest], f = coarsest
    while f > 1 { f = max(1, f / 2); out.append(f) }
    return out
  }

  /// The least share of `b` a fit may end with on `a`: the coarse search starts at a tenth, and a fit
  /// that slid well under it (roll 1153's 10 and 11 fitted at 6.7% where they overlap by 58%) has
  /// found a thin band that only looks alike.
  static let leastOverlap = 0.08

  /// Where `b` lies on `a` (their greens at full size, `greens`): found coarse to fine, then fitted,
  /// from each of the few places the coarse search leaves (`coarse`), the one that fits best kept.
  /// `lens` given, the lens is held there; nil, it is fitted too. Nil when they do not overlap well
  /// enough to tell.
  static func align(_ a: Plane, _ b: Plane, lens: Double?) -> Match? {
    let side = max(a.width, a.height)
    let coarsest = max(1, Int((Double(side) / 192).rounded(.up)))
    let levels = scales(from: coarsest)
    var shrunk = [Int: (a: Plane, b: Plane)]()
    func planes(_ f: Int) -> (a: Plane, b: Plane) {
      if let kept = shrunk[f] { return kept }
      let made = (shrink(a, f), shrink(b, f))
      shrunk[f] = made
      return made
    }
    // Correlated on their detail, about 2% of the picture across.
    func detailed(_ f: Int) -> (a: Plane, b: Plane) {
      let p = planes(f), r = max(2, side / f / 48)
      return (detail(p.a, radius: r), detail(p.b, radius: r))
    }
    let top = detailed(coarsest)
    let fine = levels.filter { $0 <= 4 }
    var stack: [(a: Plane, b: Plane)]?
    func followed(_ place: (dx: Int, dy: Int, r: Double)) -> Match? {
      var found = place, f = coarsest
      // Down to a half of the picture's points each way by correlation, then fitted from a quarter.
      for next in levels.dropFirst() where next >= 2 {
        let p = detailed(next)
        let ratio = Double(f) / Double(next)
        let near = (Int((Double(found.dx) * ratio).rounded()), Int((Double(found.dy) * ratio).rounded()))
        found = refine(p.a, p.b, near: near, radius: Int(ratio.rounded(.up)) + 1)
        f = next
      }
      // Two pictures that only look alike at a glance (a sky on a sky) agree no better in detail.
      guard f == coarsest || found.r > 0.5 else { return nil }
      let start = Rigid(angle: 0, x: Double(found.dx * f), y: Double(found.dy * f))
      if stack == nil {
        stack = (fine.isEmpty ? [1] : fine).map { f -> (a: Plane, b: Plane) in
          let p = planes(f)
          return (fitted(p.a), fitted(p.b))
        }
      }
      guard let match = fit(stack!, full: (a.width, a.height), start: start, lens: lens ?? 0, fitLens: lens == nil),
        match.r > 0.5, match.overlap >= leastOverlap
      else { return nil }
      return match
    }
    var best: Match?
    for place in coarse(top.a, top.b) {
      if let m = followed(place), m.r > (best?.r ?? -1) { best = m }
    }
    return best
  }
}

// MARK: Putting the tiles together

extension Stitch {
  /// A tile to put in: its picture and how its frame reads it.
  struct Tile {
    var url: URL
    var crosstalk: Crosstalk?
    var flat: FlatField?
    /// The part of the file that is picture (`FilmFrame.pictureArea`); nil all of it.
    var area: NormalRect?
  }

  /// What a stitch came to.
  struct Report {
    var width: Int, height: Int
    /// Where the picture's top left lies on the first tile, straightened.
    var origin: (x: Double, y: Double)
    /// Each tile's place on the first, straightened through the lens.
    var placed: [Rigid]
    /// The lens's barrel or pincushion taken out (`Lens.k`), and how far it moved a corner.
    var lens: Double
    var lensReach: Double
    /// Each tile's levels against the first's, red, green and blue.
    var gains: [[Float]]
    /// The worst pair's agreement where they overlap (1 alike).
    var worstAgreement: Double
    /// Each seam's largest touch-up (`Seam`), in pixels; 0 where none was needed.
    var seams: [Double]
    /// Whether the tiles were resampled (turned, or the lens taken out), or put down pixel for pixel.
    var resampled: Bool
    /// The film moved along the picture's long side as copied (x), or across it.
    var alongX: Bool
    /// The largest turn of any tile against the first, in degrees.
    var largestTurn: Double { placed.map { abs($0.angle) * 180 / .pi }.max() ?? 0 }
    /// How far the levels of the tiles differed, at most, as a fraction.
    var largestGain: Double { gains.flatMap { $0 }.map { abs(Double($0) - 1) }.max() ?? 0 }
  }

  /// A tile read as its frame reads it: the light taken out, each channel times `gain`, and with
  /// `remix` the crosstalk mixed back in.
  static func read(_ tile: Tile, gain: [Float] = [1, 1, 1], remix: Bool) throws -> Pixels {
    let image = try ImagePipeline.shared.loadDecoded(tile.url)
    let crop = (tile.area ?? .full).pixels(CGSize(width: image.width, height: image.height))
    guard let p = pixels(image, crop: crop) else { throw DeskError.message("读不了 \(tile.url.lastPathComponent)") }
    takeOutLight(p, crosstalk: tile.crosstalk, flat: tile.flat, full: (image.width, image.height),
      origin: (Int(crop.minX), Int(crop.minY)), gain: gain, remix: remix)
    return p
  }

  /// A small copy of `p`, `scale` pixels to a point each way, red, green and blue from 0 to 1.
  struct Thumb {
    let width: Int, height: Int, scale: Int
    var v: [Float]
    /// Read between points; nil outside.
    func sample(_ x: Double, _ y: Double) -> SIMD3<Float>? {
      guard x >= 0, y >= 0, x < Double(width - 1), y < Double(height - 1) else { return nil }
      let ix = Int(x), iy = Int(y), tx = Float(x - Double(ix)), ty = Float(y - Double(iy))
      func at(_ i: Int, _ j: Int) -> SIMD3<Float> { let k = (j * width + i) * 3; return SIMD3(v[k], v[k + 1], v[k + 2]) }
      let top = at(ix, iy) + (at(ix + 1, iy) - at(ix, iy)) * tx, bottom = at(ix, iy + 1) + (at(ix + 1, iy + 1) - at(ix, iy + 1)) * tx
      return top + (bottom - top) * ty
    }
  }
  static func thumb(_ p: Pixels, scale f: Int) -> Thumb {
    let w = p.width / f, h = p.height / f
    var v = [Float](repeating: 0, count: max(0, w * h * 3))
    v.withUnsafeMutableBufferPointer { out in
      let o = out.baseAddress!
      DispatchQueue.concurrentPerform(iterations: h) { j in
        for i in 0..<w {
          var s = SIMD3<Float>(0, 0, 0)
          for y in (j * f)..<(j * f + f) { for x in (i * f)..<(i * f + f) {
            let k = (y * p.width + x) * 3
            s += SIMD3(Float(p.data[k]), Float(p.data[k + 1]), Float(p.data[k + 2]))
          } }
          s /= Float(f * f) * 65535
          o[(j * w + i) * 3] = s.x; o[(j * w + i) * 3 + 1] = s.y; o[(j * w + i) * 3 + 2] = s.z
        }
      }
    }
    return Thumb(width: w, height: h, scale: f, v: v)
  }

  /// Each channel of `a` against `b` where `b` lies on it (`match`): the median ratio over the
  /// overlap, where both are well above nothing and below white.
  static func gain(_ a: Thumb, _ b: Thumb, match: Match, lens: Lens) -> [Float] {
    var ratios: [[Float]] = [[], [], []]
    let f = Double(b.scale), half = (f - 1) / 2
    for j in 0..<b.height { for i in 0..<b.width {
      let u = lens.straight(half + f * Double(i), half + f * Double(j)), v = match.rigid.apply(u), q = lens.bent(v.0, v.1)
      guard let av = a.sample((q.0 - half) / f, (q.1 - half) / f) else { continue }
      let k = (j * b.width + i) * 3
      for c in 0..<3 {
        let bv = b.v[k + c]
        if av[c] > 0.01, bv > 0.01, av[c] < 0.92, bv < 0.92 { ratios[c].append(av[c] / bv) }
      }
    } }
    return ratios.map { r in
      guard r.count >= 16 else { return 1 }
      var r = r
      return quickMedian(&r, r.count / 2)
    }
  }

  /// A tile's straight edges where they lie on the first tile, inward: the furthest out its left,
  /// right, top and bottom reach anywhere along them is where it covers all the way.
  static func inner(_ placed: Rigid, lens: Lens, width w: Int, height h: Int) -> (left: Double, right: Double, top: Double, bottom: Double) {
    let n = 17
    func at(_ x: Double, _ y: Double) -> (Double, Double) { placed.apply(lens.straight(x, y)) }
    let ys = (0..<n).map { Double(h - 1) * Double($0) / Double(n - 1) }, xs = (0..<n).map { Double(w - 1) * Double($0) / Double(n - 1) }
    return (ys.map { at(0, $0).0 }.max()!, ys.map { at(Double(w - 1), $0).0 }.min()!,
            xs.map { at($0, 0).1 }.max()!, xs.map { at($0, Double(h - 1)).1 }.min()!)
  }

  /// Where the tiles go, all on the first's grid: the picture's size and where its top left lies,
  /// each tile's place, the order along the row, and where each meets the next (a band about the
  /// middle of their overlap, along the row).
  struct Layout {
    var width: Int, height: Int
    var origin: (x: Double, y: Double)
    var placed: [Rigid]
    var order: [Int]
    var bands: [(centre: Double, half: Double)]
    var alongX: Bool
    var exact: Bool
  }

  static func layout(placed given: [Rigid], lens: Lens, width w: Int, height h: Int) throws -> Layout {
    var placed = given
    let span = Double(max(w, h))
    // Put down pixel for pixel when nothing turned and the lens is left as it is: a shift of under
    // half a pixel between tiles shows nowhere, and no resampling softens the picture.
    let exact = lens.k == 0 && placed.allSatisfy { abs($0.angle) * span <= 0.3 }
    if exact { placed = placed.map { Rigid(angle: 0, x: $0.x.rounded(), y: $0.y.rounded()) } }
    let first = placed.first ?? .none, last = placed.last ?? .none
    let alongX = abs(last.x - first.x) >= abs(last.y - first.y)
    let edges = placed.map { inner($0, lens: lens, width: w, height: h) }
    let centre = placed.map { $0.apply(lens.straight(Double(w - 1) / 2, Double(h - 1) / 2)) }
    let order = placed.indices.sorted { alongX ? centre[$0].0 < centre[$1].0 : centre[$0].1 < centre[$1].1 }
    func start(_ k: Int) -> Double { alongX ? edges[k].left : edges[k].top }
    func end(_ k: Int) -> Double { alongX ? edges[k].right : edges[k].bottom }
    for (a, b) in zip(order, order.dropFirst()) where start(b) > end(a) - 8 {
      throw DeskError.message("第 \(min(a, b) + 1) 张和第 \(max(a, b) + 1) 张之间没有重叠：每张要和下一张重叠一段（至少十分之一）")
    }
    let alongStart = start(order[0]).rounded(.up), alongEnd = end(order[order.count - 1]).rounded(.down)
    let acrossStart = (alongX ? edges.map(\.top).max()! : edges.map(\.left).max()!).rounded(.up)
    let acrossEnd = (alongX ? edges.map(\.bottom).min()! : edges.map(\.right).min()!).rounded(.down)
    let along = Int(alongEnd - alongStart) + 1, across = Int(acrossEnd - acrossStart) + 1
    guard along > 0, across > Int(Double(alongX ? h : w) * 0.5) else {
      throw DeskError.message("各张上下错开太多，拼不出完整的一排")
    }
    var bands = zip(order, order.dropFirst()).map { a, b -> (centre: Double, half: Double) in
      let s = start(b) - alongStart, e = end(a) - alongStart
      return ((s + e) / 2, max(1, (e - s) / 4))
    }
    // No band reaching into the next.
    for i in bands.indices.dropLast() {
      let room = (bands[i + 1].centre - bands[i].centre) / 2 - 1
      bands[i].half = max(1, min(bands[i].half, room))
      bands[i + 1].half = max(1, min(bands[i + 1].half, room))
    }
    return Layout(width: alongX ? along : across, height: alongX ? across : along,
      origin: alongX ? (alongStart, acrossStart) : (acrossStart, alongStart), placed: placed, order: order, bands: bands,
      alongX: alongX, exact: exact)
  }

  /// What is left over where two tiles meet, once each is where the fit puts it: film that does not
  /// lie flat (its edges curling, differently each time it is moved) and what the lens's one number
  /// leaves of it, a pixel or two, mostly towards the film's edges. Measured block by block down
  /// the middle of the band (`shift(at:)`, a point of the canvas across the row), it is what moves
  /// the second tile onto the first there.
  struct Seam {
    var at: [Double] = []
    var dx: [Double] = []
    var dy: [Double] = []
    /// How far past the first and last block the way they were going is followed (a block's side).
    var reach = 0.0
    /// The shift at `s` across the row: between the blocks measured; past the first and last, on
    /// as the two nearest go for `reach`, then held.
    func shift(_ s: Double) -> (Double, Double) {
      guard let first = at.first, let last = at.last else { return (0, 0) }
      let n = at.count
      if s <= first || s >= last {
        let (i, j) = s <= first ? (0, min(1, n - 1)) : (n - 1, max(0, n - 2))
        guard i != j else { return (dx[i], dy[i]) }
        let past = min(abs(s - at[i]), reach) / abs(at[i] - at[j])
        return (dx[i] + (dx[i] - dx[j]) * past, dy[i] + (dy[i] - dy[j]) * past)
      }
      var lo = 0, hi = at.count - 1
      while hi - lo > 1 { let m = (lo + hi) / 2; if at[m] <= s { lo = m } else { hi = m } }
      let t = (s - at[lo]) / (at[hi] - at[lo])
      return (dx[lo] + (dx[hi] - dx[lo]) * t, dy[lo] + (dy[hi] - dy[lo]) * t)
    }
    /// The largest shift, in pixels.
    var largest: Double { zip(dx, dy).map { ($0 * $0 + $1 * $1).squareRoot() }.max() ?? 0 }
  }

  /// The seam where `b` meets `a` in `band` (their `fitted` planes, at any one scale, and where the
  /// layout puts each): each block down the middle of the band found by itself, `b` moved onto `a`
  /// by Gauss–Newton as `fit` does with nothing but a shift; blocks with too little in them to tell,
  /// or that disagree with those beside them, left out. Nil when too few blocks could tell.
  static func seam(_ a: Plane, _ b: Plane, placed: (a: Rigid, b: Rigid), lens: Lens, layout: Layout,
                   band: (centre: Double, half: Double)) -> Seam? {
    let f = Double(a.scale), half = (f - 1) / 2
    let across = Double(layout.alongX ? layout.height : layout.width)
    // Square blocks half as wide as the band (within reason), half overlapping down it, out to
    // where the picture ends.
    let side = min(max(band.half, 16 * f), 128 * f)
    let step = f, count = Int(side / step)
    guard count >= 8, across > side else { return nil }
    let starts = Array(stride(from: side * 0.3, through: across - side * 0.3, by: side / 2))
    // Canvas point → a plane's point, nil off its picture.
    @inline(__always) func onto(_ p: Plane, _ g: Rigid, _ x: Double, _ y: Double) -> (Double, Double)? {
      let u = g.invert((layout.origin.x + x, layout.origin.y + y)), q = lens.bent(u.0, u.1)
      let px = (q.0 - half) / f, py = (q.1 - half) / f, edge = Double(p.border + 1)
      guard px >= edge, py >= edge, px <= Double(p.width - 2) - edge, py <= Double(p.height - 2) - edge else { return nil }
      return (px, py)
    }
    var found = [(at: Double, dx: Double, dy: Double)?](repeating: nil, count: starts.count)
    a.v.withUnsafeBufferPointer { pa in
      b.v.withUnsafeBufferPointer { pb in
        found.withUnsafeMutableBufferPointer { out in
          DispatchQueue.concurrentPerform(iterations: starts.count) { bi in
            let s = starts[bi]
            // The block's points, and a's reading at each.
            var points = [(x: Double, y: Double, A: Double)]()
            points.reserveCapacity(count * count)
            for j in 0..<count { for i in 0..<count {
              let along = band.centre - side / 2 + (Double(i) + 0.5) * step, down = s - side / 2 + (Double(j) + 0.5) * step
              let x = layout.alongX ? along : down, y = layout.alongX ? down : along
              guard let q = onto(a, placed.a, x, y) else { continue }
              points.append((x, y, Double(Plane.sample(pa.baseAddress!, a.width, q.0, q.1))))
            } }
            guard points.count >= count * count / 2 else { return }
            var d = (0.0, 0.0), gain = 1.0, offset = 0.0, limit = Double.infinity
            var r = 0.0, settled = false
            for iteration in 0..<12 {
              var h = [Double](repeating: 0, count: 16), g = [Double](repeating: 0, count: 4)
              var sizes = [Double](), n = 0.0, sa = 0.0, sb = 0.0, saa = 0.0, sbb = 0.0, sab = 0.0
              sizes.reserveCapacity(points.count)
              for p in points {
                let x = p.x + d.0, y = p.y + d.1
                guard let q = onto(b, placed.b, x, y), let qx0 = onto(b, placed.b, x - step, y), let qx1 = onto(b, placed.b, x + step, y),
                  let qy0 = onto(b, placed.b, x, y - step), let qy1 = onto(b, placed.b, x, y + step) else { continue }
                let B = Double(Plane.sample(pb.baseAddress!, b.width, q.0, q.1))
                let bx = Double(Plane.sample(pb.baseAddress!, b.width, qx1.0, qx1.1) - Plane.sample(pb.baseAddress!, b.width, qx0.0, qx0.1)) / (2 * step)
                let by = Double(Plane.sample(pb.baseAddress!, b.width, qy1.0, qy1.1) - Plane.sample(pb.baseAddress!, b.width, qy0.0, qy0.1)) / (2 * step)
                let res = p.A - (gain * B + offset), size = abs(res)
                sizes.append(size)
                let w = size <= limit ? 1.0 : limit / size
                let J = [-gain * bx, -gain * by, -B, -1.0]
                for m in 0..<4 {
                  g[m] += w * J[m] * res
                  for k in m..<4 { h[m * 4 + k] += w * J[m] * J[k] }
                }
                n += 1; sa += p.A; sb += B; saa += p.A * p.A; sbb += B * B; sab += p.A * B
              }
              guard n >= Double(count * count) * 0.4 else { return }
              for m in 0..<4 { for k in 0..<m { h[m * 4 + k] = h[k * 4 + m] } }
              let va = saa - sa * sa / n, vb = sbb - sb * sb / n
              r = va > 0 && vb > 0 ? (sab - sa * sb / n) / (va * vb).squareRoot() : 0
              sizes.sort()
              limit = max(1e-4, 1.5 * sizes[sizes.count / 2])
              guard let delta = solve((0..<4).map { m in (0..<4).map { h[m * 4 + $0] } }, g.map { -$0 }) else { return }
              let moved = (delta[0] * delta[0] + delta[1] * delta[1]).squareRoot()
              // A block that has to go far is one that does not see the same thing.
              let scale = moved > f ? f / moved : 1
              d = (d.0 + delta[0] * scale, d.1 + delta[1] * scale)
              gain += delta[2]; offset += delta[3]
              guard (d.0 * d.0 + d.1 * d.1).squareRoot() < 8 else { return }
              if moved < 0.003 && iteration >= 1 { settled = true; break }
            }
            guard settled, r > 0.6 else { return }
            out[bi] = (s, d.0, d.1)
          }
        }
      }
    }
    var kept = found.compactMap { $0 }
    // Blocks that disagree with those beside them (most of one on the film's edge, half on a dust
    // speck) are left out: each against the middle of its five nearest.
    func middle(_ v: [Double]) -> Double { let s = v.sorted(); return s[s.count / 2] }
    kept = kept.indices.filter { i in
      let near = kept[max(0, i - 2)...min(kept.count - 1, i + 2)]
      let mx = middle(near.map(\.dx)), my = middle(near.map(\.dy))
      return abs(kept[i].dx - mx) < 0.75 && abs(kept[i].dy - my) < 0.75
    }.map { kept[$0] }
    guard kept.count >= 3 else { return nil }
    // Each a little smoothed with those beside it.
    var seam = Seam(reach: side)
    for i in kept.indices {
      let l = kept[max(0, i - 1)], m = kept[i], h = kept[min(kept.count - 1, i + 1)]
      seam.at.append(m.at)
      seam.dx.append((l.dx + 2 * m.dx + h.dx) / 4)
      seam.dy.append((l.dy + 2 * m.dy + h.dy) / 4)
    }
    return seam
  }

  /// Tile `p` put down on `canvas` where `placed` puts it, from the middle of the band where it
  /// meets the one before (`enter`, blended in across it) to the far side of the band where the
  /// next meets it (`leave`, which the next blends over). With `seam`, moved onto the one before
  /// where they meet: all the way through the band, less and less past it, none `length` further.
  static func draw(_ p: Pixels, into canvas: Pixels, placed g: Rigid, lens: Lens, layout: Layout,
                   enter: (centre: Double, half: Double)?, leave: (centre: Double, half: Double)?,
                   seam: (Seam, length: Double)? = nil) {
    let count = layout.alongX ? canvas.width : canvas.height
    let lo = max(0, enter.map { Int(($0.centre - $0.half).rounded(.down)) } ?? 0)
    let hi = min(count - 1, leave.map { Int(($0.centre + $0.half).rounded(.up)) } ?? count - 1)
    guard lo <= hi else { return }
    let rows = layout.alongX ? 0..<canvas.height : lo..<(hi + 1)
    let cols = layout.alongX ? lo..<(hi + 1) : 0..<canvas.width
    let W = p.width, H = p.height, cw = canvas.width
    let ox = Int(layout.origin.x - g.x), oy = Int(layout.origin.y - g.y)
    let c = cos(g.angle), s = sin(g.angle)
    @inline(__always) func cubic(_ t: Float) -> SIMD4<Float> {
      let t2 = t * t, t3 = t2 * t
      return SIMD4((-t3 + 2 * t2 - t) / 2, (3 * t3 - 5 * t2 + 2) / 2, (-3 * t3 + 4 * t2 + t) / 2, (t3 - t2) / 2)
    }
    DispatchQueue.concurrentPerform(iterations: rows.count) { r in
      let Y = rows.lowerBound + r
      let out = canvas.data + Y * cw * 3
      for X in cols {
        let u = Double(layout.alongX ? X : Y)
        var w: Float = 1
        if let enter, u < enter.centre + enter.half {
          let t = Float(min(max((u - (enter.centre - enter.half)) / (2 * enter.half), 0), 1))
          w = t * t * (3 - 2 * t)
        }
        var v = SIMD3<Float>(0, 0, 0)
        var moved = (0.0, 0.0)
        if let seam, let enter {
          let from = enter.centre + enter.half
          var t = 1.0
          if u > from { t = max(0, 1 - (u - from) / seam.length); t = t * t * (3 - 2 * t) }
          if t > 0 { let d = seam.0.shift(Double(layout.alongX ? Y : X)); moved = (d.0 * t, d.1 * t) }
        }
        if layout.exact && moved == (0, 0) {
          let sx = min(max(X + ox, 0), W - 1), sy = min(max(Y + oy, 0), H - 1), k = (sy * W + sx) * 3
          v = SIMD3(Float(p.data[k]), Float(p.data[k + 1]), Float(p.data[k + 2]))
        } else {
          let gx = layout.origin.x + Double(X) + moved.0 - g.x, gy = layout.origin.y + Double(Y) + moved.1 - g.y
          let q = lens.bent(c * gx + s * gy, -s * gx + c * gy)
          let fx = q.0.rounded(.down), fy = q.1.rounded(.down)
          let wx = cubic(Float(q.0 - fx)), wy = cubic(Float(q.1 - fy)), ix = Int(fx), iy = Int(fy)
          for j in 0..<4 {
            let yy = min(max(iy - 1 + j, 0), H - 1)
            var line = SIMD3<Float>(0, 0, 0)
            for i in 0..<4 {
              let xx = min(max(ix - 1 + i, 0), W - 1), k = (yy * W + xx) * 3
              line += SIMD3(Float(p.data[k]), Float(p.data[k + 1]), Float(p.data[k + 2])) * wx[i]
            }
            v += line * wy[j]
          }
        }
        let k = X * 3
        if w < 1 { v = SIMD3(Float(out[k]), Float(out[k + 1]), Float(out[k + 2])) * (1 - w) + v * w }
        for ch in 0..<3 { out[k + ch] = UInt16(min(max(v[ch], 0), 65535).rounded()) }
      }
    }
  }

  /// The largest picture written: a TIFF without its 64-bit form holds under 4 GB.
  static let largestBytes = 3_900_000_000

  /// `tiles`, in the order shot, put together into a 16-bit TIFF at `out`, read through the first's
  /// crosstalk as the sensor read it. `progress` hears what is being done, from this thread.
  static func run(_ tiles: [Tile], to out: URL, progress: (String) -> Void = { _ in }) throws -> Report {
    guard tiles.count >= 2 else { throw DeskError.message("接片要至少两张") }
    let n = tiles.count
    var size: (width: Int, height: Int)?
    var thumbs = [Thumb](), halves = [Plane](), first = [Match]()
    var previous: Plane?
    for (k, tile) in tiles.enumerated() {
      progress("接片：读第 \(k + 1) / \(n) 张…")
      // Each file let go as soon as it is read: one work item, the whole stitch, kept every
      // decoded file (a third of a gigabyte each) until it ended.
      let g = try autoreleasepool { () throws -> Plane in
        let p = try read(tile, remix: false)
        if let size, size.width != p.width || size.height != p.height { throw DeskError.message("第 \(k + 1) 张和第 1 张大小不同，接不了") }
        size = (p.width, p.height)
        thumbs.append(thumb(p, scale: 8))
        return greens(p)
      }
      halves.append(fitted(shrink(g, 2)))
      if let a = previous {
        progress("接片：找第 \(k) 和第 \(k + 1) 张的重叠…")
        guard let m = align(a, g, lens: nil) else {
          throw DeskError.message("第 \(k) 张和第 \(k + 1) 张找不到重叠：要按拍的顺序选，每张和下一张重叠一段（至少十分之一）")
        }
        first.append(m)
      }
      previous = g
    }
    previous = nil
    guard let size else { throw DeskError.message("接片要至少两张") }
    // One lens for all: the pairs' middle reading, kept only where it is the same lens pair to pair
    // and moves a corner more than a third of a pixel and less than 40 (more is no lens of this kind).
    let ks = first.map(\.lens).sorted()
    var k = ks[ks.count / 2]
    let probe = Lens(k: k, width: size.width, height: size.height)
    let agree = ks.allSatisfy { abs($0 - k) * probe.n2.squareRoot() < max(1, probe.reach * 0.5) }
    if probe.reach < 0.33 || probe.reach > 40 || !agree { k = 0 }
    let lens = Lens(k: k, width: size.width, height: size.height)
    // Each pair again with that lens, at half size, from where they were found.
    progress("接片：统一镜头畸变，再对一次…")
    var matches = [Match]()
    for (i, m) in first.enumerated() {
      guard let again = fit([(halves[i], halves[i + 1])], full: size, start: m.rigid, lens: k, fitLens: false) else {
        throw DeskError.message("第 \(i + 1) 张和第 \(i + 2) 张对不齐")
      }
      matches.append(again)
    }
    var placed = [Rigid.none], gains: [[Float]] = [[1, 1, 1]]
    for (i, m) in matches.enumerated() {
      placed.append(placed[placed.count - 1].after(m.rigid))
      let ratio = gain(thumbs[i], thumbs[i + 1], match: m, lens: lens)
      gains.append((0..<3).map { gains[gains.count - 1][$0] * ratio[$0] })
    }
    let layout = try layout(placed: placed, lens: lens, width: size.width, height: size.height)
    // Where each tile meets the next, what the fit leaves: a seam of half a pixel or more is put right
    // on the second tile, through the band and fading out past it, before the next band.
    progress("接片：对齐接缝…")
    var seams = [Seam?](repeating: nil, count: layout.bands.count)
    for (rank, band) in layout.bands.enumerated() {
      let ta = layout.order[rank], tb = layout.order[rank + 1]
      // Put down pixel for pixel, a seam of under half a pixel is left as it is rather than resampled.
      let found = seam(halves[ta], halves[tb], placed: (layout.placed[ta], layout.placed[tb]), lens: lens, layout: layout, band: band)
      if let found, found.largest >= (layout.exact ? 0.5 : 0.25) { seams[rank] = found }
    }
    halves = []
    let bytes = layout.width * layout.height * 6
    guard bytes <= largestBytes else {
      throw DeskError.message(String(format: "接出来有 %d×%d（%.1f GB），超过 TIFF 能存的 4 GB：少接几张，或用单张或 4 张像素位移拍", layout.width, layout.height, Double(bytes) / 1e9))
    }
    let folder = out.deletingLastPathComponent()
    let free = (try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage ?? .max
    guard free > Int64(bytes) + 200_000_000 else {
      throw DeskError.message(String(format: "磁盘空间不够放接好的图（约 %.1f GB）", Double(bytes) / 1e9))
    }
    let canvas = Pixels(width: layout.width, height: layout.height)
    for (rank, t) in layout.order.enumerated() {
      progress("接片：放第 \(t + 1) / \(n) 张…")
      let enter = rank == 0 ? nil : layout.bands[rank - 1], leave = rank == layout.order.count - 1 ? nil : layout.bands[rank]
      // Faded out over as much again as the two tiles overlap, and before the band with the next.
      var touch: (Seam, length: Double)?
      if let enter, let s = seams[rank - 1] {
        let room = (leave.map { $0.centre - $0.half } ?? Double(layout.alongX ? layout.width : layout.height)) - (enter.centre + enter.half)
        touch = (s, max(1, min(4 * enter.half, room)))
      }
      try autoreleasepool {
        let p = try read(tiles[t], gain: gains[t], remix: true)
        draw(p, into: canvas, placed: layout.placed[t], lens: lens, layout: layout, enter: enter, leave: leave, seam: touch)
      }
    }
    progress("接片：写文件…")
    let temporary = folder.appendingPathComponent(".\(UUID().uuidString).tif")
    defer { try? FileManager.default.removeItem(at: temporary) }
    try withExtendedLifetime(canvas) {
      guard let image = canvas.image else { throw DeskError.message("接好的图生成不了") }
      try ImagePipeline.shared.saveTIFF(image, to: temporary, dpi: 300)
    }
    if FileManager.default.fileExists(atPath: out.path) { _ = try FileManager.default.replaceItemAt(out, withItemAt: temporary) }
    else { try FileManager.default.moveItem(at: temporary, to: out) }
    return Report(width: layout.width, height: layout.height, origin: layout.origin, placed: layout.placed, lens: k, lensReach: lens.reach, gains: gains,
      worstAgreement: matches.map(\.r).min() ?? 0, seams: seams.map { $0?.largest ?? 0 }, resampled: !layout.exact || seams.contains { $0 != nil },
      alongX: layout.alongX)
  }
}
