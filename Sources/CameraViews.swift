import AppKit
import SwiftUI

/// Module ①'s workspace with the camera: the live view filling the copy stand's dark base, and
/// floating over it on glass the camera's focus magnifier and the sharpness above and the focus
/// controls and the shutter below. On the picture the focus box (click to move it). The last
/// picture's focus check is in the right panel.
/// Module ① with the camera: the live view, or the pictures taken as a contact sheet or one at a
/// time, as the scanner's are shown. The sheet and the frame show each picture in daylight white
/// balance (日光) or as read (原样), with its exposure.
struct CaptureViewPicker: View {
  @ObservedObject var m: AppModel
  enum Way: Hashable { case live, sheet, single }
  var body: some View {
    Picker("视图", selection: Binding(
      get: { !m.reviewingShots ? Way.live : m.singleView ? .single : .sheet },
      set: { way in
        switch way {
        case .live: m.reviewingShots = false
        case .sheet: m.reviewingShots = true; m.showSingle(false)
        case .single: m.reviewingShots = true; m.showSingle(true)
        }
      })) {
      Text("取景").tag(Way.live)
      Text("单张").tag(Way.single)
      Text("接触表").tag(Way.sheet)
    }.pickerStyle(.segmented).labelsHidden().frame(width: 200)
      .disabled(m.frames.isEmpty && !m.reviewingShots)
      .help(m.frames.isEmpty ? "拍了照片以后，可以在单张或接触表里看拍好的照片" : "实时取景，或看拍好的照片：单张 / 接触表（⌘1 在两者间切换）")
  }
}

