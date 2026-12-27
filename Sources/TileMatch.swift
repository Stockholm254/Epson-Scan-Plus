import CoreGraphics
import Foundation

/// How far the live view's picture lies from the last tile shot, while 接片拍 waits for the film to
/// be moved: as fractions of the frame, the picture moving right or down positive.
struct TileOffset: Equatable {
  var dx: Double
  var dy: Double
  /// How alike the two are where they overlap (normalised correlation, 1 the same).
  var score: Double
  /// The way the picture moved in the live view.
  enum Way: Equatable { case left, right, up, down }
  var horizontal: Bool { abs(dx) >= abs(dy) }
  /// How far it moved along the way it went, and across it.
  var along: Double { horizontal ? abs(dx) : abs(dy) }
  var across: Double { horizontal ? abs(dy) : abs(dx) }
  /// How much of the frame along the move the two still share.
  var overlap: Double { max(0, 1 - along) }
  var way: Way { horizontal ? (dx < 0 ? .left : .right) : (dy < 0 ? .up : .down) }
}

/// The live view against the last tile, found by correlation on small grey copies of both: some
/// 50 ms a frame off the main thread, so it follows the film as it is moved.
enum TileMatch {
  /// A picture small and grey, its slow light (the copy light's fall-off, which stays where it is
  /// while the film moves) taken out, so that only the film's detail is matched.
  struct Grey {
    /// On a coarse grid, for the whole of where the film can be, and on one twice as fine for a thin
    /// strip shared: a sixth of the frame (6×7 in two shots) is six rows of the coarse one.
    let broad: Grid, fine: Grid
  }
  struct Grid {
    /// Its pixels, rows of `w`: the picture drawn `full` across, less `border` along each edge,
    /// where taking the slow light out leaves its own pattern, the same in every frame.
    let w: Int, h: Int
    var v: [Float]
    var full: (w: Int, h: Int)
  }
  static func grey(_ image: CGImage) -> Grey? {
    guard let broad = grid(image, width: 112), let fine = grid(image, width: 224) else { return nil }
    return Grey(broad: broad, fine: fine)
  }
  static func grid(_ image: CGImage, width: Int) -> Grid? {
    guard image.width > 0, image.height > 0 else { return nil }
    let w = width, h = max(8, Int((Double(width) * Double(image.height) / Double(image.width)).rounded()))
    var v = [Float](repeating: 0, count: w * h)
    let drawn = v.withUnsafeMutableBytes { raw -> Bool in
      guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 32, bytesPerRow: w * 4,
        space: CGColorSpaceCreateDeviceGray(),
        bitmapInfo: CGImageAlphaInfo.none.rawValue | CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
      else { return false }
      ctx.interpolationQuality = .medium
      ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
      return true
    }
    guard drawn else { return nil }
    let r = border
    let slow = blurred(v, w, h, radius: r)
    var inner = [Float](repeating: 0, count: (w - 2 * r) * (h - 2 * r))
    for y in r..<(h - r) {
      for x in r..<(w - r) { inner[(y - r) * (w - 2 * r) + x - r] = v[y * w + x] - slow[y * w + x] }
    }
    return Grid(w: w - 2 * r, h: h - 2 * r, v: inner, full: (w, h))
  }
  /// The slow light's reach, which is also the border left out.
  static let border = 3

  /// A box blur of `radius`, the edges held.
  static func blurred(_ v: [Float], _ w: Int, _ h: Int, radius r: Int) -> [Float] {
    func pass(_ src: [Float], count: Int, lines: Int, step: Int, next: Int) -> [Float] {
      var out = src
      for line in 0..<lines {
        let base = line * next
        var sum: Float = 0
        for k in -r...r { sum += src[base + min(max(k, 0), count - 1) * step] }
        for i in 0..<count {
          out[base + i * step] = sum / Float(2 * r + 1)
          sum += src[base + min(i + r + 1, count - 1) * step] - src[base + max(i - r, 0) * step]
        }
      }
      return out
    }
    return pass(pass(v, count: w, lines: h, step: 1, next: w), count: h, lines: w, step: w, next: 1)
  }

  /// The least of the frame along the move the two must share to be found on the coarse grid: past
  /// it, the shared strip is too thin there to trust.
  static let leastShared = 0.06
  /// How far across the move it is looked for, against the frame across it.
  static let reachAcross = 0.22
  /// How alike the two must be where they overlap to be taken as the same film.
  static let leastScore = 0.45

  /// The shares of the frame looked at again on the fine grid, down to about the least 接片 takes
  /// (`Stitch.coarse`, a tenth). On 14 pairs of real 6×6 tiles cut to share less and less, the
  /// coarse grid alone lost the film under 14%; with this it is followed to 10%.
  static let thinShared = 0.09...0.25
  /// How far across the move a thin strip is looked for.
  static let thinAcross = 0.14
  /// How alike a thin strip must be: chance reaches 0.58 on so few pixels (two films sharing
  /// nothing, in the self-test), the real tiles never fell under 0.76.
  static let leastThinScore = 0.65

