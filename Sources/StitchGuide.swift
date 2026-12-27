import SwiftUI

/// 接片's guide: how to shoot a film bigger than one copy as a row of tiles, and how to put them
/// together. From the Help menu, ① 采集 and 画面 › 接片…; the first time 接片 is chosen; and in place
/// of it when the frames chosen cannot be stitched, saying why.
enum StitchGuide {
  /// What the camera's long side takes in across 120: the picture, or the whole film with its edge
  /// print (user 2026-12-26: 同时加上带边字情况).
  enum Take: CaseIterable {
    case picture, film
    /// The 56 mm picture and 2 mm either side; or the film's 61.5 mm and 0.75 mm either side, much
    /// as the author's own 6×6 tiles take it in (62 mm, roll 1153).
    var acrossMM: Double { self == .picture ? 60 : 63 }
    /// The camera's 36 mm side over it: 0.6, or 0.57.
    var magnification: Double { 36 / acrossMM }
    /// The film along it one shot takes in: 40 mm, or 42.
    var fieldMM: Double { 24 / magnification }
    var name: String { self == .picture ? "只拍画面" : "带边字" }
    /// 「0.6 倍」, 「0.57 倍」.
    var said: String { String(format: "%g 倍", (magnification * 100).rounded() / 100) }
  }
  /// The least of each shot the next takes in again when the shots are planned: 接片 finds a tenth
  /// (`Stitch.coarse`; real 6×6 tiles cut to share 10% still fit to within two pixels), and the
  /// film is moved by hand.
  static let leastPlanned = 0.15
  /// The film taken in past either end of the picture, in millimetres.
  static let endMM = 2.0

  /// What one format takes: the fewest shots that leave `leastPlanned` shared, how far the film
  /// moves between them, against the whole picture in one shot.
  struct Row: Identifiable {
    let name: String
    /// The picture's length along the film, in millimetres.
    let alongMM: Double
    let format: FilmFormat
    var take = Take.picture
    var id: String { name }
    var fieldMM: Double { take.fieldMM }
    var magnification: Double { take.magnification }
    /// The film to take in along it: the picture and `endMM` either side.
    var span: Double { alongMM + 2 * endMM }
    var shots: Int { span <= fieldMM ? 1 : Int(((span - fieldMM) / (fieldMM * (1 - leastPlanned))).rounded(.up)) + 1 }
    /// How far to move the film between shots, in millimetres.
    var step: Double { step(shots: shots) }
    func step(shots: Int) -> Double { shots > 1 ? (span - fieldMM) / Double(shots - 1) : 0 }
    /// How much of a shot the next one takes in again.
    var overlap: Double { shots > 1 ? 1 - step / fieldMM : 0 }
    /// The magnification the whole picture is shot at in one, the camera turned the way that takes
    /// it in larger: its long side across the film, or along it (6×7 and longer).
    var single: Double { max(min(magnification, 24 / span), min(24 / take.acrossMM, 36 / span)) }
    /// How many times the camera's pixels a millimetre of film gets, stitched.
    var gain: Double { magnification / single }
    /// Hardly more than one shot: not worth stitching.
    var worthIt: Bool { gain >= 1.2 }

    /// What to aim for between two of `shots` shots.
    func aim(shots: Int) -> Aim {
      let step = step(shots: shots), shared = 1 - step / fieldMM
      // Fewer than cover it: only the general word.
      guard shots > 1, shared >= 0.1 else { return .any }
      // Moved less than this each time, the shots end before the picture does.
      let least = (alongMM + endMM - fieldMM) / Double(shots - 1)
      return Aim(stepMM: step, overlap: shared, good: min(0.2, shared * 0.75)...max(shared, 1 - least / fieldMM))
    }
  }

  /// What the film's move from one shot to the next should leave shared.
  struct Aim: Equatable {
    /// How far to move it, in millimetres, where the format says.
    var stepMM: Double?
    var overlap: Double
    /// The shares that will do.
    var good: ClosedRange<Double>
    /// For a film of no known length.
    static let any = Aim(stepMM: nil, overlap: 1.0 / 3, good: 0.2...0.5)
    /// Under this 接片 does not look for it.
    static let least = 0.1
    /// 「一半左右」, 「三分之一左右」, 「 16% 左右」 (a space before the figure, as it follows words).
    var words: String {
      switch overlap {
      case 0.47...0.53: return "一半左右"
      case 0.31...0.36: return "三分之一左右"
      default: return " \(Int((overlap * 100).rounded()))% 左右"
      }
    }
  }

