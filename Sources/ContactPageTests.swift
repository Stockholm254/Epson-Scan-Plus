import AppKit
import Foundation

/// The light table's pages: frames of their own files laid out as a contact sheet, 36 to a page,
/// the page following the frame selected, and the film strip's pick for the loupe.
enum ContactPageTests {
  static func run(folder: URL) throws {
    func check(_ value: Bool, _ label: String) throws {
      guard value else { throw DeskError.message("FAIL: " + label) }; print("PASS: " + label)
    }
    // A page's layout: six strips of six, in reading order, each frame 3:2 inside the page.
    let full = AppModel.sheetLayout(count: 36, pages: 2)
    let inside = full.cells.allSatisfy { CGRect(origin: .zero, size: full.size).contains($0) }
    let order = zip(full.cells, full.cells.dropFirst()).allSatisfy { a, b in b.minY > a.minY || (b.minY == a.minY && b.minX > a.maxX) }
    let short = AppModel.sheetLayout(count: 4, pages: 2), alone = AppModel.sheetLayout(count: 4, pages: 1)
    try check(full.cells.count == 36 && full.strips.count == 6 && inside && order
      && full.cells.allSatisfy { abs($0.width / $0.height - 1.5) < 0.01 },
      "a contact sheet page holds six strips of six frames, 3:2, in reading order")
    try check(short.size == full.size && short.cells.count == 4 && alone.size.height < full.size.height,
      "every page of a longer roll keeps the full page's size, so turning keeps the scale; a roll of one page is as tall as its strips")
    let three = AppModel.sheetLayout(count: 3, pages: 1), six = AppModel.sheetLayout(count: 6, pages: 1)
    try check(three.size.width < six.size.width && abs(three.strips[0].maxX + 48 - three.size.width) < 0.5 && six.size.width == full.size.width,
      "a roll of fewer than six frames is as wide as its frames, so the light table shows it large, not in a corner of an empty page")
    // A frame turned upright among 3:2 ones, and a wide one: each cell its frame's shape.
    let mixed = AppModel.sheetLayout(aspects: [1.5, 2.0 / 3, 1.5, 3], pages: 1), band = mixed.cells[0]
    try check(mixed.cells[1].size == CGSize(width: 160, height: 240) && mixed.cells[1].minY == band.minY
      && mixed.cells[3].size == CGSize(width: 360, height: 120) && mixed.cells[3].midY == band.midY
      && mixed.cells[2].minX - mixed.cells[1].maxX == mixed.cells[1].minX - band.maxX
      && mixed.size.height == alone.size.height && mixed.strips[0].width == alone.strips[0].width - 200
      && mixed.size.width == alone.size.width - 200,
      "on a page a frame turned upright gets an upright cell as tall as a 3:2 one, a wide one a lower cell, the next a gap on; a one-page roll is as wide as its strip")
    // A 6×6 roll of one page: two strips of six squares, the page as wide as they are, not as six
    // 3:2 frames, so the light table shows them a half as large again.
    let squares = AppModel.sheetLayout(aspects: Array(repeating: 1, count: 12), pages: 1)
    try check(squares.strips.count == 2 && abs(squares.strips[0].maxX + 48 - squares.size.width) < 0.5
      && squares.size.width < six.size.width * 0.75 && squares.cells.allSatisfy { $0.width == 240 && $0.height == 240 },
      "a one-page roll of 6×6 squares is laid out as wide as its squares: \(Int(squares.size.width)) against \(Int(six.size.width)) for 3:2")
    let longSquares = AppModel.sheetLayout(aspects: Array(repeating: 1, count: 12), pages: 2)
    try check(longSquares.size == full.size, "a longer roll's pages keep the full page's size whatever its frames' shape")
    func solid(_ w: Int, _ h: Int) -> CGImage {
      let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: ImagePipeline.shared.outputSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
      ctx.setFillColor(CGColor(srgbRed: 0.8, green: 0.8, blue: 0.8, alpha: 1))
      ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
      return ctx.makeImage()!
    }
    guard let composed = AppModel.composeSheet([("01", solid(60, 40), 1.5), ("02", solid(40, 60), 2.0 / 3)], pages: 1) else {
      throw DeskError.message("FAIL: a page with a frame turned upright is composed")
    }
    let shown = ImagePipeline.shared.raster(composed, maxDimension: max(composed.width, composed.height))
    let upright = AppModel.sheetLayout(aspects: [1.5, 2.0 / 3], pages: 1).cells[1]
    let edges = [shown.pixel(Int(upright.minX) + 1, Int(upright.midY)), shown.pixel(Int(upright.maxX) - 2, Int(upright.midY)),
      shown.pixel(Int(upright.midX), Int(upright.minY) + 1), shown.pixel(Int(upright.midX), Int(upright.maxY) - 2)]
    try check(shown.width == composed.width && edges.allSatisfy { $0.values.min()! > 0.7 }
      && shown.pixel(Int(upright.maxX) + 10, Int(upright.midY)).values.max()! < 0.2,
      "the frame turned upright fills its cell to every edge, nothing but the light table just beyond it")

    // A roll of 40 pictures a file each, as a camera or an import brings them.
    let pictures = folder.appendingPathComponent("contact-pages", isDirectory: true)
    try? FileManager.default.removeItem(at: pictures)
    try FileManager.default.createDirectory(at: pictures, withIntermediateDirectories: true)
    var urls = [URL]()
    for i in 0..<40 {
      let ctx = CGContext(data: nil, width: 60, height: 40, bitsPerComponent: 8, bytesPerRow: 0, space: ImagePipeline.shared.outputSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
      ctx.setFillColor(CGColor(srgbRed: 0.8, green: 0.5, blue: CGFloat(i) / 40, alpha: 1))
      ctx.fill(CGRect(x: 0, y: 0, width: 60, height: 40))
      let url = pictures.appendingPathComponent(String(format: "p%02d.png", i))
      try ImagePipeline.shared.savePNG(ctx.makeImage()!, to: url)
      urls.append(url)
    }
    let suite = "EpsonScanPlus.tests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let model = AppModel(libraryURL: folder.appendingPathComponent("contact-pages-library"), preferences: Preferences(defaults: defaults))
    model.importURLs(urls)
    model.singleView = false
    try check(model.contactPages == [.sheet(0), .sheet(1)] && model.onSheetPage && model.contactFrames.count == 36,
      "40 pictures a file each lie on two contact sheet pages, 36 on the first")
    model.mirrorRoll()
    let mirroredAll = model.rollMirrored && model.frames.allSatisfy { $0.adjustments.flipHorizontal == true }
    model.mirrorRoll()
    try check(mirroredAll && !model.rollMirrored && model.frames.allSatisfy { $0.adjustments.flipHorizontal == false },
      "on pages laid out from files the roll's mirror key mirrors every frame, and pressed again takes it back")
    let last = model.frames[38]
    model.select(last.id)
    let cell = model.contactRect(last), layout = AppModel.sheetLayout(count: 4, pages: 2)
    try check(model.contactPage == 1 && model.contactFrames.count == 4 && model.contactFrames.contains { $0.id == last.id }
      && abs(cell.x - layout.cells[2].minX / layout.size.width) < 1e-9 && abs(cell.y - layout.cells[2].minY / layout.size.height) < 1e-9,
      "selecting the 39th turns the table to the second page, where it lies third")
    model.showContactPage(5)
    let clamped = model.contactPage == 1
    model.showContactPage(0)
    model.open(model.frames[3].id)
    try check(clamped && model.contactPage == 0 && model.selectedID == model.frames[3].id && model.singleView,
      "the pages turn no further than there are; a pick in the film strip selects it and, with no canvas, shows it on its own at once")
    model.singleView = false
    // A picture turned upright: its cell on the page stands upright, the next frame right after
    // it; among the negatives, which lie as on the film, it stays 3:2.
    let pageSize = AppModel.sheetLayout(count: 36, pages: 2).size
    func shape(_ r: NormalRect) -> CGFloat { CGFloat(r.width) * pageSize.width / (CGFloat(r.height) * pageSize.height) }
    model.frames[0].adjustments.rotation = 1
    let turned = model.contactRect(model.frames[0]), next = model.contactRect(model.frames[1])
    model.showNegative = true
    let lying = model.contactRect(model.frames[0]), oneChoice = model.showNegative
    model.showNegative = false
    model.frames[0].adjustments.rotation = 0
    try check(oneChoice && !model.showNegative, "the light table and the single frame show negatives or positives as one choice")
    try check(abs(shape(turned) - 2.0 / 3) < 0.01 && abs(shape(lying) - 1.5) < 0.01
      && abs((next.x - turned.x - turned.width) * pageSize.width - 18) < 0.01,
      "a picture turned upright lies in an upright cell on the page, the next one a gap after it; its negative lies 3:2")

    // On the table: the loupe magnifies a frame of the page, and the pick grows to the middle.
    func settle(_ seconds: Double) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }
    for _ in 0..<50 where model.displayed == nil || model.rendering { settle(0.1) }
    let canvas = FilmCanvasView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
    let window = NSWindow(contentRect: NSRect(x: -9000, y: -9000, width: 900, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = canvas
    canvas.model = model
    // As the App's canvas does when it is made.
    model.frameOpener = { [weak canvas] id in canvas?.open(id) }
    model.viewWillChange = { [weak canvas] change in canvas?.viewWillChange(change) }
    defer {
      model.frameOpener = nil
      model.viewWillChange = nil
    }
    canvas.display()
    model.preferences.showLoupe = true
    canvas.updateLoupe()
    settle(0.3)
    let box = canvas.screen(model.contactRect(model.frames[3]).cg)
    try check(!canvas.loupe.isHidden && (canvas.loupe.magnification ?? 0) > 2 && canvas.loupeField * 2 >= box.width,
      "on a contact sheet page the loupe magnifies, a frame's whole width in its field")
    model.preferences.showLoupe = false
    canvas.updateLoupe()
    let still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    try check(still || canvas.rippleCount == 36 && canvas.rippleShare(35) < 1 || canvas.rippleStart == nil && canvas.drawnFrameIDs.count == 40,
      "a new roll's frames come in on the table one after another")
    for _ in 0..<20 where canvas.rippleRunning { settle(0.1) }
    model.showSingle(true)
    let growing = canvas.opening, start = (growing?.picture.animation(forKey: "position") as? CABasicAnimation)?.fromValue as? NSValue
    let middle = CGPoint(x: canvas.openRect.midX, y: canvas.openRect.midY)
    try check(model.singleView && model.selectedID == model.frames[3].id && growing != nil
      && growing.map { abs($0.picture.frame.midX - middle.x) < 1 && abs($0.picture.frame.midY - middle.y) < 1 && $0.picture.frame.width > box.width * 3 } == true
      && (still || start.map { box.contains($0.pointValue) } == true)
      && (still || growing.map { $0.cover.animation(forKey: "transform.scale") != nil && abs($0.cover.frame.width / canvas.bounds.width - $0.picture.frame.width / box.width) < 0.01 } == true),
      "the view switch closes in on the frame selected: the table grows about it as much as it grows, to the middle of the canvas")
    for _ in 0..<50 where model.rendering { settle(0.1) }
    settle(0.8)
    canvas.settleOpening()
    try check(canvas.opening == nil, "once the frame's own picture is here it takes the place of what grew")
    // Turned in single view: the picture as it was turns into the new one.
    let unturned = model.frames[3].adjustments.rotation
    model.turn(clockwise: true)
    let turning = canvas.change
    for _ in 0..<50 where model.rendering { settle(0.1) }
    canvas.settleOpening()
    let spun = canvas.change?.cover.animation(forKey: "transform.rotation.z") != nil
    settle(0.7)
    canvas.settleOpening()
    try check(turning?.hold == true && (still || spun) && canvas.change == nil && model.frames[3].adjustments.rotation == (unturned + 1) % 4,
      "a frame turned in single view turns over into its new picture, the canvas drawing none under it meanwhile")
    model.turn(clockwise: false)
    for _ in 0..<50 where model.rendering { settle(0.1) }
    settle(0.7)
    canvas.settleOpening()
    // Into picking the base, the frame among its surroundings, and out of it (the crop did so in ②
    // until it became ③'s, from 0.26.20).
    model.useTool(.base)
    let entering = canvas.change
    for _ in 0..<50 where model.rendering { settle(0.1) }
    canvas.settleOpening()
    let settling = canvas.change?.started == true
    settle(0.7)
    canvas.settleOpening()
    model.useTool(.select)
    let leaving = canvas.change
    for _ in 0..<50 where model.rendering { settle(0.1) }
    canvas.settleOpening()
    settle(0.7)
    canvas.settleOpening()
    var enteringKind = false, leavingKind = false
    if case .edit(true, _)? = entering?.kind { enteringKind = true }
    if case .edit(false, _)? = leaving?.kind { leavingKind = true }
    try check(enteringKind && settling && leavingKind && canvas.change == nil && model.tool == .select,
      "into picking the base it settles among its surroundings, and out of it the crop grows to fill the view")
    // Out of it again before its view came: nothing changed on the canvas, nothing plays.
    model.useTool(.base)
    let entryWaiting = canvas.change.map { !$0.started } ?? false
    model.useTool(.select)
    let nothingPlayed = canvas.change == nil
    for _ in 0..<50 where model.rendering { settle(0.1) }
    settle(0.3)
    canvas.settleOpening()
    try check(entryWaiting && nothingPlayed && canvas.change == nil && model.tool == .select,
      "out of picking the base again before its view comes, nothing plays")
    func press(_ key: UInt16) {
      canvas.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
        windowNumber: window.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: key)!)
    }
    canvas.display()
    press(124)
    let inSingle = model.selectedID == model.frames[4].id
    let before = model.displayed
    for _ in 0..<50 where model.rendering || model.displayed === before { settle(0.1) }
    canvas.display()
    // A layer keeps its transition under kCATransition, whatever key it was added with.
    let slid = (canvas.layer?.animation(forKey: kCATransition) as? CATransition).map { still ? $0.type == .fade : $0.type == .push && $0.subtype == .fromRight } == true
    try check(slid, "in single view the next frame slides in from the side it lies on")
    // The same frame sharper, a full scan in place of its preview, fades up; the same picture again
    // plays nothing.
    func picture(_ side: Int) -> CGImage {
      CGContext(data: nil, width: side, height: side * 2 / 3, bitsPerComponent: 8, bytesPerRow: 0, space: ImagePipeline.shared.outputSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage()!
    }
    canvas.layer?.removeAllAnimations()
    canvas.transitionPicture(picture(300), play: false)
    canvas.transitionPicture(picture(300), play: true)
    let same = canvas.layer?.animation(forKey: kCATransition) == nil
    canvas.transitionPicture(picture(1200), play: true)
    let sharper = canvas.layer?.animation(forKey: kCATransition) as? CATransition
    try check(same && sharper?.type == .fade && abs((sharper?.duration ?? 0) - 0.35) < 0.01,
      "the same frame come sharper, a full scan for its preview, fades up; a picture of the same size plays nothing")
    // After a change made at once (自动调整, 重置, ⌘Z) the new picture fades in over the old.
    canvas.layer?.removeAllAnimations()
    model.fadeInNextPicture()
    canvas.transitionPicture(picture(1200), play: true)
    let fadedIn = canvas.layer?.animation(forKey: kCATransition) as? CATransition
    model.cancelPictureFade()
    canvas.layer?.removeAllAnimations()
    canvas.transitionPicture(picture(1200), play: true)
    try check(fadedIn?.type == .fade && abs((fadedIn?.duration ?? 0) - 0.22) < 0.01 && canvas.layer?.animation(forKey: kCATransition) == nil,
      "after 自动调整, 重置 or ⌘Z the frame's new picture fades in; otherwise it is cut to")
    // Back to the table: the view draws back from the frame.
    model.showSingle(false)
    let closing = canvas.change
    let marksWhileWaiting = canvas.marksShown
    // Played once the turn is committed (back to ③'s sheet it waits for the panels to go).
    settle(0.02)
    for _ in 0..<50 where model.rendering { settle(0.1) }
    canvas.settleOpening()
    // The table and the frame carried on one layer (`playClose`), the table zoomed on it.
    let table = canvas.change?.layers.first?.sublayers?.first
    let drawingBack = canvas.change?.started == true && (still || table?.animation(forKey: "transform.scale") != nil)
    let marksWhileDrawingBack = canvas.marksShown
    settle(0.8)
    canvas.settleOpening()
    var closeKind = false
    if case .close? = closing?.kind { closeKind = true }
    try check(closeKind && drawingBack && canvas.change == nil && !model.singleView,
      "back on the light table the view draws back from the frame to the whole page")
    try check(!marksWhileWaiting && !marksWhileDrawingBack && canvas.marksShown,
      "the frames' outlines are drawn on the table only once it has drawn back: none over it, already where it ends, as it plays")
    if !still {
      // Opened and straight back out: the opening turns back from where it has got to; caught on
      // its way back, the frame opens again from there, not from the table at rest.
      model.showSingle(true)
      settle(0.12)
      let wasOpening = canvas.opening != nil
      model.showSingle(false)
      let turnedBack = canvas.opening == nil && canvas.caughtTable() != nil && canvas.change == nil
      settle(0.1)
      model.showSingle(true)
      let reopenedFrom = (canvas.opening?.cover.animation(forKey: "transform.scale") as? CABasicAnimation)?.fromValue as? CGFloat
      for _ in 0..<50 where model.rendering { settle(0.1) }
      settle(0.8)
      canvas.settleOpening()
      try check(wasOpening && turnedBack && (reopenedFrom ?? 1) > 1.01 && canvas.opening == nil && canvas.caughtTable() == nil && model.singleView,
        "opened and closed again at once, the opening turns back where it is, and opened again on its way back, it grows from there (from \(reopenedFrom.map { String(format: "%.2f×", $0) } ?? "rest"))")
      // Turned again while turning: the turn goes on from where it is to the new angle; four
      // quarter turns, and it is as it was.
      let turnedAt = model.selected?.adjustments.rotation
      model.turn(clockwise: true)
      settle(0.1)
      model.turn(clockwise: true)
      var further = false
      if case .orient(2, false, _)? = canvas.change?.kind { further = true }
      let spunTo = (canvas.change?.cover.animation(forKey: "transform.rotation.z") as? CABasicAnimation)?.toValue as? CGFloat
      model.turn(clockwise: true)
      model.turn(clockwise: true)
      for _ in 0..<50 where model.rendering { settle(0.1) }
      settle(0.6)
      canvas.settleOpening()
      try check(further && abs((spunTo ?? 0) - .pi) < 1e-6 && canvas.change == nil && model.selected?.adjustments.rotation == turnedAt,
        "turned again while still turning, the picture turns on from where it is to the new angle")
      // A frame chosen while its own picture is still being made: the film strip's picture of it
      // slides in meanwhile, and its own fades in over that once it is here.
      // Its picture not made ahead (from 0.26.1 one made ahead shows at once, `showPreparedNow`).
      model.forgetMadeAhead()
      canvas.lastPictureMove = 0
      let standInFrom = model.displayed
      press(124)
      let standInID = model.selectedID
      canvas.display()
      let standIn = canvas.interimFace()
      let stoodIn = canvas.interimShown == standInID && standIn != nil && standIn === standInID.flatMap { model.thumbnails[$0] }
      for _ in 0..<50 where model.rendering || model.displayed === standInFrom { settle(0.1) }
      canvas.display()
      let cameUp = canvas.layer?.animation(forKey: kCATransition) as? CATransition
      try check(stoodIn && canvas.interimShown == nil && canvas.interimFace() == nil && cameUp?.type == .fade && abs((cameUp?.duration ?? 0) - 0.2) < 0.01,
        "a frame chosen while its picture is made shows the film strip's picture of it at once, its own fading in over it"
          + (stoodIn ? "" : " (stood in \(canvas.interimShown != nil) as \(standIn != nil))") + (cameUp?.type == .fade ? "" : " (came up \(cameUp?.type.rawValue ?? "without a transition"))"))
      press(123)
      for _ in 0..<50 where model.rendering { settle(0.1) }
      canvas.display()
      // Frames flipped through quicker than one slides in cross-fade in briefly.
      canvas.lastPictureMove = CACurrentMediaTime() + 60
      canvas.layer?.removeAllAnimations()
      let flipFrom = model.displayed
      press(124)
      // The first picture drawn for the frame brings the move: the film strip's picture of it, at
      // once, when the window draws before its own is here, else its own. (Its own fading in over
      // the strip's after that is checked above.)
      canvas.display()
      var flipped = canvas.layer?.animation(forKey: kCATransition) as? CATransition
      if flipped == nil {
        for _ in 0..<250 where model.displayed === flipFrom { settle(0.02) }
        canvas.display()
        flipped = canvas.layer?.animation(forKey: kCATransition) as? CATransition
      }
      for _ in 0..<50 where model.rendering { settle(0.1) }
      canvas.lastPictureMove = 0
      press(123)
      for _ in 0..<50 where model.rendering { settle(0.1) }
      try check(flipped?.type == .fade && abs((flipped?.duration ?? 0) - 0.12) < 0.01,
        "frames flipped through quicker than one slides in come in with a short cross-fade (\(flipped.map { "\($0.type.rawValue) \($0.duration)" } ?? "none"))")
      model.showSingle(false)
      for _ in 0..<50 where model.rendering { settle(0.1) }
      settle(0.8)
      canvas.settleOpening()
    }
    // ← → on the table: the selection's outline slides to the next frame on the page.
    model.select(model.frames[2].id)
    canvas.display()
    let fromBox = model.contactRect(model.frames[2]).cg, toBox = model.contactRect(model.frames[3]).cg
    press(124)
    let sliding = canvas.glidingSelectionRect()
    settle(FilmCanvasView.selectionGlides + 0.1)
    let between = sliding.map { fromBox.union(toBox).insetBy(dx: -1e-9, dy: -1e-9).contains($0) } ?? false
    try check(still || (between && canvas.glidingSelectionRect() == nil && model.selectedID == model.frames[3].id),
      "← → on the light table slide the selection's outline to the next frame, and it lands there")
    model.select(model.frames[35].id)
    press(124)
    let across = model.selectedID == model.frames[36].id && model.contactPage == 1 && !model.singleView
    press(123)
    try check(inSingle && across && model.selectedID == model.frames[35].id && model.contactPage == 0,
      "← → go to the frame before or after in single view and on the table, where the page turns with it")

    // A preview being read shows on the light table; the single view waits for it.
    model.singleView = true
    let partial = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0, space: ImagePipeline.shared.outputSpace,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage()!
    model.scanner.previewSoFar = partial
    let leftSingle = !model.singleView
    model.showSingle(true)
    model.open(model.frames[2].id)
    model.singleView = true
    try check(leftSingle && !model.singleView && canvas.opening == nil && model.previewShowing,
      "while a preview comes in it shows on the light table: the single view can't be entered by its switch, a pick or a tool")
    model.scanner.previewSoFar = nil
    model.showSingle(true)
    try check(model.singleView, "once the preview is read the single view opens again")
    settle(0.8)
    canvas.settleOpening()
    window.contentView = nil
    model.singleView = true
    try check(!model.onSheetPage && model.contactTurn == 0, "the single frame is not a page of the contact sheet")

    // The loupe over a frame turned upside down on a page: its sharper picture is turned as the
    // page shows the frame, not as the frame lies on the film, so it does not turn over under it.
    let marked = folder.appendingPathComponent("contact-pages-turned", isDirectory: true)
    try? FileManager.default.removeItem(at: marked)
    try FileManager.default.createDirectory(at: marked, withIntermediateDirectories: true)
    var turnedURLs = [URL]()
    for i in 0..<2 {
      let ctx = CGContext(data: nil, width: 120, height: 80, bitsPerComponent: 8, bytesPerRow: 0, space: ImagePipeline.shared.outputSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
      ctx.setFillColor(CGColor(srgbRed: 0.6, green: 0.45, blue: 0.3, alpha: 1))
      ctx.fill(CGRect(x: 0, y: 0, width: 120, height: 80))
      // A dark corner at the top left (drawn with y up).
      ctx.setFillColor(CGColor(srgbRed: 0.08, green: 0.06, blue: 0.04, alpha: 1))
      ctx.fill(CGRect(x: 0, y: 50, width: 40, height: 30))
      let url = marked.appendingPathComponent("t\(i).png")
      try ImagePipeline.shared.savePNG(ctx.makeImage()!, to: url)
      turnedURLs.append(url)
    }
    let turnedModel = AppModel(libraryURL: folder.appendingPathComponent("contact-pages-turned-library"), preferences: Preferences(defaults: defaults))
    turnedModel.importURLs(turnedURLs)
    turnedModel.singleView = false
    turnedModel.frames[0].adjustments.rotation = 2
    var detail: CGImage?
    turnedModel.loupeDetail(for: turnedModel.frames[0]) { detail = $0 }
    for _ in 0..<100 where detail == nil { settle(0.05) }
    // Which corner differs from the rest: the dark one, now light in the positive.
    func corner(_ image: CGImage?) -> Int? {
      guard let image else { return nil }
      let r = ImagePipeline.shared.samples(image, maxDimension: 120)
      let means = [(0, 0), (1, 0), (0, 1), (1, 1)].map { qx, qy -> Double in
        let x = qx == 0 ? r.width / 8 : r.width * 7 / 8, y = qy == 0 ? r.height / 8 : r.height * 7 / 8
        return r.pixel(x, y).g
      }
      let middle = means.sorted()[1]
      return means.indices.max { abs(means[$0] - middle) < abs(means[$1] - middle) }
    }
    try check(turnedModel.onSheetPage && corner(detail) == 3,
      "on a contact sheet page the loupe shows a frame turned upside down as the page does, its marked corner at the bottom right, not as it lies on the film")
  }
}