struct CameraStage: View {
  @ObservedObject var m: AppModel
  @ObservedObject var camera: CameraController
  @State private var ring: CGFloat = 0
  @State private var histogram = true
  /// Where the pieces of glass over the stage are named, so one flows out of another.
  @Namespace private var glass
  /// How tall the bars over the stage are, so the live picture lies between them.
  @State private var topBar: CGFloat = 0
  @State private var bottomBar: CGFloat = 0
  @Environment(\.colorScheme) private var scheme
  var body: some View {
    HStack(spacing: 0) {
      ZStack {
        // The window's ground shows: the live view itself frosted past recognition and mostly
        // grey, so a negative's orange mask does not colour the window.
        Color.clear
        // The live picture between the bars, which cover none of it: the film's edges show whole,
        // as the frame is set on the copy stand.
        GeometryReader { geo in
          liveView(in: CGSize(width: geo.size.width, height: max(80, geo.size.height - topBar - bottomBar)))
            .offset(y: topBar)
        }
        VStack(spacing: 0) {
          Group {
            if Liquid.available {
              LiquidGroup(spacing: 12) { fittedTopRow }.padding(.horizontal, 12).padding(.top, 10)
            } else {
              // Concentric with the stage's corners, 12 points in from them.
              fittedTopRow.padding(.horizontal, 10).padding(.vertical, 6).glassPane(radius: CameraStage.corner - 12)
                .padding(.horizontal, 12).padding(.top, 10)
            }
          }.onHeightChange { topBar = $0 }
          Spacer()
          if !Liquid.available, let toast = m.captureToast {
            GlassToast(text: toast).transition(.move(edge: .bottom).combined(with: .opacity)).padding(.bottom, 8)
          }
          Group {
            if Liquid.available {
              LiquidGroup(spacing: 14) {
                VStack(spacing: 10) {
                  if m.tileShoot != nil {
                    tiles.padding(.horizontal, 14).padding(.vertical, 8)
                      .liquid(RoundedRectangle(cornerRadius: 18), LiquidStyle(tint: scheme == .light ? .white.opacity(0.25) : .black.opacity(0.22)), id: "tiles", in: glass) { $0 }
                      .transition(.opacity)
                  }
                  controls
                }
              }.padding(.horizontal, 12).padding(.bottom, 12)
            } else {
              VStack(spacing: 8) {
                if m.tileShoot != nil {
                  tiles
                  Divider()
                }
                controls
              }.padding(.horizontal, 12).padding(.vertical, 10).glassPane(radius: CameraStage.corner - 12)
                .padding(.horizontal, 12).padding(.bottom, 12)
            }
          }.onHeightChange { bottomBar = $0 }
          .animation(Liquid.flow, value: m.tileShoot == nil)
        }.animation(.spring(response: 0.35, dampingFraction: 0.8), value: m.captureToast)
      }
    }.background(CameraKeyCatcher { press($0) })
  }
  /// Space and Return pressed on the live view (`CameraKeys`): AF and the shutter, when their keys
  /// would take a press.
  func press(_ key: CameraKeys.Press) -> Bool {
    switch key {
    case .focus:
      guard camera.connected || camera.phase == .missing else { return false }
      camera.autofocus()
    case .shoot:
      guard camera.connected && !camera.awaitingPicture else { return false }
      m.pressShutter()
    }
    return true
  }
  /// The stage's corner radius where it floats between the panels; what lies in its corners is
  /// concentric with it.
  static let corner: CGFloat = 24
  /// A group of controls as a drop of glass of its own, over the picture; named `id`, it flows out
  /// of the glass beside it as it comes, and back into it as it goes.
  func drop(_ group: some View, id: String? = nil, tint: Color? = nil) -> some View {
    group.padding(.horizontal, 10).padding(.vertical, 5)
      .liquid(Capsule(), LiquidStyle(tint: tint ?? (scheme == .light ? .white.opacity(0.25) : .black.opacity(0.22))), id: id, in: id == nil ? nil : glass) { $0 }
  }
  /// The top row as wide as the stage allows: with the live histogram's strip, or without it on a
  /// narrow stage, where it would push the window's columns past its edges.
  var fittedTopRow: some View {
    WidthFit {
      topRow(strip: true)
    } compact: {
      topRow(strip: false)
    }
  }
  /// The camera's focus magnifier, the histogram, and the sharpness.
  @ViewBuilder func topRow(strip: Bool) -> some View {
    HStack(spacing: 10) {
      // To the pictures taken, on the light table or one at a time, and back.
      if Liquid.available { drop(CaptureViewPicker(m: m)) } else { CaptureViewPicker(m: m) }
      // The camera's own magnifier: the live view is then that part of the sensor, pixel for pixel.
      if !camera.magnifications.isEmpty {
        let viewing = Picker("对焦放大", selection: Binding(get: { camera.magnification }, set: { camera.magnify($0) })) {
          Text("1×").tag(Int64(0))
          ForEach(camera.magnifications, id: \.self) { m in Text(String(format: "%.1f×", Double(m) / 10)).tag(m) }
        }.pickerStyle(.segmented).labelsHidden().frame(width: 150)
          .help("相机的对焦放大：实时取景传回对焦点附近的真实像素，用来看清楚对没对上焦；点画面移对焦点前先回 1×")
        // The picker and the readout on drops of glass; the keys are glass themselves.
        if Liquid.available { drop(viewing) } else { viewing }
      }
      Button {
        withAnimation(Liquid.flow) { histogram.toggle() }
      } label: {
        Image(systemName: "chart.bar.xaxis").frame(width: 16)
      }.glassAction(on: histogram).controlSize(.small).liquidName("histogram-key", in: glass)
        .accessibilityLabel("直方图").accessibilityValue(histogram ? "开" : "关")
        .help(histogram ? "收起实时取景的直方图" : "在上面这条显示实时取景的直方图")
      // The live histogram in the bar, over none of the picture, beside its key: shown, it flows
      // out of the key as a drop, and back into it put away.
      if strip, histogram, let h = camera.liveHistogram {
        if Liquid.available { drop(LiveHistogramStrip(histogram: h), id: "histogram") } else { LiveHistogramStrip(histogram: h) }
      }
      Spacer(minLength: 8)
      if let s = camera.sharpness {
        let sharp = Text(String(format: "清晰度 R %.1f  G %.1f  B %.1f", s.r * 1e4, s.g * 1e4, s.b * 1e4)).readout(10)
          .help("对焦框里的清晰度（拉普拉斯能量 × 10⁴）：越大越清楚，只在同一画面里前后比较")
        if Liquid.available { drop(sharp) } else { sharp }
      }
    }
  }
  /// The live frame fitted to the stage, under the bars as a picture lies under glass, with the
  /// focus box over it.
  @ViewBuilder func liveView(in size: CGSize) -> some View {
    if let live = camera.live {
      let fit = fitted(CGSize(width: live.width, height: live.height), in: size)
      let at = CGPoint(x: camera.focusPoint.x * fit.width, y: camera.focusPoint.y * fit.height)
      Image(decorative: live, scale: 1).resizable().interpolation(.high)
        .frame(width: fit.width, height: fit.height)
        .overlay {
          if camera.magnification == 0 {
            let b = camera.focusBox
            Rectangle().stroke(Hardware.amber, lineWidth: 1.5)
              .frame(width: b.width * fit.width, height: b.height * fit.width).position(at)
          }
        }
        // 接片拍: where the last tile lies now, the part shared tinted.
        .overlay {
          if camera.magnification == 0, let t = m.tileShoot, t.shot > 0, !t.done, !camera.awaitingPicture {
            TileOverlapMarks(follow: m.tileFollow, last: t.shot)
          }
        }
        .contentShape(Rectangle())
        .gesture(SpatialTapGesture().onEnded { tap in
          guard camera.magnification == 0 else { return }
          camera.setFocusPoint(CGPoint(x: tap.location.x / fit.width, y: tap.location.y / fit.height))
        })
        .frame(width: size.width, height: size.height)
    } else {
      VStack(spacing: 8) {
        // The copy stand the live view will come from: the camera over the film, lit from below.
        CopyStandObject().frame(width: 240, height: 284)
          .opacity(camera.connected ? 1 : 0.7)
        Text(camera.connected ? "等待实时取景…" : camera.phase == .missing ? "这份 App 没有带 Sony SDK" : "相机还没有连接")
          .font(.system(size: 13)).foregroundStyle(.secondary)
        // The way in where the eye is, as the left panel's key: one click from the empty view.
        if !camera.connected && camera.phase != .missing {
          Button {
            m.connectCamera()
          } label: {
            Label(camera.phase == .connecting ? "正在连接…" : "连接相机", systemImage: "cable.connector")
          }.buttonStyle(KeyStyle(prominent: true)).controlSize(.large).disabled(camera.phase == .connecting)
            .help("用左边「连接方式」里选的方式连接 A7R IV（相机的 USB 连接方式选「PC 遥控」）")
            .padding(.top, 6)
        }
      }.frame(width: size.width, height: size.height)
    }
  }
  func fitted(_ size: CGSize, in box: CGSize) -> CGSize {
    let k = min((box.width - 24) / max(1, size.width), (box.height - 24) / max(1, size.height))
    return CGSize(width: size.width * k, height: size.height * k)
  }
  /// 接片拍's bar (`TileShootBar`), over the controls while it is on.
  var tiles: some View { TileShootBar(m: m, camera: camera, follow: m.tileFollow) }
  /// Focusing on one row, pixel shift on the next, and beside both AF and the shutter release, two
  /// round keys of one size, as on a camera's back. With SwiftUI's glass each group is a drop of its
  /// own, the pixel-shift files counted in beads of glass, and each note of a picture filed rising
  /// out of the shutter as a drop pinches off.
  var controls: some View {
    let liquid = Liquid.available
    return HStack(spacing: 16) {
      VStack(spacing: 8) {
        HStack(spacing: 10) {
          // The lock as a drop of amber glass, flowing in as AF locks and away let go.
          if camera.focusLocked {
            let lock = Label("已锁焦", systemImage: "lock.fill").font(.system(size: 11, weight: .medium)).lineLimit(1).fixedSize()
              .accessibilityLabel("焦点已锁住")
            if liquid {
              drop(lock, id: "focus-lock", tint: Hardware.accent.opacity(0.5))
            } else {
              lock.padding(.horizontal, 8).padding(.vertical, 4).background(Capsule().fill(Hardware.accent.opacity(0.35)))
            }
            // Let go of the lock without taking a picture.
            Button {
              camera.unlockFocus()
            } label: {
              Label("解除锁焦", systemImage: "lock.open").lineLimit(1).fixedSize()
            }.glassAction()
              .help("松开 AF 锁焦时按住的半按：焦点不再锁住，按快门时相机会先对焦一次；要再锁住，按 AF")
          }
          let stepping = HStack(spacing: 3) {
            ForEach([-6, -3, -1], id: \.self) { s in
              Button { camera.step(s) } label: { Text(s == -6 ? "«" : s == -3 ? "‹‹" : "‹").frame(width: 16) }.glassAction()
                .help("对焦往近处走（Near \(-s) 档）：相机在手动对焦，或按 AF 锁住焦点之后")
            }
            FocusRing(offset: $ring) { camera.step($0) }.frame(minWidth: 56, idealWidth: 120, maxWidth: 120).frame(height: 24)
            ForEach([1, 3, 6], id: \.self) { s in
              Button { camera.step(s) } label: { Text(s == 6 ? "»" : s == 3 ? "››" : "›").frame(width: 16) }.glassAction()
                .help("对焦往远处走（Far \(s) 档）：相机在手动对焦，或按 AF 锁住焦点之后")
            }
          }
          // Named, as the round keys are: the arrows and the ring alone read as a slider of nothing.
          Text("对焦").font(.system(size: 11)).foregroundStyle(.secondary).fixedSize()
          stepping
          Spacer(minLength: 0)
        }
        HStack(spacing: 10) {
          let shifting = HStack(spacing: 10) {
            Picker("像素位移", selection: Binding(get: { m.pixelShiftCount }, set: { m.choosePixelShift($0) })) {
              Text("单张").tag(1)
              Text("位移 4").tag(4)
              Text("位移 16").tag(16)
            }.pickerStyle(.segmented).labelsHidden().frame(width: 190)
              .disabled(camera.shiftSwitching != nil || camera.awaitingPicture || !m.pendingShift.isEmpty || (m.tileShoot?.shot ?? 0) > 0)
              .help((camera.shiftDirect ? "选了就由 App 把相机设好：打开或关上像素位移，张数 4 或 16，连着时直接改，取景不停；" : "选了就由 App 把相机设好：打开或关上像素位移，张数 4 或 16。Sony 的 SDK 改不了这一项，App 先断开它，用相机自己的 PTP 设好再连上，取景停十来秒；") + "没连着时，连接时设。连接时这里先跟着相机现在的设置。间隔在相机菜单里选最短。一次快门收到的一组合成一张：4 张时每个点的红、绿、蓝都是实测的，没有去马赛克的假色；16 张再加上半像素的位移，合成长宽各两倍的画面（A7R IV 约 2.45 亿像素，每组约 2 GB 原片加 1.5 GB 合成图）")
            if m.pixelShiftCount == 16 {
              Toggle("超采样", isOn: $m.shiftSupersample).toggleStyle(.checkbox).font(.system(size: 11))
                .help("超采样到传感器原生尺寸：颜色更干净、噪声略低、文件小四分之三；解析力和 4 张相同。不勾时合成长宽各两倍的画面（A7R IV 约 2.45 亿像素、1.5 GB）")
            }
            if camera.shiftSwitching != nil {
              ProgressView().controlSize(.small).help("正在把相机设为" + CameraController.shiftName(camera.shiftSwitching ?? 1))
            } else if m.pixelShiftCount > 1 {
              ShiftBeads(count: m.pixelShiftCount, got: m.pendingShift.count)
            }
          }
          if liquid { drop(shifting) } else { shifting }
          // A film larger than one copy, shot as a row of tiles one at a time.
          Button {
            withAnimation(Liquid.flow) { m.tileShoot == nil ? m.startTileShoot() : m.endTileShoot() }
          } label: {
            Label("接片拍", systemImage: "rectangle.split.3x1").lineLimit(1).fixedSize()
          }.glassAction(on: m.tileShoot != nil).liquidName("tile-key", in: glass)
            .help(m.tileShoot == nil
              ? "接片拍：比一次翻拍大的底片（120 的长边）一张张带着拍。取景上标出和上一张重叠的部分，说该往哪挪、挪够没有；焦点一直锁着，像素位移不变；拍完一格接成一张"
              : "结束接片拍：拍好的几张留着，以后在胶片条上右键接")
          Spacer()
        }
      }
      // Each round key named under it with its key, the shutter's blank face otherwise unlabelled.
      VStack(spacing: 4) {
        AFKey { camera.autofocus() }.liquidName("af", in: glass)
          .help("自动对焦（空格）：在对焦框处自动对焦一次并锁住焦点：相机能切手动对焦就切过去；不能（镜头开关在 AF）就在 DMF 里半按按住。锁住时可以步进微调，快门不会再对焦；拍完一张会松开")
        Text("对焦 · 空格").font(.system(size: 10)).foregroundStyle(.secondary).fixedSize().accessibilityHidden(true)
      }
      VStack(spacing: 4) {
        ShutterKey(enabled: camera.connected && !camera.awaitingPicture, busy: camera.awaitingPicture, shots: camera.shots) { m.pressShutter() }
          .help(camera.awaitingPicture ? "上一张还在写入和传输，到了再拍" : "拍摄（回车）：只拍不对焦，对焦请按 AF（空格）")
          .overlay(alignment: .topTrailing) {
            if liquid, let toast = m.captureToast {
              DropToast(text: toast).id(toast).transition(.scale(scale: 0.3, anchor: .bottomTrailing).combined(with: .opacity))
            }
          }
        Text("拍摄 · 回车").font(.system(size: 10)).foregroundStyle(.secondary).fixedSize().accessibilityHidden(true)
      }
    }.buttonStyle(.bordered).controlSize(.small).disabled(!camera.connected && camera.phase != .missing)
      .animation(Liquid.flow, value: camera.focusLocked)
  }
}

