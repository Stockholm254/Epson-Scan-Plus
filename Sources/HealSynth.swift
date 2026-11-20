import CoreGraphics
import Foundation

/// 内容识别's patches for a spot: for each pixel round it, on the picture it was made on, where on
/// the film its 7 × 7 patch is taken from (found by PatchMatch). Kept with the spot, so the
/// repair is the same each time it is read, at any size: a picture's pixel finds its patch's
/// offset by where it lies in the coordinates, scaled to that picture's pixels.
struct HealField: Codable, Equatable {
  /// The picture's pixels per the coordinates' width and height, as it was made on.
  var scaleX: Double, scaleY: Double
  /// Its box's top left in the coordinates, and its size in those pixels.
  var left: Double, top: Double
  var width: Int, height: Int
  /// Each pixel's offset, x then y, row by row, as 16-bit integers (`none` where a pixel has
  /// none), zlib-compressed.
  var offsets: Data
  /// The offsets hashed, to tell repairs apart without reading them all.
  var key: UInt64

  static let none = Int16.min

  init(scaleX: Double, scaleY: Double, left: Double, top: Double, width: Int, height: Int, offsets raw: [Int16]) {
    (self.scaleX, self.scaleY, self.left, self.top, self.width, self.height) = (scaleX, scaleY, left, top, width, height)
    let bytes = raw.withUnsafeBufferPointer { Data(buffer: $0) }
    offsets = ((try? (bytes as NSData).compressed(using: .zlib)) as Data?) ?? bytes
    var hash: UInt64 = 0xcbf2_9ce4_8422_2325
    for byte in bytes {
      hash ^= UInt64(byte)
      hash = hash &* 0x0000_0100_0000_01b3
    }
    key = hash
  }

  /// The offsets as they were made: `2 × width × height` of them.
  func unpacked() -> [Int16]? {
    let count = 2 * width * height
    let bytes: Data
    if offsets.count == count * 2 {
      bytes = offsets
    } else {
      guard let d = try? (offsets as NSData).decompressed(using: .zlib) as Data else { return nil }
      bytes = d
    }
    guard bytes.count == count * 2 else { return nil }
    return bytes.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
  }
}

/// 内容识别 as Lightroom's Content-Aware Remove does it, from the film itself: patches of the
/// film round the spot laid over it, found by PatchMatch (Barnes 2009) and made to agree, coarse
/// to fine (Wexler 2007), in log. Laid on, each pixel keeps its own patch's grain, with the broad
/// tone of all the patches over it, and the rim joined to the film round it as Heal joins it.
enum HealSynth {
  /// Patches 7 × 7.
  static let reach = 3

