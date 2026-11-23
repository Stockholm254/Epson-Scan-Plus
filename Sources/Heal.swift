import CoreGraphics
import Foundation

// MARK: The spots

/// How a spot is repaired from its source, as Lightroom's Remove tool does it.
enum HealMode: String, Codable, CaseIterable {
  /// Patches of the film round the spot laid over it, found and made to agree with each other and
  /// the film round them (Lightroom's Content-Aware Remove): no source of its own.
  case remove = "内容识别"
  /// The source's texture, its colour and brightness matched to the film around the spot
  /// (Lightroom's Heal): the smooth surface the spot's rim spans plus the source less its own.
  case heal = "修复"
  /// The source copied as it is, its edge feathered (Lightroom's Clone).
  case clone = "仿制"
}

/// A spot painted out by hand: a click (one point, a round spot) or a stroke, repaired from a
/// source the same shape a little way off, as the frame is read, before anything else reads it.
struct HealSpot: Codable, Equatable, Identifiable {
  var id = UUID()
  var mode: HealMode = .heal
  /// The brush's way, in the coordinates the frame's rect is in (as `DustSpot.box`: the preview's,
  /// or its own file's, 0–1), so a new crop, turn or straightening leaves it where it is on the film.
  var path: [CGPoint]
  /// The brush's radius, in those coordinates' width: a picture `W` pixels wide covering `rect`
  /// has it `radius × W / rect.width` pixels.
  var radius: Double
  /// How soft its edge is: 0 hard, 1 soft from its middle.
  var feather: Double = 0.5
  /// How much of the repair is laid over the film: 1 all, less to tone a thing down (Lightroom's).
  var opacity: Double = 1
  /// Where the source lies from the spot, in the same coordinates (x in widths, y in heights);
  /// found when the spot is made, kept so the repair stays the same at every size.
  var shift: CGPoint
  /// 内容识别's patches, found when the spot is made or moved and kept, so it repairs the same at
  /// every size and each time it is read.
  var field: HealField?
  /// Which of the ways to lay its patches 内容识别 found (Lightroom's 刷新 tries another).
  var seed: Int?
  /// The spot of another frame this one was synced from (同步修复), so syncing again replaces it.
  var copiedFrom: UUID?
  /// Where 内容识别 may take its patches from (⌘-dragged, as Lightroom's), in the same coordinates;
  /// nil for anywhere round the spot.
  var sampleArea: CGRect?

  /// The point the spot is pinned at on the picture: its first.
  var anchor: CGPoint { path.first ?? .zero }
  /// Its box in those coordinates, the brush's reach round its way.
  func box(aspect: Double) -> CGRect {
    let xs = path.map(\.x), ys = path.map(\.y)
    guard let x0 = xs.min(), let x1 = xs.max(), let y0 = ys.min(), let y1 = ys.max() else { return .null }
    let rx = radius, ry = radius * aspect
    return CGRect(x: x0 - rx, y: y0 - ry, width: x1 - x0 + 2 * rx, height: y1 - y0 + 2 * ry)
  }
}

extension Array where Element == HealSpot {
  /// Changes whenever what the spots repair does: for the pictures kept by what they show.
  var signature: String {
    guard !isEmpty else { return "" }
    var hash: UInt64 = 0xcbf2_9ce4_8422_2325
    func mix(_ v: UInt64) {
      hash ^= v
      hash = hash &* 0x0000_0100_0000_01b3
    }
    for s in self {
      for byte in s.id.uuidString.utf8 { mix(UInt64(byte)) }
      mix(s.mode == .heal ? 1 : s.mode == .clone ? 2 : 3)
      for v in [s.radius, s.feather, s.opacity, Double(s.shift.x), Double(s.shift.y)] { mix(v.bitPattern) }
      mix(s.field?.key ?? 0)
      mix(UInt64(bitPattern: Int64(s.seed ?? 0)))
      if let a = s.sampleArea { for v in [a.minX, a.minY, a.width, a.height] { mix(Double(v).bitPattern) } }
      for p in s.path { mix(Double(p.x).bitPattern); mix(Double(p.y).bitPattern) }
    }
    return "heal\(count)-" + String(hash, radix: 16)
  }
}