/// The files of a pixel-shift shot as beads, one lit as each comes in; when the group is complete
/// they run together into one drop for a moment.
struct ShiftBeads: View {
  let count: Int
  let got: Int
  @State private var gathered = false
  var body: some View {
    let size: CGFloat = count > 8 ? 7 : 10
    HStack(spacing: gathered ? -size * 0.8 : count > 8 ? 2 : 3) {
      ForEach(0..<count, id: \.self) { i in
        let lit = gathered || i < got
        Color.clear.frame(width: size, height: size)
          .liquid(Circle(), LiquidStyle(tint: lit ? Hardware.amber.opacity(0.85) : nil)) {
            $0.overlay(Circle().fill(lit ? Hardware.amber : Hardware.adaptive(NSColor(white: 1, alpha: 0.16), NSColor(white: 0, alpha: 0.16))))
          }
      }
    }
    .animation(Liquid.flow, value: got)
    .onChange(of: got) { old, new in
      // Back to none from some: the group came in whole.
      guard new == 0, old > 0 else { return }
      withAnimation(Liquid.flow) { gathered = true }
      DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { withAnimation(Liquid.flow) { gathered = false } }
    }
    .help("像素位移：已收到 \(got) / \(count) 张")
    .accessibilityElement().accessibilityLabel("像素位移").accessibilityValue("\(got) / \(count)")
  }
}

