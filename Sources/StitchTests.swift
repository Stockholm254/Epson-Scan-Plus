import AppKit
import Foundation
import SwiftUI

/// 接片 without a camera: tiles cut from a known scene as a copy stand would shoot them (the film
/// moved by fractions of a pixel, turned a little, seen through a lens with some barrel, the copy
/// light's crosstalk mixed in and its fall-off over them, its level flickering between shots, the
/// sensor's noise) are found against each other to a few hundredths of a pixel and put together
/// into the scene as it is; in a roll the frames chosen become one, which ⌘Z takes back.
enum StitchTests {
  /// A scene with detail everywhere and nothing that repeats: soft blobs of colour over a slow
  /// wash, linear light from 0 to 1.
  struct Scene {
    var blobs: [(x: Double, y: Double, r2: Double, a: SIMD3<Double>)] = []
    var cells: [[Int]] = []
    let cell = 40.0, columns: Int, rows: Int
    init(width: Double, height: Double, seed: UInt64 = 7) {
      var state = seed
      func next() -> Double {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Double(state >> 11) / Double(1 << 53)
      }
      columns = Int(width / cell) + 4
      rows = Int(height / cell) + 4
      cells = Array(repeating: [], count: columns * rows)
      let count = Int(width * height / 700)
      for _ in 0..<count {
        let x = next() * (width + 80) - 40, y = next() * (height + 80) - 40, r = 3 + 22 * next() * next()
        let a = SIMD3(next() - 0.5, next() - 0.5, next() - 0.5) * 0.3
        blobs.append((x, y, r * r, a))
        let reach = 3 * r
        for cy in max(0, Int((y - reach + 80) / cell))...min(rows - 1, Int((y + reach + 80) / cell)) {
          for cx in max(0, Int((x - reach + 80) / cell))...min(columns - 1, Int((x + reach + 80) / cell)) { cells[cy * columns + cx].append(blobs.count - 1) }
        }
      }
    }
    func value(_ x: Double, _ y: Double) -> SIMD3<Double> {
      var v = SIMD3<Double>(0.42, 0.38, 0.33) + 0.06 * SIMD3(sin(x / 37 + 1), sin(y / 29 + 2), sin((x + y) / 41))
      let cx = min(max(Int((x + 80) / cell), 0), columns - 1), cy = min(max(Int((y + 80) / cell), 0), rows - 1)
      for k in cells[cy * columns + cx] {
        let b = blobs[k], d2 = (x - b.x) * (x - b.x) + (y - b.y) * (y - b.y)
        if d2 < 9 * b.r2 { v += b.a * exp(-d2 / b.r2) }
      }
      return SIMD3(min(max(v.x, 0.03), 0.9), min(max(v.y, 0.03), 0.9), min(max(v.z, 0.03), 0.9))
    }
  }

  /// How a tile was shot: where the film lay (its point u, straightened through the lens, shows
  /// the scene at R(angle)·u + offset), the lens, the light's level, crosstalk and fall-off, and
  /// the sensor's noise.
  struct Shot {
    var offset: (Double, Double)
    var angle = 0.0
    var lens = 0.0
    var gain = 1.0
    var crosstalk: Crosstalk? = nil
    var flat: FlatField? = nil
    var noise = 0.0
    var seed: UInt64 = 1
    /// Film that did not lie flat: its rows moved along by this much at the top and bottom edges,
    /// less towards the middle, none there.
    var bow = 0.0
  }

  static func tile(_ scene: Scene, _ shot: Shot, width w: Int, height h: Int) -> Stitch.Pixels {
    let p = Stitch.Pixels(width: w, height: h)
    let lens = Stitch.Lens(k: shot.lens, width: w, height: h), place = Stitch.Rigid(angle: shot.angle, x: shot.offset.0, y: shot.offset.1)
    let m = shot.crosstalk?.m
    DispatchQueue.concurrentPerform(iterations: h) { j in
      var state = shot.seed &* 0x9E3779B97F4A7C15 &+ UInt64(j) &* 0xBF58476D1CE4E5B9
      func uniform() -> Double {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return (Double(state >> 11) + 0.5) / Double(1 << 53)
      }
      for i in 0..<w {
        var at = place.apply(lens.straight(Double(i), Double(j)))
        let t = 2 * Double(j) / Double(h - 1) - 1
        at.0 += shot.bow * t * t
        var v = scene.value(at.0, at.1) * shot.gain
        if let flat = shot.flat {
          let f = flat.value(at: CGPoint(x: (Double(i) + 0.5) / Double(w), y: (Double(j) + 0.5) / Double(h)))
          v *= SIMD3(f.r, f.g, f.b)
        }
        if let m { v = SIMD3(m[0] * v.x + m[1] * v.y + m[2] * v.z, m[3] * v.x + m[4] * v.y + m[5] * v.z, m[6] * v.x + m[7] * v.y + m[8] * v.z) }
        for c in 0..<3 {
          var value = v[c]
          if shot.noise > 0 { value += shot.noise * (-2 * log(uniform())).squareRoot() * cos(2 * .pi * uniform()) }
          p.data[(j * w + i) * 3 + c] = UInt16(min(max(value * 65535, 0), 65535).rounded())
        }
      }
    }
    return p
  }