  /// The formats the guide shows: up to 6×7 for now (the user's word, 2026-12-26).
  static func rows(_ take: Take) -> [Row] {
    [
      Row(name: "6×4.5", alongMM: 41.5, format: .six45, take: take),
      Row(name: "6×6", alongMM: 56, format: .six6, take: take),
      Row(name: "6×7", alongMM: 69.5, format: .six7, take: take),
    ]
  }
  /// 6×9 is not shown, but a roll can be it, and two shots would leave its end out: 接片拍 plans it.
  static func longer(_ take: Take) -> Row { Row(name: "6×9", alongMM: 84, format: .six9, take: take) }
  /// The row of a roll's format; nil for 135, 自动 and 120 of no length given.
  static func row(for format: FilmFormat, _ take: Take) -> Row? { (rows(take) + [longer(take)]).first { $0.format == format } }
  /// How many 接片拍 plans for a roll's format: its row's, and two for anything else.
  static func shots(for format: FilmFormat, _ take: Take) -> Int { max(2, row(for: format, take)?.shots ?? 2) }
  /// To the half millimetre: 「33.5 mm」, 「20 mm」.
  static func mm(_ v: Double) -> String { String(format: "%g mm", (v * 2).rounded() / 2) }

  /// How to shoot them, one step a line.
  static func shooting(_ take: Take) -> [String] { [
    take == .picture
      ? "相机和灯都不动，只挪底片。相机的长边横跨画面：60 mm 对 36 mm，约 0.6 倍；片边上的边字会被切掉。"
      : "相机和灯都不动，只挪底片。相机的长边横跨整条胶片：63 mm 对 36 mm，约 0.57 倍；片夹要把两条片边都露出来。",
    "在 ① 按「接片拍」，App 一张张带着拍：取景上标出和上一张重叠的部分，说重叠了多少、该往哪挪；焦点一直锁着，像素位移不再变。",
    "从画面的一头拍起，往同一个方向挪图上写的距离，上下别错开。和上一张至少重叠十分之一，再少就接不上。",
  ] }
  /// How to put them together, one step a line.
  static let stitching = [
    "用接片拍时，拍满一格就自动接成一张，接着拍下一格；不想马上接，⌘Z 撤销那次接片，以后在胶片条上右键这一格的任意一张「接片」。没用接片拍拍的，⌘ 或 ⇧ 连选这几张再右键。",
    "接好的一张换掉这几张，沿用第一张的调整；⌘Z 撤销，原来的文件不动。",
  ]
  /// How the app puts them together, and what it can put together: behind ⓘ.
  static let how = """
    App 先按每张自己的读法去串色、除平场，再在重叠处对准：底片挪了多少、转了多少，镜头的桶形或枕形畸变，底片没压平留下的错位；几张的亮度拉齐，在重叠的中间渐变过去。两张 6100 万像素约 3–6 秒。接好的存在这一卷的 Decoded 里。

    能接的：同一卷里从传感器读出的翻拍（无压缩 RAW），大小一样（单张和像素位移不混着），去串色一样，平场用同一张空白帧；重叠至少十分之一，错开不超过画面高的八分之一。只能接成一排：4×5 这种要横竖都分的还接不了。
    """
}

/// The guide shown: with `problem`, why the frames chosen cannot be stitched; with `tiles`, 接片
/// asked for the first time, the guide's 接片 key going on with it.
struct StitchGuideShowing: Identifiable, Equatable {
  let id = UUID()
  var problem: String? = nil
  var tiles = 0
}

