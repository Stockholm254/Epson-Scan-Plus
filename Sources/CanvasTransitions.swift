import AppKit

/// A change of view the canvas plays once the new picture is drawn: what covers the canvas until
/// then, and how it goes on.
struct ViewChangeInFlight {
  enum Kind {
    /// Back from the single frame to the light table: the frame shown, and where.
    case close(id: UUID, face: CGImage?, faceRect: CGRect)
    /// Into a frame's crop or out of it, from where the frame lay.
    case edit(entering: Bool, from: CGRect)
    /// The picture turned or mirrored, from where it lay.
    case orient(turns: Int, mirror: Bool, from: CGRect)
  }
  var kind: Kind
  /// The canvas as it was, over the canvas until the change plays.
  var cover: CALayer
  /// Layers the change plays on, over or in place of the cover.
  var layers: [CALayer] = []
  /// The picture the model showed before the change.
  var over: CGImage?
  /// How the table lay before the change.
  var turnBefore: QuarterTurn
  var started = false
  /// Played at once, ahead of the new picture: until when, and it gives way to the new picture
  /// only once that is here and drawn.
  var playsUntil: Date?
  /// The canvas draws no picture under it meanwhile: the turned picture plays in its place.
  var hold: Bool
  /// The frames chosen on the light table that a turn or a mirror changes, each playing in its
  /// own place; none for one frame or the whole roll.
  var cells: [UUID] = []
  /// Back to ③'s sheet looked at alone, the panels going as the frame flies back: the canvas as
  /// it was and the frame on it, in the window's coordinates, the close waiting until the canvas
  /// has the size the panels leave it (`canvasResized`), then flying from there.
  var relayout: (canvas: CGRect, face: CGRect)?
  /// The close asked to play once the run loop has committed the canvas's new layout.
  var armed = false
  /// A close played while the canvas still grows (the inspector folding away on AppKit's own
  /// animation, about half a second): where the table lay as it began, its layers following the
  /// table as the canvas grows (`canvasResized`), so that they land where the table then lies.
  var tableAt: CGRect?
}

/// How the canvas animates the model's changes of view. Each one takes the canvas's picture
/// before the change and plays once the new picture is drawn, on the system's spring:
/// - back from a frame to the light table, the view drawing back as it closed in;
/// - into a frame's crop, the frame settling among its surroundings, and out of it, the crop
///   growing to fill the view;
/// - a frame, or the table, turned a quarter or mirrored, the picture turning over;
/// - one frame for the next, sliding in from the side it lies on;
/// - a new look (负片 / 原片 / 反相) or a sharper picture of the same frame, cross-faded;
/// - a new roll's frames coming in on the table one after another.
/// With Reduce Motion, short fades instead.
extension FilmCanvasView {
  static var stillMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

  // MARK: Changes played once the new picture is here