  /// A copy light falling off towards the bottom right, each light its own way, on a coarse grid.
  static func falloff() -> FlatField {
    let w = 12, h = 8
    var values = [Float]()
    for j in 0..<h { for i in 0..<w {
      let x = (Double(i) + 0.5) / Double(w), y = (Double(j) + 0.5) / Double(h)
      for c in 0..<3 { values.append(Float(1 - (0.18 + 0.05 * Double(c)) * x * x - 0.22 * y * y - 0.04 * x * y)) }
    } }
    return FlatField(width: w, height: h, values: values)
  }

  static func run(folder: URL) throws {
    _ = NSApplication.shared
    func check(_ value: Bool, _ label: String) throws {
      guard value else { throw DeskError.message("FAIL: " + label) }; print("PASS: " + label)
    }
    func settle(_ seconds: Double = 0.05) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }
    let root = folder.appendingPathComponent("stitch", isDirectory: true)
    try? FileManager.default.removeItem(at: root)
    let decoded = root.appendingPathComponent("Decoded", isDirectory: true)
    try FileManager.default.createDirectory(at: decoded, withIntermediateDirectories: true)
    let w = 480, h = 320
    let scene = Scene(width: 1300, height: 720)
    let pipe = ImagePipeline.shared

    // The light taken out as a frame's own reading takes it out: the crosstalk, then a fall-off
    // that is not the same upside down, to within a few levels of 16 bits.
    let light = falloff()
    let small = tile(scene, Shot(offset: (0, 0), crosstalk: .measured, flat: light), width: 96, height: 64)
    let viaPipe = withExtendedLifetime(small) { () -> Stitch.Pixels? in
      guard let image = small.image else { return nil }
      return Stitch.pixels(pipe.corrected(image, crosstalk: .measured, flat: light))
    }
    let mine = tile(scene, Shot(offset: (0, 0), crosstalk: .measured, flat: light), width: 96, height: 64)
    Stitch.takeOutLight(mine, crosstalk: .measured, flat: light, full: (96, 64), remix: false)
    var apart = 0
    if let viaPipe { for k in 0..<(96 * 64 * 3) { apart = max(apart, abs(Int(viaPipe.data[k]) - Int(mine.data[k]))) } }
    try check(viaPipe != nil && apart <= 100,
      "a tile's crosstalk and fall-off come out as the frame's own reading takes them out (\(apart) levels of 16 bits apart at most)")

    // Found to a few hundredths of a pixel: moved along by a fraction, drifted across, the second
    // brighter, with the sensor's noise.
    let a = tile(scene, Shot(offset: (0, 0), noise: 0.002, seed: 1), width: w, height: h)
    let b = tile(scene, Shot(offset: (300.4, 1.3), gain: 1.02, noise: 0.002, seed: 2), width: w, height: h)
    let ga = Stitch.greens(a), gb = Stitch.greens(b)
    let found = Stitch.align(ga, gb, lens: 0)
    try check(found.map { abs($0.rigid.x - 300.4) < 0.05 && abs($0.rigid.y - 1.3) < 0.05 && abs($0.rigid.angle) < 2e-4 } == true,
      String(format: "two tiles overlapping by a third are found to a few hundredths of a pixel: (%.3f, %.3f) for (300.4, 1.3)", found?.rigid.x ?? -1, found?.rigid.y ?? -1))
    // The other way along, and across the picture's short side.
    let back = Stitch.align(gb, ga, lens: 0)
    try check(back.map { abs($0.rigid.x + 300.4) < 0.05 && abs($0.rigid.y + 1.3) < 0.05 } == true,
      "the film moved the other way is found as well")
    let up = tile(scene, Shot(offset: (40.25, 0), noise: 0.002, seed: 3), width: h, height: w)
    let down = tile(scene, Shot(offset: (39.5, 190.75), noise: 0.002, seed: 4), width: h, height: w)
    let across = Stitch.align(Stitch.greens(up), Stitch.greens(down), lens: 0)
    try check(across.map { abs($0.rigid.x + 0.75) < 0.05 && abs($0.rigid.y - 190.75) < 0.05 } == true,
      String(format: "and along the short side of the picture: (%.3f, %.3f) for (−0.75, 190.75)", across?.rigid.x ?? -1, across?.rigid.y ?? -1))

    // The film turned a little between shots.
    let turned = tile(scene, Shot(offset: (300.4, 1.3), angle: 0.2 * .pi / 180, noise: 0.002, seed: 5), width: w, height: h)
    let turn = Stitch.align(ga, Stitch.greens(turned), lens: 0)
    try check(turn.map { abs($0.rigid.angle * 180 / .pi - 0.2) < 0.003 && abs($0.rigid.x - 300.4) < 0.08 && abs($0.rigid.y - 1.3) < 0.08 } == true,
      String(format: "a tile turned 0.2° is found turned %.4f°", (turn?.rigid.angle ?? 0) * 180 / .pi))

    // A lens with some barrel: seen from both sides of the picture where the tiles overlap.
    let bentA = tile(scene, Shot(offset: (0, 0), lens: -0.02, noise: 0.002, seed: 6), width: w, height: h)
    let bentB = tile(scene, Shot(offset: (300.4, 1.3), lens: -0.02, noise: 0.002, seed: 7), width: w, height: h)
    let bent = Stitch.align(Stitch.greens(bentA), Stitch.greens(bentB), lens: nil)
    try check(bent.map { abs($0.lens + 0.02) < 0.003 && abs($0.rigid.x - 300.4) < 0.08 && abs($0.rigid.y - 1.3) < 0.08 } == true,
      String(format: "the lens's barrel is measured where the tiles overlap: k %.4f for −0.02 (%.1f pixels at the corners)", bent?.lens ?? 0, 0.02 * 288))
    let straight = Stitch.align(ga, gb, lens: nil)
    try check(straight.map { abs($0.lens) * 288 < 0.3 } == true, "a lens without one is measured as none")

