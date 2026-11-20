import CoreGraphics
import Foundation

/// 修复 over MCP: an assistant paints out a spot, a stroke or a thing on the selected frame (内容识别,
/// 修复 or 仿制, as the user does with Q), lists the spots, gives one another source or another
/// way of laying it, and takes them away, all as the app's own edits, so ⌘Z takes each back.
/// Points are where they are seen in the single view, 0–1 from its top left.
extension MCPTools {
  private static func healNumber(_ text: String, _ range: ClosedRange<Double>) -> [String: Any] {
    ["type": "number", "minimum": range.lowerBound, "maximum": range.upperBound, "description": text]
  }
  static let healTools: [Tool] = [
    Tool(name: "heal_add", description: "在选中的这张上去掉一个污点、一条划痕或一样杂物，像 App 里的「修复」（Q）：points 是 [[x, y], …]，单张视图里看到的位置（0–1，左上为原点）；一个点是一个圆点，几个点连成一笔。mode：remove 内容识别（默认：从四周的胶片取一块块小片拼过来，适合跨过不同东西的杂物，比如电线、路牌、行人）、heal 修复（取旁边一块的颗粒，颜色和明暗按四周接上，适合天空、墙上的斑点）、clone 仿制（原样拷过来）。size 是笔刷直径占画面长边的比例（0.002–0.3，省略时用 App 里笔刷的大小）；笔刷要把整个东西连同一圈边盖住，盖不住的部分会被当成四周、留下痕迹。回报这一处的序号、像素大小，以及修复、仿制取样的地方。补在胶片的原始读数上，②、③、导出都是修好的。可用 undo 撤销。", properties: [
      "points": ["type": "array", "minItems": 1, "maxItems": 200, "description": "[[x, y], …]，0 到 1",
        "items": ["type": "array", "items": ["type": "number", "minimum": 0, "maximum": 1], "minItems": 2, "maxItems": 2]],
      "mode": ["type": "string", "enum": ["remove", "heal", "clone"], "description": "remove 内容识别（默认）、heal 修复、clone 仿制"],
      "size": healNumber("笔刷直径，占画面长边的比例", 0.002...0.3),
      "sample_area": ["type": "array", "items": ["type": "number", "minimum": 0, "maximum": 1], "minItems": 4, "maxItems": 4,
        "description": "只用于 remove：[x0, y0, x1, y1]，单张视图里的一块（0–1），只从这里取小片（像 Lightroom 的 ⌘ 拖出取样区）"],
    ], required: ["points"]),
    Tool(name: "heal_list", description: "列出选中的这张的修复：序号、模式、位置（单张视图里，0–1）、像素大小、羽化、不透明度，修复和仿制还有取样的地方。只读。", properties: [:]),
    Tool(name: "heal_refresh", description: "给选中的这张的第 index 处（heal_list 的序号，从 1 起）换一个取样的地方（修复、仿制），或换一种补法（内容识别，像 Lightroom 的「刷新」）。可用 undo 撤销。", properties: [
      "index": ["type": "integer", "minimum": 1, "description": "heal_list 里的序号"],
    ], required: ["index"]),
    Tool(name: "heal_delete", description: "删掉选中的这张的第 index 处修复（heal_list 的序号，从 1 起）；all 为 true 时删掉这一张的全部修复。可用 undo 撤销。", properties: [
      "index": ["type": "integer", "minimum": 1, "description": "heal_list 里的序号"],
      "all": ["type": "boolean", "description": "true：全部删掉"],
    ]),
  ]

  /// A point seen in the single view, in the frame's spot coordinates; and back.
  private static func spotPoint(_ p: CGPoint, _ frame: FilmFrame, _ model: AppModel) -> CGPoint {
    let q = ImageGeometry.raw(p, settings: frame.adjustments, aspect: model.shownAspect(frame))
    return CGPoint(x: frame.rect.x + q.x * frame.rect.width, y: frame.rect.y + q.y * frame.rect.height)
  }
  private static func seenPoint(_ s: CGPoint, _ frame: FilmFrame, _ model: AppModel) -> [Double] {
    let q = CGPoint(x: (s.x - frame.rect.x) / frame.rect.width, y: (s.y - frame.rect.y) / frame.rect.height)
    let d = ImageGeometry.display(q, settings: frame.adjustments, aspect: model.shownAspect(frame))
    return [(Double(d.x) * 1000).rounded() / 1000, (Double(d.y) * 1000).rounded() / 1000]
  }
  private static func describe(_ spot: HealSpot, _ index: Int, _ frame: FilmFrame, _ model: AppModel) -> [String: Any] {
    let mode = ["内容识别": "remove", "修复": "heal", "仿制": "clone"][spot.mode.rawValue] ?? "heal"
    var d: [String: Any] = [
      "index": index, "mode": mode, "points": spot.path.map { seenPoint($0, frame, model) },
      "feather": (spot.feather * 100).rounded() / 100, "opacity": (spot.opacity * 100).rounded() / 100,
    ]
    if let long = model.frameLongSidePixels(frame) {
      let size = spot.radius * 2 / max(frame.rect.width, frame.rect.height / max(1e-6, model.healAspect(frame)))
      d["diameter_pixels"] = Int((size * long).rounded())
    }
    if spot.mode != .remove { d["source"] = spot.path.map { seenPoint(CGPoint(x: $0.x + spot.shift.x, y: $0.y + spot.shift.y), frame, model) } }
    return d
  }

