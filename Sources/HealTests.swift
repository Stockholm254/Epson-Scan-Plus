import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// 修复 on synthetic negatives (a gentle gradient with grain, a dense scratch across it): a stroke
/// painted over the scratch takes it out, the gradient and the grain carried on and nothing beyond
/// the brush touched; clone copies its source; feather and opacity lay the repair on as asked; a
/// wide spot on a smooth ramp heals to the ramp; the source found clears the spot, the picture's
/// edges and other spots and matches the spot's side of an edge; through the app a spot is made
/// with its source, repairs the frame at any size and through a crop, moves, takes another
/// source, goes, clears, and comes back with undo.
enum HealTests {
  static func run(folder: URL) throws {
    func check(_ value: Bool, _ label: String) throws {
      guard value else { throw DeskError.message("FAIL: " + label) }; print("PASS: " + label)
    }
    let w = 600, h = 400
    var seed: UInt64 = 0xBA_5EED
    func random() -> Double {
      seed = seed &* 6364136223846793005 &+ 1442695040888963407
      return Double(seed >> 11) / Double(1 << 53)
    }
    func gauss() -> Double { (0..<4).map { _ in random() }.reduce(0, +) - 2 }
    // Densities over the base, a ramp left to right, grain; a scratch: a dense line from (180, 120)
    // to (420, 260), 3 px across; film twice as dense from `edgeFrom` across.
    let base = [0.35, 0.55, 0.75]
    func ramp(_ x: Int, _ c: Int) -> Double { base[c] + 0.3 * Double(x) / Double(w) }
    func onScratch(_ x: Int, _ y: Int) -> Bool {
      let ax = 180.0, ay = 120.0, dx = 240.0, dy = 140.0
      let t = max(0, min(1, ((Double(x) - ax) * dx + (Double(y) - ay) * dy) / (dx * dx + dy * dy)))
      return hypot(Double(x) - ax - t * dx, Double(y) - ay - t * dy) <= 1.5
    }
    func negative(grain: Double = 0.025, scratch: Bool = true, edgeFrom: Int = w) -> CGImage {
      var px = [UInt16](repeating: 0, count: w * h * 3)
      for y in 0..<h {
        for x in 0..<w {
          let g = gauss() * grain, dense = scratch && onScratch(x, y) ? 0.6 : 0
          for c in 0..<3 {
            let d = ramp(x, c) + g * (1 + 0.1 * Double(c)) + dense + (x >= edgeFrom ? 0.8 : 0)
            px[(y * w + x) * 3 + c] = UInt16(max(1, min(65535, (65535 * pow(10, -d)).rounded())))
          }
        }
      }
      return CGImage(
        width: w, height: h, bitsPerComponent: 16, bitsPerPixel: 48, bytesPerRow: w * 6,
        space: CGColorSpace(name: CGColorSpace.linearSRGB)!,
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue | CGBitmapInfo.byteOrder16Little.rawValue),
        provider: CGDataProvider(data: px.withUnsafeBufferPointer { Data(buffer: $0) } as CFData)!, decode: nil,
        shouldInterpolate: false, intent: .defaultIntent)!
    }
    func densities(_ image: CGImage) -> [[Double]] {
      let px = DustPixels.rgba16(image, x: 0, y: 0, width: image.width, height: image.height)!
      return (0..<3).map { c in (0..<(image.width * image.height)).map { Double(DustPixels.density(px[$0 * 4 + c])) } }
    }
    func spread(_ v: [Double]) -> Double {
      let m = v.reduce(0, +) / Double(v.count)
      return sqrt(v.reduce(0) { $0 + ($1 - m) * ($1 - m) } / Double(v.count))
    }
    // The frame's coordinates are its own picture's here (rect .full): x in widths, y in heights.
    func pt(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: x / Double(w), y: y / Double(h)) }
    let r = 7.0 / Double(w)
    let scratched = negative()
    let before = densities(scratched)
    // The source straight below the scratch, clear of it.
    let stroke = HealSpot(mode: .heal, path: [pt(180, 120), pt(300, 190), pt(420, 260)], radius: r, feather: 0.3, shift: pt(0, 40))
    let healed = densities(HealFill.apply([stroke], to: scratched, rect: .full))
    var onLine = [Int](), outside = [Int]()
    for y in 0..<h {
      for x in 0..<w {
        if onScratch(x, y), x > 190, x < 410 { onLine.append(y * w + x) }
        let ax = 180.0, ay = 120.0, dx = 240.0, dy = 140.0
        let t = max(0, min(1, ((Double(x) - ax) * dx + (Double(y) - ay) * dy) / (dx * dx + dy * dy)))
        if hypot(Double(x) - ax - t * dx, Double(y) - ay - t * dy) > 8.5 { outside.append(y * w + x) }
      }
    }
    let error = onLine.map { i in abs(healed[1][i] - ramp(i % w, 1)) }.reduce(0, +) / Double(onLine.count)
    try check(error < 0.03, String(format: "a stroke over a scratch takes it out, the ramp carried on (mean %.3f D off)", error))
    let grainHere = spread(onLine.map { healed[1][$0] - ramp($0 % w, 1) })
    let grainThere = spread(outside.prefix(20000).map { before[1][$0] - ramp($0 % w, 1) })
    try check(grainHere > 0.5 * grainThere && grainHere < 1.6 * grainThere,
      String(format: "the repair has the film's grain (%.4f against %.4f)", grainHere, grainThere))
    try check(outside.allSatisfy { i in (0..<3).allSatisfy { abs(healed[$0][i] - before[$0][i]) < 1e-9 } },
      "nothing beyond the brush is touched")

    // Clone: the source as it is at the spot's middle; a soft edge between; half the opacity halfway.
    let plain = negative(scratch: false)
    let plainD = densities(plain)
    let centre = (x: 300, y: 200), shiftPx = (x: -60, y: 30)
    var clone = HealSpot(mode: .clone, path: [pt(Double(centre.x) + 0.5, Double(centre.y) + 0.5)], radius: 12.0 / Double(w), feather: 0,
      shift: pt(Double(shiftPx.x), Double(shiftPx.y)))
    let cloned = densities(HealFill.apply([clone], to: plain, rect: .full))
    let at = centre.y * w + centre.x, from = (centre.y + shiftPx.y) * w + centre.x + shiftPx.x
    try check((0..<3).allSatisfy { abs(cloned[$0][at] - plainD[$0][from]) < 1e-3 }, "clone copies its source as it is")
    clone.opacity = 0.5
    let half = densities(HealFill.apply([clone], to: plain, rect: .full))
    let wanted = -log10((pow(10, -plainD[1][at]) + pow(10, -plainD[1][from])) / 2)
    try check(abs(half[1][at] - wanted) < 2e-3, "half the opacity lays half of it on")
    clone.opacity = 1
    clone.feather = 1
    let soft = HealFill.cover(HealFill.brush(clone, width: w, height: h, rect: .full), width: w, height: h)!
    let middle = soft.alpha[(centre.y - soft.y) * soft.width + centre.x - soft.x]
    let nearEdge = soft.alpha[(centre.y - soft.y) * soft.width + centre.x + 10 - soft.x]
    try check(middle > 0.95 && nearEdge > 0 && nearEdge < 0.25, "a soft brush fades out towards its edge")

    // A wide round spot healed from a source on the same smooth ramp comes out as the ramp.
    let smooth = negative(grain: 0, scratch: false)
    let wide = HealSpot(mode: .heal, path: [pt(250, 200)], radius: 90.0 / Double(w), feather: 0, shift: pt(200, 0))
    let started = Date()
    let wideHealed = densities(HealFill.apply([wide], to: smooth, rect: .full))
    let took = Date().timeIntervalSince(started)
    var worst = 0.0
    for y in 120..<280 { for x in 170..<330 where hypot(Double(x - 250), Double(y - 200)) < 88 { worst = max(worst, abs(wideHealed[1][y * w + x] - ramp(x, 1))) } }
    try check(worst < 0.012, String(format: "a wide spot heals to the smooth film around it (worst %.4f D, %.0f ms)", worst, took * 1000))

    // The source found: clear of the spot, inside the picture, clear of other spots, and on the
    // spot's own side of an edge (pale film on the left, dense on the right from x 330).
    let edged = negative(scratch: false, edgeFrom: 330)
    let spot = HealSpot(mode: .heal, path: [pt(300, 200)], radius: 10.0 / Double(w), shift: .zero)
    let found = HealFill.findShift(for: spot, in: edged, rect: .full)
    let sx = found.map { Double($0.x) * Double(w) } ?? 0, sy = found.map { Double($0.y) * Double(h) } ?? 0
    try check(found != nil && hypot(sx, sy) > 20 && 300 + sx + 10 < 330 && 300 + sx - 10 > 0 && 200 + sy - 10 > 0 && 200 + sy + 10 < Double(h),
      String(format: "the source found clears the spot and the picture's edges, on its side of an edge (%+.0f, %+.0f px)", sx, sy))
    if let found {
      let there = CGRect(x: (300 + sx - 16) / Double(w), y: (200 + sy - 16) / Double(h), width: 32 / Double(w), height: 32 / Double(h))
      let other = HealFill.findShift(for: spot, in: edged, rect: .full, avoiding: [there])
      try check(other != nil && other != found, "another spot where the source was moves it elsewhere")
    }

    // Kept in the project, and told apart by what they repair.
    let coded = try JSONDecoder().decode([HealSpot].self, from: JSONEncoder().encode([stroke, clone]))
    var moved = stroke
    moved.shift.x += 0.01
    try check(coded == [stroke, clone] && [stroke].signature != [moved].signature && [stroke].signature == [stroke].signature,
      "spots kept in the project as made, and their repair told apart")

    // Through the app: a frame of its own file.
    let roll = folder.appendingPathComponent("heal-roll", isDirectory: true)
    try FileManager.default.createDirectory(at: roll, withIntermediateDirectories: true)
    let file = roll.appendingPathComponent("EPS00001.tif")
    let destination = CGImageDestinationCreateWithURL(file as CFURL, UTType.tiff.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, scratched, nil)
    guard CGImageDestinationFinalize(destination) else { throw DeskError.message("FAIL: test file written") }
    let model = AppModel(libraryURL: roll)
    model.readOnly = true
    let undo = UndoManager()
    undo.groupsByEvent = false
    model.undoManager = undo
    var frame = FilmFrame(name: "01", rect: .full, format: "135")
    frame.sourcePath = file.path
    frame.sourceBits = 16
    frame.adjustments.inputGamma = 1
    model.frames = [frame]
    model.selectedID = frame.id
    model.healBrush.size = 16.0 / Double(w)
    model.healBrush.feather = 0.3
    model.addHeal(path: [pt(180, 120), pt(300, 190), pt(420, 260)])
    let made = model.frames[0].heals ?? []
    try check(made.count == 1 && made[0].shift != .zero && model.healSelected == made[0].id && abs(made[0].radius - 8.0 / Double(w)) < 1e-9,
      "a stroke makes a spot of the brush's size, its source found and the spot chosen")
    func scratchLeft(_ image: CGImage, scale: Double = 1, rect: NormalRect = .full) -> Double {
      let d = densities(image)
      let points = onLine.filter { $0 % 7 == 0 }
      var total = 0.0, n = 0.0
      for i in points {
        // Where the frame's pixel lies in this picture of `rect`.
        let fx = (Double(i % w) / Double(w) - rect.x) / rect.width, fy = (Double(i / w) / Double(h) - rect.y) / rect.height
        guard fx >= 0, fx < 1, fy >= 0, fy < 1 else { continue }
        let x = Int(fx * Double(image.width)), y = Int(fy * Double(image.height))
        total += d[1][y * image.width + x] - ramp(i % w, 1)
        n += 1
      }
      return n > 0 ? total / n : 1
    }
    try check(scratchLeft(try model.source(for: model.frames[0], maxDimension: w)) < 0.05, "the frame is read with the scratch painted out")
    try check(scratchLeft(try model.source(for: model.frames[0], maxDimension: w / 2)) < 0.08, "and at half the size too")
    var cropped = model.frames[0]
    cropped.rect = NormalRect(x: 0.2, y: 0.15, width: 0.6, height: 0.7)
    try check(scratchLeft(try model.source(for: cropped, maxDimension: w), rect: cropped.rect) < 0.05,
      "cropped differently, the spot stays where it is on the film")
    var shifted = made[0]
    shifted.path = shifted.path.map { CGPoint(x: $0.x, y: $0.y + 0.05) }
    model.replaceHeal(shifted, name: "移动修复", key: "test-move")
    try check(model.frames[0].heals?.first?.path == shifted.path, "a spot moved is kept where it was put")
    let oldShift = model.frames[0].heals?.first?.shift
    model.newHealSource(made[0].id)
    try check(model.frames[0].heals?.first?.shift != oldShift, "/ gives the spot another source")
    model.deleteHeal(made[0].id)
    try check(model.frames[0].heals == nil && model.healSelected == nil, "a spot deleted is gone")
    undo.undo()
    try check(model.frames[0].heals?.count == 1, "undo brings it back")
    model.clearHeals()
    try check(model.frames[0].heals == nil, "全部清除 takes the frame's spots away")
    undo.undo()
    undo.undo()
    undo.undo()
    try check(model.frames[0].heals?.first?.path == made[0].path, "and undo goes back step by step to the spot as made")
    // The brush changed with a spot chosen changes the spot, as Lightroom's sliders do.
    model.healSelected = made[0].id
    model.setHealBrush { $0.opacity = 0.4 }
    try check(model.frames[0].heals?.first?.opacity == 0.4, "the brush changed with a spot chosen changes that spot")
  }
}
