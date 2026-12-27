import AppKit
import Combine
import SwiftUI

/// Where a frame lies in the row of tiles it was shot in by 接片拍 (`FilmFrame.tile`): the tiles of
/// one film share a group, numbered from 1 in the order shot.
struct TileMark: Codable, Equatable {
  var group: UUID
  var index: Int
}

/// 接片拍 in ① 采集: one film larger than a copy shot as a row of tiles, one at a time, the app
/// saying for each where the film is against the last (`TileMatch` on the live view), holding the
/// focus and the pixel shift as the first had them, and putting the row together at the end.
struct TileShoot: Equatable {
  /// The tiles' mark in the roll: a new group for each film.
  var group = UUID()
  /// How many to shoot: what the guide's table gives the roll's format, changed with − and +.
  var planned: Int
  /// Shutter presses for this film, their pictures in or on their way.
  var shot = 0
  /// The frames come in, in the order shot.
  var tiles: [UUID] = []
  /// The way the picture went in the live view between the first two, for the rest to follow.
  var way: TileOffset.Way?
  /// A picture that came in and cannot be a tile, said until the next press.
  var note: String?
  /// How many tiles the film before had when it was given to 接片 (shot full, or its key), said
  /// until this one's first press.
  var stitchedBefore: Int?
  /// Every tile planned is shot and in.
  var done: Bool { shot >= planned && tiles.count >= shot }
  /// A press whose picture has not come yet.
  var waiting: Bool { tiles.count < shot }
  static let most = 9
}

/// The live view against the last tile, read a few times a second while 接片拍 is on: apart from
/// the model, so that following the film redraws only the bar and the live view's marks.
final class TileFollower: ObservableObject {
  @Published var offset: TileOffset?
  /// Read, and nothing in the live view matched the last tile.
  @Published var lost = false
  /// Set only when it moved enough to show, so the views are not redrawn for nothing.
  func show(_ found: TileOffset?) {
    if lost != (found == nil) { lost = found == nil }
    guard let found else {
      if offset != nil { offset = nil }
      return
    }
    if let now = offset, abs(now.dx - found.dx) < 0.002, abs(now.dy - found.dy) < 0.002 { return }
    offset = found
  }
  func clear() {
    if offset != nil { offset = nil }
    if lost { lost = false }
  }
}

extension AppModel {
  static let tileQueue = DispatchQueue(label: "epscan.tiles", qos: .userInitiated)

  /// What the roll's copies take in across the film, for 接片拍 and its guide: the whole width with
  /// the edge print when the roll is set to 带片边.
  var stitchTake: StitchGuide.Take { filmEdges == .rebate ? .film : .picture }

