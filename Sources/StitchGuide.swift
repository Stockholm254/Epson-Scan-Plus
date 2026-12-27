import SwiftUI

/// 接片's guide: how to shoot a film bigger than one copy as a row of tiles, and how to put them
/// together. From the Help menu, ① 采集 and 画面 › 接片…; the first time 接片 is chosen; and in place
/// of it when the frames chosen cannot be stitched, saying why.
enum StitchGuide {
  /// The film the camera's 36 mm side takes in across 120: its 56 mm picture and 2 mm either side.
  static let acrossMM = 60.0
  /// The magnification tiles are shot at, the camera's long side across the film: about 0.6.
  static let magnification = 36 / acrossMM
  /// The film along it one shot takes in: about 40 mm.
  static let fieldMM = 24 / magnification
  /// What one format takes: the shots, how far the film moves between them (a third of each shot
  /// overlapping the next), against the whole picture in one shot.
  struct Row: Identifiable {
    let name: String
    /// The picture's length along the film, in millimetres.
    let alongMM: Double
    let format: FilmFormat?
    var id: String { name }
    /// The film to take in along it: the picture and 2 mm either side.
    var span: Double { alongMM + 4 }
    var shots: Int { span <= fieldMM ? 1 : Int(((span - fieldMM) / (fieldMM * 2 / 3)).rounded(.up)) + 1 }
    /// How far to move the film between shots, in millimetres.
    var step: Double { shots > 1 ? (span - fieldMM) / Double(shots - 1) : 0 }
    /// How much of a shot the next one takes in again.
    var overlap: Double { shots > 1 ? 1 - step / fieldMM : 0 }
    /// The magnification the whole picture would be shot at in one.
    var single: Double { min(magnification, 24 / span) }
    /// How many more of the camera's pixels a millimetre of film gets, stitched.
    var gain: Double { magnification / single }
    /// Hardly more than one shot: not worth stitching.
    var worthIt: Bool { gain >= 1.2 }
  }
  static let rows = [
    Row(name: "6×4.5", alongMM: 41.5, format: .six45),
    Row(name: "6×6", alongMM: 56, format: .six6),
    Row(name: "6×7", alongMM: 69.5, format: .six7),
    Row(name: "6×9", alongMM: 84, format: .six9),
    Row(name: "6×12", alongMM: 112, format: nil),
    Row(name: "6×17", alongMM: 168, format: nil),
  ]
  /// The row of a roll's format, else 6×7's as the example.
  static func row(for format: FilmFormat) -> Row { rows.first { $0.format == format } ?? rows[2] }
  /// How many 接片拍 plans for a roll's format: its row's, three for 120 of no length given, two
  /// for anything else.
  static func shots(for format: FilmFormat) -> Int {
    if let row = rows.first(where: { $0.format == format }) { return max(2, row.shots) }
    return format == .medium ? 3 : 2
  }
  static func mm(_ v: Double) -> String { "\(Int(v.rounded())) mm" }

