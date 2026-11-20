import CoreGraphics
import Foundation

/// 修复's brush for the next spot, as Lightroom's Remove tool keeps its own: the mode, the size
/// (its diameter, a share of the frame's longer side), the feather and the opacity.
struct HealBrush: Equatable {
  /// 内容识别 first, as Lightroom's Remove tool starts.
  var mode: HealMode = .remove
  var size = 0.03
  var feather = 0.5
  var opacity = 1.0
  static let sizes = 0.002...0.3
}

/// The frames' spots painted out with 修复: made, moved, given another source, changed and taken
/// away, each an edit of its own; and repaired as each frame is read.
extension AppModel {
  /// `image`, the frame's pixels as read with its dust filled, with its spots repaired. The last
  /// few repaired pictures are kept, so a slider dragged over the frame does not repair it each step;
  /// and how each was repaired, so a spot added or changed repairs that one (and those after it).
  func healed(_ image: CGImage, _ frame: FilmFrame) -> CGImage {
    guard let heals = frame.heals, !heals.isEmpty else { return image }
    let provider = image.dataProvider.map { "\(ObjectIdentifier($0))" } ?? "-"
    let base = "\(frame.id) \(frame.rect) \(image.width)x\(image.height) \(provider)"
    let key = base + " " + heals.signature
    if let kept = DustKept.heals.image(key) { return kept }
    // Full resolution is kept by the zoom on its own, and repaired whole.
    guard image.width * image.height <= 16_000_000 else { return HealFill.apply(heals, to: image, rect: frame.rect) }
    let repaired = HealFill.apply(heals, to: image, rect: frame.rect, keeping: base)
    DustKept.heals.keep(repaired, key)
    return repaired
  }

  /// The width over the height, in pixels, of the coordinates the frame's spots are in (its file's,
  /// or the preview's): a spot's radius, in their width, is this much more of their height.
  func healAspect(_ frame: FilmFrame) -> Double {
    if let path = frame.sourcePath {
      let px = filePixels(path)
      if px.width > 0, px.height > 0 { return Double(px.width / px.height) }
    }
    if let a = frameAspect(frame), frame.rect.width > 0, frame.rect.height > 0 { return a * frame.rect.height / frame.rect.width }
    return 1
  }
  /// The brush's radius on `frame`, in its coordinates' width, for a brush `size` of its longer side across.
  func healRadius(_ frame: FilmFrame, size: Double) -> Double {
    let a = healAspect(frame)
    return size / 2 * max(frame.rect.width, frame.rect.height / max(1e-6, a))
  }
  /// The selected frame's spot chosen on the canvas.
  var selectedHeal: HealSpot? {
    guard let id = healSelected else { return nil }
    return selected?.heals?.first { $0.id == id }
  }

  /// What a new spot's source is looked for on: the frame as read with its dust filled and `prior`
  /// spots repaired, at the size the view reads; and where else not to take it from.
  private func healGround(_ frame: FilmFrame, prior: [HealSpot]) -> (image: CGImage, dust: [CGRect])? {
    var f = frame
    f.heals = prior
    guard let image = try? source(for: f, maxDimension: 3000, raw: true) else { return nil }
    return (image, frame.dust.map { $0.on ? $0.spots.filter(\.filled).map(\.box.cg) : [] } ?? [])
  }

  /// `spot` given what it repairs from, on `frame` with the spots `prior` to it repaired and clear
  /// of `others`: for Heal and Clone a source nearby; for 内容识别 its patches. False, with what
  /// went wrong said, when there is none.
  private func prepare(_ spot: inout HealSpot, _ frame: FilmFrame, prior: [HealSpot], others: [HealSpot]) -> Bool {
    guard let ground = healGround(frame, prior: prior) else {
      status = "读不到这一张，修复不了"
      return false
    }
    guard let ready = Self.prepared(spot, on: ground.image, rect: frame.rect, dust: ground.dust, others: others) else {
      status = spot.mode == .remove
        ? "这里周围没有能取样的胶片：笔刷太大，或太靠近画面边缘；换小一点的笔刷再试"
        : "这里找不到能取样的地方：笔刷太大，或太靠近画面边缘；换小一点的笔刷再试"
      return false
    }
    spot = ready
    return true
  }
  /// `spot` with what it repairs from found on `ground` (a picture covering `rect`), clear of the
  /// boxes `dust` and the `others`: a source, or 内容识别's patches. Nil where there is none. Off
  /// the main thread too.
  static func prepared(_ spot: HealSpot, on ground: CGImage, rect: NormalRect, dust: [CGRect], others: [HealSpot]) -> HealSpot? {
    var spot = spot
    if spot.mode == .remove {
      guard let buffer = HealBuffer(ground),
        let field = HealSynth.field(for: spot, in: buffer, rect: rect, avoiding: dust, spots: others, seed: spot.seed ?? 0)
      else { return nil }
      spot.field = field
      spot.shift = .zero
      return spot
    }
    guard let shift = HealFill.findShift(for: spot, in: ground, rect: rect, avoiding: dust, spots: others) else { return nil }
    spot.shift = shift
    spot.field = nil
    return spot
  }