// MARK: Repairing

/// The spots repaired in a picture of the frame, on its pixels as read (linear, before anything
/// converts them), so all that reads the frame later reads the repaired film.
///
/// - Heal works in log, where a negative's conversion before its tone curve is, channel by
///   channel, a scale and an offset: the membrane it adds (a harmonic surface through the rim) is
///   the same membrane in the positive, so a repair made here is the one the print shows.
/// - Clone copies the source's values as they are.
/// - Both lay the repair over the film by the brush's feathered edge and the spot's opacity.
enum HealFill {
  /// `spots` repaired in `image`, a picture covering `rect` of the coordinates they are in, one
  /// after another (a later spot's source may take an earlier repair, as Lightroom's do).
  static func apply(_ spots: [HealSpot], to image: CGImage, rect: NormalRect) -> CGImage {
    guard !spots.isEmpty, rect.width > 0, rect.height > 0 else { return image }
    guard var buffer = HealBuffer(image) else { return image }
    for spot in spots { repair(spot, in: &buffer, rect: rect) }
    return buffer.image(like: image) ?? image
  }

  /// The same, the repairs kept under `base` (what `image` is: the frame, its rect, its size and
  /// what it was read from) as they are made: a spot added, changed or taken away puts back what
  /// the spots from it on wrote over and repairs only those again, not all of them.
  static func apply(_ spots: [HealSpot], to image: CGImage, rect: NormalRect, keeping base: String) -> CGImage {
    guard !spots.isEmpty, rect.width > 0, rect.height > 0 else { return image }
    var state: HealProgress.State
    if let kept = HealProgress.shared.take(base), kept.buffer.width == image.width, kept.buffer.height == image.height {
      state = kept
    } else {
      guard let buffer = HealBuffer(image) else { return image }
      state = HealProgress.State(base: base, source: image, spots: [], buffer: buffer, patches: [])
    }
    var same = 0
    while same < min(state.spots.count, spots.count), state.spots[same] == spots[same] { same += 1 }
    while state.spots.count > same {
      state.spots.removeLast()
      restore(state.patches.removeLast(), in: &state.buffer)
    }
    for spot in spots[same...] {
      state.patches.append(repair(spot, in: &state.buffer, rect: rect))
      state.spots.append(spot)
    }
    let repaired = state.buffer.image(like: image) ?? image
    HealProgress.shared.put(state, repaired: spots.count - same)
    return repaired
  }

  /// The box of a picture a repair wrote in, as it was before.
  struct Patch {
    var x = 0, y = 0, width = 0, height = 0
    var data = [UInt16]()
  }
  static func saved(_ c: Cover, in buffer: HealBuffer) -> Patch {
    var data = [UInt16](repeating: 0, count: c.width * c.height * 4)
    let W = buffer.width
    buffer.data.withUnsafeBufferPointer { p in
      data.withUnsafeMutableBufferPointer { d in
        for row in 0..<c.height {
          let from = ((c.y + row) * W + c.x) * 4
          for i in 0..<(c.width * 4) { d[row * c.width * 4 + i] = p[from + i] }
        }
      }
    }
    return Patch(x: c.x, y: c.y, width: c.width, height: c.height, data: data)
  }
  /// What `patch` saved put back.
  static func restore(_ patch: Patch, in buffer: inout HealBuffer) {
    guard patch.width > 0, patch.height > 0 else { return }
    let W = buffer.width
    buffer.data.withUnsafeMutableBufferPointer { p in
      patch.data.withUnsafeBufferPointer { d in
        for row in 0..<patch.height {
          let to = ((patch.y + row) * W + patch.x) * 4
          for i in 0..<(patch.width * 4) { p[to + i] = d[row * patch.width * 4 + i] }
        }
      }
    }
  }

