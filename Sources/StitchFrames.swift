import Foundation

/// A frame stitched from several (`FilmFrame.stitch`): what it was made from.
struct StitchInfo: Codable, Equatable {
  /// The tiles' pictures, in the order stitched: a name where it lies beside the stitched picture
  /// (in the roll's Decoded folder), else the whole path.
  var tiles: [String]
  /// The flat field the tiles were divided by, which the stitched picture already is: a slide read
  /// in its camera's colour still takes its white from it (`AppModel.cameraReading`).
  var flatID: String?
}

extension FilmFrame {
  /// The tiles a stitched frame was made from, as files; none for any other frame.
  var stitchTiles: [URL] {
    guard let stitch, let path = sourcePath else { return [] }
    let folder = URL(fileURLWithPath: path).deletingLastPathComponent()
    return stitch.tiles.map { $0.contains("/") ? URL(fileURLWithPath: $0) : folder.appendingPathComponent($0) }
  }
}

/// 接片 in a roll: copies of one film shot as a row of overlapping tiles (`Stitch`) put together
/// into one frame in their place.
extension AppModel {
  static let stitchQueue = DispatchQueue(label: "epscan.stitch", qos: .userInitiated, autoreleaseFrequency: .workItem)

  /// Whether the frames chosen look like tiles to stitch, for showing the command at all: copies
  /// read from the camera's sensor, more than one.
  func offersStitch(_ chosen: [FilmFrame]) -> Bool { chosen.count > 1 && chosen.allSatisfy { $0.sensorRead == true } }

  /// Why the frames chosen cannot be stitched, in words; nil when they can.
  func stitchBlocked(_ chosen: [FilmFrame]) -> String? {
    guard chosen.count >= 2 else { return "接片要选至少两张（⌘ 或 ⇧ 点胶片条）" }
    guard chosen.allSatisfy({ $0.sensorRead == true && $0.sourcePath != nil }) else {
      return "只有相机联机翻拍、从传感器读出的画面能接片"
    }
    guard chosen.allSatisfy({ $0.stitch == nil }) else { return "接好的画面不能再接" }
    let blanks = blankFrameIDs
    guard !chosen.contains(where: { blanks.contains($0.id) }) else { return "空白帧（平场）不能接进去" }
    let sizes = chosen.map { pictureSize($0).map { "\($0.width)×\($0.height)" } ?? "?" }
    guard Set(sizes).count == 1, sizes[0] != "?" else { return "所选的几张大小不同（单张和像素位移混着），接不了" }
    guard chosen.allSatisfy({ $0.crosstalk == chosen[0].crosstalk }) else { return "所选的几张去串色不同，接不了" }
    return nil
  }

  /// The frames 接片 puts together: those chosen; one alone of a row 接片拍 shot stands for its row.
  var stitchChoice: [FilmFrame] {
    let chosen = selection
    guard chosen.count == 1, let mark = chosen[0].tile else { return chosen }
    let row = frames.filter { $0.tile?.group == mark.group }
    return row.count >= 2 ? row : chosen
  }

  /// 接片 asked for from a menu: the guide in its place, saying why, when the frames chosen cannot
  /// be stitched; the guide first, its 接片 key going on, the first time; else stitched at once.
  /// One tile of a row chosen alone, its row is chosen with it, to show what goes in.
  func requestStitch() {
    guard !isWorking else { return }
    let chosen = stitchChoice
    if chosen.count > selection.count, let first = chosen.first {
      selectedID = first.id
      alsoSelected = Set(chosen.dropFirst().map(\.id))
    }
    if let why = stitchBlocked(chosen) {
      stitchGuide = StitchGuideShowing(problem: why)
    } else if !preferences.stitchGuideSeen {
      stitchGuide = StitchGuideShowing(tiles: chosen.count)
    } else {
      stitchSelection()
    }
  }
  /// The guide alone (the Help menu, ① 采集).
  func showStitchGuide() { stitchGuide = StitchGuideShowing() }
  /// The guide's 接片 key: put away, not shown before 接片 again, the frames chosen stitched.
  func stitchFromGuide() {
    preferences.stitchGuideSeen = true
    stitchGuide = nil
    stitchSelection()
  }

  /// The frames chosen stitched (`stitch`).
  func stitchSelection() { stitch(selection.map(\.id)) }

  /// The frames `ids`, in the order shot, stitched into one frame in place of them: an edit ⌘Z
  /// undoes; the tiles' files stay in the roll's folder. The work goes on off the main thread, the
  /// status saying how far it is; asked for while another row is being stitched, it waits for it.
  func stitch(_ ids: [UUID]) {
    let chosen = Self.inOrderShot(frames, ids)
    if let why = stitchBlocked(chosen) {
      status = "接片：" + why
      return
    }
    if stitching {
      stitchesWaiting.append(chosen.map(\.id))
      status = "接片：这一格排在上一格后面（\(stitchesWaiting.count) 格在等）"
      return
    }
    guard !isWorking, let root = sessionURL else {
      if isWorking { status = "接片：等手上的事做完，再在胶片条上右键这几张「接片」" }
      return
    }
    let decoded = root.appendingPathComponent("Decoded", isDirectory: true)
    let made = ((try? FileManager.default.contentsOfDirectory(atPath: decoded.path)) ?? []).filter { $0.hasPrefix("Stitch-") }.count
    let out = Self.unused(decoded.appendingPathComponent(String(format: "Stitch-%03d.tif", made + 1)))
    let tiles = chosen.map { f in
      Stitch.Tile(url: URL(fileURLWithPath: f.sourcePath ?? ""), crosstalk: f.crosstalk, flat: f.flatField, area: f.pictureArea)
    }
    let ids = chosen.map(\.id)
    stitching = true
    status = "接片：\(chosen.count) 张…"
    Self.stitchQueue.async {
      let result = Result {
        try Stitch.run(tiles, to: out) { said in DispatchQueue.main.async { if self.stitching { self.status = said } } }
      }
      DispatchQueue.main.async {
        self.stitching = false
        guard self.sessionURL == root else {
          self.stitchesWaiting = []
          if case .success = result { self.status = "接片已写好（\(out.lastPathComponent)），但这时已换到别的卷，没有加进那一卷" }
          return
        }
        switch result {
        case .success(let report): self.addStitched(out, tiles: ids, report: report)
        case .failure(let error):
          self.status = "接片没有完成：" + error.localizedDescription
          self.errorText = "接片没有完成：\(error.localizedDescription)"
        }
        if !self.stitchesWaiting.isEmpty { self.stitch(self.stitchesWaiting.removeFirst()) }
      }
    }
  }