  /// The model is about to change what the canvas shows.
  func viewWillChange(_ change: AppModel.ViewChange) {
    guard let model, let layer, bounds.width > 0, shown != nil else { return }
    // Back to the table while the frame still opens: the opening turns back where it is.
    if change == .close, turnBackOpening() { return }
    // Turned again while still turning: the turn goes on from where it is to the new angle.
    if case .orient(let turns, false) = change, model.singleView, turnFurther(by: turns) { return }
    // Out of the crop before its view came, nothing changed on the canvas and nothing plays; out of
    // it while the frame settles in, the view grows back from where the frame has got to.
    var settlingAt: CGRect?
    if change == .edit(entering: false), let flight = self.change, case .edit(true, _) = flight.kind {
      if !flight.started { return finishChange() }
      settlingAt = flight.cover.presentation()?.frame
    }
    endTurningBack()
    finishChange()
    guard let shot = tableSnapshot() else { return }
    let kind: ViewChangeInFlight.Kind
    var relayout: (canvas: CGRect, face: CGRect)?
    switch change {
    case .close:
      guard model.singleView, let id = model.selectedID else { return }
      kind = .close(id: id, face: model.displayed, faceRect: imageRect)
      if model.focusesSheetOnClose {
        // Back to ③'s sheet, looked at alone: the panels go as the frame flies back, in one
        // motion. They went once it had flown back, the table then gliding to fill the window:
        // two motions. The window updates in this turn, the panels with it (`panelsAtOnce`); the
        // close waits for the canvas's new size (`canvasResized`), the old view kept where it
        // was on the screen.
        relayout = (convert(bounds, to: nil), convert(imageRect, to: nil))
        model.panelsAtOnce = true
      } else {
        // The panels coming or going with the table wait for the frame to have flown back; the
        // window's update for the table (some 120 ms) too, which held the close's first frame back.
        model.canvasSettlesAt = max(model.canvasSettlesAt, CACurrentMediaTime() + (Self.stillMotion ? 0.2 : 0.5))
        model.windowGate.hold(for: Self.stillMotion ? 0.2 : 0.5)
      }
    case .edit(let entering):
      // Zoomed in past the canvas, the frame settles from no place of its own.
      guard model.singleView, !entering || bounds.contains(imageRect.insetBy(dx: 1, dy: 1)) else { return }
      kind = .edit(entering: entering, from: entering ? imageRect : model.canvasCrop.map { screen($0.cg) } ?? imageRect)
    case .orient(let turns, let mirror):
      // Zoomed in, the part shown turned is not the part then shown.
      guard bounds.contains(imageRect.insetBy(dx: 1, dy: 1)) else { return }
      kind = .orient(turns: turns, mirror: mirror, from: imageRect)
    }
    // Growing, the whole canvas; settling or turning, only its picture.
    let whole: Bool
    switch kind {
    case .close: whole = true
    case .edit(let entering, _): whole = !entering
    case .orient: whole = false
    }
    let cover = CALayer()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    if whole {
      cover.frame = bounds
      cover.contents = shot
    } else {
      let r = imageRect.intersection(bounds), k = CGFloat(shot.width) / bounds.width
      cover.frame = r
      cover.contents = shot.cropping(to: CGRect(x: r.minX * k, y: r.minY * k, width: r.width * k, height: r.height * k).integral)
    }
    layer.addSublayer(cover)
    CATransaction.commit()
    var hold = false
    if case .orient = kind { hold = true }
    var flight = ViewChangeInFlight(kind: kind, cover: cover, over: model.displayed, turnBefore: turn, hold: hold)
    // Waiting for the panels to go, the canvas draws nothing round the old view: not the table at
    // its new size, a moment before it flies in.
    if relayout != nil { (flight.relayout, flight.hold) = (relayout, true) }
    // Several frames chosen on the light table turn each in its place.
    if case .orient = kind, !model.singleView, model.multiSelected { flight.cells = model.selection.map(\.id) }
    self.change = flight
    // Its marks are in the picture it plays; none drawn over it (`marksShown`).
    overlay.needsDisplay = true
    // Where the frame goes is known now in single view, so the change plays at once, ahead of
    // the new picture, as the system turns a photo the moment it is asked.
    switch kind {
    case .orient(let turns, let mirror, let from) where model.singleView:
      let to = Self.fitted(turns % 2 != 0 ? CGSize(width: from.height, height: from.width) : from.size, in: fitArea)
      self.change?.started = true
      playOrient(turns: turns, mirror: mirror, from: from, to: to)
      startsNow()
    case .edit(false, let from):
      self.change?.started = true
      playEdit(entering: false, from: from, to: Self.fitted(from.size, in: fitArea), caught: settlingAt)
    default: break
    }
    // Should the new picture never come, the canvas shows what it has.
    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
      if self?.change?.cover === cover, self?.change?.started == false { self?.finishChange() }
    }
    if relayout != nil {
      // No window took the panels away in this turn (none shows them, as in the self-test): the
      // close plays where it is, once the turn is committed.
      let after = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, false, 2_100_000) { [weak self] _, _ in
        guard let self, let model = self.model, self.change?.cover === cover, self.change?.relayout != nil, model.panelsAtOnce else { return }
        model.panelsAtOnce = false
        self.change?.relayout = nil
        self.settleChange()
        CATransaction.flush()
      }
      CFRunLoopAddObserver(CFRunLoopGetMain(), after, .commonModes)
      // Taken away, and the canvas left as large as it was: the close plays where it is.
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
        guard let self, self.change?.cover === cover, self.change?.relayout != nil else { return }
        self.change?.relayout = nil
        self.settleChange()
      }
    }
  }
  /// The canvas laid out at a new size: a close waiting for the size the panels leave it
  /// (`relayout`) puts the old view back where it was on the screen and flies from there.
  func canvasResized() {
    // A close under way while the canvas grows: its layers moved with the table, as one motion.
    if let flight = change, let from = flight.tableAt, let carried = flight.layers.first, flight.relayout == nil {
      let to = imageRect, s = from.width > 0 ? to.width / from.width : 1
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      carried.transform = CATransform3DScale(CATransform3DMakeTranslation(to.minX - from.minX * s, to.minY - from.minY * s, 0), s, s, 1)
      CATransaction.commit()
      return
    }
    guard var flight = change, let r = flight.relayout, case .close(let id, let face, _) = flight.kind else { return }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    flight.cover.frame = convert(r.canvas, from: nil)
    CATransaction.commit()
    flight.kind = .close(id: id, face: face, faceRect: convert(r.face, from: nil))
    let armed = flight.armed
    flight.armed = true
    change = flight
    guard !armed else { return }
    // Played once the layout this turn makes is on the screen (the sidebar and the inspector may
    // each resize the canvas in it), in the same turn: the run loop's last observer, after Core
    // Animation's commit (ordered 2 000 000), its own changes sent at once.
    let cover = flight.cover
    let after = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, false, 2_100_000) { [weak self] _, _ in
      guard let self, self.change?.cover === cover, self.change?.relayout != nil else { return }
      self.change?.relayout = nil
      self.settleChange()
      CATransaction.flush()
    }
    CFRunLoopAddObserver(CFRunLoopGetMain(), after, .commonModes)
  }

  /// Plays a change once the model's new picture is here; a change played ahead gives way to it.
  func settleChange() {
    guard let model, let flight = change, flight.relayout == nil else { return }
    if case .close = flight.kind, model.singleView { return }
    var arrived = model.displayed !== flight.over
    // The table turns with its frames: its picture, the overview, may stay the same.
    if case .orient = flight.kind, !model.singleView { arrived = true }
    if flight.started {
      if let until = flight.playsUntil, Date() >= until, arrived, !model.rendering { finishChange() }
      return
    }
    // Back on the table its last print shows at once, while a new one is made.
    if case .close = flight.kind {} else if model.rendering { return }
    guard arrived, shown != nil else { return }
    change?.started = true
    switch flight.kind {
    case .close(let id, let face, let faceRect): playClose(id: id, face: face, faceRect: faceRect)
    case .edit(let entering, let from):
      playEdit(entering: entering, from: from, to: entering ? model.canvasCrop.map { screen($0.cg) } ?? imageRect : imageRect)
    case .orient(_, let mirror, let from):
      // The table turns as far as it now lies turned from before, which its frames decide.
      let quarters = ((turn.turns - flight.turnBefore.turns) % 4 + 4) % 4
      let flipped = mirror && turn.mirrored != flight.turnBefore.mirrored
      playOrient(turns: quarters == 3 ? -1 : quarters, mirror: flipped, from: from, to: imageRect)
    }
  }

  /// The view draws back from the frame to the light table: the table, as large as the frame was
  /// shown, shrinks back about it to the whole roll, and the frame into its place on it.
  private func playClose(id: UUID, face: CGImage?, faceRect: CGRect) {
    // The light table drawn now, under the layers that play (held back while the panels went).
    change?.hold = false
    guard let model, let layer, let flight = change, let f = model.contactFrames.first(where: { $0.id == id }), let page = shown
    else { return finishChange() }
    var cell = screen(model.contactRect(f).cg)
    if model.onSheetPage, let face, face.width > 0, face.height > 0 { cell = Self.fitted(CGSize(width: face.width, height: face.height), in: cell) }
    let still = Self.stillMotion
    let tableLayer = CALayer(), pageLayer = CALayer(), faceLayer = CALayer()
    // Both carried on one layer, which follows the table should the canvas grow meanwhile. The
    // table's picture alone, not a picture of the whole canvas: the light table under it is the
    // canvas's own, drawn for its size as it grows (a picture of it, carried, showed its edge).
    let carrier = CALayer()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    carrier.anchorPoint = .zero
    carrier.frame = bounds
    tableLayer.frame = carrier.bounds
    pageLayer.frame = imageRect
    pageLayer.contents = ScreenCopy.of(page)
    tableLayer.addSublayer(pageLayer)
    faceLayer.frame = cell
    faceLayer.contents = face
    faceLayer.contentsGravity = .resizeAspect
    carrier.addSublayer(tableLayer)
    carrier.addSublayer(faceLayer)
    layer.insertSublayer(carrier, below: flight.cover)
    flight.cover.opacity = 0
    faceLayer.opacity = 0
    CATransaction.commit()
    change?.layers = [carrier]
    change?.tableAt = imageRect
    CATransaction.begin()
    // The single view's surround gives way to the table round the frame.
    flight.cover.add(Self.fade(from: 1, to: 0, duration: still ? 0.2 : 0.12), forKey: "fade")
    if !still {
      Self.springZoom(tableLayer, from: zoomed(showing: cell, at: faceRect), to: (1, CGPoint(x: bounds.midX, y: bounds.midY)))
      Self.spring(faceLayer, from: faceRect)
      // The frame's own picture gives way to its place on the table as it arrives there.
      faceLayer.add(Self.fade(from: 1, to: 0, duration: 0.2, after: 0.3), forKey: "fade")
    }
    CATransaction.commit()
    DispatchQueue.main.asyncAfter(deadline: .now() + (still ? 0.25 : 0.6)) { [weak self] in
      if self?.change?.cover === flight.cover { self?.finishChange() }
    }
  }

  /// Into a frame's crop the frame settles among its surroundings, where its crop lies on them;
  /// out of it, the crop grows to fill the view, the surroundings going off the canvas.
  /// Out of the crop `caught` part way in: from where the frame had got to on screen.
  private func playEdit(entering: Bool, from: CGRect, to: CGRect, caught: CGRect? = nil) {
    guard let flight = change else { return finishChange() }
    let still = Self.stillMotion
    let cover = flight.cover, start = cover.frame
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    if entering, !still { cover.frame = to }
    cover.opacity = 0
    CATransaction.commit()
    CATransaction.begin()
    if still {
      cover.add(Self.fade(from: 1, to: 0, duration: 0.2), forKey: "fade")
    } else {
      if entering {
        Self.spring(cover, from: start)
      } else {
        Self.springZoom(cover, from: caught.map { zoomed(showing: from, at: $0) } ?? (1, CGPoint(x: bounds.midX, y: bounds.midY)),
          to: zoomed(showing: from, at: to))
      }
      // Gone once it lies where the new view has it.
      cover.add(Self.fade(from: 1, to: 0, duration: 0.15, after: 0.4), forKey: "fade")
    }
    CATransaction.commit()
    if entering {
      DispatchQueue.main.asyncAfter(deadline: .now() + (still ? 0.25 : 0.6)) { [weak self] in
        if self?.change?.cover === cover { self?.finishChange() }
      }
    } else {
      // Ahead of the cropped picture: it stays, grown, until that is here.
      cover.removeAnimation(forKey: "fade")
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      cover.opacity = 1
      CATransaction.commit()
      playAhead(cover, for: still ? 0.2 : 0.5)
    }
  }
  /// The single frame turned again while its last turn still plays: the turning picture goes on
  /// from the angle, size and place it has reached to the new angle, as large as the frame turned
  /// that far is shown, rather than the turn starting over from the picture not yet turned.
  private func turnFurther(by turns: Int) -> Bool {
    guard var flight = change, flight.started, flight.layers.isEmpty, !Self.stillMotion,
      case .orient(let had, false, let from) = flight.kind, had != 0, let p = flight.cover.presentation()
    else { return false }
    let total = had + turns
    flight.kind = .orient(turns: total, mirror: false, from: from)
    change = flight
    let quarter = total % 2 != 0
    let to = Self.fitted(quarter ? CGSize(width: from.height, height: from.width) : from.size, in: fitArea)
    let scale = quarter ? to.width / max(1, from.height) : to.width / max(1, from.width)
    let target = CGFloat(total) * .pi / 2, reached = CGFloat(had) * .pi / 2
    // The angle as the picture shows it now, read in a turn's range, taken to the turn it is on.
    var angle = (p.value(forKeyPath: "transform.rotation.z") as? CGFloat) ?? reached
    angle += 2 * .pi * ((reached - angle) / (2 * .pi)).rounded()
    let size = (p.value(forKeyPath: "transform.scale") as? CGFloat) ?? 1, place = p.position
    let cover = flight.cover
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    cover.removeAllAnimations()
    cover.position = CGPoint(x: to.midX, y: to.midY)
    CATransaction.commit()
    CATransaction.begin()
    let move = CASpringAnimation(perceptualDuration: 0.4, bounce: 0)
    move.keyPath = "position"
    move.fromValue = NSValue(point: place)
    let spin = CASpringAnimation(perceptualDuration: 0.4, bounce: 0)
    spin.keyPath = "transform.rotation.z"
    spin.fromValue = angle
    spin.toValue = target
    let grow = CASpringAnimation(perceptualDuration: 0.4, bounce: 0)
    grow.keyPath = "transform.scale"
    grow.fromValue = size
    grow.toValue = scale
    for a in [move, spin, grow] {
      a.duration = a.settlingDuration
      a.fillMode = .forwards
      a.isRemovedOnCompletion = false
      cover.add(a, forKey: a.keyPath)
    }
    CATransaction.commit()
    playAhead(cover, for: 0.45)
    startsNow()
    return true
  }
  /// A turn played ahead sent to the screen at once, before the model has changed: the rest of the
  /// key's turn (the frame's edit, the window's update for it) took some 100 ms, and the picture
  /// began to turn only after it. The window then waits until the picture has turned.
  private func startsNow() {
    CATransaction.flush()
    model?.windowGate.hold(for: 0.5)
  }
  /// A change played ahead of the new picture gives way to it once both are done.
  private func playAhead(_ cover: CALayer, for duration: TimeInterval) {
    change?.playsUntil = Date().addingTimeInterval(duration)
    DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.01) { [weak self] in
      guard let self, self.change?.cover === cover else { return }
      self.settleChange()
    }
  }

  /// A quarter turn, or a mirror: the picture as it was turns, or turns over, into the picture as
  /// it is now, as large as the new one is shown.
  private func playOrient(turns: Int, mirror: Bool, from: CGRect, to: CGRect) {
    guard let flight = change else { return finishChange() }
    let still = Self.stillMotion
    let cover = flight.cover
    if still {
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      change?.hold = false
      needsDisplay = true
      cover.opacity = 0
      CATransaction.commit()
      cover.add(Self.fade(from: 1, to: 0, duration: 0.2), forKey: "fade")
      playAhead(cover, for: 0.25)
      return
    }
    // The frames chosen turned, the table as it lay: each turns in its own place.
    if turns == 0, !mirror, !flight.cells.isEmpty, case .orient(let asked, let askedMirror, _) = flight.kind {
      return playCells(flight.cells, turns: asked, mirror: askedMirror)
    }
    guard turns != 0 || mirror else {
      // Its frames turned, the table did not: the new picture fades in.
      change?.hold = false
      needsDisplay = true
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      cover.opacity = 0
      CATransaction.commit()
      cover.add(Self.fade(from: 1, to: 0, duration: 0.25), forKey: "fade")
      playAhead(cover, for: 0.3)
      return
    }
    let quarter = turns % 2 != 0
    // The old picture's sides, turned, against the new one's: as large as it is now shown.
    let scale = quarter ? to.width / max(1, from.height) : to.width / max(1, from.width)
    let angle = CGFloat(turns) * .pi / 2
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    cover.position = CGPoint(x: to.midX, y: to.midY)
    CATransaction.commit()
    CATransaction.begin()
    let move = CASpringAnimation(perceptualDuration: 0.45, bounce: 0)
    move.keyPath = "position"
    move.fromValue = NSValue(point: CGPoint(x: from.midX, y: from.midY))
    // Turned by its angle, not through its matrix, so it keeps its size on the way; mirrored, it
    // turns over edge-on, narrowing to a line and opening again mirrored, a little raised as it
    // does. It stays so until it gives way to the new picture.
    var animations: [CAAnimation] = [move]
    if mirror, let face = cover.contents, let mirrored = Self.mirrored(face as! CGImage), let canvasLayer = layer {
      // Narrowing edge-on, then its back opening: the same picture mirrored.
      let back = CALayer()
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      back.bounds = cover.bounds
      back.position = CGPoint(x: to.midX, y: to.midY)
      back.contents = mirrored
      back.transform = CATransform3DMakeScale(scale, scale, 1)
      canvasLayer.addSublayer(back)
      CATransaction.commit()
      change?.layers.append(back)
      let half = 0.2, mid = (1 + scale) / 2 * 1.04
      let narrow = CABasicAnimation(keyPath: "transform.scale.x")
      narrow.fromValue = 1
      narrow.toValue = 0
      narrow.timingFunction = CAMediaTimingFunction(name: .easeIn)
      let rise = CABasicAnimation(keyPath: "transform.scale.y")
      rise.fromValue = 1
      rise.toValue = mid
      rise.timingFunction = CAMediaTimingFunction(name: .easeIn)
      animations += [narrow, rise]
      let open = CABasicAnimation(keyPath: "transform.scale.x")
      open.fromValue = 0
      open.toValue = scale
      let settle = CABasicAnimation(keyPath: "transform.scale.y")
      settle.fromValue = mid
      settle.toValue = scale
      for a in [open, settle] {
        a.beginTime = CACurrentMediaTime() + half
        a.duration = half
        a.fillMode = .backwards
        a.timingFunction = CAMediaTimingFunction(name: .easeOut)
        back.add(a, forKey: a.keyPath)
      }
      for a in [narrow, rise] { a.duration = half }
    } else {
      let spin = CASpringAnimation(perceptualDuration: 0.45, bounce: 0)
      spin.keyPath = "transform.rotation.z"
      spin.fromValue = 0
      spin.toValue = angle
      let grow = CASpringAnimation(perceptualDuration: 0.45, bounce: 0)
      grow.keyPath = "transform.scale"
      grow.fromValue = 1
      grow.toValue = scale
      animations += [spin, grow]
    }
    for a in animations {
      if let spring = a as? CASpringAnimation { spring.duration = spring.settlingDuration }
      a.fillMode = .forwards
      a.isRemovedOnCompletion = false
      cover.add(a, forKey: (a as? CAPropertyAnimation)?.keyPath)
    }
    CATransaction.commit()
    playAhead(cover, for: 0.5)
  }

  /// The frames chosen turned, or mirrored, on a table that lies as it did: each frame's picture as
  /// it was turns, or turns over edge-on, in its own place, as large as it will lie there turned,
  /// then gives way to the table's new picture under it.
  private func playCells(_ ids: [UUID], turns: Int, mirror: Bool) {
    guard let model, let layer, let flight = change, let contents = flight.cover.contents else { return finishChange() }
    let shot = contents as! CGImage
    let r = flight.cover.frame, k = CGFloat(shot.width) / max(1, r.width)
    var cells: [(CALayer, CGRect)] = []
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    change?.hold = false
    needsDisplay = true
    flight.cover.opacity = 0
    for id in ids {
      guard let f = model.contactFrames.first(where: { $0.id == id }) else { continue }
      let c = screen(model.contactRect(f).cg).intersection(r)
      let crop = CGRect(x: (c.minX - r.minX) * k, y: (c.minY - r.minY) * k, width: c.width * k, height: c.height * k).integral
      guard c.width > 2, c.height > 2, let picture = shot.cropping(to: crop) else { continue }
      // Under it, the table's own light just beside the cell, so the frame's new picture shows only
      // once it has turned, not behind it as it turns.
      let backing = CALayer()
      backing.frame = c
      if let lit = Self.colour(in: shot, at: CGPoint(x: max(0, crop.minX - 3 * k) / CGFloat(shot.width), y: crop.midY / CGFloat(shot.height))) {
        backing.backgroundColor = CGColor(colorSpace: shot.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!, components: [lit.r, lit.g, lit.b, 1])
      }
      layer.addSublayer(backing)
      let cell = CALayer()
      cell.frame = c
      cell.contents = picture
      layer.addSublayer(cell)
      cells.append((cell, c))
      cells.append((backing, c))
    }
    CATransaction.commit()
    change?.layers += cells.map(\.0)
    let now = CACurrentMediaTime(), turnFor = 0.4
    for (cell, c) in cells {
      // A backing stays as it lies and goes with its picture.
      if cell.contents == nil {
        let fade = Self.fade(from: 1, to: 0, duration: 0.14)
        fade.beginTime = now + turnFor * 0.85
        fade.fillMode = .both
        fade.isRemovedOnCompletion = false
        cell.add(fade, forKey: "fade")
        continue
      }
      var animations: [CAAnimation] = []
      if mirror {
        let over = CAKeyframeAnimation(keyPath: "transform.scale.x")
        over.values = [1, 0, -1]
        over.keyTimes = [0, 0.5, 1]
        over.timingFunctions = [CAMediaTimingFunction(name: .easeIn), CAMediaTimingFunction(name: .easeOut)]
        over.duration = turnFor
        animations.append(over)
      } else {
        // A quarter turn lays it the other way in the same cell, so smaller.
        let quarter = turns % 2 != 0, fit = quarter ? min(c.width / c.height, c.height / c.width) : 1
        let spin = CASpringAnimation(perceptualDuration: turnFor, bounce: 0)
        spin.keyPath = "transform.rotation.z"
        spin.fromValue = 0
        spin.toValue = CGFloat(turns) * .pi / 2
        let shrink = CASpringAnimation(perceptualDuration: turnFor, bounce: 0)
        shrink.keyPath = "transform.scale"
        shrink.fromValue = 1
        shrink.toValue = fit
        for s in [spin, shrink] { s.duration = s.settlingDuration }
        animations += [spin, shrink]
      }
      for a in animations {
        a.fillMode = .forwards
        a.isRemovedOnCompletion = false
        cell.add(a, forKey: (a as? CAPropertyAnimation)?.keyPath)
      }
      // Turned, it fades into the new picture of itself under it.
      let fade = Self.fade(from: 1, to: 0, duration: 0.14)
      fade.beginTime = now + turnFor * 0.85
      fade.fillMode = .both
      fade.isRemovedOnCompletion = false
      cell.add(fade, forKey: "fade")
    }
    playAhead(flight.cover, for: turnFor + 0.15)
  }

  /// Done, or given up: the canvas draws its own picture again.
  func finishChange() {
    guard let done = change else { return }
    change = nil
    model?.panelsAtOnce = false
    needsDisplay = true
    // The canvas's own picture drawn before what covered it goes, so nothing blinks between.
    if done.hold || done.tableAt != nil { displayIfNeeded() }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    done.cover.removeFromSuperlayer()
    for l in done.layers { l.removeFromSuperlayer() }
    CATransaction.commit()
  }

  // MARK: Pictures that follow one another

  /// The single frame or the table's picture, as drawn: one frame for the next slides in from
  /// the side it lies on; a new look, or the same frame sharper, cross-fades; a page of the
  /// contact sheet for another pushes in.
  func transitionPicture(_ picture: CGImage, play: Bool) {
    guard let model, let layer else { return }
    // ②'s frames de-masked and ③'s graded are other looks too: the table's print of one cross-fades
    // into the other's with the panels, where it was cut to.
    // ③'s crop shows the frame's whole picture, its crop a box on it: in and out, a look too, the
    // one picture cross-fading into the other rather than cut to.
    let look = [model.showsNegative ? 1 : 0, model.showsOriginal ? 1 : 0, model.showsDemasked ? 1 : 0, model.composing ? 1 : 0]
    let now = (id: model.singleView ? model.selectedID : nil, look: look, size: CGSize(width: picture.width, height: picture.height))
    defer {
      // ③'s crop box waits for the whole picture (`drawOverlays`): drawn as it comes, not with
      // the window's next update.
      if drawnSingle?.look.last != now.look.last { overlay.needsDisplay = true }
      drawnSingle = now
    }
    let interim = interimShown
    interimShown = nil
    guard play, let last = drawnSingle, opening == nil, change == nil else { return }
    let move = CATransition()
    move.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
    if model.singleView, let id = now.id, let was = last.id, id != was, let slide = frameMove(from: was, to: id) {
      layer.add(slide, forKey: "picture")
      model.canvasSettlesAt = CACurrentMediaTime() + slide.duration
      // The panels for the new frame once it has slid in: their update meanwhile (two of some
      // 60–70 ms, the frame's settings and then its histograms) cost the slide every other frame.
      model.windowGate.hold(for: slide.duration)
      return
    } else if model.singleView, let id = now.id, interim == id, last.id == id, last.look == now.look {
      // The frame's own picture over the film strip's that stood in for it: the detail comes up.
      move.type = .fade
      move.duration = 0.2
    } else if !model.singleView, last.id == nil, now.id == nil, last.look != now.look, !Self.stillMotion {
      // ②'s table for ③'s, or back: the side panels go or come with it (③'s sheet is looked at
      // alone) and the table glides to its new place. The pictures cross-fade on the picture's
      // own layer in the turn the panels change, so the two are one motion; the table
      // cross-faded first and glided after looked like two steps.
      holdPicture()
      return
    } else if last.id == now.id, last.look != now.look {
      move.type = .fade
      move.duration = 0.25
    } else if model.singleView, last.id == now.id, now.size.width > last.size.width * 1.2, now.size.height > last.size.height * 1.2 {
      // A full scan in place of the preview: the detail comes up.
      move.type = .fade
      move.duration = 0.35
    } else if last.id == now.id, model.picturesFade {
      // A change made at once (自动调整, 重置, ⌘Z, a neutral picked): the new picture comes in over
      // the old, not cut to.
      move.type = .fade
      move.duration = 0.22
    } else {
      return
    }
    layer.add(move, forKey: "picture")
    model.canvasSettlesAt = CACurrentMediaTime() + move.duration
  }

  /// One frame for another in the single view: sliding in from the side it lies on; flipped
  /// through quicker than a frame slides in, a short cross-fade, so the picture keeps up with the
  /// keys rather than sliding again from where the last slide began.
  func frameMove(from was: UUID, to id: UUID) -> CATransition? {
    guard let model, let i = model.frames.firstIndex(where: { $0.id == id }), let j = model.frames.firstIndex(where: { $0.id == was })
    else { return nil }
    let still = Self.stillMotion
    let at = CACurrentMediaTime(), quick = at - lastPictureMove < 0.32
    lastPictureMove = at
    let move = CATransition()
    move.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
    move.type = still || quick ? .fade : .push
    move.subtype = i > j ? .fromRight : .fromLeft
    move.duration = quick ? 0.12 : still ? 0.2 : 0.3
    return move
  }

  // MARK: A roll's frames coming in

  /// Notes the roll on the table; a new roll's frames, none of them there before, come in one
  /// after another (another page of the same roll does not). Whether they are still coming in.
  @discardableResult func noteFrames() -> Bool {
    guard let model, !model.singleView, model.scanner.previewSoFar == nil else { return rippleRunning }
    let ids = Set(model.frames.map(\.id))
    defer { drawnFrameIDs = ids }
    if !ids.isEmpty, ids != drawnFrameIDs, drawnFrameIDs.isDisjoint(with: ids), window != nil, !Self.stillMotion {
      rippleStart = Date()
      rippleCount = model.contactFrames.count
      rippleTimer?.invalidate()
      rippleTimer = Timer.scheduledTimer(withTimeInterval: 1 / 60, repeats: true) { [weak self] timer in
        guard let self else { return timer.invalidate() }
        self.needsDisplay = true
        if !self.rippleRunning {
          timer.invalidate()
          self.rippleStart = nil
        }
      }
    }
    return rippleRunning
  }
  /// How long a roll's frames take to come in, and whether they still are.
  var rippleDuration: TimeInterval { 0.3 + min(0.05, 0.5 / Double(max(1, rippleCount))) * Double(max(0, rippleCount - 1)) }
  var rippleRunning: Bool { rippleStart.map { Date().timeIntervalSince($0) < rippleDuration } ?? false }
  /// How far the frame at `index` has come in: 0 not yet, 1 there.
  func rippleShare(_ index: Int) -> CGFloat {
    guard let start = rippleStart else { return 1 }
    let step = min(0.05, 0.5 / Double(max(1, rippleCount)))
    let t = (Date().timeIntervalSince(start) - Double(index) * step) / 0.25
    let x = CGFloat(min(1, max(0, t)))
    return 1 - (1 - x) * (1 - x) * (1 - x)
  }

  // MARK: Zooming

  /// How far a double click zooms in on the single frame, against fitting the canvas: about the
  /// film's grain on a 60-megapixel frame on a Retina screen.
  static let doubleClickZoom = 3.0
  /// The single frame zoomed to `target`, about `anchor` (that point of the picture staying under
  /// it), or with none back in the middle: gliding there as a pinch about one point would, a
  /// third of a second on a spring with no overshoot. Off screen, or with Reduce Motion, at once.
  func glideZoom(to target: Double, about anchor: CGPoint?) {
    guard let model, model.singleView, shown != nil else { return }
    let z0 = model.zoom, p0 = pan, z1 = clamp(target, 0.5, 32)
    var p1 = CGPoint.zero
    let r = imageRect
    if let anchor, r.width > 0, r.height > 0 {
      let n = CGPoint(x: (anchor.x - r.minX) / r.width, y: (anchor.y - r.minY) / r.height)
      let k = CGFloat(z1 / z0), w = r.width * k, h = r.height * k
      // At the new zoom with the pan as it is, the picture keeps its middle.
      p1 = clamped(CGPoint(x: p0.x + anchor.x - (r.midX - w / 2 + n.x * w), y: p0.y + anchor.y - (r.midY - h / 2 + n.y * h)), zoom: z1)
    }
    endZoomGlide()
    noteViewport()
    guard window?.isVisible == true, !Self.stillMotion, abs(z1 - z0) > 1e-3 || hypot(p1.x - p0.x, p1.y - p0.y) > 0.5 else {
      place(zoom: z1, pan: p1)
      clampPan()
      return
    }
    let glide = ZoomGlide(from: (z0, p0), to: (z1, p1))
    zoomGlide = glide
    let link = displayLink(target: self, selector: #selector(stepZoomGlide(_:)))
    link.add(to: .main, forMode: .common)
    glide.link = link
  }
  @objc func stepZoomGlide(_ link: CADisplayLink) {
    guard let glide = zoomGlide, glide.link === link else { return link.invalidate() }
    let now = CACurrentMediaTime()
    let start = glide.start ?? now
    glide.start = start
    let s = ZoomGlide.progress(now - start)
    let step = glide.at(s)
    place(zoom: step.zoom, pan: step.pan)
    if s >= 1 {
      endZoomGlide()
      clampPan()
    }
  }
  /// The glide stopped where it is: the pointer took over, or the zoom was set from elsewhere.
  func endZoomGlide() {
    zoomGlide?.link?.invalidate()
    zoomGlide = nil
  }

  // MARK: Shared

  /// Where a layer the canvas's size lies, scaled, so that `part` of it shows at `shownAt`: its
  /// scale, and its position.
  func zoomed(showing part: CGRect, at shownAt: CGRect) -> (scale: CGFloat, position: CGPoint) {
    let k = min(shownAt.width / max(1, part.width), shownAt.height / max(1, part.height))
    return (k, CGPoint(x: shownAt.midX - k * (part.midX - bounds.midX), y: shownAt.midY - k * (part.midY - bounds.midY)))
  }
  /// A layer the canvas's size zoomed from one scale and place to another on the system's spring,
  /// by its transform: its picture stays as it is, however large it is shown.
  static func springZoom(_ layer: CALayer, from: (scale: CGFloat, position: CGPoint), to: (scale: CGFloat, position: CGPoint)) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    layer.position = to.position
    layer.transform = CATransform3DMakeScale(to.scale, to.scale, 1)
    CATransaction.commit()
    let move = CASpringAnimation(perceptualDuration: 0.5, bounce: 0.15)
    move.keyPath = "position"
    move.fromValue = NSValue(point: from.position)
    let grow = CASpringAnimation(perceptualDuration: 0.5, bounce: 0.15)
    grow.keyPath = "transform.scale"
    grow.fromValue = from.scale
    grow.toValue = to.scale
    for a in [move, grow] {
      a.duration = a.settlingDuration
      layer.add(a, forKey: a.keyPath)
    }
  }

  /// From `start` to where `layer` now lies, on the system's spring: half a second, a slight bounce.
  static func spring(_ layer: CALayer, from start: CGRect) {
    let move = CASpringAnimation(perceptualDuration: 0.5, bounce: 0.15)
    move.keyPath = "position"
    move.fromValue = NSValue(point: CGPoint(x: start.midX, y: start.midY))
    let grow = CASpringAnimation(perceptualDuration: 0.5, bounce: 0.15)
    grow.keyPath = "bounds.size"
    grow.fromValue = NSValue(size: start.size)
    for a in [move, grow] {
      a.duration = a.settlingDuration
      layer.add(a, forKey: a.keyPath)
    }
  }
  /// A picture mirrored left to right.
  static func mirrored(_ image: CGImage) -> CGImage? {
    guard let ctx = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
      space: image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return nil }
    ctx.translateBy(x: CGFloat(image.width), y: 0)
    ctx.scaleBy(x: -1, y: 1)
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    return ctx.makeImage()
  }
  static func fade(from: Float, to: Float, duration: TimeInterval, after delay: TimeInterval = 0) -> CABasicAnimation {
    let fade = CABasicAnimation(keyPath: "opacity")
    fade.fromValue = from
    fade.toValue = to
    fade.duration = duration
    fade.timingFunction = CAMediaTimingFunction(controlPoints: 0.25, 0.1, 0.25, 1)
    if delay > 0 {
      fade.beginTime = CACurrentMediaTime() + delay
      fade.fillMode = .backwards
    }
    return fade
  }
}