  /// The brush in a picture's pixels: its way, its radius and its source's shift.
  struct Brush {
    var points: [CGPoint]
    var radius: Double
    var feather: Double
    var shift: (x: Int, y: Int)
  }
  static func brush(_ spot: HealSpot, width W: Int, height H: Int, rect: NormalRect) -> Brush {
    let sx = Double(W) / rect.width, sy = Double(H) / rect.height
    let points = spot.path.map { CGPoint(x: (Double($0.x) - rect.x) * sx, y: (Double($0.y) - rect.y) * sy) }
    return Brush(points: points, radius: spot.radius * sx, feather: spot.feather,
      shift: (Int((Double(spot.shift.x) * sx).rounded()), Int((Double(spot.shift.y) * sy).rounded())))
  }

  /// Where a brush lies in a picture: its box (a pixel of rim round it) and how much of each pixel
  /// of the box it takes, 1 inside its soft edge down to 0 at its radius. Nil when none of it is in.
  struct Cover {
    var x: Int, y: Int, width: Int, height: Int
    var alpha: [Float]
    func inside(_ i: Int) -> Bool { alpha[i] > 0 }
  }
  static func cover(_ b: Brush, width W: Int, height H: Int) -> Cover? {
    guard b.radius >= 0.5, let first = b.points.first else { return nil }
    let r = b.radius
    var x0 = first.x, x1 = first.x, y0 = first.y, y1 = first.y
    for p in b.points { (x0, x1, y0, y1) = (min(x0, p.x), max(x1, p.x), min(y0, p.y), max(y1, p.y)) }
    let bx0 = max(0, Int((x0 - r).rounded(.down)) - 1), by0 = max(0, Int((y0 - r).rounded(.down)) - 1)
    let bx1 = min(W, Int((x1 + r).rounded(.up)) + 2), by1 = min(H, Int((y1 + r).rounded(.up)) + 2)
    guard bx1 > bx0, by1 > by0 else { return nil }
    let w = bx1 - bx0, h = by1 - by0
    // Each pixel's distance to the way, segment by segment within each one's reach.
    var distance = [Float](repeating: .greatestFiniteMagnitude, count: w * h)
    let segments = b.points.count == 1 ? [(b.points[0], b.points[0])] : (1..<b.points.count).map { (b.points[$0 - 1], b.points[$0]) }
    for (a, c) in segments {
      let ax = Double(a.x), ay = Double(a.y), dx = Double(c.x) - ax, dy = Double(c.y) - ay
      let length2 = dx * dx + dy * dy
      let sx0 = max(bx0, Int((min(ax, ax + dx) - r).rounded(.down)) - 1), sx1 = min(bx1, Int((max(ax, ax + dx) + r).rounded(.up)) + 2)
      let sy0 = max(by0, Int((min(ay, ay + dy) - r).rounded(.down)) - 1), sy1 = min(by1, Int((max(ay, ay + dy) + r).rounded(.up)) + 2)
      guard sx1 > sx0, sy1 > sy0 else { continue }
      for y in sy0..<sy1 {
        let py = Double(y) + 0.5
        for x in sx0..<sx1 {
          let px = Double(x) + 0.5
          var t = length2 > 0 ? ((px - ax) * dx + (py - ay) * dy) / length2 : 0
          t = min(1, max(0, t))
          let d = Float(hypot(px - ax - t * dx, py - ay - t * dy))
          let i = (y - by0) * w + (x - bx0)
          if d < distance[i] { distance[i] = d }
        }
      }
    }
    // Hard out to (1 − feather) of the radius, then down to nothing at it, smoothly.
    let soft = Float(max(0, min(1, b.feather)) * r), core = Float(r) - soft
    var alpha = [Float](repeating: 0, count: w * h)
    var any = false
    for i in 0..<(w * h) {
      let d = distance[i]
      guard d < Float(r) else { continue }
      if d <= core || soft < 1e-3 {
        alpha[i] = 1
      } else {
        let t = (d - core) / soft
        alpha[i] = 1 - t * t * (3 - 2 * t)
      }
      if alpha[i] > 0 { any = true }
    }
    guard any else { return nil }
    return Cover(x: bx0, y: by0, width: w, height: h, alpha: alpha)
  }

