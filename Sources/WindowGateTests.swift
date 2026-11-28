import AppKit

/// The window's gate (`WindowGate`): a change on its own reaches the window at once; a slider's
/// steps, 60 a second, reach it about ten times a second, the last of them always.
enum WindowGateTests {
  static func run(folder: URL) throws {
    func check(_ value: Bool, _ label: String) throws {
      guard value else { throw DeskError.message("FAIL: " + label) }; print("PASS: " + label)
    }
    func pump(_ seconds: Double) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }
    let suite = "EpsonScanPlus.tests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let model = AppModel(libraryURL: folder.appendingPathComponent("window-gate"), preferences: Preferences(defaults: defaults))
    model.frames = (1...3).map { FilmFrame(name: "0\($0)", rect: .full, format: "135") }
    model.selectedID = model.frames[0].id
    let gate = model.windowGate
    pump(0.3)
    var sent = gate.sent
    model.change { $0.exposure = 0.2 }
    try check(gate.sent > sent && !model.adjustingContinuously, "a change on its own reaches the window at once")
    pump(0.3)
    sent = gate.sent
    let held = gate.held
    // A drag: 30 steps at 60 a second, or as fast as they go.
    let began = Date()
    for k in 0..<30 {
      model.change { $0.exposure = Double(k) * 0.02 }
      // The first step goes at once, its several changes in one update of the window: counted
      // from the second.
      if k == 0 { sent = gate.sent }
      pump(1.0 / 60)
    }
    let during = gate.sent - sent, took = Date().timeIntervalSince(began)
    try check(model.adjustingContinuously && gate.held > held, "steps of a drag are held back")
    // The last step held goes with the gate's next turn, at most an interval later.
    pump(WindowGate.interval + 0.15)
    let all = gate.sent - sent
    try check(Double(during) <= took / WindowGate.interval + 2 && during < 25 && all >= during + 1,
      String(format: "a drag reaches the window twice a second, not with each of its 30 steps: %d during %.2f s, %d in all", during, took, all))
    try check(!model.adjustingContinuously && model.frames[0].adjustments.exposure == 29 * 0.02,
      "and once it stops the window has the last step")
    // A change after the drag reaches the window at once again.
    sent = gate.sent
    model.change { $0.exposure = 0 }
    try check(gate.sent > sent, "a change after the drag goes at once again")
    // A curve's point dragged: the window waits for the whole drag and is updated once let go;
    // a drag whose end never came lets go by itself.
    pump(0.6)
    sent = gate.sent
    for k in 0..<45 {
      gate.hold()
      model.change { $0.exposure = Double(k) * 0.01 }
      pump(1.0 / 60)
    }
    let whileHeld = gate.sent - sent
    gate.release()
    let onRelease = gate.sent - sent
    pump(0.1)
    sent = gate.sent
    gate.hold()
    model.change { $0.exposure = 0.3 }
    pump(WindowGate.holdStep + 0.15)
    try check(whileHeld == 0 && onRelease == 1 && gate.sent - sent == 1 && !gate.holding,
      "a curve's point dragged holds the window until it is let go, then updates it once; an unfinished drag lets go by itself")

    // A turn deferred (`deferThisTurn`): its changes reach the window once the turn has been
    // committed, as one update; held for more, until `releaseDeferred` or the time given.
    pump(0.3)
    sent = gate.sent
    gate.deferThisTurn()
    model.change { $0.exposure = 0.4 }
    model.change { $0.exposure = 0.5 }
    let inTurn = gate.sent - sent
    pump(0.05)
    try check(inTurn == 0 && gate.sent - sent == 1, "a deferred turn's changes reach the window after it, once (\(inTurn) in the turn, \(gate.sent - sent) after)")
    sent = gate.sent
    gate.deferThisTurn(upTo: 0.3)
    model.change { $0.exposure = 0.6 }
    pump(0.08)
    let beforeRelease = gate.sent - sent
    gate.releaseDeferred()
    pump(0.05)
    try check(beforeRelease == 0 && gate.sent - sent == 1, "held for more, it goes on as soon as it is released")
    sent = gate.sent
    gate.deferThisTurn(upTo: 0.1)
    model.change { $0.exposure = 0.7 }
    pump(0.04)
    let early = gate.sent - sent
    pump(0.2)
    try check(early == 0 && gate.sent - sent == 1, "and, never released, after the time given")