    // A thin overlap that looks alike only at a glance (roll 1153's 10 and 11): the left tenth of
    // one and the right tenth of the other carry the same coarse pattern (a value to each 3×3
    // block) under opposite fine grains, which cancel when shrunk, so the coarse search puts that
    // tenth first; fitted in detail it does not hold, and the true place, a third along on a fine
    // grain, is kept.
    func grain(_ x: Int, _ y: Int, _ seed: UInt64) -> Float {
      var z = (UInt64(bitPattern: Int64(x)) &* 0x9E3779B97F4A7C15) ^ (UInt64(bitPattern: Int64(y)) &* 0xBF58476D1CE4E5B9) ^ seed
      z = (z ^ (z >> 31)) &* 0x94D049BB133111EB
      z ^= z >> 29
      return Float((Double(z >> 11) + 0.5) / Double(1 << 53))
    }
    func gauss(_ x: Int, _ y: Int, _ seed: UInt64) -> Float {
      Float((-2 * log(Double(grain(x, y, seed)))).squareRoot() * cos(2 * .pi * Double(grain(x, y, seed &+ 77))))
    }
    func lookalike(shift: Int, band: ClosedRange<Int>, sign: Float, seed: UInt64) -> Stitch.Plane {
      var v = [Float](repeating: 0, count: w * h)
      let c: [Float] = [1, 1, -2]
      for j in 0..<h { for i in 0..<w {
        var value = 2 * grain(i + shift, j, 3) - 1
        if band.contains(i) {
          value = 1.5 * gauss((i - band.lowerBound) / 3, j / 3, 5) + sign * 2 * c[i % 3] * c[j % 3]
        }
        v[j * w + i] = value + 0.19 * gauss(i, j, seed)
      } }
      return Stitch.Plane(width: w, height: h, v: v)
    }
    let thinA = lookalike(shift: 0, band: 0...47, sign: 1, seed: 21), thinB = lookalike(shift: 300, band: 432...479, sign: -1, seed: 22)
    let places = Stitch.coarse(Stitch.detail(Stitch.shrink(thinA, 3), radius: 3), Stitch.detail(Stitch.shrink(thinB, 3), radius: 3))
    let thinFound = Stitch.align(thinA, thinB, lens: 0)
    let placesSaid = places.map { "(\($0.dx), \($0.dy)) \(String(format: "%.3f", $0.r))" }.joined(separator: ", ")
    try check(places.first?.dx == -144 && places.contains { $0.dx == 100 && $0.dy == 0 }
      && thinFound.map { abs($0.rigid.x - 300) < 0.05 && abs($0.rigid.y) < 0.05 && $0.overlap > 0.2 } == true,
      String(format: "a thin overlap that agrees best when shrunk but not in detail loses to the true place: (%.2f, %.2f) for (300, 0), %.0f%% of it fitted; coarse places %@", thinFound?.rigid.x ?? -1, thinFound?.rigid.y ?? -1, (thinFound?.overlap ?? 0) * 100, placesSaid))

    // Three tiles in files, under the copy light, the third shot brighter: put together pixel for
    // pixel into the scene as it is, the light taken out and the levels one, read through the
    // crosstalk alone.
    func write(_ p: Stitch.Pixels, _ name: String) throws -> URL {
      let url = decoded.appendingPathComponent(name)
      try withExtendedLifetime(p) { try pipe.saveTIFF(p.image!, to: url, dpi: 300) }
      return url
    }
    let offsets: [(Double, Double)] = [(0, 0), (300, 2), (601, -1)]
    var tiles = [Stitch.Tile]()
    for (k, o) in offsets.enumerated() {
      let p = tile(scene, Shot(offset: o, gain: k == 2 ? 1.015 : 1, crosstalk: .measured, flat: light, noise: 0.0005, seed: UInt64(10 + k)), width: w, height: h)
      tiles.append(Stitch.Tile(url: try write(p, "T\(k + 1).tif"), crosstalk: .measured, flat: light, area: nil))
    }
    let out = decoded.appendingPathComponent("Stitch-001.tif")
    var said = [String]()
    let report = try Stitch.run(tiles, to: out) { said.append($0) }
    let stitched = try Stitch.pixels(pipe.loadDecoded(out))
    try check(report.width == 1081 && report.height == 317 && !report.resampled && report.alongX && stitched?.width == 1081
      && said.contains { $0.contains("放第 3 / 3 张") } && AppModel.readFromSensor(out.path),
      "three tiles a row long come out as one picture as wide as the row, as high as all three cover, pixel for pixel: \(report.width)×\(report.height)")
    func error(_ p: Stitch.Pixels?, origin: (x: Double, y: Double)) -> (mean: Double, worst: Double) {
      guard let p else { return (1, 1) }
      let u = Crosstalk.measured.inverse
      var sum = 0.0, worst = 0.0, n = 0
      for y in stride(from: 2, to: p.height - 2, by: 2) { for x in stride(from: 2, to: p.width - 2, by: 2) {
        let s = (0..<3).map { Double(p.at(x, y, $0)) / 65535 }
        let read = (0..<3).map { c in u[3 * c] * s[0] + u[3 * c + 1] * s[1] + u[3 * c + 2] * s[2] }
        let want = scene.value(origin.x + Double(x), origin.y + Double(y))
        for c in 0..<3 { let e = abs(read[c] - want[c]); sum += e; worst = max(worst, e); n += 1 }
      } }
      return (sum / Double(max(1, n)), worst)
    }
    let flatErr = error(stitched, origin: report.origin)
    try check(flatErr.mean < 0.0015 && flatErr.worst < 0.008 && abs(Double(report.gains[2][1]) - 1 / 1.015) < 0.002,
      String(format: "read through the crosstalk, it is the scene with the light's fall-off and flicker gone: off by %.4f on average, %.4f at most; the third tile's level %.4f", flatErr.mean, flatErr.worst, report.gains[2][1]))