  /// The log a repair works in: of the 16-bit value, 64 added so the darkest noise stays finite.
  @inline(__always) static func lg(_ v: UInt16) -> Float { logs[Int(v)] }
  /// `lg` for every 16-bit value, looked up: 内容识别 reads each pixel's patches dozens of times.
  static let logs: [Float] = (0..<65536).map { log(Float($0) + 64) }
  @inline(__always) static func ex(_ l: Float) -> UInt16 { UInt16(max(0, min(65535, (exp(l) - 64).rounded()))) }

  /// One spot repaired in place; what it wrote over, as it was.
  @discardableResult
  static func repair(_ spot: HealSpot, in buffer: inout HealBuffer, rect: NormalRect) -> Patch {
    let W = buffer.width, H = buffer.height
    let b = brush(spot, width: W, height: H, rect: rect)
    guard let c = cover(b, width: W, height: H) else { return Patch() }
    let n = c.width * c.height, opacity = Float(max(0, min(1, spot.opacity)))
    guard opacity > 0 else { return Patch() }
    let before = saved(c, in: buffer)
    if spot.mode == .remove {
      HealSynth.lay(spot, cover: c, in: &buffer, rect: rect, opacity: opacity)
      return before
    }
    func source(_ x: Int, _ y: Int) -> Int {
      let sx = max(0, min(W - 1, x + b.shift.x)), sy = max(0, min(H - 1, y + b.shift.y))
      return (sy * W + sx) * 4
    }
    let inside = c.alpha.map { $0 > 0 }
    buffer.data.withUnsafeMutableBufferPointer { p in
      switch spot.mode {
      case .clone:
        // Read first, all of it: a source that overlaps its spot copies the film as it was.
        var copied = [UInt16](repeating: 0, count: n * 3)
        for i in 0..<n where inside[i] {
          let at = source(c.x + i % c.width, c.y + i / c.width)
          for k in 0..<3 { copied[i * 3 + k] = p[at + k] }
        }
        for i in 0..<n where inside[i] {
          let at = ((c.y + i / c.width) * W + c.x + i % c.width) * 4, a = c.alpha[i] * opacity
          for k in 0..<3 {
            let t = Float(p[at + k]), s = Float(copied[i * 3 + k])
            p[at + k] = UInt16(max(0, min(65535, (t + a * (s - t)).rounded())))
          }
        }
      case .heal, .remove:
        // The rim: the film just outside the spot, where the membrane is pinned to the difference
        // between the film and the source.
        var rim = [Bool](repeating: false, count: n)
        for i in 0..<n where !inside[i] {
          let x = i % c.width, y = i / c.width
          if (x > 0 && inside[i - 1]) || (x < c.width - 1 && inside[i + 1]) || (y > 0 && inside[i - c.width]) || (y < c.height - 1 && inside[i + c.width]) {
            rim[i] = true
          }
        }
        // A channel at a time, each read whole before it is written (a source may overlap its spot).
        for k in 0..<3 {
          var target = [Float](repeating: 0, count: n), taken = target, difference = target
          for i in 0..<n where inside[i] || rim[i] {
            let x = c.x + i % c.width, y = c.y + i / c.width
            target[i] = lg(p[(y * W + x) * 4 + k])
            taken[i] = lg(p[source(x, y) + k])
            if rim[i] { difference[i] = target[i] - taken[i] }
          }
          membrane(&difference, fixed: rim, free: inside, width: c.width, height: c.height)
          for i in 0..<n where inside[i] {
            let at = ((c.y + i / c.width) * W + c.x + i % c.width) * 4 + k
            let healed = taken[i] + difference[i], a = c.alpha[i] * opacity
            p[at] = ex(target[i] + a * (healed - target[i]))
          }
        }
      }
    }
    return before
  }