  /// Where `live` lies against `tile`: nil when nothing in it matches (the film moved past it).
  static func offset(_ tile: Grey, _ live: Grey) -> TileOffset? {
    let broad = search(tile.broad, live.broad, thin: false)
    if let b = broad, b.found.overlap > thinShared.upperBound, b.found.score >= 0.6 { return b.found }
    guard let thin = search(tile.fine, live.fine, thin: true) else { return broad?.found }
    // A broad strip that agrees as well for its size is the likelier.
    if let b = broad, b.found.overlap > thinShared.upperBound, b.weight >= thin.weight { return b.found }
    return thin.found
  }
  /// The best place on one grid, with what it weighed: everywhere, or where only a thin strip is shared.
  private static func search(_ tile: Grid, _ live: Grid, thin: Bool) -> (found: TileOffset, weight: Double)? {
    guard tile.w == live.w, tile.h == live.h, tile.full == live.full else { return nil }
    let w = tile.w, h = tile.h
    return tile.v.withUnsafeBufferPointer { a in
      live.v.withUnsafeBufferPointer { b -> (found: TileOffset, weight: Double)? in
        /// The correlation where `live` at (x, y) shows `tile` at (x − sx, y − sy), and the pixels
        /// they share.
        func correlation(_ sx: Int, _ sy: Int) -> (Double, Int) {
          let x0 = max(0, sx), x1 = min(w, w + sx), y0 = max(0, sy), y1 = min(h, h + sy)
          guard x1 > x0, y1 > y0 else { return (-1, 0) }
          var sa: Float = 0, sb: Float = 0, saa: Float = 0, sbb: Float = 0, sab: Float = 0
          for y in y0..<y1 {
            let rb = y * w, ra = (y - sy) * w - sx
            for x in x0..<x1 {
              let p = a[ra + x], q = b[rb + x]
              sa += p; sb += q; saa += p * p; sbb += q * q; sab += p * q
            }
          }
          let n = (x1 - x0) * (y1 - y0), fn = Float(n)
          let cov = sab - sa * sb / fn, va = saa - sa * sa / fn, vb = sbb - sb * sb / fn
          guard va > 1e-12, vb > 1e-12 else { return (0, n) }
          return (Double(cov / (va * vb).squareRoot()), n)
        }
        // A thin strip matches by chance more easily than a broad one: what it shares weighs in.
        func weighed(_ c: (Double, Int)) -> Double { c.0 - 0.9 / (Double(c.1) / 5).squareRoot() }
        var best = (weight: -2.0, sx: 0, sy: 0, score: -1.0)
        func look(_ xs: ClosedRange<Int>, _ ys: ClosedRange<Int>) {
          for sy in ys {
            for sx in xs {
              let c = correlation(sx, sy), k = weighed(c)
              if k > best.weight { best = (k, sx, sy, c.0) }
            }
          }
        }
        if thin {
          /// The moves along a side `full` long, `inner` of it kept, that leave a thin strip.
          func moves(_ full: Int, _ inner: Int) -> ClosedRange<Int> {
            let least = Int(((1 - thinShared.upperBound) * Double(full)).rounded())
            return least...max(least, min(inner - 3, Int(((1 - thinShared.lowerBound) * Double(full)).rounded())))
          }
          let x = moves(tile.full.w, w), y = moves(tile.full.h, h)
          let acrossY = Int((Double(tile.full.h) * thinAcross).rounded()), acrossX = Int((Double(tile.full.w) * thinAcross).rounded())
          look(-x.upperBound...(-x.lowerBound), -acrossY...acrossY)
          look(x, -acrossY...acrossY)
          look(-acrossX...acrossX, -y.upperBound...(-y.lowerBound))
          look(-acrossX...acrossX, y)
        } else {
          let alongX = w - max(3, Int((Double(tile.full.w) * leastShared).rounded())), alongY = h - max(3, Int((Double(tile.full.h) * leastShared).rounded()))
          let acrossY = Int((Double(tile.full.h) * reachAcross).rounded()), acrossX = Int((Double(tile.full.w) * reachAcross).rounded())
          look(-alongX...alongX, -acrossY...acrossY)
          look(-acrossX...acrossX, -alongY...alongY)
        }
        guard best.score >= (thin ? leastThinScore : leastScore) else { return nil }
        // To a fraction of a pixel, from the scores either side.
        func fraction(_ minus: Double, _ here: Double, _ plus: Double) -> Double {
          let curve = minus - 2 * here + plus
          return curve < -1e-9 ? min(max(0.5 * (minus - plus) / curve, -0.5), 0.5) : 0
        }
        let fx = fraction(correlation(best.sx - 1, best.sy).0, best.score, correlation(best.sx + 1, best.sy).0)
        let fy = fraction(correlation(best.sx, best.sy - 1).0, best.score, correlation(best.sx, best.sy + 1).0)
        return (TileOffset(dx: (Double(best.sx) + fx) / Double(tile.full.w), dy: (Double(best.sy) + fy) / Double(tile.full.h), score: best.score), best.weight)
      }
    }
  }
}