  func startTileShoot() {
    guard tileShoot == nil else { return }
    tileShoot = TileShoot(planned: StitchGuide.shots(for: format, stitchTake))
    (tileGreys, tilePressed) = ([:], [])
    tileFollow.clear()
    tileFollowing = camera.$live.receive(on: DispatchQueue.main).sink { [weak self] in self?.followTiles($0) }
    status = "接片拍：从画面的一头拍起，每张拍完，取景上会标出和上一张重叠的部分"
  }
  /// The guide's 开始接片拍: to ①'s live view, 接片拍 on.
  func beginTileShootFromGuide() {
    if page != .capture { page = .capture }
    if captureSource != .camera { captureSource = .camera }
    reviewingShots = false
    startTileShoot()
  }
  func endTileShoot() {
    tileShoot = nil
    tileFollowing = nil
    (tileGreys, tilePressed) = ([:], [])
    tileWaiting = nil
    tileFollow.clear()
  }
  /// − and +: no fewer than shot, two at least.
  func planTiles(_ count: Int) {
    guard var t = tileShoot else { return }
    t.planned = min(max(count, t.shot, 2), TileShoot.most)
    tileShoot = t
    // Down to those shot, all in: full.
    stitchIfFull()
  }
  /// The shutter from ①: in 接片拍, over a focus lock kept held, so that every tile is focused as
  /// the first was; the live view as it was pressed kept, to follow the film from.
  func pressShutter() {
    guard var t = tileShoot, camera.connected, !camera.awaitingPicture else { return camera.shoot() }
    if t.shot >= t.planned { t.planned = min(t.shot + 1, TileShoot.most) }
    t.shot += 1
    if t.shot == 2, t.way == nil, !tileFollow.lost, let o = tileFollow.offset, o.along >= Self.tileStill { t.way = o.way }
    t.note = nil
    tileShoot = t
    // Magnified to focus, the live view is a piece of the frame: the whole is taken as it comes in.
    tilePressed.append(camera.magnification == 0 ? camera.live.flatMap { TileMatch.grey($0) } : nil)
    tileFollow.clear()
    camera.shoot(keepFocus: true)
  }
  /// What the live view is followed against: the last press's picture while it is on its way, else
  /// the last tile still in the roll (the one before a tile deleted to be shot again).
  var tileReference: TileMatch.Grey? {
    if let pressed = tilePressed.last, let grey = pressed { return grey }
    return tileShoot?.tiles.last.flatMap { tileGreys[$0] }
  }
  /// The tiles still in the roll: a tile deleted drops out, and so does the film once another roll
  /// is open; the presses still on their way are kept.
  func pruneTiles() {
    guard var t = tileShoot else { return }
    let present = t.tiles.filter { id in frames.contains { $0.id == id } }
    guard present.count < t.tiles.count else { return }
    t.tiles = present
    t.shot = present.count + tilePressed.count
    if present.count < 2 { t.way = nil }
    tileShoot = t
    tileFollow.clear()
  }
  /// A frame just put into the roll while 接片拍 is on: the next tile, or said why it cannot be.
  func tookTile(_ f: FilmFrame) {
    guard var t = tileShoot else { return }
    // The live view as it was pressed; shot with the camera's own shutter, as it is now.
    let now = camera.magnification == 0 ? camera.live.flatMap { TileMatch.grey($0) } : nil
    let pressed = (tilePressed.isEmpty ? nil : tilePressed.removeFirst()) ?? now
    if f.tile?.group == t.group {
      t.tiles.append(f.id)
      if let pressed { tileGreys[f.id] = pressed }
      if t.tiles.count > t.shot {
        t.shot = t.tiles.count
        tileFollow.clear()
      }
    } else {
      t.shot = max(t.tiles.count, t.shot - 1)
      t.note = "第 \(f.name) 张不能用来接片：它不是直接从传感器读出的 RAW。请把相机的 RAW 设为无压缩，在这个位置再拍一张"
    }
    tileShoot = t
  }
  /// The tiles a picture coming in now becomes, its mark: when 接片拍 is on and it is read from the
  /// sensor.
  func tileMarkForNext(sensor: Bool) -> TileMark? {
    pruneTiles()
    guard let t = tileShoot, sensor else { return nil }
    return TileMark(group: t.group, index: t.tiles.count + 1)
  }
  /// The film's tiles still in the roll, in its order.
  func tilesOfShoot() -> [UUID] {
    guard let t = tileShoot else { return [] }
    let ours = Set(t.tiles)
    return frames.filter { ours.contains($0.id) }.map(\.id)
  }
  /// 接片 for the tiles just shot, and on to the next film: its 接片 waits for the last to be done.
  func stitchShotTiles() {
    let ids = tilesOfShoot()
    guard let t = tileShoot, ids.count >= 2 else { return }
    preferences.stitchGuideSeen = true
    nextTileFilm(planned: t.planned)
    tileShoot?.stitchedBefore = ids.count
    stitch(ids)
  }
  /// A film shot full, every tile planned in: stitched at once, and on to the next (the user's
  /// word, 2026-12-26: 排满选定张数后就自动接片). Called as a tile comes in, once its padded lines
  /// are known (`measurePictureAreas`, so that all are read alike), and as − takes the count down.
  func stitchIfFull() {
    guard let t = tileShoot, t.done, tilesOfShoot().count >= 2 else { return }
    stitchShotTiles()
  }
  /// On to the next film, the tiles shot kept as they are, to be stitched later from the strip.
  func nextTileFilm(planned: Int? = nil) {
    guard let t = tileShoot else { return }
    tileShoot = TileShoot(planned: planned ?? t.planned)
    tilePressed = []
    tileFollow.clear()
  }

  /// The row of tiles `f` was shot in by 接片拍, in the roll's order; empty when it was not one.
  func tileRow(_ f: FilmFrame) -> [FilmFrame] {
    guard let group = f.tile?.group else { return [] }
    return frames.filter { $0.tile?.group == group }
  }
  /// 接片 from one tile's menu: its row chosen and stitched (`requestStitch`).
  func stitchRow(of id: UUID) {
    select(id)
    requestStitch()
  }

  /// Moved less than this along, as a fraction of the frame, the film has not been moved yet.
  static let tileStill = 0.04