  static func runHeal(_ name: String, _ arguments: [String: Any], _ model: AppModel) throws -> [[String: Any]] {
    func say(_ text: String) -> [[String: Any]] { [["type": "text", "text": text]] }
    func spot(_ arguments: [String: Any]) throws -> (Int, HealSpot) {
      guard let index = (arguments["index"] as? NSNumber)?.intValue else { throw DeskError.message("需要 index（heal_list 的序号，从 1 起）。") }
      return try onMain {
        guard let frame = model.selected else { throw DeskError.message("没有选中的画面。") }
        let all = frame.heals ?? []
        guard index >= 1, index <= all.count else { throw DeskError.message("这一张有 \(all.count) 处修复，没有第 \(index) 处。") }
        return (index, all[index - 1])
      }
    }
    switch name {
    case "heal_add":
      guard let list = arguments["points"] as? [[Any]], !list.isEmpty else { throw DeskError.message("需要 points：[[x, y], …]。") }
      let seen = try list.map { pair -> CGPoint in
        guard pair.count == 2, let x = (pair[0] as? NSNumber)?.doubleValue, let y = (pair[1] as? NSNumber)?.doubleValue,
          (0...1).contains(x), (0...1).contains(y)
        else { throw DeskError.message("每个点要是 0 到 1 之间的 [x, y]。") }
        return CGPoint(x: x, y: y)
      }
      let mode: HealMode
      switch arguments["mode"] as? String ?? "remove" {
      case "remove": mode = .remove
      case "heal": mode = .heal
      case "clone": mode = .clone
      default: throw DeskError.message("mode 只能是 remove、heal 或 clone。")
      }
      var seenArea: [CGPoint]?
      if let a = arguments["sample_area"] as? [Any] {
        let v = a.compactMap { ($0 as? NSNumber)?.doubleValue }
        guard v.count == 4, v.allSatisfy({ (0...1).contains($0) }), v[2] > v[0], v[3] > v[1] else {
          throw DeskError.message("sample_area 要是 0 到 1 之间的 [x0, y0, x1, y1]，x1 > x0、y1 > y0。")
        }
        seenArea = [CGPoint(x: v[0], y: v[1]), CGPoint(x: v[2], y: v[1]), CGPoint(x: v[2], y: v[3]), CGPoint(x: v[0], y: v[3])]
      }
      let size = (arguments["size"] as? NSNumber)?.doubleValue
      if let size, !HealBrush.sizes.contains(size) { throw DeskError.message("size 要在 0.002 到 0.3 之间。") }
      return try onMain {
        guard let frame = model.selected else { throw DeskError.message("没有选中的画面。先在 App 里打开工程，或用 select_frame。") }
        let before = frame.heals?.count ?? 0
        let kept = model.healBrush
        model.healBrush.mode = mode
        if let size { model.healBrush.size = size }
        // The brush the assistant asked for, not the user's next one.
        defer {
          model.healBrush.mode = kept.mode
          model.healBrush.size = kept.size
        }
        // The area's corners in the frame's coordinates, and the box round them.
        let area = seenArea.map { corners -> CGRect in
          let c = corners.map { spotPoint($0, frame, model) }
          let xs = c.map(\.x), ys = c.map(\.y)
          return CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
        }
        model.addHeal(path: seen.map { spotPoint($0, frame, model) }, sampleArea: area)
        guard let now = model.selected, let all = now.heals, all.count > before, let made = all.last else {
          throw DeskError.message("没有修：\(model.status)")
        }
        var reply = describe(made, all.count, now, model)
        reply["said"] = "已\(made.mode.rawValue)一处（第 \(all.count) 处）。可用 preview 看结果，undo 撤销。"
        return text(reply)
      }
    case "heal_list":
      return try onMain {
        guard let frame = model.selected else { throw DeskError.message("没有选中的画面。") }
        let all = frame.heals ?? []
        return text(["frame": frame.name, "count": all.count, "spots": all.enumerated().map { describe($0.element, $0.offset + 1, frame, model) }])
      }
    case "heal_refresh":
      let (index, chosen) = try spot(arguments)
      return try onMain {
        let was = chosen
        model.newHealSource(chosen.id)
        guard let frame = model.selected, let now = frame.heals?.first(where: { $0.id == chosen.id }), now != was else {
          throw DeskError.message("没有换：\(model.status)")
        }
        var reply = describe(now, index, frame, model)
        reply["said"] = now.mode == .remove ? "第 \(index) 处换了一种补法。" : "第 \(index) 处换了一处取样。"
        return text(reply)
      }
    case "heal_delete":
      if arguments["all"] as? Bool == true {
        let n: Int = try onMain {
          guard let frame = model.selected else { throw DeskError.message("没有选中的画面。") }
          let n = frame.heals?.count ?? 0
          model.clearHeals()
          return n
        }
        return say(n > 0 ? "删掉了这一张的 \(n) 处修复。可用 undo 撤销。" : "这一张没有修复。")
      }
      let (index, chosen) = try spot(arguments)
      onMain { model.deleteHeal(chosen.id) }
      return say("删掉了第 \(index) 处修复。可用 undo 撤销。")
    default:
      throw DeskError.message("没有名为 \(name) 的工具。")
    }
  }
}