    // The film turned on the second shot: resampled onto the first's grid.
    var turnedTiles = [Stitch.Tile]()
    for (k, o) in [(0.0, 0.0), (300.4, 1.3)].enumerated() {
      let p = tile(scene, Shot(offset: o, angle: k == 1 ? 0.25 * .pi / 180 : 0, noise: 0.0005, seed: UInt64(20 + k)), width: w, height: h)
      turnedTiles.append(Stitch.Tile(url: try write(p, "R\(k + 1).tif"), crosstalk: nil, flat: nil, area: nil))
    }
    let turnedOut = decoded.appendingPathComponent("Stitch-002.tif")
    let turnedReport = try Stitch.run(turnedTiles, to: turnedOut)
    let turnedPicture = try Stitch.pixels(pipe.loadDecoded(turnedOut))
    func plain(_ p: Stitch.Pixels?, origin: (x: Double, y: Double)) -> (mean: Double, worst: Double) {
      guard let p else { return (1, 1) }
      var sum = 0.0, worst = 0.0, n = 0
      for y in stride(from: 2, to: p.height - 2, by: 2) { for x in stride(from: 2, to: p.width - 2, by: 2) {
        let want = scene.value(origin.x + Double(x), origin.y + Double(y))
        for c in 0..<3 { let e = abs(Double(p.at(x, y, c)) / 65535 - want[c]); sum += e; worst = max(worst, e); n += 1 }
      } }
      return (sum / Double(max(1, n)), worst)
    }
    let turnedErr = plain(turnedPicture, origin: turnedReport.origin)
    try check(turnedReport.resampled && abs(turnedReport.largestTurn - 0.25) < 0.005 && turnedErr.mean < 0.002 && turnedErr.worst < 0.03,
      String(format: "a tile turned 0.25° is turned back onto the first's grid: %.3f°, off by %.4f on average, %.4f at most", turnedReport.largestTurn, turnedErr.mean, turnedErr.worst))

    // The second tile's film bowed, its top and bottom edges 2 pixels along from its middle: no
    // one place fits it all along the seam, so the seam itself is measured and the second tile
    // moved onto the first there, fading out past it.
    var bowedTiles = [Stitch.Tile]()
    for (k, o) in [(0.0, 0.0), (300.4, 1.3)].enumerated() {
      let p = tile(scene, Shot(offset: o, noise: 0.0005, seed: UInt64(40 + k), bow: k == 1 ? 2 : 0), width: w, height: h)
      bowedTiles.append(Stitch.Tile(url: try write(p, "B\(k + 1).tif"), crosstalk: nil, flat: nil, area: nil))
    }
    let bowedOut = decoded.appendingPathComponent("Stitch-004.tif")
    let bowedReport = try Stitch.run(bowedTiles, to: bowedOut)
    let bowedPicture = try Stitch.pixels(pipe.loadDecoded(bowedOut))
    // Over the band where the two are blended: the first tile as it was put down (its film flat, the
    // lens as measured: some of the bow, which the second tile alone has, reads as barrel too).
    let firstLens = Stitch.Lens(k: bowedReport.lens, width: w, height: h)
    let start = bowedReport.placed[1].x - bowedReport.origin.x, end = Double(w - 1) - bowedReport.origin.x
    let bandLo = Int((start + end) / 2 - (end - start) / 4), bandHi = Int((start + end) / 2 + (end - start) / 4)
    var bandSum = 0.0, bandWorst = 0.0, bandN = 0
    if let p = bowedPicture {
      for y in 2..<(p.height - 2) { for x in bandLo...bandHi {
        let q = firstLens.bent(bowedReport.origin.x + Double(x), bowedReport.origin.y + Double(y)), want = scene.value(q.0, q.1)
        for c in 0..<3 { let e = abs(Double(p.at(x, y, c)) / 65535 - want[c]); bandSum += e; bandWorst = max(bandWorst, e); bandN += 1 }
      } }
    }
    let bandMean = bandSum / Double(max(1, bandN))
    try check((bowedReport.seams.first ?? 0) > 0.5 && bowedReport.resampled && bandMean < 0.0012 && bandWorst < 0.012,
      String(format: "film that did not lie flat is put right where the tiles meet: %.2f pixels at most along the seam (lens %.4f); over it off by %.4f on average, %.4f at most", bowedReport.seams.first ?? 0, bowedReport.lens, bandMean, bandWorst))