    // A motion of the canvas's own (a frame sliding in, the picture turning): the window waits
    // until it has played, then updates once; a deferred turn released meanwhile waits with it.
    pump(0.3)
    sent = gate.sent
    gate.deferThisTurn(upTo: 0.3)
    model.change { $0.exposure = 0.8 }
    gate.hold(for: 0.25)
    pump(0.05)
    gate.releaseDeferred()
    model.change { $0.exposure = 0.9 }
    pump(0.12)
    let duringMotion = gate.sent - sent
    pump(0.2)
    try check(duringMotion == 0 && gate.sent - sent == 1 && !gate.holding,
      "a motion of the canvas holds the window's updates, a deferred turn's too, until it has played, then one (\(duringMotion) during, \(gate.sent - sent) in all)")
    sent = gate.sent
    gate.hold(for: 0.3)
    gate.hold(for: 0.05)
    model.change { $0.exposure = 1.0 }
    pump(0.15)
    let cutShort = gate.sent - sent
    pump(0.25)
    try check(cutShort == 0 && gate.sent - sent == 1, "a shorter motion begun during a longer one does not let the window through before the longer has played")

    // The light table's curves histograms: worked out off the main thread as a frame is chosen,
    // the window's update waiting for them, the same as worked out the way they were before.
    func pattern(_ seed: Int) -> CGImage {
      let w = 300, h = 200
      var bytes = [UInt8](repeating: 255, count: w * h * 4)
      var s = UInt32(seed)
      for i in 0..<(w * h) {
        for c in 0..<3 {
          s = s &* 1103515245 &+ 12345
          bytes[i * 4 + c] = UInt8(truncatingIfNeeded: Int((s >> 16) & 0x7F) + c * 30 + (i % w) / 4)
        }
      }
      let ctx = CGContext(data: &bytes, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
      return ctx.makeImage()!
    }
    /// The histograms worked out as until 0.26, each pixel's channels through its `values`.
    func before(_ image: CGImage, curves: ToneCurves?) -> ([Double], [[Double]]) {
      let r = ImagePipeline.shared.raster(image, maxDimension: 250)
      let inverse = CurveInverse(curves)
      func bin(_ v: Double) -> Int { min(63, max(0, Int(v * 63))) }
      var hist = [Double](repeating: 0, count: 64)
      var channels = [[Double]](repeating: [Double](repeating: 0, count: 64), count: 3)
      for y in 0..<r.height {
        for x in 0..<r.width {
          let shown = r.pixel(x, y)
          let c = inverse?.input(shown) ?? shown
          hist[bin(0.2126 * c.r + 0.7152 * c.g + 0.0722 * c.b)] += 1
          for i in 0..<3 {
            guard let inverse else { channels[i][bin(c.values[i])] += 1; continue }
            let span = inverse.span(i, shown.values[i])
            let from = bin(span.lowerBound), to = bin(span.upperBound)
            for b in from...to { channels[i][b] += 1 / Double(to - from + 1) }
          }
        }
      }
      let maxBin = hist.max() ?? 1, maxChannel = channels.joined().max() ?? 1
      return (hist.map { $0 / max(1, maxBin) }, channels.map { $0.map { $0 / max(1, maxChannel) } })
    }
    var bend = ToneCurves()
    bend.rgb.points = [CurvePoint(x: 0, y: 0.1), CurvePoint(x: 0.5, y: 0.4), CurvePoint(x: 1, y: 0.9)]
    bend.blue.points = [CurvePoint(x: 0, y: 0), CurvePoint(x: 0.3, y: 0.3), CurvePoint(x: 0.6, y: 0.3), CurvePoint(x: 1, y: 1)]
    let pictures = (1...3).map(pattern)
    let same = [nil, bend].allSatisfy { curves in
      let a = AppModel.histograms(pictures[0], curves: curves), b = before(pictures[0], curves: curves)
      return a.0 == b.0 && a.1 == b.1
    }
    try check(same, "the curves' histograms come out bit for bit as they did, with curves and without")
    for (f, picture) in zip(model.frames, pictures) { model.thumbnails[f.id] = picture }
    model.singleView = false
    model.select(model.frames[0].id)
    pump(0.3)
    sent = gate.sent
    model.select(model.frames[2].id)
    let pendingAtOnce = model.tableHistogramsPending, sentAtOnce = gate.sent - sent
    for _ in 0..<40 where model.tableHistogramsPending { pump(0.02) }
    pump(0.05)
    let expected = AppModel.histograms(pictures[2], curves: model.frames[2].adjustments.curves)
    try check(pendingAtOnce && sentAtOnce == 0 && !model.tableHistogramsPending && model.histogram == expected.0 && model.channelHistograms == expected.1
      && gate.sent - sent >= 1,
      "on the light table a frame's curves histograms are worked out off the main thread, the window updated after them (\(gate.sent - sent) updates)")
  }
}