/// A note of a picture filed, out of the shutter: a drop that grows from the key, still joined
/// to it, and rises away until it pinches off.
struct DropToast: View {
  let text: String
  @State private var risen = false
  @Environment(\.accessibilityReduceMotion) private var still
  var body: some View {
    Text(text).font(.system(size: 12, weight: .medium)).foregroundStyle(Hardware.ink).fixedSize()
      .padding(.horizontal, 14).padding(.vertical, 7)
      .liquid(Capsule(), LiquidStyle(tint: Hardware.adaptive(NSColor(white: 0, alpha: 0.3), NSColor(white: 1, alpha: 0.3)))) { $0.glassPane(radius: 16, darken: 0.35) }
      .offset(y: risen ? -58 : -18)
      .allowsHitTesting(false)
      .onAppear {
        if still { risen = true } else { withAnimation(.spring(response: 0.7, dampingFraction: 0.6).delay(0.08)) { risen = true } }
      }
  }
}

/// A knurled focus ring lying on its side: drag it to turn the lens, a Near/Far step of 1 for every
/// 14 points, the knurling moving with it.
struct FocusRing: View {
  @Binding var offset: CGFloat
  let step: (Int) -> Void
  @State private var last: CGFloat = 0
  var body: some View {
    GeometryReader { geo in
      ZStack {
        RoundedRectangle(cornerRadius: 4).fill(LinearGradient(colors: [Color(white: 0.3), Color(white: 0.12), Color(white: 0.22)], startPoint: .top, endPoint: .bottom))
        HStack(spacing: 4) {
          ForEach(0..<Int(geo.size.width / 5) + 4, id: \.self) { _ in
            Rectangle().fill(Color.black.opacity(0.45)).frame(width: 1.2)
          }
        }.offset(x: offset.truncatingRemainder(dividingBy: 5)).clipped()
        RoundedRectangle(cornerRadius: 4).stroke(Color.white.opacity(0.12), lineWidth: 0.6)
      }
      .frame(width: geo.size.width, height: geo.size.height)
      .clipShape(RoundedRectangle(cornerRadius: 4))
      .contentShape(Rectangle())
      .gesture(DragGesture(minimumDistance: 1).onChanged { g in
        let moved = g.translation.width - last
        offset += moved
        if abs(moved) >= 14 {
          step(moved > 0 ? 1 : -1)
          last = g.translation.width
        }
      }.onEnded { _ in last = 0 })
    }
    .help("拖动对焦环：每 14 点走 1 档（要手动对焦模式）")
    .accessibilityElement().accessibilityLabel("对焦环").accessibilityAdjustableAction { d in step(d == .increment ? 1 : -1) }
  }
}