    // Tiles that do not overlap are told, not forced together.
    let apartTile = tile(Scene(width: 600, height: 400, seed: 99), Shot(offset: (0, 0), noise: 0.002, seed: 30), width: w, height: h)
    let lonely = [turnedTiles[0], Stitch.Tile(url: try write(apartTile, "X.tif"), crosstalk: nil, flat: nil, area: nil)]
    var refused = ""
    do { _ = try Stitch.run(lonely, to: decoded.appendingPathComponent("Stitch-003.tif")) } catch { refused = error.localizedDescription }
    try check(refused.contains("找不到重叠") && !FileManager.default.fileExists(atPath: decoded.appendingPathComponent("Stitch-003.tif").path),
      "two pictures of different things are not stitched, and say so: \(refused)")

    // In a roll: three copies chosen become one frame where the first was, read from the sensor
    // through the roll's crosstalk, no flat field of its own; ⌘Z brings the three back.
    let model = AppModel(libraryURL: root.appendingPathComponent("library"), preferences: Preferences())
    let edits = UndoManager()
    edits.groupsByEvent = false
    model.undoManager = edits
    model.preferences.removeCrosstalk = true
    try model.startCameraRoll()
    let rollDecoded = model.sessionURL!.appendingPathComponent("Decoded", isDirectory: true)
    try FileManager.default.createDirectory(at: rollDecoded, withIntermediateDirectories: true)
    for (k, t) in tiles.enumerated() {
      let url = rollDecoded.appendingPathComponent("DSC0000\(k + 1).tif")
      try FileManager.default.copyItem(at: t.url, to: url)
      model.addCapturedFrame(url, original: url, linear: true, sensor: true, pictureArea: .full)
    }
    // An odd one out: another size.
    let odd = rollDecoded.appendingPathComponent("DSC00009.tif")
    try withExtendedLifetime(small) { try pipe.saveTIFF(small.image!, to: odd, dpi: 300) }
    model.addCapturedFrame(odd, original: odd, linear: true, sensor: true, pictureArea: .full)
    for i in 0..<3 { model.frames[i].flatField = light }
    let ids = model.frames.map(\.id)
    model.selectedID = ids[0]
    model.alsoSelected = Set(ids[1...3])
    let mixed = model.stitchBlocked(model.selection)
    model.alsoSelected = Set(ids[1...2])
    let readingOf = model.frames[0].crosstalk
    try check(mixed?.contains("大小不同") == true && model.offersStitch(model.selection) && model.stitchBlocked(model.selection) == nil && readingOf != nil,
      "copies of one size can be stitched; one of another size among them is told: \(mixed ?? "-")")
    // The first time, 接片 shows the guide and waits for its key; one frame alone shows it saying why.
    model.requestStitch()
    let firstAsk = model.stitchGuide
    try check(firstAsk?.tiles == 3 && firstAsk?.problem == nil && !model.stitching,
      "the first 接片 shows the guide first, with a key to stitch the three, and does not start yet")
    let shown = NSHostingView(rootView: StitchGuideSheet(m: model, showing: firstAsk ?? StitchGuideShowing()))
    shown.layoutSubtreeIfNeeded()
    try check(shown.fittingSize.width >= 760 && shown.fittingSize.height > 300 && shown.fittingSize.height < 900,
      "the guide lays out: \(Int(shown.fittingSize.width))×\(Int(shown.fittingSize.height))")
    model.stitchFromGuide()
    let busy = model.isWorking
    for _ in 0..<600 where model.stitching { settle() }
    let made = model.frames.first
    try check(busy && !model.stitching && model.frames.count == 2 && made?.stitch?.tiles == ["DSC00001.tif", "DSC00002.tif", "DSC00003.tif"]
      && made?.sourcePath?.hasSuffix("Decoded/Stitch-001.tif") == true && made?.sensorRead == true && made?.flatField == nil && made?.flatID == nil
      && made?.crosstalk == readingOf && made?.pictureArea == .full && model.selectedID == made?.id && model.status.contains("接片完成：3 张接成 1081×317"),
      "in a roll the three chosen become one frame in their place, read through the roll's crosstalk with no flat field of its own: \(model.status)")
    try check(made.flatMap { Sharpening.copyShots($0) } == .one && made.flatMap { PhotoInfo.file(for: $0)?.lastPathComponent } == "DSC00001.tif",
      "it is sharpened as its tiles' shots are, and its camera and exposure are the first tile's")
    if let i = model.frames.firstIndex(where: { $0.stitch != nil }) { model.relight(i, crosstalk: model.frames[i].crosstalk, flatID: "any") }
    try check(model.frames.first?.flatID == nil && model.frames.first?.flatField == nil, "a flat field given to the roll passes it by")
    edits.undo()
    try check(model.frames.count == 4 && model.frames.map(\.id) == ids && FileManager.default.fileExists(atPath: rollDecoded.appendingPathComponent("DSC00002.tif").path),
      "⌘Z brings the three tiles back as they were; their files never left")
    try check(model.preferences.stitchGuideSeen && model.stitchGuide == nil, "the guide's key puts it away and it is not asked again")
    model.selectedID = ids[0]
    model.alsoSelected = []
    model.requestStitch()
    try check(model.stitchGuide?.problem?.contains("至少两张") == true && !model.stitching,
      "接片 from the menu with one frame chosen shows the guide saying why: \(model.stitchGuide?.problem ?? "-")")
    model.stitchGuide = nil
    model.alsoSelected = Set(ids[1...2])
    model.requestStitch()
    let atOnce = model.stitching && model.stitchGuide == nil
    for _ in 0..<600 where model.stitching { settle() }
    try check(atOnce && model.frames.count == 2 && model.frames.first?.sourcePath?.hasSuffix("Stitch-002.tif") == true,
      "once the guide has been gone through, 接片 stitches at once")

