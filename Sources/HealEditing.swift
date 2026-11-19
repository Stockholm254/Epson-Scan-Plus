import CoreGraphics
import Foundation

/// 修复's brush for the next spot, as Lightroom's Remove tool keeps its own: the mode, the size
/// (its diameter, a share of the frame's longer side), the feather and the opacity.
struct HealBrush: Equatable {
  var mode: HealMode = .heal
  var size = 0.03
  var feather = 0.5
  var opacity = 1.0
  static let sizes = 0.002...0.3
}

/// The frames' spots painted out with 修复: made, moved, given another source, changed and taken
/// away, each an edit of its own; and repaired as each frame is read.
extension AppModel {
  /// `image`, the frame's pixels as read with its dust filled, with its spots repaired. The last
  /// few repaired pictures are kept, so a slider dragged over the frame does not repair it each step.
  func healed(_ image: CGImage, _ frame: FilmFrame) -> CGImage {
    guard let heals = frame.heals, !heals.isEmpty else { return image }
    let provider = image.dataProvider.map { "\(ObjectIdentifier($0))" } ?? "-"
    let key = "\(frame.id) \(frame.rect) \(image.width)x\(image.height) \(provider) \(heals.signature)"
    if let kept = DustKept.heals.image(key) { return kept }
    let repaired = HealFill.apply(heals, to: image, rect: frame.rect)
    // Full resolution is kept by the zoom on its own.
    if image.width * image.height <= 16_000_000 { DustKept.heals.keep(repaired, key) }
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

  /// Paints out `path` (in the selected frame's coordinates; one point, a round spot) with the
  /// brush, its source found nearby, as one edit.
  func addHeal(path: [CGPoint]) {
    guard let i = selectedIndex, !path.isEmpty else { return }
    let frame = frames[i], prior = frame.heals ?? []
    var spot = HealSpot(
      mode: healBrush.mode, path: path, radius: healRadius(frame, size: healBrush.size),
      feather: healBrush.feather, opacity: healBrush.opacity, shift: .zero)
    guard let ground = healGround(frame, prior: prior) else {
      status = "读不到这一张，修复不了"
      return
    }
    guard let shift = HealFill.findShift(for: spot, in: ground.image, rect: frame.rect, avoiding: ground.dust, spots: prior) else {
      status = "这里找不到能取样的地方：笔刷太大，或太靠近画面边缘；换小一点的笔刷再试"
      return
    }
    spot.shift = shift
    recordEdit("修复", key: UUID().uuidString)
    frames[i].heals = prior + [spot]
    healSelected = spot.id
    status = "\(spot.mode.rawValue)了一处 · 拖虚线圈换取样的地方，/ 自动换一处"
    healChanged()
  }

  /// The spot `spot.id` of the selected frame put back as `spot` (moved, its source dragged, its
  /// size or opacity changed), as one edit named `name`; `key` joins edits made in a run.
  func replaceHeal(_ spot: HealSpot, name: String, key: String? = nil) {
    guard let i = selectedIndex, let j = frames[i].heals?.firstIndex(where: { $0.id == spot.id }), frames[i].heals?[j] != spot else { return }
    recordEdit(name, key: key)
    frames[i].heals?[j] = spot
    healChanged()
  }

  /// A spot of the selected frame given another source, as Lightroom's /: the best place left once
  /// the one it has is ruled out too.
  func newHealSource(_ id: UUID) {
    guard let i = selectedIndex, let all = frames[i].heals, let j = all.firstIndex(where: { $0.id == id }) else { return }
    let frame = frames[i], spot = all[j]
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