/// The last picture about the focus point at full resolution, one pixel of the file to one pixel of
/// the screen or larger, unsmoothed, with its sharpness channel by channel.
struct FocusCheck: View {
  @ObservedObject var m: AppModel
  @ObservedObject var camera: CameraController
  @State private var crop: CGImage?
  @State private var histogram: Histogram?
  /// The copy light's colour as the sensor reads it (green 1), for a slide's exposure note: the
  /// roll's last blank frame's, else D65 through the camera's matrix.
  @State private var lightWhite: RGB?
  @State private var scale = 2
  @State private var loading = false
  /// What is checked: the live view as it comes, or the last picture taken at full resolution.
  enum Source: Hashable { case live, shot }
  @State private var source = Source.live
  /// The live frame about the focus point: with the camera's magnifier on, the live view is that
  /// part of the sensor pixel for pixel, so it is the middle of it.
  private var liveCrop: CGImage? {
    guard let live = camera.live else { return nil }
    let w = CGFloat(live.width), h = CGFloat(live.height), side = min(248, w, h)
    let at = camera.magnification > 0 ? CGPoint(x: 0.5, y: 0.5) : camera.focusPoint
    let x = min(max(at.x * w - side / 2, 0), w - side), y = min(max(at.y * h - side / 2, 0), h - side)
    return live.cropping(to: CGRect(x: x, y: y, width: side, height: side).integral)
  }
  var body: some View {
    let live = source == .live
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        SectionTitle(text: "对焦检查", symbol: "plus.magnifyingglass")
        Spacer()
        Picker("看", selection: $source) {
          Text("实时").tag(Source.live)
          Text("上一张").tag(Source.shot)
        }.pickerStyle(.segmented).labelsHidden().fixedSize()
          .help("实时：取景画面里对焦框那一块，跟着对焦变（打开相机的对焦放大时是传感器的原始像素）；上一张：拍好的文件的全分辨率像素")
      }
      Picker("倍率", selection: $scale) {
        Text("100%").tag(1)
        Text("200%").tag(2)
        Text("400%").tag(4)
      }.pickerStyle(.segmented).labelsHidden()
      // A square as wide as the panel, the live frame's or the file's pixels about its middle.
      Color.black.opacity(0.4).aspectRatio(1, contentMode: .fit).overlay {
        if live {
          if let shown = liveCrop {
            Image(decorative: shown, scale: NSScreen.main?.backingScaleFactor ?? 2).resizable().interpolation(.none)
              .frame(width: CGFloat(shown.width) * CGFloat(scale) / (NSScreen.main?.backingScaleFactor ?? 2),
                height: CGFloat(shown.height) * CGFloat(scale) / (NSScreen.main?.backingScaleFactor ?? 2))
          } else {
            Text(camera.liveOn ? "等取景画面…" : "打开取景后在这里实时看对焦").font(.system(size: 11)).foregroundStyle(.secondary)
          }
        } else if let crop {
          let shown = crop
          let pixels = 248 / CGFloat(scale)
          Image(decorative: shown, scale: NSScreen.main?.backingScaleFactor ?? 2).resizable().interpolation(.none)
            .frame(width: CGFloat(shown.width) * CGFloat(scale) / (NSScreen.main?.backingScaleFactor ?? 2),
              height: CGFloat(shown.height) * CGFloat(scale) / (NSScreen.main?.backingScaleFactor ?? 2))
            .help(String(format: "每个文件像素放大到 %d 个屏幕像素；窗口里约 %.0f × %.0f 个文件像素", scale, pixels, pixels))
        } else {
          Text(loading ? "读取中…" : "拍一张后在这里看对焦").font(.system(size: 11)).foregroundStyle(.secondary)
        }
      }.clipped()
        .help("取的是相机文件本身的全分辨率像素（RAW 按系统默认显示），以对焦框的位置为中心。")
      if live, let s = camera.sharpness {
        Text(String(format: "清晰度×10⁴ R %.1f G %.1f B %.1f", s.r * 1e4, s.g * 1e4, s.b * 1e4)).fixedSize().readout(10)
          .help("取景画面对焦框里的清晰度，跟着对焦变：转对焦环到最大")
      } else if !live, let crop {
        let s = Sharpness.measure(crop, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        Text(String(format: "清晰度×10⁴ R %.1f G %.1f B %.1f", s.r * 1e4, s.g * 1e4, s.b * 1e4)).fixedSize().readout(10)
          .help("这块原图的清晰度：三个通道差得多时，说明有色差，红和蓝的焦点不在同一处")
      }
      if let histogram { LastHistogram(histogram: histogram) }
      // A slide's light is its picture: past the sensor's white it is lost, and the sprocket holes
      // and the clearest film go first.
      if m.reversalRoll, let histogram, let note = LastHistogram.slideExposure(histogram, white: lightWhite) {
        Text(note).font(.system(size: 11)).foregroundStyle(Hardware.amberText).fixedSize(horizontal: false, vertical: true)
          .help("反转片的读数就是画面：过曝的地方读不回来，片孔透过的灯光和片子最透的地方最先溢出。估算按这盏灯的颜色（本卷最近的平场空白帧；没有时按日光）从没溢出的通道推出溢出的通道本来有多亮。")
      }
      // The base's balance in the last picture, for setting the narrowband light by.
      if let shot = m.lastShotBalance {
        VStack(alignment: .leading, spacing: 4) {
          Text("第 \(shot.frame) 张 · 片基偏色").font(.system(size: 11, weight: .medium))
          HStack(spacing: 6) {
            BaseSwatch(level: shot.balance.balanced)
            Text(shot.balance.short).fixedSize().readout(10)
            InfoButton(text: shot.balance.text, about: "片基偏色")
          }
        }.help(shot.balance.isEven ? "片基在日光白平衡下是灰的：灯的配比消掉了片基的颜色，和取景里看到的一样" : "片基在日光白平衡下还偏色：点 ⓘ 看哪盏灯调多少，调完再拍一张")
      }
      if let url = m.lastCapture {
        Text(url.lastPathComponent).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1)
        Button("按对焦点重新取") { load(url) }.font(.system(size: 11))
      }
    }.onChange(of: m.lastCapture) { _, url in
      // A new roll: the last roll's picture goes.
      if let url { load(url) } else { (crop, histogram) = (nil, nil) }
    }
      .onAppear { if crop == nil, let url = m.lastCapture { load(url) } }
  }
  func load(_ url: URL) {
    loading = true
    let point = camera.focusPoint
    let flatWhite = m.rollFlats.last.flatMap { CameraColour.white(cells: $0.cells) }
    AppModel.captureQueue.async {
      let image = AppModel.focusCrop(url, at: point, side: 248)
      let counted = Histogram.sensor(url) ?? (try? ImagePipeline.shared.load(url, maxDimension: 512)).map(Histogram.picture)
      let white = flatWhite ?? CameraColour.model(of: url).flatMap { CameraColour.toSRGB($0)?.d65 }
      DispatchQueue.main.async {
        crop = image
        histogram = counted
        lightWhite = white
        loading = false
      }
    }
  }
}