    // The guide's formats, up to 6×7 (the user's word, 2026-12-26): the fewest shots that leave 15%
    // shared, so 6×7 in two; 6×9 not shown, but planned in the three it takes. One shot of the
    // whole is with the camera turned the way that takes it in larger: 6×7 and 6×9 at 0.4 as 6×6.
    // With the edge print the camera takes in the film's whole 61.5 mm: further off, 42 mm a shot.
    func plan(_ take: StitchGuide.Take) -> [String] {
      StitchGuide.rows(take).map { "\($0.name) \($0.shots) \(StitchGuide.mm($0.step)) \(String(format: "%.2f", $0.gain))" }
    }
    let nine = StitchGuide.Take.allCases.map { StitchGuide.row(for: .six9, $0)! }
    try check(plan(.picture) == ["6×4.5 2 5.5 mm 1.14", "6×6 2 20 mm 1.50", "6×7 2 33.5 mm 1.50"]
      && plan(.film) == ["6×4.5 2 3.5 mm 1.08", "6×6 2 18 mm 1.43", "6×7 2 31.5 mm 1.50"]
      && StitchGuide.Take.allCases.allSatisfy { take in
        let rows = StitchGuide.rows(take)
        return rows.allSatisfy { $0.shots == 1 || ($0.overlap >= StitchGuide.leastPlanned && $0.overlap < 0.93) }
          && !rows[0].worthIt && rows[1...].allSatisfy(\.worthIt)
          && [FilmFormat.six7, .six9, .medium, .mm135, .auto].map { StitchGuide.shots(for: $0, take) } == [2, 3, 2, 2, 2]
      }
      && abs(StitchGuide.Take.picture.fieldMM - 40) < 1e-9 && abs(StitchGuide.Take.film.fieldMM - 42) < 1e-9
      && nine.map(\.step) == [24, 23] && nine.allSatisfy { $0.shots == 3 && abs($0.gain - 1.5) < 1e-9 },
      "the guide's shots, steps and detail for each format: the picture \(plan(.picture).joined(separator: ", ")); with the edge print \(plan(.film).joined(separator: ", "))")
    // A roll whose copies take in the film's edge is planned with it; the author's own 6×6 tiles,
    // 59% shared, are right so.
    let edgesBefore = model.filmEdges
    model.filmEdges = .rebate
    let withEdges = model.stitchTake
    model.filmEdges = .picture
    let without = model.stitchTake
    model.filmEdges = edgesBefore
    let six6Film = StitchGuide.row(for: .six6, .film)!.aim(shots: 2), six7Film = StitchGuide.row(for: .six7, .film)!.aim(shots: 2)
    try check(withEdges == .film && without == .picture && six6Film.good.contains(0.59) && !StitchGuide.row(for: .six6, .picture)!.aim(shots: 2).good.contains(0.59)
      && abs(six7Film.overlap - 0.25) < 1e-9 && six7Film.good.contains(0.2) && !six7Film.good.contains(0.31),
      "a roll set to 带片边 is planned with its edge print: 6×6\(six6Film.words), 6×7\(six7Film.words)")

    // 接片拍: the live view followed against the last tile under the copy light's fall-off, which
    // stays where it is as the film moves: found to within a hundredth of the frame, the film not
    // moved told apart, a film moved past it or another film not matched at all.
    func liveGrey(_ x: Double, _ y: Double, of picture: Scene = scene, seed: UInt64) -> TileMatch.Grey? {
      let p = tile(picture, Shot(offset: (x, y), flat: light, noise: 0.003, seed: seed), width: 360, height: 240)
      return withExtendedLifetime(p) { p.image.flatMap { TileMatch.grey($0) } }
    }
    let lastTile = liveGrey(200, 150, seed: 40)
    var spent = 0.0
    func follow(_ x: Double, _ y: Double, of picture: Scene = scene, seed: UInt64) -> TileOffset? {
      let start = Date()
      defer { spent += Date().timeIntervalSince(start) }
      guard let lastTile, let now = liveGrey(x, y, of: picture, seed: seed) else { return nil }
      return TileMatch.offset(lastTile, now)
    }
    let along = follow(200 + 0.62 * 360, 150 + 0.04 * 240, seed: 41)
    let downward = follow(200 - 0.03 * 360, 150 + 0.5 * 240, seed: 42)
    let unmoved = follow(200, 150, seed: 43)
    let thin = follow(200 + 0.84 * 360, 150, seed: 44)
    let thinner = follow(200 + 0.88 * 360, 150, seed: 47)
    let past = follow(200 + 0.95 * 360, 150, seed: 45)
    let otherFilm = follow(200, 150, of: Scene(width: 1300, height: 720, seed: 99), seed: 46)
    try check(along.map { abs($0.dx + 0.62) < 0.01 && abs($0.dy + 0.04) < 0.01 && $0.way == .left && abs($0.overlap - 0.38) < 0.01 } == true
      && downward.map { abs($0.dx - 0.03) < 0.01 && abs($0.dy + 0.5) < 0.01 && $0.way == .up && abs($0.across - 0.03) < 0.01 } == true
      && unmoved.map { $0.along < AppModel.tileStill } == true && thin.map { abs($0.overlap - 0.16) < 0.01 } == true
      && thinner.map { abs($0.overlap - 0.12) < 0.01 && $0.across < 0.01 } == true
      && past == nil && otherFilm == nil,
      String(format: "接片拍 follows the film in the live view: %.3f, %.3f for −0.62, −0.04; %.3f, %.3f for 0.03, −0.5; a sixth and an eighth still shared found, past it and another film not (%.0f ms a frame)",
        along?.dx ?? 9, along?.dy ?? 9, downward?.dx ?? 9, downward?.dy ?? 9, spent / 7 * 1000)
        + " " + [thin, thinner, past, otherFilm].map { $0.map { String(format: "%.3f, %.3f at %.2f", $0.dx, $0.dy, $0.score) } ?? "none" }.joined(separator: "; "))