  /// The patches for `spot`, found on `buffer` (a picture covering `rect`), from film round it
  /// clear of the boxes `avoiding` and the film the other `spots` cover. Nil when there is no film
  /// round it to take from.
  static func field(for spot: HealSpot, in buffer: HealBuffer, rect: NormalRect, avoiding: [CGRect] = [], spots: [HealSpot] = [], seed: Int = 0) -> HealField? {
    let W = buffer.width, H = buffer.height
    let sx = Double(W) / rect.width, sy = Double(H) / rect.height
    var zero = spot
    zero.shift = .zero
    let b = HealFill.brush(zero, width: W, height: H, rect: rect)
    guard let c = HealFill.cover(b, width: W, height: H) else { return nil }
    // Where to start: the place Heal would take the whole spot from, copied coarsest of all, so
    // the patches start out as one piece of film (and keep its texture) and only change where the
    // film round the spot asks for something else. Another seed (刷新) starts from the next best
    // place, clear of those before it.
    var heal = zero
    heal.mode = .heal
    var clear = spots.filter { $0.id != spot.id }, start: (x: Double, y: Double)?
    let area = spot.sampleArea
    for _ in 0...(max(0, seed) % 6) {
      guard let found = HealFill.findShift(for: heal, in: buffer, rect: rect, avoiding: avoiding, spots: clear, within: area) else { break }
      start = (Double(found.x) * sx, Double(found.y) * sy)
      var there = heal
      there.path = heal.path.map { CGPoint(x: $0.x + found.x, y: $0.y + found.y) }
      clear.append(there)
    }
    // A sample area given: its pixels, and where the spot starts from when no place in it fits
    // the whole spot (its middle over the area's).
    let areaPixels = area.map { r -> (x0: Int, y0: Int, x1: Int, y1: Int) in
      (max(0, Int(((r.minX - rect.x) * sx).rounded(.down))), max(0, Int(((r.minY - rect.y) * sy).rounded(.down))),
       min(W, Int(((r.maxX - rect.x) * sx).rounded(.up))), min(H, Int(((r.maxY - rect.y) * sy).rounded(.up))))
    }
    if start == nil, let a = areaPixels {
      start = (Double(a.x0 + a.x1) / 2 - Double(c.x) - Double(c.width) / 2, Double(a.y0 + a.y1) / 2 - Double(c.y) - Double(c.height) / 2)
    }
    // The film round it, as far again as four of its radii, as far as where it starts from, and
    // over the sample area.
    let margin = max(32, Int((4 * b.radius).rounded()))
    let ox = Int((start?.x ?? 0).rounded()), oy = Int((start?.y ?? 0).rounded())
    var wx0 = max(0, min(c.x, c.x + ox) - margin), wy0 = max(0, min(c.y, c.y + oy) - margin)
    var wx1 = min(W, max(c.x, c.x + ox) + c.width + margin), wy1 = min(H, max(c.y, c.y + oy) + c.height + margin)
    if let a = areaPixels {
      (wx0, wy0, wx1, wy1) = (min(wx0, max(0, a.x0 - reach)), min(wy0, max(0, a.y0 - reach)), max(wx1, min(W, a.x1 + reach)), max(wy1, min(H, a.y1 + reach)))
    }
    let w = wx1 - wx0, h = wy1 - wy0
    guard w > 2 * reach + 1, h > 2 * reach + 1 else { return nil }
    var hole = [Bool](repeating: false, count: w * h)
    for i in 0..<(c.width * c.height) where c.alpha[i] > 0 {
      hole[(c.y + i / c.width - wy0) * w + c.x + i % c.width - wx0] = true
    }
    // Not to be taken from: the boxes, the film the other spots cover, and with a sample area all
    // outside it.
    var banned = [Bool](repeating: false, count: w * h)
    if let a = areaPixels {
      for y in 0..<h {
        for x in 0..<w where wx0 + x < a.x0 || wx0 + x >= a.x1 || wy0 + y < a.y0 || wy0 + y >= a.y1 { banned[y * w + x] = true }
      }
    }
    for r in avoiding {
      let x0 = max(wx0, Int(((r.minX - rect.x) * sx).rounded(.down)) - 2), x1 = min(wx1, Int(((r.maxX - rect.x) * sx).rounded(.up)) + 2)
      let y0 = max(wy0, Int(((r.minY - rect.y) * sy).rounded(.down)) - 2), y1 = min(wy1, Int(((r.maxY - rect.y) * sy).rounded(.up)) + 2)
      guard x1 > x0, y1 > y0 else { continue }
      for y in y0..<y1 { for x in x0..<x1 { banned[(y - wy0) * w + x - wx0] = true } }
    }
    for other in spots where other.id != spot.id {
      var ob = HealFill.brush(other, width: W, height: H, rect: rect)
      ob.radius += 2
      ob.feather = 0
      ob.shift = (0, 0)
      guard let o = HealFill.cover(ob, width: W, height: H) else { continue }
      for i in 0..<(o.width * o.height) where o.inside(i) {
        let x = o.x + i % o.width - wx0, y = o.y + i / o.width - wy0
        if x >= 0, x < w, y >= 0, y < h { banned[y * w + x] = true }
      }
    }
    var values = [Float](repeating: 0, count: w * h * 3)
    for y in 0..<h {
      for x in 0..<w {
        let at = ((wy0 + y) * W + wx0 + x) * 4
        for k in 0..<3 { values[(y * w + x) * 3 + k] = HealFill.lg(buffer.data[at + k]) }
      }
    }
    // Halved while the spot is wider than a few patches, and there is room round it.
    var levels = [Level(w: w, h: h, values: values, hole: hole, banned: banned)]
    var radius = b.radius
    while radius > 4, let top = levels.last, min(top.w, top.h) / 2 > 4 * reach + 2, levels.count < 9 {
      levels.append(top.halved())
      radius /= 2
    }
    var random = SplitMix(UInt64(bitPattern: Int64(seed)) &+ 0x5EED_F11E)
    var offsets: [Int32]? = nil
    for l in stride(from: levels.count - 1, through: 0, by: -1) {
      let coarsest = l == levels.count - 1
      if !coarsest {
        // The coarser repair spread over this one's hole, to match patches against.
        let coarse = levels[l + 1]
        for y in 0..<levels[l].h {
          for x in 0..<levels[l].w where levels[l].hole[y * levels[l].w + x] {
            let j = (min(coarse.h - 1, y / 2) * coarse.w + min(coarse.w - 1, x / 2)) * 3
            for k in 0..<3 { levels[l].values[(y * levels[l].w + x) * 3 + k] = coarse.values[j + k] }
          }
        }
      }
      let scale = Double(1 << l)
      let begin = start.map { (x: Int(($0.x / scale).rounded()), y: Int(($0.y / scale).rounded())) }
      guard let found = levels[l].complete(from: offsets, coarser: coarsest ? nil : (levels[l + 1].w, levels[l + 1].h),
        start: begin, rounds: coarsest ? 8 : l == 0 ? 2 : 4, random: &random)
      else { return nil }
      offsets = found
    }
    guard let offsets else { return nil }
    // The box of the pixels with a patch: the spot and a patch's reach round it.
    let fine = levels[0]
    var bx0 = w, by0 = h, bx1 = -1, by1 = -1
    for i in 0..<(w * h) where offsets[i * 2] != Int32.min {
      let x = i % w, y = i / w
      (bx0, bx1, by0, by1) = (min(bx0, x), max(bx1, x), min(by0, y), max(by1, y))
    }
    guard bx1 >= bx0, by1 >= by0 else { return nil }
    let bw = bx1 - bx0 + 1, bh = by1 - by0 + 1
    var raw = [Int16](repeating: HealField.none, count: bw * bh * 2)
    for y in 0..<bh {
      for x in 0..<bw {
        let i = (by0 + y) * fine.w + bx0 + x
        guard offsets[i * 2] != Int32.min else { continue }
        raw[(y * bw + x) * 2] = Int16(clamping: offsets[i * 2])
        raw[(y * bw + x) * 2 + 1] = Int16(clamping: offsets[i * 2 + 1])
      }
    }
    return HealField(scaleX: sx, scaleY: sy, left: rect.x + Double(wx0 + bx0) / sx, top: rect.y + Double(wy0 + by0) / sy,
      width: bw, height: bh, offsets: raw)
  }