  /// The free pixels of `v` given the smoothest surface through the fixed ones around them (a
  /// membrane, harmonic: each free pixel the mean of its neighbours that are fixed or free); the
  /// rest of the grid is left out. Solved coarse to fine: a large spot first on a grid halved
  /// until it is small, that surface spread to the next as where to start, so a few sweeps finish
  /// it at each size (in place of the thousands a wide spot needs from a flat start).
  static func membrane(_ v: inout [Float], fixed: [Bool], free: [Bool], width w: Int, height h: Int, depth: Int = 0) {
    guard free.contains(true) else { return }
    var sweeps: Int
    if max(w, h) > 48, depth < 10 {
      let cw = (w + 1) / 2, ch = (h + 1) / 2
      var sum = [Float](repeating: 0, count: cw * ch), count = [Float](repeating: 0, count: cw * ch)
      var anyFree = [Bool](repeating: false, count: cw * ch)
      for y in 0..<h {
        for x in 0..<w {
          let i = y * w + x, j = (y / 2) * cw + x / 2
          if fixed[i] {
            sum[j] += v[i]
            count[j] += 1
          } else if free[i] {
            anyFree[j] = true
          }
        }
      }
      var cv = [Float](repeating: 0, count: cw * ch), cFixed = [Bool](repeating: false, count: cw * ch), cFree = cFixed
      for j in 0..<(cw * ch) {
        if count[j] > 0 {
          cFixed[j] = true
          cv[j] = sum[j] / count[j]
        } else if anyFree[j] {
          cFree[j] = true
        }
      }
      membrane(&cv, fixed: cFixed, free: cFree, width: cw, height: ch, depth: depth + 1)
      for y in 0..<h { for x in 0..<w where free[y * w + x] { v[y * w + x] = cv[(y / 2) * cw + x / 2] } }
      sweeps = 40
    } else {
      // Small: from the mean of the rim.
      var sum: Float = 0, count: Float = 0
      for i in 0..<(w * h) where fixed[i] {
        sum += v[i]
        count += 1
      }
      let start = count > 0 ? sum / count : 0
      for i in 0..<(w * h) where free[i] { v[i] = start }
      sweeps = min(600, 40 + 6 * max(w, h))
    }
    let holes = (0..<(w * h)).filter { free[$0] }
    let used = (0..<(w * h)).map { fixed[$0] || free[$0] }
    let omega: Float = max(w, h) > 24 ? 1.85 : 1.6
    v.withUnsafeMutableBufferPointer { p in
      for _ in 0..<sweeps {
        var change: Float = 0
        for i in holes {
          let x = i % w, y = i / w
          var s: Float = 0, k: Float = 0
          if x > 0, used[i - 1] { s += p[i - 1]; k += 1 }
          if x < w - 1, used[i + 1] { s += p[i + 1]; k += 1 }
          if y > 0, used[i - w] { s += p[i - w]; k += 1 }
          if y < h - 1, used[i + w] { s += p[i + w]; k += 1 }
          guard k > 0 else { continue }
          let next = p[i] + omega * (s / k - p[i])
          change = max(change, abs(next - p[i]))
          p[i] = next
        }
        if change < 2e-5 { break }
      }
    }
  }

  // MARK: Finding a source

