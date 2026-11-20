import AppKit
import CoreImage

/// 修复 on the canvas, as Lightroom's Remove tool: a click paints out a round spot, a drag a
/// stroke (⇧ along a level or upright line), each from a source found nearby; the chosen spot shows
/// its source dashed, joined to it by a line, and either can be dragged; ⌥ takes a spot away.
extension FilmCanvasView {
  /// A canvas point in the selected frame's coordinates (those its rect and spots are in), past
  /// the picture's edges too.
  func healPoint(_ p: CGPoint) -> CGPoint? {
    guard let model, let frame = model.selected else { return nil }
    let r = imageRect
    guard r.width > 0, r.height > 0 else { return nil }
    let n = CGPoint(x: (p.x - r.minX) / r.width, y: (p.y - r.minY) / r.height)
    let q = ImageGeometry.raw(n, settings: frame.adjustments, aspect: model.shownAspect(frame))
    let crop = frame.rect
    return CGPoint(x: crop.x + q.x * crop.width, y: crop.y + q.y * crop.height)
  }
  /// A point of the frame's coordinates on the canvas, through its crop, turn and mirror.
  func healScreen(_ s: CGPoint, _ frame: FilmFrame) -> CGPoint {
    let crop = frame.rect, r = imageRect
    let q = CGPoint(x: (s.x - crop.x) / max(1e-9, crop.width), y: (s.y - crop.y) / max(1e-9, crop.height))
    let d = ImageGeometry.display(q, settings: frame.adjustments, aspect: model?.shownAspect(frame))
    return CGPoint(x: r.minX + d.x * r.width, y: r.minY + d.y * r.height)
  }
  /// A radius in the frame's coordinates' width, as long on the canvas.
  func healScreenRadius(_ radius: Double, at s: CGPoint, _ frame: FilmFrame) -> CGFloat {
    let a = healScreen(s, frame), b = healScreen(CGPoint(x: s.x + radius, y: s.y), frame)
    return hypot(b.x - a.x, b.y - a.y)
  }
  /// The brush's reach along `path` on the canvas: a circle for one point, else the stroke's outline.
  func healOutline(_ path: [CGPoint], radius: Double, _ frame: FilmFrame) -> NSBezierPath? {
    guard let first = path.first else { return nil }
    let points = path.map { healScreen($0, frame) }
    let r = healScreenRadius(radius, at: first, frame)
    guard r > 0.2 else { return nil }
    if points.allSatisfy({ hypot($0.x - points[0].x, $0.y - points[0].y) < 0.5 }) {
      return NSBezierPath(ovalIn: CGRect(x: points[0].x - r, y: points[0].y - r, width: 2 * r, height: 2 * r))
    }
    let line = CGMutablePath()
    line.addLines(between: points)
    let outline = line.copy(strokingWithWidth: 2 * r, lineCap: .round, lineJoin: .round, miterLimit: 10)
    return NSBezierPath(cgPath: outline.normalized(using: .winding))
  }
  /// How far `p` lies from `path` on the canvas.
  private func healDistance(_ p: CGPoint, _ path: [CGPoint], _ frame: FilmFrame) -> CGFloat {
    let points = path.map { healScreen($0, frame) }
    guard let first = points.first else { return .greatestFiniteMagnitude }
    var best = hypot(p.x - first.x, p.y - first.y)
    for (a, b) in zip(points, points.dropFirst()) {
      let dx = b.x - a.x, dy = b.y - a.y, l2 = dx * dx + dy * dy
      let t = l2 > 0 ? max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / l2)) : 0
      best = min(best, hypot(p.x - a.x - t * dx, p.y - a.y - t * dy))
    }
    return best
  }
  /// The spot under `p`: the chosen spot's source first, then the spots, the last made first.
  func healHit(_ p: CGPoint) -> (id: UUID, source: Bool)? {
    guard let model, let frame = model.selected, let spots = frame.heals, !spots.isEmpty else { return nil }
    func reach(_ s: HealSpot) -> CGFloat { max(6, healScreenRadius(s.radius, at: s.anchor, frame)) }
    if let chosen = model.selectedHeal, chosen.mode != .remove {
      let moved = chosen.path.map { CGPoint(x: $0.x + chosen.shift.x, y: $0.y + chosen.shift.y) }
      if healDistance(p, moved, frame) <= reach(chosen) { return (chosen.id, true) }
    }
    for s in spots.reversed() where healDistance(p, s.path, frame) <= reach(s) { return (s.id, false) }
    return nil
  }

  // MARK: Presses

  func beginHeal(at p: CGPoint, event: NSEvent) {
    guard let model, let frame = model.selected, let s = healPoint(p) else { return }
    // ⌘ with a 内容识别 spot chosen: its sample area, dragged out (a click clears it).
    if event.modifierFlags.contains(.command), model.selectedHeal?.mode == .remove {
      healSampleDraft = (s, s)
      needsDisplay = true
      return
    }
    if let hit = healHit(p) {
      if event.modifierFlags.contains(.option) {
        model.deleteHeal(hit.id)
        needsDisplay = true
        return
      }
      model.healSelected = hit.id
      if let spot = frame.heals?.first(where: { $0.id == hit.id }) {
        healHold = (hit.id, hit.source, s, spot)
        healDraft = spot
        // The panel shows the chosen spot's own, as Lightroom's sliders show the pin's.
        (model.healBrush.mode, model.healBrush.feather, model.healBrush.opacity) = (spot.mode, spot.feather, spot.opacity)
      }
    } else {
      model.healSelected = nil
      healStroke = [s]
      healStrokeStart = p
    }
    needsDisplay = true
  }
  /// Whether the drag was 修复's: the stroke goes on (⇧ held, a level or upright line from where it
  /// began), or the spot or its source held moves.
  func dragHeal(to p: CGPoint, event: NSEvent) -> Bool {
    if let draft = healSampleDraft {
      if let s = healPoint(p) { healSampleDraft = (draft.from, s) }
      overlay.needsDisplay = true
      return true
    }
    if var stroke = healStroke, let frame = model?.selected {
      if event.modifierFlags.contains(.shift), let start = healStrokeStart {
        let q = abs(p.x - start.x) >= abs(p.y - start.y) ? CGPoint(x: p.x, y: start.y) : CGPoint(x: start.x, y: p.y)
        if let end = healPoint(q) { stroke = [stroke[0], end] }
      } else if let s = healPoint(p), let last = stroke.last {
        let l = healScreen(last, frame)
        if hypot(l.x - p.x, l.y - p.y) >= 2 { stroke.append(s) }
      }
      healStroke = stroke
      // Only the marks: the picture under them is as it was.
      overlay.needsDisplay = true
      return true
    }
    if let hold = healHold, let s = healPoint(p) {
      let dx = s.x - hold.from.x, dy = s.y - hold.from.y
      var spot = hold.spot
      if hold.source {
        spot.shift = CGPoint(x: hold.spot.shift.x + dx, y: hold.spot.shift.y + dy)
      } else {
        // The spot moves; its source stays where it was on the picture (内容识别 has none: its
        // patches are found again where it is let go).
        spot.path = hold.spot.path.map { CGPoint(x: $0.x + dx, y: $0.y + dy) }
        if spot.mode != .remove { spot.shift = CGPoint(x: hold.spot.shift.x - dx, y: hold.spot.shift.y - dy) }
      }
      healDraft = spot
      overlay.needsDisplay = true
      return true
    }
    return false
  }
  /// Whether the press let go was 修复's: the stroke painted out, or the spot moved kept.
  func endHeal() -> Bool {
    if let draft = healSampleDraft, let model, let frame = model.selected {
      healSampleDraft = nil
      let a = healScreen(draft.from, frame), b = healScreen(draft.to, frame)
      // A click (under a few points): from anywhere again.
      model.setHealSample(hypot(a.x - b.x, a.y - b.y) < 4 ? nil : healArea(draft.from, draft.to))
      needsDisplay = true
      return true
    }
    if let stroke = healStroke {
      healStroke = nil
      healStrokeStart = nil
      model?.addHeal(path: stroke)
      return true
    }
    if let hold = healHold {
      healHold = nil
      if let moved = healDraft, moved != hold.spot {
        model?.replaceHeal(moved, name: hold.source ? "换修复取样处" : "移动修复", key: UUID().uuidString)
      }
      healDraft = nil
      return true
    }
    return false
  }
  /// 修复's keys, as Lightroom's: [ ] the brush's size (and the chosen spot's), with ⇧ its
  /// feather; / another source for the chosen spot; A 显示斑点.
  func healKey(_ event: NSEvent) -> Bool {
    guard let model, model.tool == .heal, model.singleView,
      event.modifierFlags.intersection([.command, .control, .option]).isEmpty
    else { return false }
    if [33, 30].contains(event.keyCode) {
      let up = event.keyCode == 30
      if event.modifierFlags.contains(.shift) {
        model.setHealBrush { $0.feather = max(0, min(1, (($0.feather + (up ? 0.1 : -0.1)) * 10).rounded() / 10)) }
      } else {
        let range = HealBrush.sizes
        model.setHealBrush { $0.size = max(range.lowerBound, min(range.upperBound, $0.size * (up ? 1.15 : 1 / 1.15))) }
      }
      needsDisplay = true
      return true
    }
    if event.charactersIgnoringModifiers?.lowercased() == "a", !event.modifierFlags.contains(.shift) {
      model.healVisualize.toggle()
      needsDisplay = true
      return true
    }
    if event.charactersIgnoringModifiers == "/", let id = model.healSelected {
      model.newHealSource(id)
      return true
    }
    // Esc lets the chosen spot go, then the tool; return puts the tool down. The zoom stays, as
    // the picture is often looked at close while it is repaired.
    if event.keyCode == 53 {
      if model.healSelected != nil {
        model.healSelected = nil
      } else {
        model.useTool(.select)
      }
      needsDisplay = true
      return true
    }
    if [36, 76].contains(event.keyCode) {
      model.useTool(.select)
      needsDisplay = true
      return true
    }
    return false
  }

  // MARK: Marks

  /// The frame's spots on the picture: each outlined, the chosen one with its source dashed and a
  /// line from the source to it (内容识别's have none); the stroke being painted; and the brush
  /// where the pointer is.
  func drawHeals(_ frame: FilmFrame) {
    guard let model else { return }
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSBezierPath(rect: imageRect).addClip()
    var spots = frame.heals ?? []
    if let draft = healDraft, let j = spots.firstIndex(where: { $0.id == draft.id }) { spots[j] = draft }
    for s in spots {
      let chosen = s.id == model.healSelected
      guard let target = healOutline(s.path, radius: s.radius, frame) else { continue }
      outline(target, width: chosen ? 1.5 : 1, alpha: chosen ? 1 : 0.6, dashed: false)
      guard chosen, s.mode != .remove else { continue }
      let moved = s.path.map { CGPoint(x: $0.x + s.shift.x, y: $0.y + s.shift.y) }
      guard let source = healOutline(moved, radius: s.radius, frame) else { continue }
      outline(source, width: 1.5, alpha: 1, dashed: true)
      // From the source to the spot, between their rims, with a head at the spot.
      let a = healScreen(moved[0], frame), b = healScreen(s.anchor, frame), r = healScreenRadius(s.radius, at: s.anchor, frame)
      let length = hypot(b.x - a.x, b.y - a.y)
      if length > 2 * r + 8 {
        let ux = (b.x - a.x) / length, uy = (b.y - a.y) / length
        let from = CGPoint(x: a.x + ux * r, y: a.y + uy * r), to = CGPoint(x: b.x - ux * r, y: b.y - uy * r)
        let line = NSBezierPath()
        line.move(to: from)
        line.line(to: to)
        line.move(to: CGPoint(x: to.x - ux * 7 - uy * 4, y: to.y - uy * 7 + ux * 4))
        line.line(to: to)
        line.line(to: CGPoint(x: to.x - ux * 7 + uy * 4, y: to.y - uy * 7 - ux * 4))
        line.lineCapStyle = .round
        line.lineJoinStyle = .round
        outline(line, width: 1.5, alpha: 1, dashed: false)
      }
    }
    // The chosen 内容识别 spot's sample area, or the one being dragged out.
    let area = healSampleDraft.map { healArea($0.from, $0.to) } ?? model.selectedHeal?.sampleArea
    if let area {
      let corners = [CGPoint(x: area.minX, y: area.minY), CGPoint(x: area.maxX, y: area.minY), CGPoint(x: area.maxX, y: area.maxY), CGPoint(x: area.minX, y: area.maxY)]
      let path = NSBezierPath()
      for (k, c) in corners.enumerated() {
        let q = healScreen(c, frame)
        if k == 0 { path.move(to: q) } else { path.line(to: q) }
      }
      path.close()
      outline(path, width: 1.5, alpha: 1, dashed: true)
    }
    let radius = model.healRadius(frame, size: model.healBrush.size)
    if let stroke = healStroke, let painted = healOutline(stroke, radius: radius, frame) {
      NSColor.white.withAlphaComponent(0.22).setFill()
      painted.fill()
      outline(painted, width: 1.5, alpha: 1, dashed: false)
    }
    // The brush under the pointer, its soft edge's inner bound dashed.
    if healStroke == nil, healHold == nil, let h = hover, imageRect.contains(h), let s = healPoint(h) {
      let r = healScreenRadius(radius, at: s, frame)
      outline(NSBezierPath(ovalIn: CGRect(x: h.x - r, y: h.y - r, width: 2 * r, height: 2 * r)), width: 1, alpha: 0.9, dashed: false)
      let inner = r * CGFloat(1 - model.healBrush.feather)
      if model.healBrush.feather > 0.05, inner > 3 {
        outline(NSBezierPath(ovalIn: CGRect(x: h.x - inner, y: h.y - inner, width: 2 * inner, height: 2 * inner)), width: 1, alpha: 0.6, dashed: true)
      }
    }
  }
  /// The box two corners span, in the frame's coordinates.
  func healArea(_ a: CGPoint, _ b: CGPoint) -> CGRect {
    CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
  }
  /// 显示斑点's layer over the picture while 修复 is in hand with it on, else hidden: on a layer of its
  /// own, so the brush moving over it redraws only the marks.
  func placeHealVisual() {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }
    guard let model, model.singleView, model.tool == .heal, model.healVisualize, let picture = shown,
      let visual = healVisualized(picture, level: model.healVisualizeLevel)
    else {
      if !healVisualLayer.isHidden { healVisualLayer.isHidden = true }
      return
    }
    if (healVisualLayer.contents as AnyObject?) !== visual { healVisualLayer.contents = visual }
    if healVisualLayer.frame != imageRect { healVisualLayer.frame = imageRect }
    healVisualLayer.isHidden = false
  }
  /// The picture as 显示斑点 shows it, kept for the picture and the level.
  private func healVisualized(_ picture: CGImage, level: Double) -> CGImage? {
    if let kept = healVisual, kept.source === picture, kept.level == level { return kept.image }
    guard let image = HealVisual.spots(picture, level: level) else { return nil }
    healVisual = (picture, level, image)
    return image
  }
  /// A mark in white over a dark rim, legible on any picture.
  private func outline(_ path: NSBezierPath, width: CGFloat, alpha: CGFloat, dashed: Bool) {
    path.setLineDash(nil, count: 0, phase: 0)
    path.lineWidth = width + 2
    NSColor.black.withAlphaComponent(0.45 * alpha).setStroke()
    path.stroke()
    path.lineWidth = width
    if dashed { path.setLineDash([4, 3], count: 2, phase: 0) }
    NSColor.white.withAlphaComponent(alpha).setStroke()
    path.stroke()
    path.setLineDash(nil, count: 0, phase: 0)
  }
}

/// 显示斑点, as Lightroom's Visualize Spots: the picture's fine detail alone (its brightness less
/// itself blurred a little, either way), white where it is more than the level lets through, on
/// black, so specks of dust, hairs and scratches stand out of the smooth film round them.
enum HealVisual {
  static let context = CIContext(options: [.workingColorSpace: NSNull(), .cacheIntermediates: false])
  /// `level` 0 shows only the strongest detail, 1 nearly all of it.
  static func spots(_ picture: CGImage, level: Double) -> CGImage? {
    let input = CIImage(cgImage: picture)
    let grey = input.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0, kCIInputContrastKey: 1])
    let blurred = grey.clampedToExtent().applyingGaussianBlur(sigma: 2.5).cropped(to: input.extent)
    let detail = grey.applyingFilter("CIDifferenceBlendMode", parameters: [kCIInputBackgroundImageKey: blurred])
    let t = max(0, min(1, level))
    // Halfway shows sharp specks and edges only, the film's texture mostly black.
    let threshold = 0.012 + 0.3 * (1 - t) * (1 - t)
    let marked = detail.applyingFilter("CIColorThreshold", parameters: ["inputThreshold": threshold])
    return context.createCGImage(marked, from: input.extent, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
  }
}