  /// 同步修复, as Lightroom syncs its spot removal: the selected frame's spots given to `ids`, each
  /// finding its own source (or patches) on that frame, off the main thread, as one edit. A copy
  /// shot's spots stay where they are on its file (the camera's and the light's dust are in the
  /// same place on each); a scan's go to the same place in each frame. What a frame had synced
  /// from these spots before is replaced; its own spots stay.
  func syncHeals(to ids: Set<UUID>) {
    guard healSync == nil, let from = selected, let spots = from.heals, !spots.isEmpty else { return }
    let targets = frames.filter { ids.contains($0.id) && $0.id != from.id }
    guard !targets.isEmpty else { return }
    let originals = Set(spots.map { $0.copiedFrom ?? $0.id })
    healSync = "同步修复…"
    let ownFile = from.sourcePath != nil
    DispatchQueue.global(qos: .userInitiated).async {
      var results = [(UUID, [HealSpot])]()
      for (n, frame) in targets.enumerated() {
        DispatchQueue.main.async { self.healSync = "同步修复：第 \(n + 1) / \(targets.count) 张" }
        let own = (frame.heals ?? []).filter { !originals.contains($0.copiedFrom ?? UUID()) }
        guard let ground = self.healGround(frame, prior: own) else { continue }
        let aspect = DispatchQueue.main.sync { self.healAspect(frame) }
        var placed = [HealSpot]()
        for spot in spots {
          var copy = spot
          copy.id = UUID()
          copy.copiedFrom = spot.copiedFrom ?? spot.id
          if !(ownFile && frame.sourcePath != nil) {
            // The same place in this frame.
            let a = from.rect, b = frame.rect
            copy.path = spot.path.map { CGPoint(x: b.x + ($0.x - a.x) / a.width * b.width, y: b.y + ($0.y - a.y) / a.height * b.height) }
            copy.radius = spot.radius * b.width / a.width
          }
          // On the frame's picture, or not given to it.
          let box = copy.box(aspect: aspect)
          guard box.intersects(frame.rect.cg.insetBy(dx: -copy.radius, dy: -copy.radius)) else { continue }
          copy.shift = .zero
          copy.field = nil
          if let ready = Self.prepared(copy, on: ground.image, rect: frame.rect, dust: ground.dust, others: own + placed) { placed.append(ready) }
        }
        results.append((frame.id, own + placed))
      }
      DispatchQueue.main.async {
        self.healSync = nil
        // Each sync an edit of its own, however soon after another.
        self.recordEdit("同步修复", key: UUID().uuidString)
        var given = 0
        for (id, heals) in results {
          guard let i = self.frames.firstIndex(where: { $0.id == id }) else { continue }
          self.frames[i].heals = heals.isEmpty ? nil : heals
          given += heals.filter { $0.copiedFrom != nil && originals.contains($0.copiedFrom!) }.count
        }
        self.status = "已把第 \(from.name) 张的 \(spots.count) 处修复同步到 \(results.count) 张（共 \(given) 处）· ⌘Z 撤销"
        self.refresh()
        self.updateThumbnails()
        self.saveProject()
      }
    }
  }

  /// Paints out `path` (in the selected frame's coordinates; one point, a round spot) with the
  /// brush, its source (or its patches, from `sampleArea` where given) found nearby, as one edit.
  func addHeal(path: [CGPoint], sampleArea: CGRect? = nil) {
    guard let i = selectedIndex, !path.isEmpty else { return }
    let frame = frames[i], prior = frame.heals ?? []
    var spot = HealSpot(
      mode: healBrush.mode, path: path, radius: healRadius(frame, size: healBrush.size),
      feather: healBrush.feather, opacity: healBrush.opacity, shift: .zero)
    if spot.mode == .remove { spot.sampleArea = sampleArea }
    guard prepare(&spot, frame, prior: prior, others: prior) else { return }
    recordEdit("修复", key: UUID().uuidString)
    frames[i].heals = prior + [spot]
    healSelected = spot.id
    status = spot.mode == .remove
      ? "内容识别了一处 · 不满意按 / 换一种补法"
      : "\(spot.mode.rawValue)了一处 · 拖虚线圈换取样的地方，/ 自动换一处"
    healChanged()
  }

  /// The spot `spot.id` of the selected frame put back as `spot` (moved, its source dragged, its
  /// size or opacity changed), as one edit named `name`; `key` joins edits made in a run.
  func replaceHeal(_ spot: HealSpot, name: String, key: String? = nil) {
    guard let i = selectedIndex, let all = frames[i].heals, let j = all.firstIndex(where: { $0.id == spot.id }), all[j] != spot else { return }
    var spot = spot
    let old = all[j]
    // What it repairs from found again where it no longer fits: 内容识别's patches once the spot
    // moves, grows or shrinks, or becomes 内容识别; a source once it stops being 内容识别.
    let again = spot.mode == .remove
      ? spot.field == nil || old.mode != .remove || old.path != spot.path || old.radius != spot.radius || old.sampleArea != spot.sampleArea
      : old.mode == .remove || spot.shift == .zero
    if again {
      let others = all.enumerated().filter { $0.offset != j }.map(\.element)
      guard prepare(&spot, frames[i], prior: Array(all[..<j]), others: others) else { return }
    }
    recordEdit(name, key: key)
    frames[i].heals?[j] = spot
    healChanged()
  }