  /// Where to take a spot's repair from, as Lightroom picks it: the place the same shape a little
  /// way off whose rim best matches the spot's (each less its own mean, for Heal, which matches the
  /// colour itself; as they are, for Clone), with about as much texture inside as the spot's rim
  /// has; clear of the spot itself, of the picture's edges, of the boxes `avoiding` and of the film
  /// `spots` take (other spots, as their brushes cover it; all in the same coordinates). Tried in
  /// sixteen directions (and straight across a long stroke) at three distances each; the nearer of
  /// two alike wins. In the spot's coordinates; nil when no place fits.
  static func findShift(for spot: HealSpot, in image: CGImage, rect: NormalRect, avoiding: [CGRect] = [], spots: [HealSpot] = [], within: CGRect? = nil) -> CGPoint? {
    guard let buffer = HealBuffer(image) else { return nil }
    return findShift(for: spot, in: buffer, rect: rect, avoiding: avoiding, spots: spots, within: within)
  }
  /// `within`, in the coordinates: all of the source inside it.
  static func findShift(for spot: HealSpot, in buffer: HealBuffer, rect: NormalRect, avoiding: [CGRect], spots: [HealSpot] = [], within: CGRect? = nil) -> CGPoint? {
    let W = buffer.width, H = buffer.height
    let sx = Double(W) / rect.width, sy = Double(H) / rect.height
    var zero = spot
    zero.shift = .zero
    let b = brush(zero, width: W, height: H, rect: rect)
    guard let c = cover(b, width: W, height: H) else { return nil }
    let n = c.width * c.height
    // The spot's pixels and its rim three deep, a few thousand of each at most.
    var holes = [Int](), rim = [Int]()
    for i in 0..<n {
      if c.inside(i) {
        holes.append(i)
        continue
      }
      let x = i % c.width, y = i / c.width
      var near = false
      for dy in -3...3 where !near {
        for dx in -3...3 {
          let xx = x + dx, yy = y + dy
          if xx >= 0, xx < c.width, yy >= 0, yy < c.height, c.inside(yy * c.width + xx) { near = true; break }
        }
      }
      if near { rim.append(i) }
    }
    guard !holes.isEmpty, !rim.isEmpty else { return nil }
    func thinned(_ a: [Int], _ most: Int) -> [Int] { a.count <= most ? a : stride(from: 0, to: a.count, by: (a.count + most - 1) / most).map { a[$0] } }
    holes = thinned(holes, 4000)
    rim = thinned(rim, 4000)
    let data = buffer.data
    func value(_ i: Int, _ ox: Int, _ oy: Int, _ k: Int) -> Float {
      let x = c.x + i % c.width + ox, y = c.y + i / c.width + oy
      return lg(data[(y * W + x) * 4 + k])
    }
    // The spot's rim, each channel less its mean, and its texture (each channel's spread).
    var mine = [[Float]](repeating: [], count: 3), means = [Float](repeating: 0, count: 3)
    for k in 0..<3 {
      mine[k] = rim.map { value($0, 0, 0, k) }
      means[k] = mine[k].reduce(0, +) / Float(rim.count)
    }
    func spread(_ v: [Float]) -> Float {
      let m = v.reduce(0, +) / Float(v.count)
      return sqrt(v.reduce(0) { $0 + ($1 - m) * ($1 - m) } / Float(v.count))
    }
    let texture = (0..<3).map { spread(mine[$0]) }
    // Where not to take from, pixel by pixel: the boxes, and the film the other spots' brushes
    // cover, a little round each.
    var taken = [Bool](repeating: false, count: W * H)
    for r in avoiding {
      let x0 = max(0, Int(((r.minX - rect.x) * sx).rounded(.down)) - 2), x1 = min(W, Int(((r.maxX - rect.x) * sx).rounded(.up)) + 2)
      let y0 = max(0, Int(((r.minY - rect.y) * sy).rounded(.down)) - 2), y1 = min(H, Int(((r.maxY - rect.y) * sy).rounded(.up)) + 2)
      guard x1 > x0, y1 > y0 else { continue }
      for y in y0..<y1 { for x in x0..<x1 { taken[y * W + x] = true } }
    }
    for other in spots {
      var b = brush(other, width: W, height: H, rect: rect)
      b.radius += 2
      b.feather = 0
      guard let o = cover(b, width: W, height: H) else { continue }
      for i in 0..<(o.width * o.height) where o.inside(i) { taken[(o.y + i / o.width) * W + o.x + i % o.width] = true }
    }
    let inside = within.map { r -> (x0: Int, y0: Int, x1: Int, y1: Int) in
      (Int(((r.minX - rect.x) * sx).rounded(.down)), Int(((r.minY - rect.y) * sy).rounded(.down)),
       Int(((r.maxX - rect.x) * sx).rounded(.up)), Int(((r.maxY - rect.y) * sy).rounded(.up)))
    }
    // What a source is read at: the spot's pixels and its rim, in the picture. The spot's extent
    // along each direction: shifted by more, it clears itself and its rim.
    let read = (holes + rim).map { (x: c.x + $0 % c.width, y: c.y + $0 / c.width) }
    let all = holes.map { CGPoint(x: Double($0 % c.width), y: Double($0 / c.width)) }
    var best: (score: Double, x: Int, y: Int)?
    // Sixteen ways round, and a long stroke's two across it, the way a wire or a scratch is best
    // mended from the film beside it.
    var angles = (0..<16).map { Double($0) / 16 * 2 * .pi }
    if let across = acrossAngle(all) { angles += [across, across + .pi] }
    for angle in angles {
      let ux = cos(angle), uy = sin(angle)
      let along = all.map { Double($0.x) * ux + Double($0.y) * uy }
      let extent = (along.max() ?? 0) - (along.min() ?? 0) + 8
      for (k, scale) in [1.0, 1.45, 2.1].enumerated() {
        let ox = Int((ux * extent * scale).rounded()), oy = Int((uy * extent * scale).rounded())
        // All of it on the picture, and none of it on film taken.
        let fits = read.allSatisfy { p in
          let x = p.x + ox, y = p.y + oy
          guard x >= 0 && x < W && y >= 0 && y < H && !taken[y * W + x] else { return false }
          if let inside, x < inside.x0 || x >= inside.x1 || y < inside.y0 || y >= inside.y1 { return false }
          return true
        }
        guard fits else { continue }
        var score = 0.0
        for ch in 0..<3 {
          let theirs = rim.map { value($0, ox, oy, ch) }
          let mean = theirs.reduce(0, +) / Float(rim.count)
          // Heal sets the colour itself; Clone keeps the source's, so a source of another colour costs.
          let offset = spot.mode == .heal ? mean - means[ch] : 0
          var sum: Float = 0
          for j in 0..<rim.count {
            let d = (theirs[j] - offset) - mine[ch][j]
            sum += d * d
          }
          score += Double(sum / Float(rim.count))
        }
        // As much texture inside as round the spot, in each channel: the rim's differences alone
        // favour smooth film (two textures differ by both their spreads, smooth film by one).
        for ch in 0..<3 {
          let inner = spread(holes.map { value($0, ox, oy, ch) })
          score += 4 * Double((inner - texture[ch]) * (inner - texture[ch]))
        }
        // The nearest of the three a little favoured.
        score *= 1 + 0.06 * Double(k)
        if best == nil || score < best!.score { best = (score, ox, oy) }
      }
    }
    guard let best else { return nil }
    return CGPoint(x: Double(best.x) / sx, y: Double(best.y) / sy)
  }