  /// One size of the film round a spot: its log values (three to a pixel), which pixels are the
  /// spot's and which are not to be taken from.
  struct Level {
    var w: Int, h: Int
    var values: [Float]
    var hole: [Bool]
    var banned: [Bool]

    /// Half the size: each pixel the mean of the four under it that are not the spot's; the spot's
    /// or not to be taken from where any of them is.
    func halved() -> Level {
      let cw = (w + 1) / 2, ch = (h + 1) / 2
      var v = [Float](repeating: 0, count: cw * ch * 3), n = [Float](repeating: 0, count: cw * ch)
      var hl = [Bool](repeating: false, count: cw * ch), bn = hl
      for y in 0..<h {
        for x in 0..<w {
          let i = y * w + x, j = (y / 2) * cw + x / 2
          if hole[i] { hl[j] = true } else {
            for k in 0..<3 { v[j * 3 + k] += values[i * 3 + k] }
            n[j] += 1
          }
          if banned[i] { bn[j] = true }
        }
      }
      for j in 0..<(cw * ch) where n[j] > 0 { for k in 0..<3 { v[j * 3 + k] /= n[j] } }
      return Level(w: cw, h: ch, values: v, hole: hl, banned: bn)
    }

    /// The spot filled with patches of the film round it, the patches' offsets found (from the
    /// coarser size's, doubled, where given; else at random) and made to agree in `rounds` of
    /// matching and laying on. The offsets of each pixel whose patch reaches into the spot, x then
    /// y, `Int32.min` where none; nil when no patch of film is clear of the spot.
    mutating func complete(from coarse: [Int32]?, coarser: (w: Int, h: Int)?, start: (x: Int, y: Int)?, rounds: Int, random: inout SplitMix) -> [Int32]? {
      let r = HealSynth.reach, w = self.w, h = self.h
      // Sums over the pixels above and left, to count the spot's and the banned in any patch.
      func table(_ m: [Bool]) -> [Int32] {
        var t = [Int32](repeating: 0, count: (w + 1) * (h + 1))
        for y in 0..<h {
          var row: Int32 = 0
          for x in 0..<w {
            if m[y * w + x] { row += 1 }
            t[(y + 1) * (w + 1) + x + 1] = t[y * (w + 1) + x + 1] + row
          }
        }
        return t
      }
      func count(_ t: [Int32], _ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int) -> Int32 {
        let a = max(0, x0), b = max(0, y0), c = min(w, x1 + 1), d = min(h, y1 + 1)
        guard c > a, d > b else { return 0 }
        return t[d * (w + 1) + c] - t[b * (w + 1) + c] - t[d * (w + 1) + a] + t[b * (w + 1) + a]
      }
      let holes = table(hole), bad = table(zip(hole, banned).map { $0 || $1 })
      // A patch may be taken from where it is all on the picture, none of it the spot's or banned.
      var valid = [Bool](repeating: false, count: w * h), sources = [Int]()
      for y in r..<max(r, h - r) {
        for x in r..<max(r, w - r) where count(bad, x - r, y - r, x + r, y + r) == 0 {
          valid[y * w + x] = true
          sources.append(y * w + x)
        }
      }
      guard !sources.isEmpty else { return nil }
      // The patches to fill: each whose 7 × 7 reaches into the spot.
      var targets = [Int]()
      var pixels = [Int32](repeating: 0, count: w * h)
      for y in 0..<h {
        for x in 0..<w where count(holes, x - r, y - r, x + r, y + r) > 0 {
          targets.append(y * w + x)
          pixels[y * w + x] = Int32((min(w - 1, x + r) - max(0, x - r) + 1) * (min(h - 1, y + r) - max(0, y - r) + 1))
        }
      }
      var isTarget = [Bool](repeating: false, count: w * h)
      for q in targets { isTarget[q] = true }
      var off = [Int32](repeating: Int32.min, count: w * h * 2)
      // Where to start: the coarser offsets doubled, or at random; then where the spot's pixels are
      // still unknown (the coarsest), the smooth surface through the film round them.
      for q in targets {
        let x = q % w, y = q / w
        var s = -1
        if let coarse, let coarser {
          let cx = min(coarser.w - 1, x / 2), cy = min(coarser.h - 1, y / 2), j = (cy * coarser.w + cx) * 2
          if coarse[j] != Int32.min {
            let tx = x + 2 * Int(coarse[j]), ty = y + 2 * Int(coarse[j + 1])
            if tx >= 0, tx < w, ty >= 0, ty < h, valid[ty * w + tx] { s = ty * w + tx }
          }
        }
        if s < 0, coarse == nil, let start {
          let tx = x + start.x, ty = y + start.y
          if tx >= 0, tx < w, ty >= 0, ty < h, valid[ty * w + tx] { s = ty * w + tx }
        }
        if s < 0 { s = sources[Int(random.next() % UInt64(sources.count))] }
        off[q * 2] = Int32(s % w - x)
        off[q * 2 + 1] = Int32(s / w - y)
      }
      if coarse == nil {
        // The spot's pixels, unknown so far: the film at `start` from them, joined to the rim as
        // Heal joins it; or, with no start, the smooth surface through the rim.
        let fixed = hole.map { !$0 }
        var copied = [Bool](repeating: false, count: w * h)
        if let start {
          for p in 0..<(w * h) where hole[p] {
            let tx = p % w + start.x, ty = p / w + start.y
            if tx >= 0, tx < w, ty >= 0, ty < h, !hole[ty * w + tx] { copied[p] = true }
          }
        }
        for k in 0..<3 {
          var plane = (0..<(w * h)).map { values[$0 * 3 + k] }
          var taken = [Float](repeating: 0, count: w * h)
          for p in 0..<(w * h) where copied[p] { taken[p] = values[((p / w + start!.y) * w + p % w + start!.x) * 3 + k] }
          // The difference the membrane spans: the film less what would be taken there, at the rim.
          if start != nil {
            for i in 0..<(w * h) where fixed[i] {
              let tx = i % w + start!.x, ty = i / w + start!.y
              plane[i] = tx >= 0 && tx < w && ty >= 0 && ty < h ? values[i * 3 + k] - values[(ty * w + tx) * 3 + k] : 0
            }
          }
          HealFill.membrane(&plane, fixed: fixed, free: hole, width: w, height: h)
          for i in 0..<(w * h) where hole[i] { values[i * 3 + k] = copied[i] ? taken[i] + plane[i] : plane[i] }
        }
      }
      var dist = [Float](repeating: 0, count: w * h)
      values.withUnsafeMutableBufferPointer { v in
        // The patches at q and s told apart: their summed squared differences, stopped once past `limit`.
        func distance(_ q: Int, _ s: Int, _ limit: Float) -> Float {
          let qx = q % w, qy = q / w, ds = s - q
          var sum: Float = 0
          for dy in -r...r {
            let y = qy + dy
            guard y >= 0, y < h else { continue }
            for dx in -r...r {
              let x = qx + dx
              guard x >= 0, x < w else { continue }
              let a = (y * w + x) * 3, b = a + ds * 3
              let d0 = v[a] - v[b], d1 = v[a + 1] - v[b + 1], d2 = v[a + 2] - v[b + 2]
              sum += d0 * d0 + d1 * d1 + d2 * d2
            }
            if sum >= limit { return sum }
          }
          return sum
        }
        // Laying on: each pixel of the spot the mean of what the patches over it bring, the better
        // matched weighing more (`even`: all alike, before they are matched).
        func vote(even: Bool) {
          let spread = targets.map { dist[$0] / Float(pixels[$0]) }.sorted()
          let sigma2 = max(1e-6, spread[min(spread.count - 1, spread.count * 3 / 4)])
          var next = [Float](repeating: 0, count: w * h * 3)
          for p in 0..<(w * h) where hole[p] {
            let px = p % w, py = p / w
            var a0: Float = 0, a1: Float = 0, a2: Float = 0, total: Float = 0
            for dy in -r...r {
              let qy = py - dy
              guard qy >= 0, qy < h else { continue }
              for dx in -r...r {
                let qx = px - dx
                guard qx >= 0, qx < w else { continue }
                let q = qy * w + qx
                guard isTarget[q] else { continue }
                let s = (p + Int(off[q * 2 + 1]) * w + Int(off[q * 2])) * 3
                let weight = even ? 1 : exp(-dist[q] / Float(pixels[q]) / (2 * sigma2))
                a0 += weight * v[s]
                a1 += weight * v[s + 1]
                a2 += weight * v[s + 2]
                total += weight
              }
            }
            guard total > 0 else { continue }
            next[p * 3] = a0 / total
            next[p * 3 + 1] = a1 / total
            next[p * 3 + 2] = a2 / total
          }
          for p in 0..<(w * h) where hole[p] { for k in 0..<3 { v[p * 3 + k] = next[p * 3 + k] } }
        }
        // From a coarser size: the spot laid first from this size's own film where the coarser
        // offsets point, so it starts with this size's texture, not the coarser picture enlarged
        // (which smooth patches would match best, and lose it).
        if coarse != nil { vote(even: true) }
        for round in 0..<rounds {
          for q in targets { dist[q] = distance(q, q + Int(off[q * 2 + 1]) * w + Int(off[q * 2]), .greatestFiniteMagnitude) }
          // Matching: each patch tries its neighbours' offsets, then ever nearer random ones round its own.
          for pass in 0..<2 {
            let forward = (round * 2 + pass) % 2 == 0
            for t in 0..<targets.count {
              let q = targets[forward ? t : targets.count - 1 - t]
              let x = q % w, y = q / w
              var bx = Int(off[q * 2]), by = Int(off[q * 2 + 1]), best = dist[q]
              for n in forward ? [q - 1, q - w] : [q + 1, q + w] {
                guard n >= 0, n < w * h, isTarget[n], abs(n % w - x) <= 1 else { continue }
                let tx = x + Int(off[n * 2]), ty = y + Int(off[n * 2 + 1])
                guard tx >= 0, tx < w, ty >= 0, ty < h, valid[ty * w + tx], tx - x != bx || ty - y != by else { continue }
                let d = distance(q, ty * w + tx, best)
                if d < best { (best, bx, by) = (d, tx - x, ty - y) }
              }
              var span = max(w, h)
              while span >= 1 {
                let tx = min(w - 1 - r, max(r, x + bx + Int(random.next() % UInt64(2 * span + 1)) - span))
                let ty = min(h - 1 - r, max(r, y + by + Int(random.next() % UInt64(2 * span + 1)) - span))
                if valid[ty * w + tx] {
                  let d = distance(q, ty * w + tx, best)
                  if d < best { (best, bx, by) = (d, tx - x, ty - y) }
                }
                span /= 2
              }
              off[q * 2] = Int32(bx)
              off[q * 2 + 1] = Int32(by)
              dist[q] = best
            }
          }
          vote(even: false)
        }
      }
      return off
    }
  }

