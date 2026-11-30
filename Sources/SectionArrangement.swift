import SwiftUI
import UniformTypeIdentifiers

/// The sections of a side column in the order the user put them: dragged by a section's title row
/// (a line between two sections shows where it will go), or moved up and down from its title's
/// menu, kept for each column
/// (② 的胶片与预设, ② 的右栏, ③ 的右栏) and back to the app's own order from the same menu.
/// Sections the column does not show at the moment (片基 for a slide, 画面范围 on the light
/// table) keep their places for when they come back.
enum SectionColumn: String, CaseIterable {
  case film, demask, grade
  /// The column's sections in the app's own order, by their keys.
  var defaults: [String] {
    switch self {
    // The roll's in the sidebar, the frame's in the inspector: ②'s base and extent moved there
    // in 0.26.23; an order saved before puts them where the app's own order has them.
    case .film: return ["film", "calibration", "chart"]
    case .demask: return ["base", "frame", "dust", "input"]
    case .grade: return ["balance", "tone", "levels", "colour", "mixer", "grading", "curves", "sharpening"]
    }
  }
  var storageKey: String { "sectionOrder." + rawValue }
}

/// Orders worked out on keys alone, so tests can check them.
enum SectionOrder {
  /// The saved order, read: keys the column no longer has left out, keys it gained since put
  /// where the app's own order has them, after the one before them.
  static func order(saved: String, defaults: [String]) -> [String] {
    var out = [String]()
    for k in saved.split(separator: ",").map(String.init) where defaults.contains(k) && !out.contains(k) { out.append(k) }
    for (i, k) in defaults.enumerated() where !out.contains(k) {
      let before = defaults[..<i].last { out.contains($0) }
      let at = before.flatMap { out.firstIndex(of: $0) }.map { $0 + 1 } ?? 0
      out.insert(k, at: at)
    }
    return out
  }
  static func saved(_ order: [String]) -> String { order.joined(separator: ",") }
  /// `dragged` put where `target` is: after it when coming from above, before it from below.
  static func place(_ dragged: String, at target: String, in order: [String]) -> [String] {
    guard dragged != target, let from = order.firstIndex(of: dragged), let to = order.firstIndex(of: target) else { return order }
    var out = order
    out.remove(at: from)
    let at = out.firstIndex(of: target)! + (from < to ? 1 : 0)
    out.insert(dragged, at: at)
    return out
  }
  /// `dragged` put in gap `gap` of those `shown`, 0 above the first and `shown.count` under the
  /// last; the gaps either side of it leave it where it is, the sections not shown keep their places.
  static func drop(_ dragged: String, atGap gap: Int, in order: [String], shown: [String]) -> [String] {
    let visible = order.filter(shown.contains)
    guard let from = visible.firstIndex(of: dragged), (0...visible.count).contains(gap), gap != from, gap != from + 1 else { return order }
    return place(dragged, at: gap < from ? visible[gap] : visible[gap - 1], in: order)
  }
  /// The gap a pointer at height `y` points to among the sections `order` (those shown, from the
  /// top), by their frames: above the first section whose middle is under it.
  static func gap(at y: CGFloat, order: [String], frames: [String: CGRect]) -> Int {
    for (i, key) in order.enumerated() { if let f = frames[key], y < f.midY { return i } }
    return order.count
  }
  /// Where the line for gap `gap` is drawn: on the divider over a section (at its top, where
  /// `ArrangedColumn` puts it), half the column's spacing above the first and under the last.
  static func markY(gap: Int, order: [String], frames: [String: CGRect]) -> CGFloat? {
    guard !order.isEmpty, (0...order.count).contains(gap) else { return nil }
    if gap < order.count { return frames[order[gap]].map { gap == 0 ? $0.minY - 8 : $0.minY + 0.5 } }
    return frames[order[order.count - 1]].map { $0.maxY + 8 }
  }
  /// `key` moved `by` places among those `shown`, the others keeping their places.
  static func move(_ key: String, by: Int, in order: [String], shown: [String]) -> [String] {
    let visible = order.filter(shown.contains)
    guard let i = visible.firstIndex(of: key) else { return order }
    let j = i + by
    guard visible.indices.contains(j) else { return order }
    return place(key, at: visible[j], in: order)
  }
}