  /// A spot of the selected frame given another source, as Lightroom's /: the best place left once
  /// the one it has is ruled out too.
  func newHealSource(_ id: UUID) {
    guard let i = selectedIndex, let all = frames[i].heals, let j = all.firstIndex(where: { $0.id == id }) else { return }
    let frame = frames[i], spot = all[j]
    if spot.mode == .remove {
      // 内容识别 has no source: its patches laid another way (Lightroom's 刷新).
      var changed = spot
      changed.seed = (spot.seed ?? 0) + 1
      let others = all.enumerated().filter { $0.offset != j }.map(\.element)
      guard prepare(&changed, frame, prior: Array(all[..<j]), others: others) else { return }
      replaceHeal(changed, name: "换一种补法", key: UUID().uuidString)
      status = "换了一种补法"
      return
    }
    guard let ground = healGround(frame, prior: Array(all[..<j])) else { return }
    // Clear of the other spots and of where it takes from now.
    var now = spot
    now.path = spot.path.map { CGPoint(x: $0.x + spot.shift.x, y: $0.y + spot.shift.y) }
    let others = all.enumerated().filter { $0.offset != j }.map(\.element) + [now]
    guard let shift = HealFill.findShift(for: spot, in: ground.image, rect: frame.rect, avoiding: ground.dust, spots: others) else {
      status = "附近没有别的地方可以取样"
      return
    }
    var changed = spot
    changed.shift = shift
    replaceHeal(changed, name: "换修复取样处", key: UUID().uuidString)
    status = "换了一处取样"
  }

  /// The chosen 内容识别 spot's sample area (⌘-dragged, in the frame's coordinates): its patches
  /// found again from there only; nil from anywhere round it again.
  func setHealSample(_ area: CGRect?) {
    guard var spot = selectedHeal, spot.mode == .remove, spot.sampleArea != area else { return }
    spot.sampleArea = area
    replaceHeal(spot, name: area == nil ? "清除取样区" : "设取样区", key: UUID().uuidString)
    if selectedHeal?.sampleArea == area {
      status = area == nil ? "取样区清除了：从四周取" : "只从取样区里取 · ⌘ 点一下清除"
    }
  }

  /// Takes a spot of the selected frame away.
  func deleteHeal(_ id: UUID) {
    guard let i = selectedIndex, let j = frames[i].heals?.firstIndex(where: { $0.id == id }) else { return }
    recordEdit("删掉修复", key: UUID().uuidString)
    frames[i].heals?.remove(at: j)
    if frames[i].heals?.isEmpty == true { frames[i].heals = nil }
    if healSelected == id { healSelected = nil }
    status = "删掉了一处修复"
    healChanged()
  }

  /// Takes all of the selected frame's spots away, as one edit (Lightroom's 重置修复).
  func clearHeals() {
    guard let i = selectedIndex, let n = frames[i].heals?.count, n > 0 else { return }
    recordEdit("清除修复", key: UUID().uuidString)
    frames[i].heals = nil
    healSelected = nil
    status = "清除了这一张的 \(n) 处修复"
    healChanged()
  }

  /// The brush's mode, feather or opacity changed: the spot chosen, if any, changes with it, as in
  /// Lightroom; dragged, the changes are one edit.
  func setHealBrush(_ change: (inout HealBrush) -> Void) {
    var brush = healBrush
    change(&brush)
    guard brush != healBrush else { return }
    let was = healBrush
    healBrush = brush
    guard var spot = selectedHeal, let frame = selected else { return }
    spot.mode = brush.mode
    spot.feather = brush.feather
    spot.opacity = brush.opacity
    if brush.size != was.size { spot.radius = healRadius(frame, size: brush.size) }
    replaceHeal(spot, name: "改修复", key: "heal-brush-\(spot.id)")
  }

  private func healChanged() {
    refresh()
    updateThumbnails()
    saveProject()
  }
}

extension DustKept {
  /// The last few pictures with their spots repaired, by what they were repaired from.
  static let heals = DustKept()
}

extension AppModel {
  /// The frame's longer side in its own pixels: its file's where it has one, else its scan's.
  func frameLongSidePixels(_ frame: FilmFrame) -> Double? {
    if let path = frame.sourcePath {
      let px = filePixels(path)
      if px.width > 0 { return Double(max(frame.rect.width * px.width, frame.rect.height * px.height)) }
    }
    if let mm = frameMM(frame), let dpi = frame.scanDPI, dpi > 0 { return Double(max(mm.width, mm.height)) / 25.4 * Double(dpi) }
    return nil
  }
}
