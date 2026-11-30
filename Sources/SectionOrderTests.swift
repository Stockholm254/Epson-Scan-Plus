import AppKit
import SwiftUI

/// The side columns' sections in the user's order: kept, read back, dropped into place, moved up
/// and down among those shown, and put back to the app's own.
enum SectionOrderTests {
  static func run(folder: URL) throws {
    func check(_ value: Bool, _ label: String) throws {
      guard value else { throw DeskError.message("FAIL: " + label) }; print("PASS: " + label)
    }
    let grade = SectionColumn.grade.defaults
    try check(SectionOrder.order(saved: "", defaults: grade) == grade,
      "a column never arranged shows its sections in the app's own order")
    // Saved: colour first, tone after levels; a key it no longer has dropped, one it gained since
    // (the mixer and grading after colour, sharpening after curves) put after the one the app's own
    // order has before it.
    let saved = "colour,balance,levels,tone,curves,gone"
    try check(SectionOrder.order(saved: saved, defaults: grade) == ["colour", "mixer", "grading", "balance", "levels", "tone", "curves", "sharpening"],
      "a saved order is read back, keys no longer there left out and new ones put where the app's own order has them")
    // Dragged: tone from above onto curves goes after it; curves from below onto balance before it.
    let order = grade
    try check(SectionOrder.place("tone", at: "curves", in: order) == ["balance", "levels", "colour", "mixer", "grading", "curves", "tone", "sharpening"]
      && SectionOrder.place("curves", at: "balance", in: order) == ["curves", "balance", "tone", "levels", "colour", "mixer", "grading", "sharpening"]
      && SectionOrder.place("tone", at: "tone", in: order) == order,
      "a section put at another's place goes after it coming from above, before it from below")
    // Let go in a gap: 0 above the first, 8 under the last; the gaps either side of it leave it
    // be; on a slide's ② column, which has no base, the dust let go above the frame's extent goes
    // there, the hidden base keeping its place.
    try check(SectionOrder.drop("tone", atGap: 4, in: order, shown: order) == ["balance", "levels", "colour", "tone", "mixer", "grading", "curves", "sharpening"]
      && SectionOrder.drop("curves", atGap: 0, in: order, shown: order) == ["curves", "balance", "tone", "levels", "colour", "mixer", "grading", "sharpening"]
      && SectionOrder.drop("balance", atGap: 8, in: order, shown: order) == ["tone", "levels", "colour", "mixer", "grading", "curves", "sharpening", "balance"]
      && SectionOrder.drop("tone", atGap: 1, in: order, shown: order) == order && SectionOrder.drop("tone", atGap: 2, in: order, shown: order) == order
      && SectionOrder.drop("tone", atGap: 9, in: order, shown: order) == order
      && SectionOrder.drop("dust", atGap: 0, in: SectionColumn.demask.defaults, shown: ["frame", "dust"]) == ["base", "dust", "frame", "input"],
      "a section let go in a gap goes there; let go next to itself it stays")
    // The gap is the one above the first section whose middle is under the pointer; its line
    // lies on that section's divider, or half the spacing over the first and under the last.
    let frames = ["a": CGRect(x: 0, y: 0, width: 300, height: 100), "b": CGRect(x: 0, y: 116, width: 300, height: 34),
      "c": CGRect(x: 0, y: 166, width: 300, height: 234)]
    let abc = ["a", "b", "c"]
    try check([10, 60, 140, 280, 390].map { SectionOrder.gap(at: $0, order: abc, frames: frames) } == [0, 1, 2, 2, 3]
      && SectionOrder.markY(gap: 0, order: abc, frames: frames) == -8 && SectionOrder.markY(gap: 1, order: abc, frames: frames) == 116.5
      && SectionOrder.markY(gap: 3, order: abc, frames: frames) == 408 && SectionOrder.markY(gap: 4, order: abc, frames: frames) == nil,
      "the pointer's height tells the gap a section dragged would go in, its line on the divider there")
    // In a window the column measures where each section lies, in its own space, top to bottom,
    // as the gap and the line are worked out from.
    let shownHere = SectionOrder.order(saved: UserDefaults.standard.string(forKey: SectionColumn.demask.storageKey) ?? "", defaults: SectionColumn.demask.defaults)
    let host = NSHostingView(rootView: ArrangedColumn(.demask, shown: SectionColumn.demask.defaults) { key in
      VStack(alignment: .leading, spacing: 8) {
        Text(key).font(.headline)
        Text(String(repeating: "· ", count: key.count * 30)).font(.caption)
      }
    }.frame(width: 260).padding(18))
    let window = NSWindow(contentRect: NSRect(x: -9000, y: -9000, width: 300, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    RunLoop.current.run(until: Date().addingTimeInterval(0.2))
    let measured = shownHere.compactMap { SectionDrag.of(.demask).frames[$0] }
    let stacked = measured.count == shownHere.count && zip(measured, measured.dropFirst()).allSatisfy { abs($1.minY - $0.maxY - 16) < 0.5 }
      && measured.first.map { abs($0.minY) < 0.5 && $0.width > 200 } == true
    try check(stacked, "a column measures its sections in its own space, one under another, 16 points apart")
    window.contentView = nil
    // Moved by its menu among those shown: with a section hidden between them, the chart moved up
    // goes above the film, past the hidden one.
    let film = SectionColumn.film.defaults
    let up = SectionOrder.move("chart", by: -1, in: film, shown: ["film", "chart"])
    try check(up.firstIndex(of: "chart")! < up.firstIndex(of: "film")! && SectionOrder.move("film", by: -1, in: film, shown: film) == film,
      "上移 moves a section past the one above it among those shown; the top one stays")
    // The roll's in the sidebar, the frame's in the inspector; an order saved when ②'s base and
    // extent were in the sidebar still shows them, at the top of the inspector's column.
    try check(!film.contains("base") && !film.contains("frame")
      && SectionOrder.order(saved: "input,dust", defaults: SectionColumn.demask.defaults) == ["base", "frame", "input", "dust"],
      "②'s base and frame extent are the inspector's sections, kept there under an order saved before they moved")
    // Kept where the app keeps its settings: written, read back, and cleared to the default.
    let suite = "local.epscan.section-order-test"
    UserDefaults().removePersistentDomain(forName: suite)
    let defaults = UserDefaults(suiteName: suite)!
    let arranger = SectionArranger(column: .grade, shown: grade, read: { defaults.string(forKey: SectionColumn.grade.storageKey) ?? "" },
      write: { defaults.set($0, forKey: SectionColumn.grade.storageKey) })
    arranger.move("colour", by: -1)
    arranger.drop("sharpening", atGap: 0)
    let kept = SectionOrder.order(saved: defaults.string(forKey: SectionColumn.grade.storageKey) ?? "", defaults: grade)
    try check(kept == ["sharpening", "balance", "tone", "colour", "levels", "mixer", "grading", "curves"] && !arranger.isDefault,
      "the order is kept as it is changed")
    arranger.reset()
    try check(arranger.isDefault && arranger.order == grade, "恢复默认顺序 puts the column back in the app's own order")
    UserDefaults().removePersistentDomain(forName: suite)
  }
}