  /// How to shoot them, one step a line.
  static let shooting = [
    "相机和灯都不动，只挪底片。相机的长边横跨 120 的片宽：60 mm 对 36 mm，约 0.6 倍。",
    "在 ① 按「接片拍」，App 一张张带着拍：取景上标出和上一张重叠的部分，说重叠了多少、该往哪挪；焦点一直锁着，像素位移不再变。",
    "从画面的一头拍起，每次往同一个方向挪，和上一张重叠三分之一左右，上下别错开。",
  ]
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
  var body: some View {
    let example = StitchGuide.row(for: m.format)
    VStack(alignment: .leading, spacing: 14) {
      VStack(alignment: .leading, spacing: 3) {
        Text("接片").font(.system(size: 15, weight: .semibold))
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
      HStack(alignment: .top, spacing: 22) {
        VStack(alignment: .leading, spacing: 8) {
          StitchTilesPicture(row: example).frame(width: 320, height: 118)
          Text("相机不动，底片每次往左挪约 \(StitchGuide.mm(example.step))（\(example.name)，\(example.shots) 张）")
            .font(.system(size: 11)).foregroundStyle(.secondary)
          table(highlight: m.format)
        }.frame(width: 320)
        VStack(alignment: .leading, spacing: 12) {
          steps("拍", StitchGuide.shooting, from: 1)
          steps("接", StitchGuide.stitching, from: StitchGuide.shooting.count + 1)
        }.frame(maxWidth: .infinity, alignment: .leading)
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

  /// Each format's shots at about 0.6, a third overlapping, against the whole picture in one shot;
  /// the roll's own format marked.
  func table(highlight: FilmFormat) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      Text("每种画幅拍几张（约 0.6 倍、重叠三分之一）").font(.system(size: 11, weight: .medium))
      Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 3) {
        GridRow {
          ForEach(["画幅", "拍几张", "每次挪", "细节比一张拍下"], id: \.self) {
            Text($0).font(.system(size: 10)).foregroundStyle(.secondary)
          }
        }
        ForEach(StitchGuide.rows) { r in
          let ours = r.format != nil && r.format == highlight
          GridRow {
            Text(r.name).fontWeight(ours ? .semibold : .regular)
            Text("\(r.shots) 张")
            Text(StitchGuide.mm(r.step))
            Text(r.worthIt ? String(format: "多 %.1f 倍", r.gain) : "差不多，一张就好")
              .foregroundStyle(r.worthIt ? .primary : .secondary)
              .help(String(format: "一张拍下整个画面是 %.2f 倍，接片是约 0.6 倍：每毫米底片的像素多 %.1f 倍", r.single, r.gain))
          }
          .font(.system(size: 11)).monospacedDigit()
          .foregroundStyle(ours ? Hardware.amberText : .primary)
        }
      }
      if highlight.alongMM != nil, highlight != .mm135 {
        Text("这一卷是 \(highlight.rawValue)，标成了琥珀色。").font(.system(size: 10)).foregroundStyle(.secondary)
      }
    }
  }
}

/// A strip of 120 with one picture on it and the shots that take it in, each a third over the last.
struct StitchTilesPicture: View {
  let row: StitchGuide.Row
  var body: some View {
    Canvas { g, size in
      let span = row.span, scale = (size.width - 24) / span
      let film = CGRect(x: 4, y: 26, width: size.width - 8, height: size.height - 40)
      g.fill(Path(film), with: .color(Color(red: 0.62, green: 0.36, blue: 0.2).opacity(0.55)))
      let picture = CGRect(x: 12 + 2 * scale, y: film.minY + 5, width: row.alongMM * scale, height: film.height - 10)
      g.fill(Path(picture), with: .color(.black.opacity(0.38)))
      let field = StitchGuide.fieldMM * scale
      let amber = Hardware.amberText
      for k in 0..<row.shots {
        let x = 12 + Double(k) * row.step * scale
        let lift = Double(k % 2) * 4
        let shot = CGRect(x: x, y: film.minY - 3 - lift, width: field, height: film.height + 6)
        if k > 0 {
          let previous = 12 + Double(k - 1) * row.step * scale
          let shared = CGRect(x: x, y: film.minY, width: previous + field - x, height: film.height)
          g.fill(Path(shared), with: .color(amber.opacity(0.22)))
        }
        g.stroke(Path(roundedRect: shot, cornerRadius: 3), with: .color(amber), lineWidth: 1.5)
        g.draw(Text("\(k + 1)").font(.system(size: 11, weight: .semibold)).foregroundColor(amber),
               at: CGPoint(x: shot.midX, y: shot.minY - 9))
      }
      // The way the film moves under the camera that stays.
      var arrow = Path()
      let y = size.height - 6, right = size.width - 40, left = size.width - 110
      arrow.move(to: CGPoint(x: right, y: y)); arrow.addLine(to: CGPoint(x: left, y: y))
      arrow.move(to: CGPoint(x: left + 6, y: y - 4)); arrow.addLine(to: CGPoint(x: left, y: y)); arrow.addLine(to: CGPoint(x: left + 6, y: y + 4))
      g.stroke(arrow, with: .color(.secondary), lineWidth: 1.2)
      g.draw(Text("底片").font(.system(size: 10)).foregroundColor(.secondary), at: CGPoint(x: right + 16, y: y))
    }
    .accessibilityLabel("\(row.name) 分 \(row.shots) 张拍，每张和上一张重叠一段")
  }
}
