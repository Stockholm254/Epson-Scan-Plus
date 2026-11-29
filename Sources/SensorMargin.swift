import Foundation

/// The lines along a copy's edge that hold no picture. Sony's uncompressed ARW stores the A7R IV's
/// sensor 9600 photosites across, but from the 9572nd on each row only repeats its last real
/// photosites. The camera's own crop (DefaultCropOrigin 32, 20; DefaultCropSize 9504 × 6336) leaves
/// them out, as the system's RAW engine, Lightroom and Capture One do. A frame read from the sensor
/// kept them, and there each row's grain was drawn out into a short dash: a strip like a barcode
/// along the edge, plain where the edge lay on grainy film near its base.
///
/// Found in the decoded picture, not taken from the camera's model, so it holds whichever side the
/// picture was turned upright on, and for frames decoded before it was known. A frame keeps where
/// its picture is (`FilmFrame.pictureArea`) and its crop stays inside it.
enum SensorMargin {
  /// Lines looked at from each edge; the A7R IV pads 28.
  static let reach = 64
  /// How near a line is to the next one in to be its copy, in 16-bit levels, on how much of it.
  static let near: Int32 = 24
  static let share = 0.98
  /// Fewer lines found than this are not padding.
  static let least = 8
  /// Lines left out past the copies found: the demosaic mixes the last real lines into the first
  /// padded ones, which are near copies but not within `near`.
  static let bleed = 6
  /// Points compared along a line: every 4th along a row, which lies in the file together; down a
  /// column, where each is a page of its own read from the disk, about 256 of them.
  static func step(down length: Int) -> Int { max(4, length / 256) }
  static let stepAlong = 4

  /// The part of a picture `width` × `height` that is picture, normalised from its top left;
  /// `.full` where no edge is padded. `pixel(x, y)` reads its 16-bit RGB.
  static func pictureArea(width w: Int, height h: Int, pixel: (Int, Int) -> SIMD3<Int32>) -> NormalRect {
    @inline(__always) func gap(_ a: SIMD3<Int32>, _ b: SIMD3<Int32>) -> Int32 {
      let d = a &- b
      return max(abs(d.x), abs(d.y), abs(d.z))
    }
    /// How many lines in from a side are padding: `point(i, j)` the `j`th point of the `i`th line
    /// from that side, `length` points along a line, `lines` lines across the picture. A padded line
    /// is a copy of the next one in nearly all along it, while that one changes along its length:
    /// a flat edge (black past the film, the light clipped) is left, its copies showing nothing.
    func padded(length: Int, lines: Int, step: Int, _ point: (Int, Int) -> SIMD3<Int32>) -> Int {
      let n = min(reach, lines / 4)
      var run = 0
      while run < n {
        var same = 0, count = 0, along = 0
        var last: SIMD3<Int32>?
        for j in stride(from: 0, to: length, by: step) {
          let a = point(run, j)
          if gap(a, point(run + 1, j)) <= near { same += 1 }
          if let last { along += Int(gap(a, last)) }
          last = a
          count += 1
        }
        guard count > 1, Double(same) >= share * Double(count), along > 8 * Int(near) * (count - 1) else { break }
        run += 1
      }
      return run >= least ? min(n, run + bleed) : 0
    }
    let down = step(down: h)
    let right = padded(length: h, lines: w, step: down) { pixel(w - 1 - $0, $1) }
    let left = padded(length: h, lines: w, step: down) { pixel($0, $1) }
    let bottom = padded(length: w, lines: h, step: stepAlong) { pixel($1, h - 1 - $0) }
    let top = padded(length: w, lines: h, step: stepAlong) { pixel($1, $0) }
    guard left + right + top + bottom > 0 else { return .full }
    return NormalRect(
      x: Double(left) / Double(w), y: Double(top) / Double(h),
      width: Double(w - left - right) / Double(w), height: Double(h - top - bottom) / Double(h))
  }

  /// The same for the uncompressed 16-bit RGB TIFF at `url`, as a frame decoded from a RAW is
  /// saved: read in place through a memory map, without decoding the picture, some 500 rows' ends
  /// and a few whole rows. Nil for any other kind of file.
  static func pictureArea(ofTIFF url: URL) -> NormalRect? {
    guard let data = try? Data(contentsOf: url, options: .alwaysMapped), data.count > 16 else { return nil }
    return data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> NormalRect? in
      let size = bytes.count
      let big: Bool
      switch (bytes[0], bytes[1]) {
      case (0x49, 0x49): big = false
      case (0x4D, 0x4D): big = true
      default: return nil
      }
      func u16(_ at: Int) -> Int {
        guard at >= 0, at + 2 <= size else { return 0 }
        let a = Int(bytes[at]), b = Int(bytes[at + 1])
        return big ? a << 8 | b : b << 8 | a
      }
      func u32(_ at: Int) -> Int { big ? u16(at) << 16 | u16(at + 2) : u16(at + 2) << 16 | u16(at) }
      guard u16(2) == 42 else { return nil }
      let ifd = u32(4), entries = u16(ifd)
      guard entries > 0, entries < 500, ifd + 2 + 12 * entries <= size else { return nil }
      /// A tag's values, SHORT or LONG, inline or not.
      var tags = [Int: [Int]]()
      for i in 0..<entries {
        let e = ifd + 2 + 12 * i
        let tag = u16(e), type = u16(e + 2), count = u32(e + 4)
        guard type == 3 || type == 4, count > 0, count < 1 << 20 else { continue }
        let width = type == 3 ? 2 : 4
        let base = width * count <= 4 ? e + 8 : u32(e + 8)
        guard base + width * count <= size else { continue }
        tags[tag] = (0..<count).map { k in type == 3 ? u16(base + 2 * k) : u32(base + 4 * k) }
      }
      let rows = tags[278]?.first ?? tags[257]?.first ?? 0
      guard let w = tags[256]?.first, let h = tags[257]?.first, w >= 16, h >= 16,
        tags[259]?.first ?? 1 == 1, tags[277]?.first == 3, tags[284]?.first ?? 1 == 1,
        tags[274]?.first ?? 1 == 1, let bits = tags[258], bits.count == 3, bits.allSatisfy({ $0 == 16 }),
        let strips = tags[273], rows > 0, strips.count == (h + rows - 1) / rows
      else { return nil }
      let rowBytes = w * 6
      for (k, start) in strips.enumerated() where start + min(rows, h - k * rows) * rowBytes > size { return nil }
      func sample(_ at: Int) -> Int32 { Int32(u16(at)) }
      return pictureArea(width: w, height: h) { x, y in
        let at = strips[y / rows] + (y % rows) * rowBytes + x * 6
        return SIMD3(sample(at), sample(at + 2), sample(at + 4))
      }
    }
  }
}