    // What the bar says to do, for each way the film can lie against the last tile.
    let six7 = StitchGuide.row(for: .six7, .picture)!
    var shoot = TileShoot(planned: 3)
    let saidFirst = TileAdvice.of(shoot, offset: nil, lost: false, aim: six7.aim(shots: 3))
    shoot.shot = 1
    shoot.tiles = [UUID()]
    func advice(_ dx: Double, _ dy: Double, lost: Bool = false, shooting: Bool = false) -> TileAdvice {
      TileAdvice.of(shoot, offset: TileOffset(dx: dx, dy: dy, score: 0.9), lost: lost, aim: six7.aim(shots: shoot.planned), shooting: shooting)
    }
    let saidStill = advice(-0.01, 0), saidGood = advice(-0.66, 0.01), saidThin = advice(-0.85, 0), saidLost = advice(0, 0, lost: true)
    let saidCrooked = advice(-0.6, 0.15), saidBusy = advice(-0.6, 0, shooting: true), saidMore = advice(-0.3, 0)
    let saidMagnified = TileAdvice.of(shoot, offset: nil, lost: false, aim: six7.aim(shots: 3), magnified: true)
    shoot.way = .left
    shoot.shot = 2
    shoot.tiles.append(UUID())
    let saidBack = advice(0.6, 0)
    shoot.shot = 3
    shoot.tiles.append(UUID())
    let saidDone = advice(0, 0)
    try check(saidFirst.text.contains("第 1 张") && saidStill.text.contains("还没挪") && saidStill.text.contains("约 17 mm")
      && saidGood.tone == .good && saidGood.text.contains("重叠 34%") && saidGood.text.contains("第 2 张") && saidThin.tone == .warn && saidThin.text.contains("重叠 15%")
      && saidLost.tone == .bad && saidLost.text.contains("找不到第 1 张") && saidCrooked.tone == .bad && saidCrooked.text.contains("上下错开")
      && saidBusy.text.contains("先别动底片") && saidMore.text.contains("再挪一点") && saidMagnified.text.contains("回到 1×") && saidBack.tone == .bad && saidBack.text.contains("方向反了") && saidBack.text.contains("往左")
      && saidDone.tone == .good && saidDone.text.contains("3 张都拍好了"),
      "the bar says what to do: \(saidGood.text) / \(saidThin.text) / \(saidLost.text) / \(saidBack.text)")

    // 6×7 in two: a sixth shared is right, under a tenth cannot be stitched, and as much as three
    // shots share would leave the picture's end out; 6×6 in two is moved half a shot.
    shoot = TileShoot(planned: 2, shot: 1, tiles: [UUID()])
    let two = [-0.02, -0.7, -0.83, -0.89, -0.92].map { advice($0, 0) }
    let six6 = StitchGuide.row(for: .six6, .picture)!.aim(shots: 2)
    try check(two[0].text.contains("约 33.5 mm") && two[1].text.contains("另一头拍不全") && two[2].tone == .good && two[3].tone == .warn && two[3].text.contains("能接")
      && two[4].tone == .bad && two[4].text.contains("接不上") && six6.words == "一半左右" && six6.good.contains(0.5) && six6.good.contains(0.3)
      && StitchGuide.row(for: .six9, .picture)!.aim(shots: 2) == .any,
      "6×7 in two shots: \(two.map(\.text).joined(separator: " / "))")