struct StitchGuideSheet: View {
  @ObservedObject var m: AppModel
  let showing: StitchGuideShowing
  @Environment(\.dismiss) private var dismiss
  /// The case chosen to be shown; until then the roll's own (`AppModel.stitchTake`).
  @State private var picked: StitchGuide.Take?
  var body: some View {
    let take = picked ?? m.stitchTake
    VStack(alignment: .leading, spacing: 14) {
      VStack(alignment: .leading, spacing: 3) {
        HStack {
          Text("接片").font(.system(size: 15, weight: .semibold))
          Spacer()
          Picker("拍到哪里", selection: Binding(get: { take }, set: { picked = $0 })) {
            ForEach(StitchGuide.Take.allCases, id: \.self) { Text($0.name).tag($0) }
          }.pickerStyle(.segmented).labelsHidden().fixedSize()
            .help("只看画面，还是连片边上的边字（片名、格号）一起拍进来：相机离底片的远近不同，每次挪的距离也不同")
        }
        Text("底片比一次翻拍能拍下的大（比如 120 的长边）时，分几张拍、再接成一张：同样的相机，每毫米底片分到的像素更多。")
          .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      }
      if let problem = showing.problem {
        Label {
          Text("所选的画面现在接不了：" + problem).fixedSize(horizontal: false, vertical: true)
        } icon: {
          Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
        .font(.system(size: 12))
        .padding(.horizontal, 10).padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.orange.opacity(0.12)))
      }
      StitchMap(format: m.format, take: take, rolls: m.stitchTake)
      HStack(alignment: .top, spacing: 26) {
        steps("拍", StitchGuide.shooting(take), from: 1).frame(maxWidth: .infinity, alignment: .leading)
        steps("接", StitchGuide.stitching, from: StitchGuide.shooting(take).count + 1).frame(maxWidth: .infinity, alignment: .leading)
      }
      HStack(spacing: 8) {
        HStack(spacing: 4) {
          InfoButton(text: StitchGuide.how, about: "接片")
          Text("App 怎么接、什么能接").font(.system(size: 11)).foregroundStyle(.secondary)
        }
        Spacer()
        if showing.tiles > 1 {
          Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
          Button("接片（\(showing.tiles) 张）") { m.stitchFromGuide() }.keyboardShortcut(.defaultAction)
        } else if m.tileShoot == nil, m.camera.connected {
          Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
          Button("开始接片拍") {
            dismiss()
            m.beginTileShootFromGuide()
          }.keyboardShortcut(.defaultAction)
            .help("到 ① 翻拍的取景，一张张带着拍")
        } else {
          Button("完成") { dismiss() }.keyboardShortcut(.defaultAction)
        }
      }
    }.padding(20).frame(width: 780)
  }

  func steps(_ title: String, _ lines: [String], from first: Int) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(Hardware.amberText)
      ForEach(Array(lines.enumerated()), id: \.offset) { k, line in
        HStack(alignment: .firstTextBaseline, spacing: 7) {
          Text("\(first + k)").font(.system(size: 11, weight: .semibold, design: .rounded)).monospacedDigit()
            .frame(width: 17, height: 17).background(Circle().fill(Color.primary.opacity(0.09)))
          Text(line).font(.system(size: 12)).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
        }
      }
    }
  }
}