  /// A live frame while 接片拍 waits for the film to be moved: read off the main thread, one at a
  /// time and no more than about seven a second, the latest waiting its turn.
  func followTiles(_ live: CGImage?) {
    guard tileShoot != nil, tileReference != nil, let live, camera.magnification == 0 else { return }
    if tileReading {
      tileWaiting = live
      return
    }
    readTiles(live)
  }
  private func readTiles(_ live: CGImage) {
    guard let reference = tileReference, let t = tileShoot else { return }
    tileReading = true
    let film = t.group, shot = t.shot
    Self.tileQueue.async {
      let found = TileMatch.grey(live).flatMap { TileMatch.offset(reference, $0) }
      DispatchQueue.main.async {
        if let now = self.tileShoot, now.group == film, now.shot == shot, self.tileReference != nil { self.tileFollow.show(found) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
          self.tileReading = false
          if let next = self.tileWaiting {
            self.tileWaiting = nil
            self.followTiles(next)
          }
        }
      }
    }
  }
}

/// What the bar says to do next, in words and a tone.
struct TileAdvice: Equatable {
  enum Tone { case plain, good, warn, bad }
  var text: String
  var tone: Tone = .plain
  /// Whether the overlap gauge has a reading to show.
  var gauge = false

  static func wayName(_ way: TileOffset.Way) -> String {
    switch way {
    case .left: return "左"
    case .right: return "右"
    case .up: return "上"
    case .down: return "下"
    }
  }
  /// For the tiles shot so far and where the live view lies against the last; `aim` what the roll's
  /// format in as many shots asks of each move (`StitchGuide.Row.aim`).
  /// `shooting`: the camera still taking or sending the last press's pictures, the film to stay
  /// where it is (a pixel-shift group takes some 19 seconds).
  static func of(_ t: TileShoot, offset: TileOffset?, lost: Bool, aim: StitchGuide.Aim = .any, shooting: Bool = false, magnified: Bool = false) -> TileAdvice {
    let about = aim.stepMM.map { "（约 \(StitchGuide.mm($0))）" } ?? ""
    if let note = t.note { return TileAdvice(text: note, tone: .bad) }
    if t.shot == 0 {
      let before = t.stitchedBefore.map { "上一格的 \($0) 张拍满了，已经在接（状态栏里看进度，⌘Z 撤销）。下一格：" } ?? ""
      return TileAdvice(text: before + "把画面的一头放进取景，那一头的片边也拍进来；对好焦以后拍第 1 张")
    }
    if shooting { return TileAdvice(text: "第 \(t.shot) 张在拍、在传：先别动底片", tone: .warn) }
    if t.shot >= t.planned {
      if t.waiting { return TileAdvice(text: "第 \(t.shot) 张在读，读好就能接") }
      return TileAdvice(text: "\(t.tiles.count) 张都拍好了，马上接成一张", tone: .good)
    }
    let last = t.shot, next = t.shot + 1
    let way = t.way.map { "让画面往\(wayName($0))走" } ?? "往一个方向挪"
    if magnified { return TileAdvice(text: "对焦放大时看不出和第 \(last) 张重叠多少：回到 1× 再挪底片") }
    if lost {
      return TileAdvice(text: "取景里找不到第 \(last) 张了：挪过头了，往回挪，留下\(aim.words)和它重叠", tone: .bad)
    }
    guard let o = offset else {
      return TileAdvice(text: "底片\(way)，和第 \(last) 张重叠\(aim.words)\(about)，再拍第 \(next) 张")
    }
    let shared = Int((o.overlap * 100).rounded()), across = o.horizontal ? "上下" : "左右"
    if o.along < AppModel.tileStill {
      return TileAdvice(text: "还没挪：底片\(way)，和第 \(last) 张重叠\(aim.words)\(about)")
    }
    if let w = t.way, o.way != w {
      return TileAdvice(text: "方向反了：和上一次一样，\(way)", tone: .bad, gauge: true)
    }
    if o.across > 1.0 / 8 {
      return TileAdvice(text: "\(across)错开了画面的 \(Int((o.across * 100).rounded()))%：把底片扶正，错开不超过八分之一", tone: .bad, gauge: true)
    }
    let crooked = o.across > 1.0 / 16 ? "；\(across)有点错开" : ""
    if o.overlap < StitchGuide.Aim.least {
      return TileAdvice(text: "重叠 \(shared)%：太少，接不上，往回挪到\(aim.words)", tone: .bad, gauge: true)
    }
    if o.overlap < aim.good.lowerBound {
      return TileAdvice(text: "重叠 \(shared)%：能接，往回一点更稳\(crooked)", tone: .warn, gauge: true)
    }
    if o.overlap <= aim.good.upperBound {
      return TileAdvice(text: "重叠 \(shared)%：正好，可以拍第 \(next) 张\(crooked)", tone: crooked.isEmpty ? .good : .warn, gauge: true)
    }
    // Moved too little to the last shot, the picture's other end is left out.
    let end = next == t.planned && aim.stepMM != nil ? "，不然画面的另一头拍不全" : ""
    return TileAdvice(text: "重叠 \(shared)%：再挪一点，到\(aim.words)\(about)\(end)\(crooked)", gauge: true)
  }
}

