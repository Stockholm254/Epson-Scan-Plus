import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// 修复 on synthetic negatives (a gentle gradient with grain, a dense scratch across it): a stroke
/// painted over the scratch takes it out, the gradient and the grain carried on and nothing beyond
/// the brush touched; clone copies its source; feather and opacity lay the repair on as asked; a
/// wide spot on a smooth ramp heals to the ramp; the source found clears the spot, the picture's
/// edges and other spots and matches the spot's side of an edge; spots repaired as they are made
/// match all of them repaired at once; a long stroke takes from beside it; 内容识别 takes a blot off
/// an edge, keeps stripes and grain, is the same for a seed and repairs any size; through the app
/// a spot is made with its source (or its patches), repairs the frame at any size and through a
/// crop, moves, takes another source, goes, clears, and comes back with undo.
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

    // Repaired as they are made: one more spot, one changed, one taken away and another added, each
    // the same picture as all of them repaired from the start, only those from the change on again.
    var dots = [HealSpot]()
    for k in 0..<6 {
      let x: Double = 80 + Double(k) * 80, y: Double = 100 + Double(k % 3) * 90, down: Double = k % 3 == 2 ? -40 : 40
      let mode: HealMode = k % 2 == 0 ? .heal : .clone
      dots.append(HealSpot(mode: mode, path: [pt(x, y)], radius: 9.0 / Double(w), feather: 0.4, shift: pt(0, down)))
    }
    var grown = dots[1]
    grown.radius *= 1.5
    let steps = [Array(dots[0..<4]), Array(dots[0..<5]), [dots[0], grown, dots[2], dots[3], dots[4]], [dots[0], grown, dots[3], dots[4], dots[5]]]
    func pixels(_ i: CGImage) -> [UInt16] { DustPixels.rgba16(i, x: 0, y: 0, width: i.width, height: i.height)! }
    HealProgress.shared.clear()
    var alike = true, again = [Int]()
    for spots in steps {
      let kept = HealFill.apply(spots, to: plain, rect: .full, keeping: "heal-test")
      again.append(HealProgress.shared.lastRepaired)
      alike = alike && pixels(kept) == pixels(HealFill.apply(spots, to: plain, rect: .full))
    }
    HealProgress.shared.clear()
    try check(alike && again == [4, 1, 4, 3],
      "spots repaired as they are made come out as all of them repaired at once, only those from the change on again (\(again))")

    // A long stroke is mended from straight beside it: on film whose density curves both ways (a
    // bowl), the nearer the source the better it matches, and straight across is the nearest.
    func film(_ d: (Int, Int) -> Double) -> CGImage {
      var px = [UInt16](repeating: 0, count: w * h * 3)
      for y in 0..<h {
        for x in 0..<w {
          let g = gauss() * 0.008, v = d(x, y)
          for c in 0..<3 { px[(y * w + x) * 3 + c] = UInt16(max(1, min(65535, (65535 * pow(10, -(base[c] + v + g))).rounded()))) }
        }
      }
      return CGImage(
        width: w, height: h, bitsPerComponent: 16, bitsPerPixel: 48, bytesPerRow: w * 6,
        space: CGColorSpace(name: CGColorSpace.linearSRGB)!,
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue | CGBitmapInfo.byteOrder16Little.rawValue),
        provider: CGDataProvider(data: px.withUnsafeBufferPointer { Data(buffer: $0) } as CFData)!, decode: nil,
        shouldInterpolate: false, intent: .defaultIntent)!
    }
    let bowl = film { x, y in 0.4 * (Double((x - 300) * (x - 300) + (y - 200) * (y - 200))) / 90000 }
    let wire = HealSpot(mode: .heal, path: [pt(150, 150), pt(300, 236.6), pt(450, 323.2)], radius: 6.0 / Double(w), shift: .zero)
    let beside = HealFill.findShift(for: wire, in: bowl, rect: .full)
    let bx = beside.map { Double($0.x) * Double(w) } ?? 0, by = beside.map { Double($0.y) * Double(h) } ?? 0
    // The stroke runs at 30°: across it is 120° or −60°.
    let turn = abs(remainder(atan2(by, bx) * 180 / .pi - 120, 180))
    try check(beside != nil && hypot(bx, by) < 40 && turn < 15,
      String(format: "a long stroke takes its source from straight beside it (%+.0f, %+.0f px)", bx, by))

    // 内容识别: a dense blot across the edge between pale film and dense comes out as both, each on
    // its own side, the edge kept sharp through it; on striped film the stripes and the grain go on
    // through it (not smoothed); the same seed lays it the same, another another way; and its
    // patches, kept, repair a picture of half the size too.
    func blotted(_ d: @escaping (Int, Int) -> Double, at centre: (x: Int, y: Int), radius: Double) -> CGImage {
      film { x, y in d(x, y) + (hypot(Double(x - centre.x), Double(y - centre.y)) <= radius ? 0.7 : 0) }
    }
    let halves: (Int, Int) -> Double = { x, _ in x < 300 ? 0.3 : 1.1 }
    let blot = blotted(halves, at: (300, 200), radius: 20)
    let removal = HealSpot(mode: .remove, path: [pt(300, 200)], radius: 27.0 / Double(w), feather: 0.2, shift: .zero)
    let started2 = Date()
    let blotField = HealSynth.field(for: removal, in: HealBuffer(blot)!, rect: .full)
    let tookField = Date().timeIntervalSince(started2)
    var laid = removal
    laid.field = blotField
    let blotOut = densities(HealFill.apply([laid], to: blot, rect: .full))
    func meanIn(_ d: [Double], _ x0: Int, _ x1: Int) -> Double {
      var sum = 0.0, n = 0.0
      for y in 185..<215 { for x in x0..<x1 { sum += d[y * w + x]; n += 1 } }
      return sum / n
    }
    let paleSide = meanIn(blotOut[1], 286, 296), denseSide = meanIn(blotOut[1], 304, 314)
    try check(blotField != nil && abs(paleSide - (base[1] + 0.3)) < 0.06 && abs(denseSide - (base[1] + 1.1)) < 0.06,
      String(format: "内容识别 takes a blot off an edge, each side as its own film (%.2f and %.2f D over the base, 0.30 and 1.10 wanted; %.0f ms)",
        paleSide - base[1], denseSide - base[1], tookField * 1000))
    let stripes: (Int, Int) -> Double = { x, _ in 0.6 + 0.2 * sin(2 * .pi * Double(x) / 24) }
    let striped = blotted(stripes, at: (300, 200), radius: 18)
    var stripeSpot = HealSpot(mode: .remove, path: [pt(300, 200)], radius: 24.0 / Double(w), feather: 0.2, shift: .zero)
    stripeSpot.field = HealSynth.field(for: stripeSpot, in: HealBuffer(striped)!, rect: .full)
    let stripeOut = densities(HealFill.apply([stripeSpot], to: striped, rect: .full))
    var inner = [Int]()
    for y in 186..<214 { for x in 286..<314 where hypot(Double(x - 300), Double(y - 200)) < 14 { inner.append(y * w + x) } }
    let pattern = inner.map { stripes($0 % w, 0) }, got = inner.map { stripeOut[1][$0] - base[1] }
    func correlation(_ a: [Double], _ b: [Double]) -> Double {
      let ma = a.reduce(0, +) / Double(a.count), mb = b.reduce(0, +) / Double(b.count)
      var ab = 0.0, aa = 0.0, bb = 0.0
      for i in a.indices { ab += (a[i] - ma) * (b[i] - mb); aa += (a[i] - ma) * (a[i] - ma); bb += (b[i] - mb) * (b[i] - mb) }
      return ab / max(1e-12, sqrt(aa * bb))
    }
    let match = correlation(pattern, got)
    let residual = spread(zip(got, pattern).map { $0 - $1 })
    // The film's grain: 0.008 times a sum of four uniforms less two, σ 0.008 / √3.
    let grainSigma = 0.008 / sqrt(3)
    try check(stripeSpot.field != nil && match > 0.85 && residual > 0.5 * grainSigma && residual < 3 * grainSigma,
      String(format: "and on striped film the stripes go on through it (correlation %.2f) with the film's grain (%.4f against %.4f)", match, residual, grainSigma))
    var sameSeed = stripeSpot, otherSeed = stripeSpot
    sameSeed.field = HealSynth.field(for: stripeSpot, in: HealBuffer(striped)!, rect: .full, seed: 0)
    otherSeed.field = HealSynth.field(for: stripeSpot, in: HealBuffer(striped)!, rect: .full, seed: 1)
    try check(sameSeed.field == stripeSpot.field && otherSeed.field != nil && otherSeed.field != stripeSpot.field && [sameSeed].signature != [otherSeed].signature,
      "the same seed lays it the same; another (刷新) another way")
    let smaller = ImagePipeline.shared.scaled(blot, maxDimension: w / 2)
    let halfOut = densities(HealFill.apply([laid], to: smaller, rect: .full))
    var halfSum = 0.0, halfN = 0.0
    for y in 95..<105 { for x in 140..<160 { halfSum += abs(halfOut[1][y * smaller.width + x] - base[1] - halves(x * 2, 0)); halfN += 1 } }
    try check(halfSum / halfN < 0.1, String(format: "its patches kept repair a picture half the size too (%.3f D off)", halfSum / halfN))
    // A sample area (⌘-dragged) on the dense side: every patch from inside it.
    var limited = removal
    limited.sampleArea = CGRect(x: 340.0 / Double(w), y: 140.0 / Double(h), width: 90.0 / Double(w), height: 120.0 / Double(h))
    limited.field = HealSynth.field(for: limited, in: HealBuffer(blot)!, rect: .full)
    var outsideArea = 0, inArea = 0
    if let f = limited.field, let o = f.unpacked() {
      for y in 0..<f.height {
        for x in 0..<f.width {
          let j = (y * f.width + x) * 2
          guard o[j] != HealField.none else { continue }
          let px = Double(x) + f.left * f.scaleX + Double(o[j]), py = Double(y) + f.top * f.scaleY + Double(o[j + 1])
          if px < 337 || px > 433 || py < 137 || py > 263 { outsideArea += 1 } else { inArea += 1 }
        }
      }
    }
    try check(inArea > 0 && outsideArea == 0 && [limited].signature != [laid].signature,
      "with a sample area, 内容识别 takes every patch from inside it (\(inArea) in, \(outsideArea) out)")
    let codedField = try JSONDecoder().decode(HealSpot.self, from: JSONEncoder().encode(laid))
    try check(codedField == laid && codedField.field?.unpacked() == blotField?.unpacked(), "its patches are kept in the project as found")

    // 显示斑点: on a grainy grey print, halfway shows the dark specks and little of the grain.
    let vw = 400, vh = 300
    var printed = [UInt8](repeating: 0, count: vw * vh * 4)
    let specks = [(60, 50), (200, 150), (330, 240)]
    for y in 0..<vh {
      for x in 0..<vw {
        var v = 0.5 + 0.012 * gauss()
        if specks.contains(where: { hypot(Double(x - $0.0), Double(y - $0.1)) <= 2 }) { v -= 0.25 }
        for c in 0..<3 { printed[(y * vw + x) * 4 + c] = UInt8(max(0, min(255, v * 255))) }
        printed[(y * vw + x) * 4 + 3] = 255
      }
    }
    let printContext = CGContext(data: &printed, width: vw, height: vh, bitsPerComponent: 8, bytesPerRow: vw * 4,
      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let shownSpots = HealVisual.spots(printContext.makeImage()!, level: 0.5)
    let marked: [UInt16] = shownSpots.flatMap { DustPixels.rgba16($0, x: 0, y: 0, width: vw, height: vh) } ?? []
    var white = 0
    for i in 0..<(marked.count / 4) where marked[i * 4] > 32768 { white += 1 }
    var onSpecks = !marked.isEmpty
    for (x, y) in specks where marked.isEmpty || marked[(y * vw + x) * 4] <= 32768 { onSpecks = false }
    let whiteShare: Double = Double(white) / Double(vw * vh)
    try check(onSpecks && whiteShare < 0.03,
      String(format: "显示斑点 halfway shows the specks and little of the grain (%.1f%% white)", 100 * whiteShare))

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
    try check(model.healBrush.mode == .remove, "修复 starts as 内容识别, as Lightroom's Remove tool does")
    model.healBrush.mode = .heal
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
    model.setHealBrush { $0.opacity = 1 }
    // 内容识别 through the app: made with its patches and no source; / lays it another way; moved,
    // its patches are found again; made 修复, it takes a source, and 内容识别 again, patches.
    model.setHealBrush { $0.mode = .remove }
    let asRemoval = model.frames[0].heals?.first
    try check(asRemoval?.mode == .remove && asRemoval?.field != nil && asRemoval?.shift == .zero, "a spot made 内容识别 takes patches in place of its source")
    model.healSelected = nil
    model.addHeal(path: [pt(500, 300)])
    let removed = model.frames[0].heals?.last
    try check(model.frames[0].heals?.count == 2 && removed?.mode == .remove && removed?.field != nil && removed?.shift == .zero,
      "内容识别 makes a spot with its patches and no source")
    if let removed {
      // ⌘-dragged: its sample area set, its patches found again; ⌘-clicked: cleared.
      model.healSelected = removed.id
      let area = CGRect(x: 0.6, y: 0.5, width: 0.2, height: 0.3)
      model.setHealSample(area)
      let sampled = model.frames[0].heals?.last
      try check(sampled?.sampleArea == area && sampled?.field != nil && sampled?.field != removed.field, "a sample area set finds the spot's patches again from there")
      model.setHealSample(nil)
      try check(model.frames[0].heals?.last?.sampleArea == nil, "and cleared, from anywhere round it again")
      model.newHealSource(removed.id)
      let refreshed = model.frames[0].heals?.last
      try check(refreshed?.seed == 1 && refreshed?.field != nil && refreshed?.field != removed.field, "/ lays a 内容识别 spot another way")
      var moved = refreshed!
      moved.path = [pt(480, 280)]
      model.replaceHeal(moved, name: "移动修复", key: "test-move-removal")
      let after = model.frames[0].heals?.last
      try check(after?.path == moved.path && after?.field != nil && after?.field != refreshed?.field && after?.shift == .zero,
        "moved, its patches are found again where it is")
      model.healSelected = removed.id
      model.setHealBrush { $0.mode = .heal }
      let healedNow = model.frames[0].heals?.last
      try check(healedNow?.mode == .heal && healedNow?.shift != .zero && healedNow?.field == nil, "made 修复 again, it takes a source")
    }
    try check(scratchLeft(try model.source(for: model.frames[0], maxDimension: w)) < 0.06, "the frame is read with all of them repaired")

    // 同步修复: the spots given to another frame of its own file, where they are on it, each with
    // its own source; synced again, they replace those synced before; the other frame's own stay.
    let file2 = roll.appendingPathComponent("EPS00002.tif")
    let destination2 = CGImageDestinationCreateWithURL(file2 as CFURL, UTType.tiff.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination2, negative(), nil)
    guard CGImageDestinationFinalize(destination2) else { throw DeskError.message("FAIL: second test file written") }
    var second = FilmFrame(name: "02", rect: .full, format: "135")
    second.sourcePath = file2.path
    second.sourceBits = 16
    second.adjustments.inputGamma = 1
    second.heals = [HealSpot(mode: .heal, path: [pt(60, 60)], radius: 6.0 / Double(w), shift: pt(0, 30))]
    model.frames.append(second)
    func syncAndWait() {
      model.syncHeals(to: [second.id])
      let end = Date().addingTimeInterval(60)
      while model.healSync != nil && Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
    }
    let mine = model.frames[0].heals ?? []
    syncAndWait()
    let given = model.frames[1].heals ?? []
    let copies = given.filter { $0.copiedFrom != nil }
    try check(given.count == mine.count + 1 && copies.count == mine.count
      && zip(copies, mine).allSatisfy { $0.path == $1.path && $0.copiedFrom == $1.id && ($0.mode == .remove ? $0.field != nil : $0.shift != .zero) },
      "同步修复 gives the frame's spots to another where they are on its file, each with its own source, its own spot kept")
    syncAndWait()
    try check(model.frames[1].heals?.count == mine.count + 1, "synced again, they replace those synced before")
    try check(scratchLeft(try model.source(for: model.frames[1], maxDimension: w)) < 0.06, "and the other frame's scratch is painted out too")
    undo.undo()
    undo.undo()
    try check(model.frames[1].heals?.count == 1, "undo takes the sync back")

    // Over MCP: a spot added (内容识别 by default), listed, given another way, deleted, all cleared.
    let spotsBefore = model.frames[0].heals?.count ?? 0
    let added = MCPTools.call("heal_add", ["points": [[0.85, 0.2]], "size": 0.03], model: model)
    let listed = MCPTools.call("heal_list", [:], model: model)
    let listedText = listed.content.first?["text"] as? String ?? ""
    try check(!added.isError && model.frames[0].heals?.count == spotsBefore + 1 && model.frames[0].heals?.last?.mode == .remove
      && listedText.contains("\"count\" : \(spotsBefore + 1)") && model.healBrush.mode == .heal,
      "heal_add over MCP paints a spot out (内容识别), heal_list lists it, and the user's brush is left as it was")
    let refreshedOver = MCPTools.call("heal_refresh", ["index": spotsBefore + 1], model: model)
    try check(!refreshedOver.isError && model.frames[0].heals?.last?.seed == 1, "heal_refresh lays it another way")
    let deletedOne = MCPTools.call("heal_delete", ["index": spotsBefore + 1], model: model)
    let wrong = MCPTools.call("heal_delete", ["index": 99], model: model)
    try check(!deletedOne.isError && model.frames[0].heals?.count == spotsBefore && wrong.isError, "heal_delete takes one away, and says when there is none")
    _ = MCPTools.call("heal_delete", ["all": true], model: model)
    try check(model.frames[0].heals == nil, "and all of them with all")
  }
}