/// The last picture's histogram, a RAW's from the sensor's own values: how near full each channel
/// came and how much of it was clipped, in numbers, for setting the exposure by.
struct LastHistogram: View {
  let histogram: Histogram
  /// Over it; by default which picture it is, the camera's last.
  var title: String? = nil
  /// For a frame's film (`ExposureReading.histogram`): the share of the picture that was bare light,
  /// left out as the exposure verdict leaves it out. Nil for a whole file's.
  var bare: Double? = nil
  /// A slide's copy, from its histogram (a RAW's from the sensor): which channels clipped and by how
  /// much to bring the exposure down so the brightest, the sprocket holes' light, sits near 90%; the
  /// clipped channels' light worked out from the brightest unclipped one through the light's colour
  /// `white` (green 1). Nil where nothing clipped and the light reaches within 1½ stops of full.
  static func slideExposure(_ h: Histogram, white: RGB?) -> String? {
    guard h.linear else { return nil }
    let clip = h.clipped.values, top = h.top.values, names = ["红", "绿", "蓝"]
    func thirds(_ stops: Double) -> String {
      let n = max(1, Int((stops * 3).rounded())), whole = n / 3, part = ["", "⅓", "⅔"][n % 3]
      return whole == 0 ? part : "\(whole)\(part)"
    }
    let over = (0..<3).filter { clip[$0] > 0.001 }
    guard !over.isEmpty else {
      let brightest = top.max() ?? 1
      guard brightest < 0.35 else { return nil }
      return "反转片：最亮处离满量程还有 \(String(format: "%.1f", -log2(max(brightest, 1e-4)))) 档，可以加约 \(thirds(log2(0.9 / max(brightest, 1e-4)))) 档曝光，暗部噪点少一些"
    }
    let share = over.map { clip[$0] }.max() ?? 0
    let said = "反转片：" + over.map { names[$0] }.joined(separator: "、") + String(format: "过曝（%.1f%% 的感光点到顶）", share * 100)
    // How bright the clipped channels' light was: the unclipped channel that reads the most light
    // for its share of the light's colour, carried across by that colour.
    let unclipped = (0..<3).filter { clip[$0] <= 0.001 }
    guard let white, let u = unclipped.max(by: { top[$0] / white.values[$0] < top[$1] / white.values[$1] }) else {
      return said + "，三个通道都到顶了：曝光先降 2 档再拍一张看"
    }
    let level = top[u] / white.values[u], worst = over.map { level * white.values[$0] }.max() ?? 1
    let stops = log2(worst / 0.9)
    guard stops > 0.15 else { return said + "，曝光降 ⅓ 档" }
    return said + "，曝光降约 \(thirds(stops)) 档，让片孔里的灯光和最亮处刚好不溢出"
  }
  /// Stops below full.
  func ev(_ v: Double) -> String { v >= 0.999 ? "  0.0" : String(format: "%+5.1f", log2(max(v, 1e-4))) }
  var body: some View {
    let h = histogram
    return VStack(alignment: .leading, spacing: 6) {
      Text(title ?? (h.linear ? "上一张 RAW · 传感器原始值" : "上一张 · 相机渲染的画面")).font(.system(size: 11, weight: .medium))
      HistogramView(histogram: h).frame(maxWidth: .infinity).frame(height: 64)
      Text(String(format: "亮端  R %3.0f%%  G %3.0f%%  B %3.0f%%", h.top.r * 100, h.top.g * 100, h.top.b * 100)
        + (h.linear ? "\n距满  R \(ev(h.top.r)) G \(ev(h.top.g)) B \(ev(h.top.b)) EV" : "")
        + String(format: "\n过曝  R %.2f%% G %.2f%% B %.2f%%", h.clipped.r * 100, h.clipped.g * 100, h.clipped.b * 100)
        + (bare.map { $0 > 0.001 ? String(format: "\n裸光  %.1f%% 不计", $0 * 100) : "" } ?? ""))
        .fixedSize().readout(10)
    }
    .help(bare != nil
      ? "这一张胶片的读数，和曝光指示看的一样：横轴从黑到满量程，按比例，左右等距就是光量等比例；竖线是 1/4、1/2、3/4。不加白平衡，所以翻拍的绿通道最高。三个通道都到顶的裸光（灯箱、空片框）不算在内。亮端是每个通道最亮的 0.5% 从哪里开始，距满是它离满量程还差几档，过曝是到顶（满量程的 98% 以上）的比例，应为 0。"
      : h.linear
      ? "横轴是传感器读数，按比例从黑到满量程，左右等距就是光量等比例；竖线是 1/4、1/2、3/4。亮端是每个通道最亮的 0.5% 从哪里开始；距满是它离满量程还差几档。过曝是到顶的感光点的比例，应为 0。"
      : "这张不是无压缩 ARW，只能看相机渲染出来的画面，按它的曲线编码，不等于传感器读数。")
  }
}