/// The formats side by side on one scale, each a piece of film with the shots that take its picture
/// in, numbered, what each shares with the last lighter; and one shot by itself, with its size.
struct StitchMap: View {
  let format: FilmFormat
  let take: StitchGuide.Take
  /// The roll's own, which 接片拍 goes by.
  let rolls: StitchGuide.Take
  /// Points a millimetre.
  static let scale = 2.62
  /// The film's piece past the shots, either side, in millimetres.
  static let pastMM = 2.0
  static let tab = 15.0
  /// Room over and under the film for a shot wider than it.
  static let room = 4.0
  private var filmHeight: Double { 61.5 * Self.scale }
  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(alignment: .top, spacing: 0) {
        ForEach(StitchGuide.rows(take)) { r in
          piece(r)
          Spacer(minLength: 12)
        }
        oneShot
      }
      VStack(alignment: .leading, spacing: 2) {
        Text("亮的一段是和上一张重叠的地方，App 靠它把两张对齐。细节：每毫米底片分到的像素，和把整格一张拍下比。")
        Text(rolls == .film ? "接片拍按这一卷的「片边」设置算：带片边，所以按带边字。" : "接片拍按这一卷的「片边」设置算：现在按只拍画面；设成「带片边」就按带边字。")
      }.font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
  }

  private func piece(_ r: StitchGuide.Row) -> some View {
    let ours = r.format == format, count = r.worthIt ? r.shots : 1
    let width = (r.span + 2 * Self.pastMM) * Self.scale
    return VStack(alignment: .leading, spacing: 5) {
      HStack(alignment: .firstTextBaseline, spacing: 7) {
        Text(r.name).font(.system(size: 15, weight: .semibold, design: .rounded))
        Text("\(count) 张").font(.system(size: 15, weight: .bold, design: .rounded)).foregroundStyle(Hardware.amberText)
        if ours {
          Text("这一卷").font(.system(size: 10, weight: .medium)).foregroundStyle(Hardware.amberText)
            .padding(.horizontal, 5).padding(.vertical, 1).background(Capsule().fill(Hardware.amber.opacity(0.18)))
        }
      }.monospacedDigit().lineLimit(1).fixedSize()
      StitchFilmPicture(row: r, count: count).frame(width: width, height: Self.tab + filmHeight + 2 * Self.room)
      VStack(alignment: .leading, spacing: 1) {
        if r.worthIt {
          Text("每次挪 \(StitchGuide.mm(r.step))").foregroundStyle(.primary)
          Text(String(format: "细节 %.1f 倍", r.gain)).foregroundStyle(.secondary)
        } else {
          Text("一张拍下就好").foregroundStyle(.primary)
          Text(String(format: "分两张细节只有 %.1f 倍", r.gain)).foregroundStyle(.secondary)
        }
      }.font(.system(size: 11)).monospacedDigit().lineLimit(1).fixedSize()
    }
    .accessibilityElement(children: .combine)
    .help(String(format: "画面长 %g mm。一张拍下整格约 %.2f 倍，", r.alongMM, r.single)
      + (r.worthIt ? String(format: "分 %d 张约 %@，两张之间重叠 %.0f%%", r.shots, take.said, r.overlap * 100) : "分两张也才约 \(take.said)"))
  }

  /// One shot of the camera on the film, to the same scale.
  private var oneShot: some View {
    let w = take.fieldMM * Self.scale, h = take.acrossMM * Self.scale, inset = (61.5 - take.acrossMM) / 2 * Self.scale
    return VStack(alignment: .leading, spacing: 5) {
      Text("一次拍下").font(.system(size: 13, weight: .medium)).frame(height: 18, alignment: .bottom)
      HStack(spacing: 7) {
        VStack(spacing: 2) {
          Text("相机画幅").foregroundStyle(.secondary)
          Text("36 × 24 mm").fontWeight(.medium)
          Text("约 \(take.said)").foregroundStyle(.secondary)
        }
        .frame(width: w, height: h)
        .background(RoundedRectangle(cornerRadius: 3).fill(Color.primary.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(StitchFilmPicture.colours[0], lineWidth: 2))
        VStack(alignment: .leading, spacing: 1) {
          Text(StitchGuide.mm(take.acrossMM))
          Text(take == .picture ? "横跨画面" : "横跨胶片").foregroundStyle(.secondary)
        }.fixedSize()
      }.padding(.top, Self.tab + Self.room + inset)
      Text("\(StitchGuide.mm(take.fieldMM))，沿胶片").padding(.top, Self.room + inset)
    }
    .font(.system(size: 11)).monospacedDigit()
    .accessibilityElement(children: .combine)
  }
}

/// A piece of film with one picture on it and the shots that take it in, to scale.
struct StitchFilmPicture: View {
  let row: StitchGuide.Row
  let count: Int
  /// The shots in turn, so that one's edges are told from the next's.
  static let colours = [Color(red: 1, green: 0.7, blue: 0.1), Color(red: 0.21, green: 0.76, blue: 1)]
  var body: some View {
    Canvas { g, size in
      let mm = StitchMap.scale, top = StitchMap.tab
      let film = CGRect(x: 0, y: top + StitchMap.room, width: size.width, height: size.height - top - 2 * StitchMap.room)
      g.fill(Path(roundedRect: film, cornerRadius: 1.5), with: .color(Color(white: 0.05)))
      let first = StitchMap.pastMM * mm
      let picture = CGRect(x: first + StitchGuide.endMM * mm, y: film.midY - 28 * mm, width: row.alongMM * mm, height: 56 * mm)
      g.drawLayer { Self.scene(&$0, in: picture, mm: mm) }
      Self.edgePrint(&g, on: film, mm: mm, dim: row.take == .picture)
      // One shot takes it all in from a little further off.
      let field = (count == 1 ? row.span : row.fieldMM) * mm
      let edges = (0..<count).map { first + Double($0) * (count == 1 ? 0 : row.step) * mm }
      for k in edges.indices.dropFirst() {
        let shared = CGRect(x: edges[k], y: picture.minY, width: edges[k - 1] + field - edges[k], height: picture.height)
        g.fill(Path(shared), with: .color(.white.opacity(0.24)))
      }
      for (k, x) in edges.enumerated() {
        let colour = Self.colours[k % 2], inset = (61.5 - row.take.acrossMM) / 2 * mm + (k % 2 == 0 ? 0 : row.take == .picture ? mm : 0.85 * mm)
        let shot = CGRect(x: x, y: film.minY + inset, width: field, height: film.height - 2 * inset)
        g.stroke(Path(roundedRect: shot, cornerRadius: 2.5), with: .color(colour), lineWidth: 2)
        let tab = CGRect(x: x - 1, y: 0, width: 17, height: shot.minY + 1)
        g.fill(Path(roundedRect: CGRect(x: tab.minX, y: 0, width: tab.width, height: top), cornerRadii: .init(topLeading: 3, topTrailing: 3)), with: .color(colour))
        g.fill(Path(CGRect(x: tab.minX, y: top - 1, width: 2, height: max(0, tab.height - top + 3))), with: .color(colour))
        g.draw(Text("\(k + 1)").font(.system(size: 10, weight: .bold, design: .rounded)).foregroundColor(.black),
               at: CGPoint(x: tab.midX, y: top / 2))
      }
    }
    .accessibilityLabel(count == 1 ? "\(row.name) 一张拍下" : "\(row.name) 分 \(count) 张拍，每张和上一张重叠一段")
  }