  // MARK: Laying it on

  /// `spot`'s patches laid over `cover` of `buffer` (a picture covering `rect`), in log: each
  /// pixel its own patch's value (its grain) moved to the broad tone all its patches bring,
  /// then the rim joined to the film round it; laid on by the brush's edge and `opacity`. With no
  /// patches (none could be found), the smooth surface through the rim.
  static func lay(_ spot: HealSpot, cover c: HealFill.Cover, in buffer: inout HealBuffer, rect: NormalRect, opacity: Float) {
    let W = buffer.width, H = buffer.height, n = c.width * c.height
    let inside = c.alpha.map { $0 > 0 }
    var rim = [Bool](repeating: false, count: n)
    for i in 0..<n where !inside[i] {
      let x = i % c.width, y = i / c.width
      if (x > 0 && inside[i - 1]) || (x < c.width - 1 && inside[i + 1]) || (y > 0 && inside[i - c.width]) || (y < c.height - 1 && inside[i + c.width]) {
        rim[i] = true
      }
    }
    let used = (0..<n).map { inside[$0] || rim[$0] }
    // Read in a scope of its own, so the picture is not copied when it is written below.
    let (target, result): ([Float], [Float]) = {
      let data = buffer.data
      func value(_ x: Int, _ y: Int, _ k: Int) -> Float {
        HealFill.lg(data[(max(0, min(H - 1, y)) * W + max(0, min(W - 1, x))) * 4 + k])
      }
      var target = [Float](repeating: 0, count: n * 3)
      for i in 0..<n where used[i] { for k in 0..<3 { target[i * 3 + k] = value(c.x + i % c.width, c.y + i / c.width, k) } }
      var result = target
      if let field = spot.field, let offsets = field.unpacked() {
        // A picture's pixels per the field's, and each pixel's cell in the field.
        let kx = Double(W) / rect.width / field.scaleX, ky = Double(H) / rect.height / field.scaleY
        func offset(_ col: Int, _ row: Int) -> (x: Int, y: Int)? {
          guard col >= 0, col < field.width, row >= 0, row < field.height else { return nil }
          let j = (row * field.width + col) * 2
          guard offsets[j] != HealField.none else { return nil }
          return (Int((Double(offsets[j]) * kx).rounded()), Int((Double(offsets[j + 1]) * ky).rounded()))
        }
        var own = target, broad = target, has = [Bool](repeating: false, count: n)
        let r = reach
        for i in 0..<n where used[i] {
          let x = c.x + i % c.width, y = c.y + i / c.width
          let fx = rect.x + (Double(x) + 0.5) * rect.width / Double(W), fy = rect.y + (Double(y) + 0.5) * rect.height / Double(H)
          let col = Int(((fx - field.left) * field.scaleX).rounded(.down)), row = Int(((fy - field.top) * field.scaleY).rounded(.down))
          guard let o = offset(col, row) else { continue }
          has[i] = true
          for k in 0..<3 { own[i * 3 + k] = value(x + o.x, y + o.y, k) }
          var s0: Float = 0, s1: Float = 0, s2: Float = 0, count: Float = 0
          for dy in -r...r {
            for dx in -r...r {
              guard let p = offset(col + dx, row + dy) else { continue }
              let at = (max(0, min(H - 1, y + p.y)) * W + max(0, min(W - 1, x + p.x))) * 4
              s0 += HealFill.lg(data[at])
              s1 += HealFill.lg(data[at + 1])
              s2 += HealFill.lg(data[at + 2])
              count += 1
            }
          }
          broad[i * 3] = s0 / count
          broad[i * 3 + 1] = s1 / count
          broad[i * 3 + 2] = s2 / count
        }
        // The broad tone less the pixel's own, smoothed over a couple of the field's pixels: what
        // moves each patch to agree with those round it, without taking its grain.
        let blur = max(1, Int((1.5 * max(kx, ky)).rounded()))
        for k in 0..<3 {
          var difference = (0..<n).map { has[$0] ? broad[$0 * 3 + k] - own[$0 * 3 + k] : 0 }
          maskedBlur(&difference, mask: has, width: c.width, height: c.height, radius: blur)
          maskedBlur(&difference, mask: has, width: c.width, height: c.height, radius: blur)
          for i in 0..<n where has[i] { result[i * 3 + k] = own[i * 3 + k] + difference[i] }
        }
      }
      // The rim joined to the film round it: what the patches put there less what is there, spread
      // smoothly over the spot.
      for k in 0..<3 {
        var difference = [Float](repeating: 0, count: n)
        for i in 0..<n where rim[i] { difference[i] = target[i * 3 + k] - result[i * 3 + k] }
        if spot.field == nil {
          // Nothing laid: the surface itself.
          for i in 0..<n where rim[i] { difference[i] = target[i * 3 + k] }
          for i in 0..<n where inside[i] { result[i * 3 + k] = 0 }
        }
        HealFill.membrane(&difference, fixed: rim, free: inside, width: c.width, height: c.height)
        for i in 0..<n where inside[i] { result[i * 3 + k] += difference[i] }
      }
      return (target, result)
    }()
    buffer.data.withUnsafeMutableBufferPointer { p in
      for i in 0..<n where inside[i] {
        let at = ((c.y + i / c.width) * W + c.x + i % c.width) * 4, a = c.alpha[i] * opacity
        for k in 0..<3 { p[at + k] = HealFill.ex(target[i * 3 + k] + a * (result[i * 3 + k] - target[i * 3 + k])) }
      }
    }
  }