  /// The way across a long thin spot (a stroke along a wire, a scratch), from its pixels' spread:
  /// nil for one not at least three times as long as it is wide.
  static func acrossAngle(_ points: [CGPoint]) -> Double? {
    guard points.count > 8 else { return nil }
    let n = Double(points.count)
    let mx = points.reduce(0) { $0 + Double($1.x) } / n, my = points.reduce(0) { $0 + Double($1.y) } / n
    var xx = 0.0, yy = 0.0, xy = 0.0
    for p in points {
      let dx = Double(p.x) - mx, dy = Double(p.y) - my
      xx += dx * dx
      yy += dy * dy
      xy += dx * dy
    }
    // The spread's two axes: the long one's variance over the short one's is the length's square
    // over the width's.
    let mean = (xx + yy) / 2, half = sqrt(max(0, (xx - yy) * (xx - yy) / 4 + xy * xy))
    let long = mean + half, short = max(1e-9, mean - half)
    guard long / short >= 9 else { return nil }
    let along = 0.5 * atan2(2 * xy, xx - yy)
    return along + .pi / 2
  }
}

/// A picture's pixels as 16-bit RGBA, rows from the top, to repair in place.
struct HealBuffer {
  var width: Int, height: Int
  var data: [UInt16]
  init?(_ image: CGImage) {
    let w = image.width, h = image.height
    guard w > 0, h > 0 else { return nil }
    let space = image.colorSpace ?? CGColorSpace(name: CGColorSpace.linearSRGB)!
    var pixels = [UInt16](repeating: 0, count: w * h * 4)
    let drawn = pixels.withUnsafeMutableBytes { raw -> Bool in
      guard let ctx = CGContext(
        data: raw.baseAddress, width: w, height: h, bitsPerComponent: 16, bytesPerRow: w * 8, space: space,
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)
      else { return false }
      ctx.interpolationQuality = .none
      ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
      return true
    }
    guard drawn else { return nil }
    (width, height, data) = (w, h, pixels)
  }
  /// The pixels as a picture in `like`'s colour space.
  func image(like: CGImage) -> CGImage? {
    let space = like.colorSpace ?? CGColorSpace(name: CGColorSpace.linearSRGB)!
    let bytes = data.withUnsafeBufferPointer { Data(buffer: $0) }
    guard let provider = CGDataProvider(data: bytes as CFData) else { return nil }
    return CGImage(
      width: width, height: height, bitsPerComponent: 16, bitsPerPixel: 64, bytesPerRow: width * 8, space: space,
      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue),
      provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
  }
}