/// Module ①'s left panel with the camera: connection, exposure, focus mode, file type, where the
/// pictures go, pixel shift, and the log for when something does not work.
struct CameraPanel: View {
  @ObservedObject var m: AppModel
  @ObservedObject var camera: CameraController
  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack(spacing: 8) {
        StatusLED(lamp: camera.connected ? .ready : camera.phase == .connecting ? .busy : .fault, size: 7)
        Text(camera.connected ? camera.model : camera.phase == .missing ? "没有 SDK" : camera.phase == .connecting ? "连接中" : "未连接").readout(10)
        if camera.connected { Text(camera.link.name).font(.system(size: 10)).foregroundStyle(.tertiary) }
        Spacer()
      }
      if !camera.message.isEmpty {
        Text(camera.message).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      }
      HStack {
        if camera.connected {
          Button("断开") { camera.disconnect() }
          Button(camera.liveOn ? "关实时取景" : "开实时取景") { camera.setLive(!camera.liveOn) }
        } else {
          Button {
            m.connectCamera()
          } label: {
            Label("连接相机", systemImage: "cable.connector")
          }.buttonStyle(KeyStyle(prominent: true)).disabled(camera.phase == .missing || camera.phase == .connecting)
        }
      }
      // How the camera is reached, chosen while it is not connected.
      if !camera.connected {
        HStack {
          Text("连接方式").font(.system(size: 12)).foregroundStyle(.secondary)
          Spacer()
          Picker("连接方式", selection: Binding(get: { camera.link }, set: { m.useCameraLink($0) })) {
            ForEach(CameraController.Link.allCases, id: \.self) { Text($0.name).tag($0) }
          }.labelsHidden().fixedSize().font(.system(size: 11)).disabled(camera.phase == .connecting)
        }.help("直连 PTP：App 直接讲相机自己的协议，和 Imaging Edge 一样，像素位移的开关和张数连着就能改，取景不停。Sony SDK：Sony 给第三方的开发包，改像素位移时要先断开它再连上。直连有问题时可以换回 SDK。")
      }
      // Where the pictures go, one choice before and while connected; never the card alone, or none would come here.
      HStack {
        Text("保存到").font(.system(size: 12)).foregroundStyle(.secondary)
        Spacer()
        Picker("保存到", selection: Binding(get: { m.keepsOnCard }, set: { m.keepOnCard($0) })) {
          Text("只存电脑").tag(false)
          Text("电脑和存储卡").tag(true)
        }.labelsHidden().fixedSize().font(.system(size: 11))
          .disabled(camera.connected && camera.properties["StillImageStoreDestination"]?.settable != true)
      }.help("照片总是传到电脑；选「电脑和存储卡」时，存储卡上再留一份（要插卡）。下次连接照这里设定，连着时改也立刻生效。")
      if camera.connected {
        Divider()
        HStack {
          SectionTitle(text: "曝光", symbol: "camera.aperture")
          Spacer()
          InfoButton(
            text: "模式由相机上的转盘决定：M 档时快门、光圈都能改，A 档只改光圈，S 档只改快门。光圈要电子镜头才能远程改（比如 Sigma 70mm F2.8 DG Macro Art）；翻拍底片一般从 f/5.6–8 开始试。\n\n每一项点 ‹ › 走一档，点中间的数值从列表里选。",
            about: "曝光")
        }
        exposureReadout
        VStack(spacing: 8) {
          setting("快门", "ShutterSpeed")
          setting("光圈", "FNumber")
          setting("ISO", "IsoSensitivity")
          setting("模式", "ExposureProgramMode")
          setting("曝光补偿", "ExposureBiasCompensation")
        }
        Divider()
        HStack {
          SectionTitle(text: "白平衡", symbol: "thermometer.sun")
          Spacer()
          InfoButton(
            text: "RAW 的数据不受白平衡影响，App 解码时整卷固定 5500K；这里只改实时取景和 JPEG 的颜色。固定一个色温，取景每张颜色一致。",
            about: "相机白平衡")
        }
        VStack(spacing: 8) {
          setting("模式", "WhiteBalance")
          if camera.properties["WhiteBalance"]?.value == CameraController.colourTemperatureMode {
            HStack {
              Text("色温").font(.system(size: 13)).foregroundStyle(.secondary)
              Spacer()
              CameraStepper(text: camera.properties["Colortemp"]?.text ?? "--", choices: [3200, 4000, 5000, 5500, 6500].map { k in ("\(k)K", { camera.setColourTemperature(k) }) },
                back: { camera.nudgeColourTemperature(by: -100) }, on: { camera.nudgeColourTemperature(by: 100) },
                backHelp: "冷一点：减 100K", onHelp: "暖一点：加 100K")
            }
          } else {
            HStack {
              Text("色温").font(.system(size: 13)).foregroundStyle(.secondary)
              Spacer()
              Button("固定为 5500K") { camera.setColourTemperature(5500) }.font(.system(size: 12))
                .help("把相机的白平衡设成色温 5500K：取景每张颜色一致")
            }
          }
        }
        Divider()
        SectionTitle(text: "对焦", symbol: "scope")
        HStack {
          Button("AF-S") { camera.set("FocusMode", 2) }
          Button("MF") { camera.set("FocusMode", 1) }
          Spacer()
          Text(camera.properties["FocusMode"]?.text ?? "--").readout(10)
        }
        setting("区域", "FocusArea")
        if let f = camera.properties["FocusIndication"] { labeled("状态", f.text) }
        Text("点取景画面移动对焦点：对焦区域要是「自由点」。")
          .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        Divider()
        Text("文件").font(.system(size: 12, weight: .medium))
        setting("格式", "FileType")
        Text("RAW 请在相机菜单里设为「无压缩」，远程改不了这一项。")
          .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      }
      Divider()
      // What to set on the camera in a line; the whole of it behind ⓘ.
      HStack {
        Text("像素位移").font(.system(size: 12, weight: .medium))
        Spacer()
        InfoButton(text: "在取景区下方左边的「单张 / 位移 4 / 位移 16」里选，App 就把相机设好：打开或关上像素位移，设好张数。直连 PTP 时在连接里直接改，取景不停；用 Sony SDK 时它改不了这一项，App 先断开它，用相机自己的 PTP 设好，再连上，取景停十来秒。在相机菜单里改了，那里也跟着变。连接时那里先跟着相机现在的设置。间隔请在相机菜单里选最短，RAW 设为无压缩。按一次快门，相机拍一组，App 把这一组放进同一个文件夹，合成一张再转换。\n\n4 张：每张传感器移一个像素，合成的每个点红、绿、蓝都是实测的，没有去马赛克的假色，颗粒和细边缘的颜色更干净；像素数不变。\n\n16 张：4 组这样的 4 张，组与组之间再移半个像素，合成长宽各两倍的画面。半像素位移由 App 从画面上实测（相机给的常差 0.1–0.2 像素），每个点取离它最近的那一组。A7R IV 一组约 19 秒、原片约 2 GB，合成图约 1.5 GB，合成时要约 3 GB 内存。能多出的细节取决于镜头：在 Vlad's 测试标靶上，16 张比 4 张只多分辨了一个元素。\n\n勾选「超采样」时，16 张合成后再缩回传感器原生尺寸（Lanczos-3）：颜色比 4 张更干净（标靶上假色少约 30%）、噪声略低（暗处低 10–15%）、文件小四分之三；解析力和 4 张相同。\n\n一组之间胶片、相机或灯不能动：两次绿色相差超过 4%（正常约 1.5%），或 16 张的半像素位移偏离超过 0.25 像素时，App 会提醒重拍。")
      }
      // Where it is chosen, in a few words; the camera's settings for it behind ⓘ.
      Text("张数在取景区下方左边选" + (camera.shiftDirect ? "" : "（取景停十来秒）"))
        .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      Divider()
      // 接片拍 started from here as from the key under the live view; how, in the guide.
      HStack {
        Text("接片").font(.system(size: 12, weight: .medium))
        Spacer()
        Button("怎么拍…") { m.showStitchGuide() }.font(.system(size: 11))
        Button(m.tileShoot == nil ? "开始接片拍" : "结束接片拍") { m.tileShoot == nil ? m.startTileShoot() : m.endTileShoot() }
          .font(.system(size: 11))
      }
      Text("比一次翻拍大的底片（120 的长边）分几张拍：「接片拍」一张张带着拍，取景上标出和上一张的重叠，拍完一格接成一张")
        .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      Divider()
      HStack {
        Text("去串色校准").font(.system(size: 12, weight: .medium))
        Spacer()
        InfoButton(text: "去串色校准：拿走底片，灯上什么都不放，只开红灯、只开绿灯、只开蓝灯各拍一张空白帧。向导一步步说开哪种灯，每张拍完马上读出曝光和串色，不合适会说怎么改；三张都能用，就算出矩阵，和现在用的一起列出来，确认以后才换上。这三张存在应用支持文件夹的「光源标定」里，不进胶片条。\n\n之后翻拍时，读出 RAW 先按这组矩阵去串色。换了灯或相机，就再标一次；灯的亮度配比怎么调都不用重标。\n\n微距镜头的暗角和灯的不匀不在这里补：在 ② 去色罩「胶片」一节的「平场」里用一张空白帧（三种灯一起开），去串色开不开都行。")
      }
      // What it does is behind ⓘ and in the wizard's own steps.
      Button {
        m.openLightWizard()
      } label: {
        Label("去串色校准…", systemImage: "light.panel")
      }.disabled(m.isWorking)
      Text(m.lightDescription).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      DisclosureGroup("诊断") {
        ScrollView {
          Text(camera.log.suffix(60).joined(separator: "\n")).font(.system(size: 9, design: .monospaced))
            .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
        }.frame(height: 160)
        Button("复制诊断信息") {
          NSPasteboard.general.clearContents()
          NSPasteboard.general.setString(camera.log.joined(separator: "\n"), forType: .string)
        }.font(.system(size: 11))
      }.font(.system(size: 11))
    }
  }
  func labeled(_ name: String, _ value: String) -> some View {
    HStack {
      Text(name).font(.system(size: 11)).foregroundStyle(.secondary)
      Spacer()
      Text(value).readout(10)
    }
  }
  /// A setting with the values the camera offers for it.
  /// A setting of the camera: ‹ and › a step either way along what it takes, the value its list.
  func setting(_ title: String, _ name: String) -> some View {
    let p = camera.properties[name]
    return HStack {
      Text(title).font(.system(size: 13)).foregroundStyle(.secondary)
      Spacer()
      if let p, p.settable, !p.values.isEmpty {
        let all = p.choices
        let i = all.firstIndex(of: p.value)
        let back: (() -> Void)? = i.flatMap { k in k > 0 ? { camera.set(name, all[k - 1]) } : nil }
        let on: (() -> Void)? = i.flatMap { k in k + 1 < all.count ? { camera.set(name, all[k + 1]) } : nil }
        CameraStepper(text: p.text, choices: all.map { v in (CameraProperty.describe(name, v), { camera.set(name, v) }) }, back: back, on: on)
      } else {
        Text(p?.text ?? "--").font(.system(size: 13, weight: .medium)).monospacedDigit().foregroundStyle(.secondary)
          .help("相机上的转盘或镜头决定，这里改不了")
      }
    }
  }
  /// Shutter, aperture and ISO together, large, as the camera's top display shows them, with the
  /// mode, the compensation, the pictures taken and the battery.
  private var exposureReadout: some View {
    let p = camera.properties
    return TopLCD(
      shutter: p["ShutterSpeed"]?.text ?? "--", aperture: p["FNumber"]?.text ?? "--", iso: p["IsoSensitivity"]?.text ?? "--",
      bias: p["ExposureBiasCompensation"]?.text, mode: p["ExposureProgramMode"]?.text, shots: camera.shots,
      battery: p["BatteryRemain"].flatMap { $0.value >= 0 && $0.value <= 100 ? Double($0.value) / 100 : nil })
      .help(p["BatteryRemain"].map { "电量 \($0.text)" } ?? "")
  }
}