  /// `v` over the pixels of `mask`, each the mean of those of them within `radius` across and down.
  static func maskedBlur(_ v: inout [Float], mask: [Bool], width w: Int, height h: Int, radius: Int) {
    var across = [Float](repeating: 0, count: w * h)
    for y in 0..<h {
      var sum: Float = 0, count: Float = 0
      // A running window, `radius` either side.
      for x in 0..<min(w, radius) where mask[y * w + x] { sum += v[y * w + x]; count += 1 }
      for x in 0..<w {
        let add = x + radius, drop = x - radius - 1
        if add < w, mask[y * w + add] { sum += v[y * w + add]; count += 1 }
        if drop >= 0, mask[y * w + drop] { sum -= v[y * w + drop]; count -= 1 }
        if mask[y * w + x], count > 0 { across[y * w + x] = sum / count }
      }
    }
    for x in 0..<w {
      var sum: Float = 0, count: Float = 0
      for y in 0..<min(h, radius) where mask[y * w + x] { sum += across[y * w + x]; count += 1 }
      for y in 0..<h {
        let add = y + radius, drop = y - radius - 1
        if add < h, mask[add * w + x] { sum += across[add * w + x]; count += 1 }
        if drop >= 0, mask[drop * w + x] { sum -= across[drop * w + x]; count -= 1 }
        if mask[y * w + x], count > 0 { v[y * w + x] = sum / count }
      }
    }
  }
}

/// A small seeded random source, the same numbers for the same seed.
struct SplitMix {
  private var state: UInt64
  init(_ seed: UInt64) { state = seed }
  mutating func next() -> UInt64 {
    state = state &+ 0x9E37_79B9_7F4A_7C15
    var z = state
    z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
    z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
    return z ^ (z >> 31)
  }
}