/// The repairs of the last few pictures kept as they were made, so a spot added, changed or taken
/// away repairs only the spots from it on: each picture repaired so far, with what each of its
/// spots wrote over, to put back.
final class HealProgress {
  static let shared = HealProgress()
  struct State {
    /// What the picture is: the frame, its rect, its size and what it was read from.
    var base: String
    /// The picture as read, held so what it was read from is not let go and another read put in
    /// its place under the same name.
    var source: CGImage
    var spots: [HealSpot]
    var buffer: HealBuffer
    /// What each spot wrote over, one for each, in order.
    var patches: [HealFill.Patch]
  }
  private let lock = NSLock()
  private var states = [State]()
  /// The state kept for `base`, taken out while it is worked on (another reading the same picture
  /// meanwhile starts from the picture as read).
  func take(_ base: String) -> State? {
    lock.lock()
    defer { lock.unlock() }
    guard let i = states.firstIndex(where: { $0.base == base }) else { return nil }
    return states.remove(at: i)
  }
  /// How many spots the last picture put back had repaired again (for the self-test).
  private(set) var lastRepaired = 0
  func put(_ state: State, repaired: Int) {
    lock.lock()
    defer { lock.unlock() }
    lastRepaired = repaired
    states.removeAll { $0.base == state.base }
    states.insert(state, at: 0)
    if states.count > 2 { states.removeLast(states.count - 2) }
  }
  /// All but the newest `count` let go (`AppModel.relieveMemory`).
  func trim(to count: Int) {
    lock.lock()
    defer { lock.unlock() }
    if states.count > count { states.removeLast(states.count - count) }
  }
  /// All let go (the self-test's, between checks).
  func clear() {
    lock.lock()
    defer { lock.unlock() }
    states.removeAll()
  }
}