/// A zoom gliding from one zoom and pan to another about the one point of the canvas that stays
/// put between them, as a pinch about it would: the zoom by equal ratios each moment, so it never
/// seems to speed up as it grows, on a critically damped spring.
final class ZoomGlide {
  typealias View = (zoom: Double, pan: CGPoint)
  let from: View, to: View
  /// When it began, as its first frame was drawn: a frame that comes late (the canvas busy as the
  /// glide is asked for) then does not take the glide's first part with it, as a jump.
  var start: CFTimeInterval?
  var link: CADisplayLink?
  init(from: View, to: View) {
    self.from = from
    self.to = to
  }
  /// Half a second, by when the spring is within a fraction of a percent and lands.
  static let settles: CFTimeInterval = 0.5
  /// Most of the way in a quarter of a second, no overshoot.
  static let omega = 2 * Double.pi / 0.4
  /// How far along, 0–1, `t` seconds in.
  static func progress(_ t: Double) -> Double {
    t >= settles ? 1 : max(0, 1 - (1 + omega * t) * exp(-omega * t))
  }
  /// The zoom and pan `s` of the way. The picture's middle sits at the canvas's middle plus the
  /// pan; about the fixed point F the pan goes F + (pan₀ − F)·k, k the zoom's ratio so far, and F
  /// is where that lands on pan₁ at the end. With the zoom unchanged, the pan moves straight.
  func at(_ s: Double) -> View {
    let ratio = to.zoom / from.zoom
    let zoom = from.zoom * pow(ratio, s)
    guard abs(1 - ratio) > 1e-4 else {
      return (zoom, CGPoint(x: from.pan.x + (to.pan.x - from.pan.x) * s, y: from.pan.y + (to.pan.y - from.pan.y) * s))
    }
    let f = CGPoint(x: (to.pan.x - ratio * from.pan.x) / (1 - ratio), y: (to.pan.y - ratio * from.pan.y) / (1 - ratio))
    let k = zoom / from.zoom
    return (zoom, CGPoint(x: f.x + (from.pan.x - f.x) * k, y: f.y + (from.pan.y - f.y) * k))
  }
}