/// What a column hands its sections: how to move one, and to put the column back.
final class SectionArranger {
  let column: SectionColumn
  let shown: [String]
  private let read: () -> String
  private let write: (String) -> Void
  /// The section being dragged, by its key, while it is.
  static var dragging: (column: SectionColumn, key: String)?
  init(column: SectionColumn, shown: [String], read: @escaping () -> String, write: @escaping (String) -> Void) {
    self.column = column
    self.shown = shown
    self.read = read
    self.write = write
  }
  var order: [String] { SectionOrder.order(saved: read(), defaults: column.defaults) }
  var isDefault: Bool { order == column.defaults }
  func canMove(_ key: String, by: Int) -> Bool { SectionOrder.move(key, by: by, in: order, shown: shown) != order }
  func move(_ key: String, by: Int) {
    let next = SectionOrder.move(key, by: by, in: order, shown: shown)
    withAnimation(.snappy(duration: 0.25)) { write(SectionOrder.saved(next)) }
  }
  /// `dragged` let go in gap `gap` of the sections shown, sliding there as its line goes.
  func drop(_ dragged: String, atGap gap: Int, then done: () -> Void = {}) {
    let next = SectionOrder.drop(dragged, atGap: gap, in: order, shown: shown)
    withAnimation(.snappy(duration: 0.25)) {
      if next != order { write(SectionOrder.saved(next)) }
      done()
    }
  }
  func reset() { withAnimation(.snappy(duration: 0.25)) { write("") } }
}

private struct SectionArrangerKey: EnvironmentKey { static let defaultValue: SectionArranger? = nil }
extension EnvironmentValues {
  /// The column a section is in, when it can be moved there.
  var sectionArranger: SectionArranger? {
    get { self[SectionArrangerKey.self] }
    set { self[SectionArrangerKey.self] = newValue }
  }
}

/// A section being dragged over its column: the gap it would be let go in, shown as a line, and
/// the sections' places in the column, to tell which gap the pointer is at. One for each column.
final class SectionDrag: ObservableObject {
  /// 0 above the first section shown, the number shown under the last; nil while no section of
  /// this column is over it.
  @Published var gap: Int?
  /// The section dragged, dimmed in its place while its line shows.
  @Published var dragged: String?
  /// Each section's frame in the column, its divider included; read as the pointer moves, so
  /// not published.
  var frames = [String: CGRect]()
  private static var kept = [SectionColumn: SectionDrag]()
  /// The column's (main thread).
  static func of(_ column: SectionColumn) -> SectionDrag {
    if let drag = kept[column] { return drag }
    let drag = SectionDrag()
    kept[column] = drag
    return drag
  }
}