    // In a roll: tiles come in while 接片拍 is on, each marked as the film's next; 先不接 goes on to
    // the next film, its tiles another's. One tile of the first chosen alone stands for its row; a
    // film shot full is stitched at once, waiting its turn while the first is stitched, and the
    // next film begins.
    let before = model.frames.count
    model.tileShoot = TileShoot(planned: StitchGuide.shots(for: .six7, .picture))
    func shootTiles(_ name: String, _ range: Range<Int>) throws -> [UUID] {
      for k in range {
        let url = rollDecoded.appendingPathComponent("\(name)\(k + 1).tif")
        try FileManager.default.copyItem(at: tiles[k].url, to: url)
        model.addCapturedFrame(url, original: url, linear: true, sensor: true, pictureArea: .full)
        if let i = model.frames.indices.last { model.frames[i].flatField = light }
      }
      return Array(model.frames.suffix(range.count).map(\.id))
    }
    let filmA = model.tileShoot?.group
    // One more planned than shot: the film stays open.
    model.planTiles(4)
    var rowA = try shootTiles("A", 0..<3)
    let marksA = rowA.compactMap { id in model.frames.first { $0.id == id }?.tile }
    try check(marksA.map(\.index) == [1, 2, 3] && marksA.allSatisfy { $0.group == filmA } && model.tileShoot?.tiles == rowA
      && model.tileShoot?.done == false && model.tileShoot?.shot == 3 && !model.stitching,
      "tiles shot in 接片拍 are marked as one film's, numbered in the order shot; with a fourth planned the film is not full yet")
    // The last shot again: deleted, it drops out of its film, and the one shot in its place takes its turn.
    model.remove(rowA[2])
    let pruned = model.tileShoot.map { $0.tiles == Array(rowA[0...1]) && $0.shot == 2 && !$0.done } == true
    let redo = rollDecoded.appendingPathComponent("A3b.tif")
    try FileManager.default.copyItem(at: tiles[2].url, to: redo)
    model.addCapturedFrame(redo, original: redo, linear: true, sensor: true, pictureArea: .full)
    if let i = model.frames.indices.last { model.frames[i].flatField = light }
    rowA[2] = model.frames.last?.id ?? rowA[2]
    try check(pruned && model.tileShoot?.tiles == rowA && model.tileShoot?.done == false && model.frames.last?.tile == TileMark(group: filmA!, index: 3) && !model.stitching,
      "a tile deleted to be shot again drops out of its film, and the one shot in its place takes its turn")
    let bar = NSHostingView(rootView: TileShootBar(m: model, camera: model.camera, follow: model.tileFollow).frame(width: 760))
    bar.layoutSubtreeIfNeeded()
    try check(bar.fittingSize.height > 30 && bar.fittingSize.height < 120, "接片拍's bar lays out over the controls: \(Int(bar.fittingSize.width))×\(Int(bar.fittingSize.height))")
    model.nextTileFilm()
    let filmB = model.tileShoot?.group
    model.planTiles(3)
    let firstOfB = try shootTiles("B", 0..<2)
    try check(filmB != filmA && model.tileShoot?.tiles == firstOfB && model.tileShoot?.planned == 3 && model.tileRow(model.frames[before]).map(\.id) == rowA
      && !model.stitching,
      "先不接，拍下一格: the next film's tiles are another row, the first's kept as they were")
    model.selectedID = rowA[1]
    model.alsoSelected = []
    let standsFor = model.stitchChoice.map(\.id)
    model.stitchRow(of: rowA[1])
    let firstGoing = model.stitching && model.selectionIDs == Set(rowA)
    // The third of three in: the film is full, and stitched as it comes in, after the first.
    let rowB = firstOfB + (try shootTiles("B", 2..<3))
    let queued = model.stitchesWaiting.count == 1 && model.status.contains("排在上一格后面")
    let nextFilm = model.tileShoot.map { $0.group != filmB && $0.tiles.isEmpty && $0.planned == 3 && $0.stitchedBefore == 3 } == true
    let toldNext = model.tileShoot.map { TileAdvice.of($0, offset: nil, lost: false).text } ?? ""
    for _ in 0..<1200 where model.stitching || !model.stitchesWaiting.isEmpty { settle() }
    let rowsMade = model.frames.filter { $0.stitch != nil && $0.tile == nil }.compactMap { $0.sourcePath.map { URL(fileURLWithPath: $0).lastPathComponent } }
    try check(standsFor == rowA && firstGoing && queued && nextFilm && toldNext.contains("上一格的 3 张") && model.frames.count == before + 2
      && !model.frames.contains { $0.tile != nil } && rowsMade.suffix(2) == ["Stitch-003.tif", "Stitch-004.tif"]
      && model.frames.last?.stitch?.tiles == ["B1.tif", "B2.tif", "B3.tif"],
      "one tile of a row chosen alone stands for its row; a film shot full is stitched at once, after the row being stitched, and the next film begins: \(rowsMade) / \(toldNext)")
    edits.undo()
    let returned = model.frames.suffix(3)
    try check(returned.map(\.id) == rowB && returned.compactMap(\.tile).map(\.index) == [1, 2, 3] && returned.allSatisfy { $0.tile?.group == filmB },
      "⌘Z brings a row's tiles back still marked as its film's")
    let kept = try JSONDecoder().decode(FilmFrame.self, from: JSONEncoder().encode(returned.first!))
    try check(kept.tile == returned.first?.tile, "a tile's mark is kept with the roll")
    // A row's last tile dragged before its first in the roll (roll 1153's 10 and 11): stitched in
    // the order shot all the same, the frame where the first of them now is.
    model.moveFrame(rowB[2], to: rowB[0])
    let movedAt = model.frames.firstIndex { $0.id == rowB[2] }, firstAt = model.frames.firstIndex { $0.id == rowB[0] }, framesThen = model.frames.count
    model.stitch(rowB)
    for _ in 0..<1200 where model.stitching { settle() }
    try check(movedAt.map { $0 + 1 } == firstAt && model.frames.count == framesThen - 2
      && movedAt.map { model.frames[$0].stitch?.tiles == ["B1.tif", "B2.tif", "B3.tif"] } == true,
      "a row 接片拍 shot, its last tile dragged before its first in the roll, is stitched in the order shot: \(model.status)")
    // Fewer planned with − down to those shot fills the film too.
    let fewer = try shootTiles("C", 0..<2)
    let openAtTwo = model.tileShoot?.tiles == fewer && !model.stitching
    model.planTiles(2)
    let fewerGoing = model.stitching && model.tileShoot?.tiles.isEmpty == true
    for _ in 0..<1200 where model.stitching { settle() }
    try check(openAtTwo && fewerGoing && model.frames.last?.stitch?.tiles == ["C1.tif", "C2.tif"],
      "− down to the tiles shot fills the film, and it is stitched at once")
    model.endTileShoot()
  }
}