/// 接片拍's bar over ①'s controls: the tiles of the film as boxes (shot, coming, to shoot), what
/// to do next, how much the live view still shares with the last tile, and at the end the keys to
/// stitch them or go on to the next film.
struct TileShootBar: View {
  @ObservedObject var m: AppModel
  @ObservedObject var camera: CameraController
  @ObservedObject var follow: TileFollower
  var body: some View {
    if let t = m.tileShoot {
      let row = StitchGuide.row(for: m.format, m.stitchTake), aim = row?.aim(shots: t.planned) ?? .any
      let advice = TileAdvice.of(t, offset: follow.offset, lost: follow.lost, aim: aim, shooting: camera.awaitingPicture, magnified: camera.magnification != 0)
      HStack(alignment: .center, spacing: 14) {
        TileBoxes(planned: t.planned, shot: t.shot, arrived: t.tiles.count)
        VStack(alignment: .leading, spacing: 4) {
          HStack(spacing: 8) {
            Text(t.done ? "接片拍 · \(t.tiles.count) 张拍好" : "接片拍 · 第 \(min(t.shot + 1, t.planned)) / \(t.planned) 张")
              .font(.system(size: 12, weight: .semibold))
            if let row, let step = aim.stepMM { Text("\(row.name)\(row.take == .film ? " · 带边字" : "") · 每次挪约 \(StitchGuide.mm(step))").font(.system(size: 11)).foregroundStyle(.secondary) }
            if camera.autofocusMode && !camera.focusLocked && !t.done {
              Label("焦点没锁：按 AF（空格）锁住，几张的焦点才一样", systemImage: "lock.open")
                .font(.system(size: 11)).foregroundStyle(Hardware.amberText).lineLimit(1)
            }
          }
          Text(advice.text).font(.system(size: 12)).foregroundStyle(Self.colour(advice.tone))
            .lineLimit(2).fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel(advice.text)
          if advice.gauge, let o = follow.offset { OverlapGauge(overlap: o.overlap, good: aim.good).frame(width: 260, height: 12) }
        }.frame(maxWidth: .infinity, alignment: .leading)
        if t.done {
          Button("接片（\(m.tilesOfShoot().count) 张）") { m.stitchShotTiles() }.glassAction(on: true)
            .disabled(m.tilesOfShoot().count < 2)
            .help(m.stitching ? "上一格还在接，这一格排在它后面" : "把这几张接成一张，换掉它们；然后接着拍下一格")
          Button("先不接，拍下一格") { m.nextTileFilm() }.glassAction()
            .help("这几张留着，标着同一格：以后在胶片条上右键其中一张「接片」")
        } else {
          HStack(spacing: 2) {
            Button { m.planTiles(t.planned - 1) } label: { Image(systemName: "minus").frame(width: 12) }
              .disabled(t.planned <= max(2, t.shot)).help("少拍一张")
            Text("\(t.planned) 张").font(.system(size: 11)).monospacedDigit().frame(minWidth: 30)
            Button { m.planTiles(t.planned + 1) } label: { Image(systemName: "plus").frame(width: 12) }
              .disabled(t.planned >= TileShoot.most).help("多拍一张")
          }.glassAction()
        }
        Button { m.showStitchGuide() } label: { Image(systemName: "questionmark") }.glassAction().help("接片怎么拍")
        Button("结束") { m.endTileShoot() }.glassAction()
          .help(t.tiles.count >= 2 ? "不再一张张带着拍；拍好的几张留着，以后在胶片条上右键接" : "不再一张张带着拍")
      }.controlSize(.small)
    }
  }
  static func colour(_ tone: TileAdvice.Tone) -> Color {
    switch tone {
    case .plain: return .primary
    case .good: return .green
    case .warn: return Hardware.amberText
    case .bad: return .red
    }
  }
}