/// A column of sections in the user's order, a divider between them: `shown` the keys it has now,
/// `section` the view for a key. A section dragged over it shows where it will go by a line
/// between two sections, and slides there when let go: the sections stay put until then. They
/// had swapped as the dragged one passed over each, and a tall one (曲线 open) swapped back and
/// forth under the pointer, with nothing to say where it would end.
struct ArrangedColumn<Section: View>: View {
  let column: SectionColumn
  let shown: [String]
  let section: (String) -> Section
  @AppStorage private var saved: String
  init(_ column: SectionColumn, shown: [String], @ViewBuilder section: @escaping (String) -> Section) {
    self.column = column
    self.shown = shown
    self.section = section
    _saved = AppStorage(wrappedValue: "", column.storageKey)
  }
  var body: some View {
    let arranger = SectionArranger(column: column, shown: shown, read: { saved }, write: { saved = $0 })
    let order = SectionOrder.order(saved: saved, defaults: column.defaults).filter(shown.contains)
    // Watched by the line and each section's dimming alone (`@ObservedObject` there), so the
    // column's panels are not made again as the line moves.
    let drag = SectionDrag.of(column)
    let space = "arranged." + column.rawValue
    // Spaced as the column it stands in, so it lies as the sections did there on their own.
    VStack(alignment: .leading, spacing: 16) {
      ForEach(Array(order.enumerated()), id: \.element) { i, key in
        VStack(alignment: .leading, spacing: 16) {
          if i > 0 { Divider() }
          section(key)
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(space)) } action: { drag.frames[key] = $0 }
        .modifier(SectionDimmed(drag: drag, key: key))
      }
    }
    .coordinateSpace(.named(space))
    .overlay(alignment: .topLeading) { SectionDropMark(drag: drag, order: order) }
    // One target for the whole column, the spaces between sections too, so wherever it is let go
    // it goes where the line was.
    .contentShape(Rectangle())
    .onDrop(of: [.utf8PlainText], delegate: SectionDrop(column: column, order: order, drag: drag, arranger: arranger))
    .environment(\.sectionArranger, arranger)
  }
}

/// The section being dragged, faded in its place while its line shows elsewhere.
private struct SectionDimmed: ViewModifier {
  @ObservedObject var drag: SectionDrag
  let key: String
  func body(content: Content) -> some View {
    content.opacity(drag.gap != nil && drag.dragged == key ? 0.35 : 1)
  }
}

/// Where the section dragged will go: a line in the accent colour with a ring at its start, as
/// Finder's sidebar shows a place, across the column at the gap the pointer is at.
struct SectionDropMark: View {
  @ObservedObject var drag: SectionDrag
  let order: [String]
  var body: some View {
    if let gap = drag.gap, let y = SectionOrder.markY(gap: gap, order: order, frames: drag.frames) {
      HStack(spacing: 0) {
        Circle().strokeBorder(Hardware.accent, lineWidth: 2).frame(width: 8, height: 8)
        Capsule().fill(Hardware.accent).frame(height: 2.5)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .frame(height: 8)
      .padding(.leading, -6)
      .offset(y: y - 4)
      .transition(.opacity)
      .allowsHitTesting(false)
      .accessibilityHidden(true)
    }
  }
}

/// A section dragged over its column: the line follows the pointer from gap to gap; let go, the
/// section goes to the line's gap; dragged out of the column, the line goes and nothing moves.
struct SectionDrop: DropDelegate {
  let column: SectionColumn
  /// The sections shown, from the top.
  let order: [String]
  let drag: SectionDrag
  let arranger: SectionArranger
  private var dragged: String? { SectionArranger.dragging.flatMap { $0.column == column ? $0.key : nil } }
  func validateDrop(info: DropInfo) -> Bool { dragged != nil }
  func dropEntered(info: DropInfo) { follow(info) }
  func dropUpdated(info: DropInfo) -> DropProposal? {
    follow(info)
    return DropProposal(operation: .move)
  }
  func dropExited(info: DropInfo) {
    withAnimation(.easeOut(duration: 0.12)) { drag.gap = nil }
  }
  func performDrop(info: DropInfo) -> Bool {
    guard let key = dragged else { return false }
    let gap = SectionOrder.gap(at: info.location.y, order: order, frames: drag.frames)
    SectionArranger.dragging = nil
    arranger.drop(key, atGap: gap) {
      drag.gap = nil
      drag.dragged = nil
    }
    return true
  }
  private func follow(_ info: DropInfo) {
    guard let key = dragged else { return }
    let gap = SectionOrder.gap(at: info.location.y, order: order, frames: drag.frames)
    if drag.dragged != key { drag.dragged = key }
    guard drag.gap != gap else { return }
    // Sliding from gap to gap, appearing where it first is.
    if drag.gap == nil { drag.gap = gap } else { withAnimation(.snappy(duration: 0.14)) { drag.gap = gap } }
  }
}
