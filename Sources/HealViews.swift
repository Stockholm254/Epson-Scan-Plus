import SwiftUI

/// ③'s 修复, as Lightroom's Remove tool: the key that takes it in hand (Q), its mode, the brush's
/// size, feather and opacity (the chosen spot's too), and what changes or clears the spots.
struct HealSection: View {
  @Gated var m: AppModel
  static let info = """
    像 Lightroom 的「移除」工具：按「修复」或 Q，在单张上点一下去掉一个圆点，按住拖动涂一笔去掉一条（划痕、发丝、电线），按住 ⇧ 拖是水平或竖直的直线。松手时自动在旁边找一块来补：找边缘和这里最接近、纹理差不多的地方，避开别的修复和灰尘。

    「内容识别」从这里四周的胶片取一块块小片拼过来，再和四周接上，没有取样圈，适合去掉跨过不同东西的杂物（电线、路牌、行人）；不满意按 / 换一种补法，或者选中它、按住 ⌘ 在画面上拖出一块「取样区」，只从那里取（⌘ 点一下清除）。「修复」取一块的纹理和颗粒，颜色和明暗按这里四周的胶片接上，适合天空、墙、皮肤上的斑点；「仿制」把那块原样拷过来，适合有图案、要对齐的地方，取样的地方要和这里颜色一样。

    选中的一处画实线，它取样的地方画虚线，中间一条线指过来。拖实线把它挪走（取样的地方不动），拖虚线换取样的地方；按 / 自动换一处。点别处或换工具取消选中。

    「显示斑点」（A）只显示画面里细小的明暗变化，白点在黑底上，灰尘、发丝、划痕一眼可见；阈值越高显示得越多。

    大小 [ ]、羽化 ⇧[ ]、不透明度：选中一处时改的是它，没选中时改的是下一笔。羽化是边缘有多软；不透明度低于 100% 时只淡化，不完全去掉。⌥ 点一处或按 ⌫ 删掉它；「全部清除」去掉这一张的所有修复。每一步都能 ⌘Z 撤销。

    「同步到本卷」（选了几张时「同步到所选」）把这一张的修复拷到别的画面，像 Lightroom 同步「污点去除」：翻拍的照片按文件里的位置（相机传感器和灯箱上的灰在每张的同一位置），扫描按画框里的同一位置；每张各自找取样的地方。再同步一次会换掉上次同步过去的，各张自己的修复不动。

    修复补在胶片的原始读数上、去色罩之前（和除尘同一步），所以 ② 去色罩、去漏光、③ 调色、导出和印样都是修好的；以后改调色、裁切、旋转都不用重做。负片、反转片、黑白片都能用。
    """
  var body: some View {
    let spots = m.selected?.heals ?? []
    let chosen = m.selectedHeal
    PanelSection("修复", key: "heal", open: false, info: Self.info, forced: m.tool == .heal) {
      if !spots.isEmpty { Text("\(spots.count) 处").readout() }
      Button {
        m.useTool(m.tool == .heal ? .select : .heal)
      } label: {
        Label(m.tool == .heal ? "完成" : "修复", systemImage: CanvasTool.heal.symbol).lineLimit(1).fixedSize()
      }
      .buttonStyle(KeyStyle(latched: m.tool == .heal)).font(.system(size: 11)).disabled(m.selected == nil)
      .help(m.tool == .heal ? "结束修复 · Q 或 Esc" : "在画面上点一下或涂一笔去掉污点、划痕、杂物 · Q")
    } content: {
      VStack(alignment: .leading, spacing: 9) {
        Picker("", selection: Binding(get: { m.healBrush.mode }, set: { mode in m.setHealBrush { $0.mode = mode } })) {
          ForEach(HealMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
        .pickerStyle(.segmented).labelsHidden()
        .help("内容识别：从四周的胶片取一块块小片拼过来，没有取样圈。修复：取一块的纹理，颜色和明暗按这里四周接上。仿制：把那块原样拷过来")
        row("大小", value: sizeText) {
          Fader(title: "大小", value: Binding(get: { log(m.healBrush.size) }, set: { v in m.setHealBrush { $0.size = exp(v) } }),
            range: log(HealBrush.sizes.lowerBound)...log(HealBrush.sizes.upperBound))
        }
        row("羽化", value: "\(Int((m.healBrush.feather * 100).rounded()))") {
          Fader(title: "羽化", value: Binding(get: { m.healBrush.feather }, set: { v in m.setHealBrush { $0.feather = v } }), range: 0...1, detent: 0.5)
        }
        row("不透明度", value: "\(Int((m.healBrush.opacity * 100).rounded()))") {
          Fader(title: "不透明度", value: Binding(get: { m.healBrush.opacity }, set: { v in m.setHealBrush { $0.opacity = v } }), range: 0...1, detent: 1)
        }
        if chosen?.mode == .remove {
          HStack(spacing: 6) {
            Text(chosen?.sampleArea == nil ? "取样区：四周 · ⌘ 拖出一块" : "取样区：画了一块").font(.system(size: 11)).foregroundStyle(.secondary)
            Spacer()
            if chosen?.sampleArea != nil {
              Button("清除取样区") { m.setHealSample(nil) }.font(.system(size: 11)).help("从四周取，不再限在取样区里 · ⌘ 点一下")
            }
          }
          .help("按住 ⌘ 在画面上拖出一块，选中的这一处只从那里取小片拼过来，像 Lightroom")
        }
        Toggle("显示斑点", isOn: Binding(get: { m.healVisualize }, set: { m.healVisualize = $0 }))
          .toggleStyle(.checkbox).font(.system(size: 12))
          .help("只显示画面里细小的明暗变化，白点在黑底上：灰尘、发丝、划痕一眼可见 · A")
        if m.healVisualize {
          row("阈值", value: "\(Int((m.healVisualizeLevel * 100).rounded()))") {
            Fader(title: "阈值", value: Binding(get: { m.healVisualizeLevel }, set: { m.healVisualizeLevel = $0 }), range: 0...1, detent: 0.5)
          }
        }
        HStack(spacing: 6) {
          Button(chosen?.mode == .remove ? "换一种补法" : "换一处取样") { if let id = chosen?.id { m.newHealSource(id) } }
            .disabled(chosen == nil)
            .help(chosen?.mode == .remove ? "选中的一处用四周的胶片重新拼一次 · /" : "给选中的一处自动换一个取样的地方 · /")
          Button("删掉") { if let id = chosen?.id { m.deleteHeal(id) } }
            .disabled(chosen == nil).help("删掉选中的一处 · ⌫，或 ⌥ 点它")
          Spacer()
          Button("全部清除") { m.clearHeals() }
            .disabled(spots.isEmpty).help("去掉这一张的所有修复 · ⌘Z 撤销")
        }.font(.system(size: 11))
        HStack(spacing: 6) {
          Button(m.multiSelected ? "同步到所选的 \(m.selection.count) 张" : "同步到本卷") {
            m.syncHeals(to: m.multiSelected ? m.selectionIDs : Set(m.frames.map(\.id)))
          }
          .disabled(spots.isEmpty || m.healSync != nil || m.frames.count < 2)
          .help("把这一张的修复拷到别的画面，每张各自找取样的地方：翻拍时相机传感器和灯箱上的灰在每张的同一位置 · ⌘Z 撤销")
          if let sync = m.healSync { Text(sync).readout() }
        }.font(.system(size: 11))
        Text(chosen.map { "选中的一处：\($0.mode.rawValue)，大小、羽化、不透明度改的是它" } ?? (spots.isEmpty ? "点一下或涂一笔去掉它；松手时自动从旁边取来补" : "点实线圈选中一处，拖它挪走，拖虚线换取样的地方"))
          .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      }.disabled(m.selected == nil)
    }
  }
  /// The brush's diameter in the frame's own pixels where they are known, else a share of its longer side.
  private var sizeText: String {
    let size = m.healBrush.size
    if let f = m.selected, let long = m.frameLongSidePixels(f) { return "\(Int((size * long).rounded())) 像素" }
    return String(format: "%.1f%%", size * 100)
  }
  private func row<Content: View>(_ title: String, value: String, @ViewBuilder _ slider: () -> Content) -> some View {
    VStack(alignment: .leading, spacing: 2) {
      HStack {
        Text(title).font(.system(size: 12))
        Spacer()
        Text(value).font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary)
      }
      slider()
    }
  }
}