  /// The film's edge print along both edges, no maker's: dimmed where the shots cut it off.
  static func edgePrint(_ g: inout GraphicsContext, on film: CGRect, mm: Double, dim: Bool) {
    let colour = Color(red: 0.98, green: 0.8, blue: 0.45).opacity(dim ? 0.35 : 0.95)
    func print(_ s: String, _ x: Double, _ y: Double) {
      g.draw(Text(s).font(.system(size: 5.5, weight: .semibold, design: .monospaced)).foregroundColor(colour), at: CGPoint(x: x, y: y))
    }
    let above = film.minY + 1.45 * mm, below = film.maxY - 1.45 * mm
    // Clear of the shots' edges, at about a third and two thirds of 6×6 and near the middle of 6×7.
    print("120 FILM", film.minX + 0.19 * film.width, above)
    print("▸ 6", film.minX + 0.82 * film.width, above)
    print("6", film.minX + 0.2 * film.width, below)
    print("▸ 6A", film.minX + 0.5 * film.width, below)
  }

  /// One landscape for all, in millimetres from the picture's middle: a longer format takes in
  /// more of it, as it does from the same place with the same lens.
  static func scene(_ g: inout GraphicsContext, in r: CGRect, mm: Double) {
    g.clip(to: Path(r))
    g.fill(Path(r), with: .linearGradient(
      Gradient(stops: [.init(color: Color(red: 0.23, green: 0.29, blue: 0.35), location: 0), .init(color: Color(red: 0.55, green: 0.56, blue: 0.57), location: 0.45),
        .init(color: Color(red: 0.79, green: 0.66, blue: 0.54), location: 0.7)]),
      startPoint: r.origin, endPoint: CGPoint(x: r.minX, y: r.maxY)))
    g.fill(Path(ellipseIn: CGRect(x: r.midX + 5.9 * mm, y: r.minY + 13.9 * mm, width: 6.2 * mm, height: 6.2 * mm)), with: .color(Color(red: 0.95, green: 0.89, blue: 0.77)))
    let hills: [(base: Double, height: Double, seed: Double, colour: Color)] = [
      (31, 5.2, 2.1, Color(red: 0.44, green: 0.5, blue: 0.53)), (36, 4.6, 5.3, Color(red: 0.3, green: 0.37, blue: 0.4)),
      (42, 3.6, 1.1, Color(red: 0.18, green: 0.25, blue: 0.28)), (48.5, 2.4, 3.7, Color(red: 0.09, green: 0.15, blue: 0.16)),
    ]
    let half = r.width / mm / 2 + 1
    for hill in hills {
      var path = Path()
      path.move(to: CGPoint(x: r.midX - half * mm, y: r.maxY + 2))
      for x in stride(from: -half, through: half + 0.5, by: 0.5) {
        var y = hill.base
        for k in 1...10 {
          let n = Double(k)
          y += hill.height * pow(n, -0.95) * sin(x * 0.0527 * n + hill.seed * n * 1.7 + n * n * 0.31)
        }
        path.addLine(to: CGPoint(x: r.midX + x * mm, y: r.minY + y * mm))
      }
      path.addLine(to: CGPoint(x: r.midX + (half + 0.5) * mm, y: r.maxY + 2))
      path.closeSubpath()
      g.fill(path, with: .color(hill.colour))
    }
  }
}