/// A view's height as laid out, told each time it changes.
private struct LaidOutHeight: PreferenceKey {
  static let defaultValue: CGFloat = 0
  static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}
extension View {
  func onHeightChange(_ action: @escaping (CGFloat) -> Void) -> some View {
    background(GeometryReader { g in Color.clear.preference(key: LaidOutHeight.self, value: g.size.height) })
      .onPreferenceChange(LaidOutHeight.self, perform: action)
  }
}


/// A camera setting's key: ‹ a step back, the value (its list on a click), › a step on.
struct CameraStepper: View {
  let text: String
  let choices: [(String, () -> Void)]
  let back: (() -> Void)?
  let on: (() -> Void)?
  var backHelp = "前一档"
  var onHelp = "后一档"
  var body: some View {
    HStack(spacing: 0) {
      Button { back?() } label: {
        Image(systemName: "chevron.left").font(.system(size: 11, weight: .semibold)).frame(width: 24, height: 24).contentShape(Rectangle())
      }.disabled(back == nil).help(backHelp)
      Menu {
        ForEach(Array(choices.enumerated()), id: \.offset) { _, c in Button(c.0, action: c.1) }
      } label: {
        Text(text).font(.system(size: 13, weight: .medium)).monospacedDigit().lineLimit(1).frame(minWidth: 58)
      }
      .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
      Button { on?() } label: {
        Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).frame(width: 24, height: 24).contentShape(Rectangle())
      }.disabled(on == nil).help(onHelp)
    }
    .buttonStyle(.plain)
    .padding(.horizontal, 2)
    .background(Capsule().fill(Color.primary.opacity(0.07)))
    .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
  }
}

/// The live view's two keys, as AF-ON and the shutter release sit side by side on a camera's back:
/// space focuses (and locks the focus, as AF does), Return takes the picture. Plain keys only, and
/// not while a field takes typing (a roll's name or notes), where a space or a new line is the
/// text's.
enum CameraKeys {
  enum Press: Equatable { case focus, shoot }
  static func press(keyCode: UInt16, modifiers: NSEvent.ModifierFlags, typing: Bool) -> Press? {
    guard !typing, modifiers.intersection([.command, .option, .control, .shift]).isEmpty else { return nil }
    switch keyCode {
    case 49: return .focus  // space
    case 36, 76: return .shoot  // return, and the keypad's enter
    default: return nil
    }
  }
}

/// Answers `CameraKeys` in the window it is in while it is shown: the window's key presses, ahead
/// of its controls, so a space does not also press whatever control has the keyboard focus. Held
/// keys go once. `press` says whether it was taken (a key that would not take a press now, the
/// camera not connected, say, goes on as usual).
struct CameraKeyCatcher: NSViewRepresentable {
  let press: (CameraKeys.Press) -> Bool
  func makeNSView(context: Context) -> Catcher { Catcher() }
  func updateNSView(_ view: Catcher, context: Context) { view.press = press }
  final class Catcher: NSView {
    var press: ((CameraKeys.Press) -> Bool)?
    private var monitor: Any?
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      stop()
      guard window != nil else { return }
      monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
        self?.handle(event) ?? event
      }
    }
    /// A key press in the window: nil when taken, the event to go on with otherwise.
    func handle(_ event: NSEvent) -> NSEvent? {
      // Typing: a field's editor has the keys (or the field itself, about to hand them to it).
      let responder = window?.firstResponder
      let typing = responder is NSText || (responder as? NSTextField)?.isEditable == true
      guard let window, event.windowNumber == window.windowNumber, window.attachedSheet == nil,
        let key = CameraKeys.press(keyCode: event.keyCode, modifiers: event.modifierFlags, typing: typing)
      else { return event }
      if event.isARepeat { return nil }
      return press?(key) == true ? nil : event
    }
    private func stop() {
      if let monitor { NSEvent.removeMonitor(monitor) }
      monitor = nil
    }
    deinit { stop() }
  }
}