  /// The frames `ids` in the order shot: a row 接片拍 shot by its tiles' numbers, wherever they were
  /// moved to in the roll (roll 1153's 10 and 11, a row's second tile dragged before its first);
  /// any others in the roll's order, which is the order they came in.
  static func inOrderShot(_ frames: [FilmFrame], _ ids: [UUID]) -> [FilmFrame] {
    let wanted = Set(ids)
    let chosen = frames.filter { wanted.contains($0.id) }
    guard let group = chosen.first?.tile?.group, chosen.allSatisfy({ $0.tile?.group == group }),
      Set(chosen.compactMap(\.tile?.index)).count == chosen.count
    else { return chosen }
    return chosen.sorted { ($0.tile?.index ?? 0) < ($1.tile?.index ?? 0) }
  }

  /// The stitched picture at `url` as a frame in place of the tiles `ids`, where the first of them
  /// in the roll was: it keeps the first's settings (its film, base, balance and grading), read through the
  /// tiles' crosstalk; where something was picked on the first tile no longer holds on it.
  func addStitched(_ url: URL, tiles ids: [UUID], report: Stitch.Report) {
    let tiles = ids.compactMap { id in frames.first { $0.id == id } }
    guard let first = tiles.first, let at = tiles.compactMap({ t in frames.firstIndex { $0.id == t.id } }).min() else {
      status = "接片已写好（\(url.lastPathComponent)），但所选的画面已经不在卷里"
      return
    }
    recordEdit("接片")
    var f = first
    f.id = UUID()
    f.sourcePath = url.path
    (f.sourceFile, f.scanFile, f.scanPath, f.scanRect, f.levels, f.preview) = (nil, nil, nil, nil, nil, nil)
    f.sourceBits = 16
    f.pictureArea = nil
    f.rect = .full
    f.initialRect = .full
    // No lines padded along its edges: the tiles' were left out before they were put together.
    f.pictureArea = .full
    // Its tiles were divided by their flat field before they were put together.
    f.flatID = nil
    f.flatField = nil
    f.edgeBase = nil
    f.dust = nil
    f.heals = nil
    f.tile = nil
    f.enabled = true
    let folder = url.deletingLastPathComponent().path
    f.stitch = StitchInfo(
      tiles: tiles.compactMap(\.sourcePath).map { path in
        let tile = URL(fileURLWithPath: path)
        return tile.deletingLastPathComponent().path == folder ? tile.lastPathComponent : path
      },
      flatID: first.flatID == Self.noFlat ? nil : first.flatID)
    // What was read on the first tile (its base, a grey) stays; where it was picked is elsewhere
    // on the stitched picture, and so are its crop, straightening and repairs.
    f.adjustments.basePicked = nil
    f.adjustments.neutralPicked = nil
    f.adjustments.analysisRegion = nil
    f.adjustments.angle = nil
    f.adjustments.composition = nil
    f.adjustments.leakFix = nil
    if f.adjustments.autoNeutral?.reading != nil { f.adjustments.autoNeutral = .pending }
    let gone = Set(ids)
    for id in ids { thumbnails[id] = nil }
    frames.removeAll { gone.contains($0.id) }
    frames.insert(f, at: min(at, frames.count))
    picturesGone(Set(tiles.compactMap(\.sourcePath)))
    if Self.numberedInOrder(frames) { Self.renumber(&frames) }
    alsoSelected = []
    selectedID = f.id
    status = Self.stitchSaid(report, tiles: tiles.count)
    updateRollBase()
    refresh()
    updateThumbnails()
    updateRollSlopes()
    saveProject()
    measureEdgeBases()
  }

  /// What a stitch came to, in a line.
  static func stitchSaid(_ r: Stitch.Report, tiles: Int) -> String {
    var facts = [String]()
    if r.lens != 0 {
      facts.append(String(format: "镜头%@ %.1f 像素已校正", r.lens < 0 ? "桶形畸变" : "枕形畸变", r.lensReach))
    }
    if r.largestTurn >= 0.005 { facts.append(String(format: "胶片转了 %.2f°，已转正", r.largestTurn)) }
    if let seam = r.seams.max(), seam > 0 { facts.append(String(format: "接缝处胶片不平错开 %.1f 像素，已对齐", seam)) }
    if r.largestGain >= 0.002 { facts.append(String(format: "各张亮度差 %.1f%%，已拉齐", r.largestGain * 100)) }
    if !r.resampled { facts.append("逐像素拼接，没有重采样") }
    return "接片完成：\(tiles) 张接成 \(r.width)×\(r.height)" + (facts.isEmpty ? "" : "：" + facts.joined(separator: "；")) + " · ⌘Z 撤销"
  }
}