/// The film's tiles as a row of small boxes overlapping as the shots do: shot and in (filled),
/// shot and on its way, the next (outlined in amber), and the rest.
struct TileBoxes: View {
  let planned: Int, shot: Int, arrived: Int
  var body: some View {
    let w: CGFloat = 22, step: CGFloat = 15
    ZStack(alignment: .leading) {
      ForEach(0..<planned, id: \.self) { k in
        let box = RoundedRectangle(cornerRadius: 3)
        let next = k == shot
        box.fill(k < arrived ? Hardware.amber.opacity(0.75) : k < shot ? Hardware.amber.opacity(0.35) : Color.primary.opacity(0.06))
          .overlay(box.stroke(next ? Hardware.amber : Color.primary.opacity(k < shot ? 0 : 0.3), lineWidth: next ? 1.6 : 1))
          .overlay(Text("\(k + 1)").font(.system(size: 9, weight: .semibold)).foregroundStyle(k < arrived ? Color.black.opacity(0.7) : .secondary))
          .frame(width: w, height: 30).offset(x: CGFloat(k) * step, y: k % 2 == 0 ? 0 : 3).zIndex(next ? 1 : 0)
      }
    }.frame(width: w + CGFloat(max(planned - 1, 0)) * step, height: 34, alignment: .leading)
      .accessibilityElement().accessibilityLabel("共 \(planned) 张，已拍 \(shot) 张")
  }
}

/// How much the live view shares with the last tile, on a scale from none to all, what to aim for
/// marked green.
struct OverlapGauge: View {
  let overlap: Double
  let good: ClosedRange<Double>
  var body: some View {
    GeometryReader { g in
      let w = g.size.width, h = g.size.height
      ZStack(alignment: .leading) {
        Capsule().fill(Color.primary.opacity(0.1)).frame(height: 4).offset(y: 0)
        // Too little to stitch, enough, the aim, more than needed.
        let least = StitchGuide.Aim.least
        Rectangle().fill(Color.red.opacity(0.35)).frame(width: w * least, height: 4)
        Rectangle().fill(Hardware.amber.opacity(0.35)).frame(width: w * max(0, good.lowerBound - least), height: 4).offset(x: w * least)
        Rectangle().fill(Color.green.opacity(0.45)).frame(width: w * (good.upperBound - good.lowerBound), height: 4).offset(x: w * good.lowerBound)
        Circle().fill(Color.primary).frame(width: h - 2, height: h - 2)
          .offset(x: min(max(w * overlap - (h - 2) / 2, 0), w - h + 2))
      }.frame(height: h)
    }.accessibilityElement().accessibilityLabel("重叠 \(Int((overlap * 100).rounded()))%")
  }
}

/// Over the live view while 接片拍 waits for the film to be moved: where the last tile now lies in
/// it, the part the two share tinted, its edge dashed, so the overlap shows on the film itself.
struct TileOverlapMarks: View {
  @ObservedObject var follow: TileFollower
  let last: Int
  var body: some View {
    GeometryReader { g in
      if let o = follow.offset, !follow.lost, o.along >= AppModel.tileStill {
        let x0 = max(0, o.dx), x1 = min(1, 1 + o.dx), y0 = max(0, o.dy), y1 = min(1, 1 + o.dy)
        let shared = CGRect(x: x0 * g.size.width, y: y0 * g.size.height, width: (x1 - x0) * g.size.width, height: (y1 - y0) * g.size.height)
        ZStack(alignment: .topLeading) {
          Rectangle().fill(Hardware.amber.opacity(0.16)).frame(width: shared.width, height: shared.height)
          Rectangle().stroke(Hardware.amber, style: StrokeStyle(lineWidth: 1.5, dash: [6, 4])).frame(width: shared.width, height: shared.height)
          Text("和第 \(last) 张重叠").font(.system(size: 11, weight: .medium)).foregroundStyle(.white)
            .padding(.horizontal, 6).padding(.vertical, 2).background(Capsule().fill(Color.black.opacity(0.55))).padding(6)
        }.offset(x: shared.minX, y: shared.minY)
      }
    }.allowsHitTesting(false).accessibilityHidden(true)
  }
}

/// A tile's mark on the strip: which of how many it is.
struct TileBadge: View {
  let index: Int, count: Int
  var body: some View {
    Label("\(index)/\(count)", systemImage: "rectangle.split.3x1")
      .font(.system(size: 9, weight: .semibold)).labelStyle(.titleAndIcon).foregroundStyle(.white.opacity(0.92))
      .padding(.horizontal, 4).padding(.vertical, 1)
      .background(Capsule().fill(Color.black.opacity(0.62)))
      .help("接片拍的一格里的第 \(index) 张（共 \(count) 张）：右键「接片」把这一格接成一张")
  }
}
