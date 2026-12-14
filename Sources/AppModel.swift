import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

final class AppModel: ObservableObject {
  let scanner: ScannerController
  @Published var frames = [FilmFrame]() {
    // Every frame reads the film's edge as the roll says, new ones too.
    didSet { stampFilmEdges() }
  }
  @Published var selectedID: UUID? {
    // The light table turns to the page the frame selected lies on.
    didSet {
      if let id = selectedID, id != oldValue, let page = contactPageIndex(of: id), page != contactPage { contactPage = page }
      if selectedID != oldValue {
        announceAutoBase()
        if curveState.reading != nil { curveState.reading = nil }
        // Another frame selected lets go of the frames chosen with the last (Finder does the same).
        if !alsoSelected.isEmpty { alsoSelected = [] }
        if let oldValue { previousID = oldValue }
      }
    }
  }
  /// The light table's page shown: the holder's preview, or one laid out from frames of their own.
  @Published var contactPage = 0
  /// The canvas, to open a frame from the light table: the view closing in on it.
  var frameOpener: ((UUID) -> Void)?
  /// A change of what the canvas shows, which it animates.
  enum ViewChange: Equatable {
    /// From the single frame back to the light table.
    case close
    /// Into a frame's crop, its surroundings round it, or out of it.
    case edit(entering: Bool)
    /// The frame, or the table, turned a quarter (clockwise positive) or mirrored.
    case orient(turns: Int, mirror: Bool)
  }
  /// The canvas, told before the model changes what it shows, so it can take its picture first.
  var viewWillChange: ((ViewChange) -> Void)?
  @Published var overview: CGImage?
  /// The light table's last picture, a page of it: shown at once on coming back to the table,
  /// while a new one is made.
  var tablePrint: (page: Int, positive: Bool, image: CGImage)? {
    didSet { tablePrintKey = nil }
  }
  /// What the table's last picture was made from: the same again (another frame selected, back
  /// from the single frame), and it is shown as it is, not made again.
  private var tablePrintKey: String?
  /// A page of the contact sheet laid out from the film strip's positives, by what it reads
  /// (`sheetKey`): the last few, with the positives they were laid out from, kept so that no
  /// other picture comes at their place while the key stands for them.
  private var sheetPrints: [(key: String, image: CGImage, tiles: [CGImage])] = []
  private var sheetAheadKey: String?
  /// What a page of the contact sheet laid out from `positives` reads: each tile's picture, else
  /// its conversion.
  private func sheetKey(_ page: [FilmFrame], aspects: [CGFloat], index: Int, positive: Bool, original: Bool, pages: Int, positives: [UUID: CGImage]) -> String {
    "sheet \(index) \(positive) \(original) \(original && preferences.balanceRawView) \(pages)|" + zip(page, aspects).map { f, aspect in
      "\(f.name) \(aspect) " + (positive ? positives[f.id].map { "\(ObjectIdentifier($0).hashValue)" } ?? "-" : analysisKey(f, everything: true))
    }.joined(separator: "|")
  }
  private func keepSheet(_ key: String, _ image: CGImage, tiles: [CGImage]) {
    sheetPrints.removeAll { $0.key == key }
    sheetPrints.insert((key, image, tiles), at: 0)
    if sheetPrints.count > 4 { sheetPrints.removeLast(sheetPrints.count - 4) }
  }
  /// The same page laid out for the other step of module ②, off the main thread: ③'s graded
  /// positives while ② shows, ②'s de-masked ones (once made) while ③ does, so that the step's
  /// switch shows its page at once.
  private func sheetAhead(page: [FilmFrame], aspects: [CGFloat], index: Int, pages: Int) {
    guard self.page == .convert, !showsNegative else { return }
    let other = showsDemasked ? thumbnails : thumbnails.merging(demaskThumbnails) { _, demasked in demasked }
    // ②'s own not made yet for every frame here: nothing to lay out ahead.
    guard showsDemasked || page.allSatisfy({ demaskThumbnails[$0.id] != nil }) else { return }
    let key = sheetKey(page, aspects: aspects, index: index, positive: true, original: false, pages: pages, positives: other)
    guard key != sheetAheadKey, !sheetPrints.contains(where: { $0.key == key }) else { return }
    sheetAheadKey = key
    let tiles = zip(page, aspects).map { f, aspect -> (name: String, image: CGImage?, aspect: CGFloat) in (f.name, other[f.id], aspect) }
    DispatchQueue.global(qos: .utility).async { [weak self] in
      // A global queue drains no pool of its own between blocks: Core Image's buffers go with it.
      let sheet = autoreleasepool { Self.composeSheet(tiles, pages: pages) }
      DispatchQueue.main.async {
        guard let self, self.sheetAheadKey == key else { return }
        self.sheetAheadKey = nil
        if let sheet { self.keepSheet(key, sheet, tiles: tiles.compactMap(\.image)) }
      }
    }
  }
  /// The picture the canvas shows. Set, it updates the window, as published state does; a new
  /// picture of the single frame goes to the canvas alone (`showOnCanvas`).
  var displayed: CGImage? {
    get { shownPicture }
    set {
      objectWillChange.send()
      shownPicture = newValue
      pictureShownAt = Date()
      shownFrameID = nil
      // The window held while the canvas plays a change of view (`WindowGate.hold(for:)`): the
      // canvas told itself, as the table's print it waits on comes, rather than after the hold.
      if windowGate.holding { pictureChanged?() }
    }
  }
  private var shownPicture: CGImage?
  /// The frame whose own picture the single view shows; nil for the table's. Another frame chosen
  /// meanwhile, the canvas shows the film strip's picture of it until its own is here.
  private(set) var shownFrameID: UUID?
  /// When the canvas was last given a picture: the render's progress shows only after a while without one.
  private(set) var pictureShownAt = Date.distantPast
  /// Draws a new picture on the canvas and does what waits for it; the canvas sets it.
  var pictureChanged: (() -> Void)?
  /// Hands the canvas a new picture of the single frame without updating the window: a slider
  /// dragged brings one every tenth of a second, and each updating the whole window, as long as
  /// the slider's own step, halved how often the slider followed the hand. With no canvas to take
  /// it, the window is updated.
  func showOnCanvas(_ picture: CGImage) {
    guard picture !== shownPicture else { return }
    shownPicture = picture
    pictureShownAt = Date()
    if let pictureChanged { pictureChanged() } else { objectWillChange.send() }
  }
  /// How far a roll opening has got, for the bar beside the frame count: its frames read for the
  /// roll's estimate (when that takes a while), then its positives converted, two or more. Nil when
  /// they are all there.
  @Published private(set) var positivesLoading: LoadProgress?
  struct LoadProgress: Equatable {
    var done: Int
    var total: Int
    var what = "转换正片"
  }
  /// The library's small copies shown in the strip while a roll opens, until each frame is
  /// converted: not written back to the library.
  private var keptPositivesShown = [UUID: CGImage]()
  /// The frames' positives, as the filmstrip shows them; the library keeps a small copy of each.
  @Published var thumbnails = [UUID: CGImage]() {
    didSet {
      // On the light table the curves' histograms are the selected positive's, as it comes.
      if !singleView, let picture = selected.flatMap({ thumbnails[$0.id] }), picture !== selected.flatMap({ oldValue[$0.id] }) {
        tableHistograms(of: picture)
      }
      if onSheetPage && !showsNegative { refresh() }
      updateStripThumbnails()
      guard !thumbnails.isEmpty, !readOnly, let folder = sessionURL else { return }
      // Only the positives that changed, so a slider dragged over one frame writes that one.
      let changed = thumbnails.filter { $0.value !== oldValue[$0.key] && $0.value !== keptPositivesShown[$0.key] }
      let keep = Set(thumbnails.keys)
      guard !changed.isEmpty || keep != Set(oldValue.keys) else { return }
      Self.libraryWrites.async { RollLibrary.storePositives(changed, keeping: keep, folder: folder) }
    }
  }
  /// The positives small, as the film strip and the output tab's sheet show them: 480 pixels, as
  /// ①'s and ②'s strip pictures. Handed the 1600-pixel positives, SwiftUI had Core Animation copy
  /// each one for its cell some 60 points tall, on the main thread as the window was updated, and
  /// keep the copies: 4.5 MB a frame, twice for the two places, 140 to 180 MB on a 14-frame roll.
  /// Made off the main thread as the positives change; a frame shows its last small copy meanwhile.
  @Published private(set) var stripThumbnails = [UUID: CGImage]()
  /// The positive each small copy is of (main thread).
  private var stripMadeOf = [UUID: CGImage]()
  static let stripDimension = 480
  private static let stripQueue = DispatchQueue(label: "epscan.strip-thumbnails", qos: .userInitiated, autoreleaseFrequency: .workItem)
  private func updateStripThumbnails() {
    let gone = stripThumbnails.keys.filter { thumbnails[$0] == nil }
    if !gone.isEmpty {
      for id in gone { stripMadeOf[id] = nil }
      stripThumbnails = stripThumbnails.filter { thumbnails[$0.key] != nil }
    }
    let wanted = thumbnails.filter { $0.value !== stripMadeOf[$0.key] }
    guard !wanted.isEmpty else { return }
    for (id, picture) in wanted { stripMadeOf[id] = picture }
    Self.stripQueue.async { [weak self] in
      let made = wanted.mapValues { ImagePipeline.shared.scaled($0, maxDimension: Self.stripDimension) }
      DispatchQueue.main.async {
        guard let self else { return }
        // Only those still of the positive shown: a newer one has its own on the way.
        let current = made.filter { id, _ in wanted[id].map { self.thumbnails[id] === $0 } ?? false }
        guard !current.isEmpty else { return }
        self.stripThumbnails.merge(current) { _, new in new }
      }
    }
  }
  /// Only the single frame zooms: back on the light table the whole roll shows again.
  @Published var singleView = false {
    didSet {
      // A preview being read shows on the light table as it comes; the single view waits for it.
      if singleView, previewShowing {
        singleView = false
        return
      }
      if !singleView, zoom != 1 { fitView() }
      if singleView != oldValue { announceAutoBase() }
      if !singleView, curveState.reading != nil { curveState.reading = nil }
      // The crop is the frame's own: back on the light table it ends (in ② on a holder's preview the
      // crop tool draws new frames instead).
      if !singleView, tool == .crop, page == .convert, convertStep == .grade || onSheetPage { (tool, levelling) = (.select, false) }
    }
  }
  /// The scanner's preview shows on the light table as it is read.
  /// A preview being read, or one made and not yet kept: the light table shows it, nothing else.
  var previewShowing: Bool { scanner.previewSoFar != nil || pendingPreview != nil }
  @Published var showNegative = false
  @Published var tool = CanvasTool.select {
    didSet { if tool != .select, levelsPicker != nil { levelsPicker = nil } }
  }
  @Published var format = FilmFormat.auto { didSet { if format != oldValue { stampFilmEdges() } } }
  /// Whether the roll's copies take in the film's edge (边字、齿孔): from the new-project sheet or
  /// ②'s film section; each frame's de-masking region and a copy's size follow it. Kept with the roll.
  @Published var filmEdges = PictureEdges.auto { didSet { stampFilmEdges() } }
  /// The roll's `filmEdges` on each frame, where its picture is read.
  private func stampFilmEdges() {
    let edges: PictureEdges? = filmEdges == .auto ? nil : filmEdges
    // A copy's or an import's, the film's whole width in it: the format, for the rebate's share.
    let gauge: String? = filmEdges == .rebate && ImagePipeline.rebateShare(format.rawValue, width: 1, height: 1) != nil ? format.rawValue : nil
    func stamped(_ f: FilmFrame) -> String? { f.sourcePath == nil ? nil : gauge }
    guard frames.contains(where: { $0.adjustments.filmEdges != edges || $0.adjustments.filmFormat != stamped($0) }) else { return }
    // All at once: each change of `frames` stamps them again (its didSet), and a frame half stamped
    // stamped it again without end.
    var all = frames
    for i in all.indices {
      all[i].adjustments.filmEdges = edges
      all[i].adjustments.filmFormat = stamped(all[i])
    }
    frames = all
  }
  @Published var dpi = 2400
  @Published var filmName = "Kodak Portra 160"
  /// The open roll's name and notes in the library.
  @Published var rollName = ""
  @Published var rollNotes = ""
  /// The roll's checks the user said not to tell again (`RollCheckItem.id`), kept with the roll:
  /// shown by a mark by the inspector's title instead, to be opened again.
  @Published var quietChecks: Set<String> = []
  /// 全卷斜率估计 as switched on this roll; nil, as `estimatesSlopesByDefault` says.
  @Published var rollSlopeEstimate: Bool? = nil
  /// The roll converts with its calibrated preset's slopes, neutral and toe; off, as the film the
  /// preset was calibrated from (`conversionProfile`), the preset itself kept.
  @Published var useCalibration = true
  /// 色阶's sibling in the film tab, 色卡: the roll's film's chart slopes before its estimate, and
  /// its chart colour matrix, each as chosen (`DeskProject.chartSlopes`, `chartColour`).
  @Published var chartSlopes = false
  @Published var chartColour = false
  /// The flat fields from blank frames the roll's frames are divided by, and those made on it:
  /// copies, kept with the roll (`FilmFrame.flatID`); undone with the frames.
  @Published var rollFlats: [FlatProfile] = []
  /// A blank frame is being measured (`makeFlat`).
  @Published var measuringFlat = false
  /// The flats table is shown, and the frames to select in it when it opens.
  @Published var showFlats = false
  /// 去串色校准, while it is open (`LightWizard`): the camera's pictures go to it, not into a roll.
  @Published var lightWizard: LightWizard?
  @Published var flatsFocus: Set<UUID>?
  /// Each picture's size as decoded, by path: whether a flat field fits it, read once.
  var pictureSizes = [String: (width: Int, height: Int)]()
  /// Where the open roll's pictures came from, when the app knows: the camera's rolls say so.
  @Published var rollSource: RollSource?
  /// The camera on the copy stand.
  lazy var camera: CameraController = {
    let c = CameraController(link: preferences.cameraLink)
    c.onCapture = { [weak self] url in self?.receiveCapture(url) }
    c.onShotEnded = { [weak self] _ in self?.releaseShift() }
    c.onShiftRead = { [weak self] count in self?.pixelShiftCount = count }
    return c
  }()
  /// Connects the camera, the pictures coming here and, as chosen, a copy staying on its card; its
  /// pixel shift set as chosen here, or, with nothing chosen yet, read for the choice to follow.
  func connectCamera() { camera.connect(keepOnCard: preferences.keepOnCard, shift: pixelShiftChosen ? pixelShiftCount : nil) }
  /// How the camera is reached from the next connection on, remembered.
  func useCameraLink(_ link: CameraController.Link) {
    preferences.cameraLink = link
    camera.use(link)
    objectWillChange.send()
  }
  /// Where the camera's pictures go: always here, and with `on` a copy on the memory card too.
  /// Remembered for the next connection; while connected the camera is set at once.
  func keepOnCard(_ on: Bool) {
    preferences.keepOnCard = on
    if camera.connected { camera.set("StillImageStoreDestination", on ? 3 : 1) }
  }
  /// Whether the pictures also stay on the card: as the camera says while connected, else as chosen.
  var keepsOnCard: Bool {
    camera.connected ? camera.properties["StillImageStoreDestination"]?.value == 3 : preferences.keepOnCard
  }
  /// Pictures a pixel-shift shot takes (set on the camera, 4), or 1: the app groups them and
  /// composes the group, and the shutter waits for it.
  @Published var pixelShiftCount = 1 {
    didSet { camera.picturesPerShot = pixelShiftCount }
  }
  /// Whether the pixel shift was chosen here since the app opened: then the camera is set to it as
  /// it connects; till then the choice follows the camera.
  private(set) var pixelShiftChosen = false
  /// Pictures a press is to take, chosen here: the camera is set to it at once while connected (the
  /// live view gone for some seconds), else as it connects.
  func choosePixelShift(_ count: Int) {
    guard count != pixelShiftCount else { return }
    pixelShiftCount = count
    pixelShiftChosen = true
    if camera.connected { camera.switchPixelShift(to: count, keepOnCard: preferences.keepOnCard) }
  }
  /// A 16-shot group brought back to the sensor's size from its doubled grid: cleaner colours and a
  /// little less noise than 4 shots, a quarter of the size, the same resolution as 4 shots.
  @Published var shiftSupersample = false
  /// The files of a pixel-shift shot still to come, and the folder they go in.
  @Published var pendingShift = [URL]()
  /// The camera's last picture as it arrived, RAW or JPEG, for checking focus.
  @Published var lastCapture: URL?
  /// A note floating up over the live view for a moment: a picture filed, a group complete.
  @Published var captureToast: String?
  @Published var profile = FilmProfile.builtins[0]
  /// The pipeline finds a calibrated preset's film among them (`ImagePipeline.analyze`).
  @Published var profiles = FilmProfile.builtins { didSet { ImagePipeline.shared.films = profiles } }
  @Published var status = "从库里开始：新建工程、打开一卷或导入照片"
  /// The files the last export wrote, with what the status said of it: while it still says so,
  /// the status line offers them in Finder.
  @Published private(set) var exported: (status: String, files: [URL])?
  /// Exports finished, for the status line to show each, also one saying what the last said.
  @Published private(set) var exportsDone = 0
  /// The exports running, frame by frame, for the status line's bar, the strip's marks and the
  /// Dock icon's count.
  @Published private(set) var exportProgress = ExportProgress() { didSet { showDockBadge() } }
  /// What each frame was last exported with, saved with the roll.
  @Published var exportStamps = [UUID: ExportStamp]()
  /// Each frame's 快照 (`GradeSnapshot`), kept with the roll.
  @Published var gradeSnapshots = [UUID: [GradeSnapshot]]()
  /// One for each export running: 停止 sets them all.
  private var exportStops = [StopFlag]()
  @Published var errorText: String?
  @Published var rendering = false
  @Published var detectingFrames = false
  /// Tiles being stitched into one frame (`stitchSelection`).
  @Published var stitching = false
  /// 接片's guide, when it is up (`requestStitch`, `showStitchGuide`).
  @Published var stitchGuide: StitchGuideShowing?
  /// Rows of tiles asked to be stitched while another was: each in turn after it.
  var stitchesWaiting = [[UUID]]()
  /// 接片拍 in ①, while it is on (`TileShoot`).
  @Published var tileShoot: TileShoot?
  /// The live view against the last tile (`TileFollower`); each tile as the live view showed it
  /// when it was shot, small and grey, to follow the film from, and the presses whose pictures
  /// have not come yet; the live frames being read.
  let tileFollow = TileFollower()
  var tileGreys = [UUID: TileMatch.Grey]()
  var tilePressed = [TileMatch.Grey?]()
  var tileFollowing: AnyCancellable?
  var tileReading = false
  var tileWaiting: CGImage?
  @Published var exporting = false
  /// The passes still to scan: one frame each, or the frames of a row scanned together.
  @Published var scanQueue = [[UUID]]()
  @Published private(set) var scanBatch = ScanBatchProgress() { didSet { showDockBadge() } }
  /// A batch of scans takes minutes a frame, an export of a roll a while: the Dock icon counts the
  /// frames done, and once the batch ends with the app behind another, it bounces once.
  /// Set here as the counts change, not by the window's update (until 0.26.19): with the window
  /// full screen on a Space not shown, the Dock still said 24/36 minutes after an export had
  /// written all 36.
  private func showDockBadge() {
    let now = scanBatch.badge ?? exportProgress.badge
    guard now != dockBadge else { return }
    let ended = dockBadge != nil && now == nil
    dockBadge = now
    dockShows(now, ended)
  }
  /// The count on the Dock icon now.
  private(set) var dockBadge: String?
  /// Puts `badge` on the Dock icon and, a batch `ended` with the app behind another, bounces it
  /// once. Not in the self-test, whose exports would count on its own icon; its checks record it.
  var dockShows: (_ badge: String?, _ ended: Bool) -> Void = { badge, ended in
    guard !CommandLine.arguments.contains("--self-test") else { return }
    NSApplication.shared.dockTile.badgeLabel = badge
    if ended, !NSApplication.shared.isActive { NSApplication.shared.requestUserAttention(.informationalRequest) }
  }
  /// What lies under the pointer over the single frame, before the curves, for their marks: an
  /// object of its own, as the window need not update when the pointer moves.
  let curveState = CurveState()
  /// The window the canvas lies in, for a change of the whole window to cross-fade (`ContentView.fadeWindow`).
  weak var canvasWindow: NSWindow?
  /// A frame flying back into ③'s sheet looked at alone: the window puts the panels away in the
  /// turn the close begins, not after it (`ContentView`'s sheet focus), so the two are one motion.
  var panelsAtOnce = false
  /// Whether going back to the table from this frame shows ③'s sheet on its own, its panels put
  /// away (as `ContentView.sheetFocusNow` will have it once the single view is left).
  var focusesSheetOnClose: Bool { page == .convert && convertStep == .grade && !previewShowing && !frames.isEmpty }
  /// The canvas, told its picture is to glide to where the next layout puts it (the panels coming
  /// or going around it), rather than jump.
  var glidePicture: (() -> Void)?
  /// When the canvas's picture transition under way (a cross-fade, a slide, a page) is over: a
  /// change of the canvas's size waits for it, as one over the other showed both pictures at once.
  var canvasSettlesAt: CFTimeInterval = 0
  /// The canvas has a change of view in flight (`FilmCanvasView.moving`).
  var canvasMoving: (() -> Bool)?
  /// 色阶's own edits, which its panel draws at once while the window waits for its gate.
  let levelsState = LevelsState()
  /// The curves left off the single frame's picture for a while, to see it without them: only the
  /// picture shown, never the frame's settings, its film-strip copy or an export.
  @Published var curvesBypassed = false {
    didSet { if curvesBypassed != oldValue { refresh() } }
  }
  /// 色阶's 预览 off: the picture shown without the frame's levels for a while, as Photoshop's
  /// Levels shows it with 预览 unticked; nothing of the frame's changes.
  @Published var levelsBypassed = false {
    didSet { if levelsBypassed != oldValue { refresh() } }
  }
  /// While a black or white input point of 色阶 is dragged with ⌥ held: the picture shown as what
  /// it cuts to black or white, as Photoshop's Levels shows it (`ImagePipeline.levelsClipping`).
  @Published var levelsClipping: LevelsClipping? = nil {
    didSet { if levelsClipping != oldValue { refresh() } }
  }
  /// 色阶's eyedropper picked up: a click on the picture sets that point (`pickLevelsPoint`).
  /// One thing takes the picture's clicks at a time: picked up, it puts down the tool in the tool
  /// bar (`tool`), and a tool taken up puts it down. Until 0.23.16 both could be held, and the
  /// eyedropper, its section scrolled out of sight, took the click meant for 中性灰 (a white wall
  /// set as 色阶's white, red, green and blue each).
  @Published var levelsPicker: LevelsPicker? = nil {
    didSet { if levelsPicker != nil, tool != .select { tool = .select } }
  }
  /// 色阶's input, as the levels panel draws and reads it (`PrintLevelsInput`).
  @Published private(set) var levelsHistogram: PrintLevelsInput?
  /// The single picture as the canvas shows it: what comes out pure black or pure white while ⌥
  /// is held on one of 色阶's points (`levelsClipping`), through the shoulder and the clip, as the
  /// picture shows it before the curves; else with 溢出 marked when that is on.
  func canvasPicture(_ image: CGImage, _ s: Adjustments, negative: Bool) -> CGImage {
    if !negative, let clip = levelsClipping {
      return ImagePipeline.shared.levelsClipping(image, curves: s.curves, levels: nil, clip)
    }
    return showClipping ? ImagePipeline.shared.markClipping(image) : image
  }
  /// The curves the single frame's picture on the canvas was printed with: what lies under the
  /// pointer before them is read through these, not through curves newer than the picture.
  private(set) var shownCurves: ToneCurves?
  @Published var histogram = [Double](repeating: 0, count: 64)
  /// Red, green and blue of the positive, on one scale, for the curves.
  @Published var channelHistograms = [[Double]](repeating: [Double](repeating: 0, count: 64), count: 3)
  /// The selected frame's tones against what a screen shows of them; only in the single view, of
  /// the positive.
  @Published var toneRange: ToneRange?
  @Published var exportType = "tiff"
  /// Rotate and mirror act on the current frame, or on every frame while syncing.
  @Published var syncOrientation = false
  /// Neutral patches picked with the calibration tool, across frames and rolls of one film.
  @Published var calibrationPoints = [NeutralPoint]() {
    // A point added is marked where it was picked, until 「标出」 is switched off.
    didSet { if calibrationPoints.count > oldValue.count { showCalibrationPoints = true } }
  }
  /// The current preset's neutral points marked on their frames; on once a preset is made.
  @Published var showCalibrationPoints = false
  /// The roll being opened from the library in the background, until it is open.
  @Published private(set) var openingRoll: URL?
  /// ②'s own marks over the picture (the calibration's neutral points, where the base was read,
  /// the dust rings) are drawn in ② alone, where their keys are: ③ shows its own.
  var showsDemaskingMarks: Bool { page == .convert && convertStep == .demask }
  /// The neutral points to mark on `frame`, numbered as listed, in its source: those being picked,
  /// else those the current preset was calibrated from; in ②, while picking or with 「标出」 on.
  func neutralMarks(on frame: FilmFrame) -> [(number: Int, at: CGPoint)] {
    guard showsDemaskingMarks, tool == .calibrate || showCalibrationPoints else { return [] }
    if !calibrationPoints.isEmpty {
      return calibrationPoints.enumerated().compactMap { i, p in p.frame == frame.id ? p.at.map { (i + 1, $0) } : nil }
    }
    guard let spots = profile.spots else { return [] }
    return spots.enumerated().compactMap { i, s in s.frame == frame.id ? (i + 1, CGPoint(x: s.x, y: s.y)) : nil }
  }
  @Published var measuringTarget = false
  /// Progress or failure of the last target measurement, shown in the scan tab.
  @Published var sharpeningMessage: String?
  /// The single frame's zoom, relative to fitting the canvas. Not published: a pinch changes it on
  /// every event, and each change updated the whole window, two thirds of a step's time; the
  /// canvas follows it through `zoomChanged`, the readout through `zoomReadout`.
  var zoom = 1.0 {
    didSet {
      guard zoom != oldValue else { return }
      zoomReadout.show(zoom)
      zoomChanged?()
    }
  }
  let zoomReadout = ZoomReadout()
  /// The canvas, told the zoom changed.
  var zoomChanged: (() -> Void)?
  /// The canvas, asked to glide to a zoom: about a point of it, or, with none, back to the middle.
  var glideZoom: ((Double, CGPoint?) -> Void)?
  /// Until when a new picture of what is shown cross-fades in, as after a change made at once
  /// (自动调整, 重置调整, ⌘Z / ⇧⌘Z, a neutral picked); a fader being dragged clears it, so its
  /// pictures follow the fingers without a fade.
  private(set) var picturesFadeUntil: Date?
  func fadeInNextPicture() { picturesFadeUntil = Date().addingTimeInterval(1.2) }
  func cancelPictureFade() { picturesFadeUntil = nil }
  var picturesFade: Bool { picturesFadeUntil.map { Date() < $0 } ?? false }
  /// Where the loupe lies on the light table, as a fraction of the canvas; nil by the edge.
  var loupeCenter: CGPoint?
  @Published var overviewDPI = 150.0
  @Published var physicalMM = CGSize(width: 149.86, height: 246.38)
  @Published var sessionURL: URL?
  @Published var sourceSummary = ""
  @Published var canvasRegion: NormalRect?
  @Published var toneAnalysis: ToneAnalysis?
  /// Counts 「适合」s: the canvas puts the picture back in the middle on a new one. Not published,
  /// like the zoom: the canvas is told (`zoomChanged`), and the window, updated for it, took 100 ms.
  private(set) var viewportRevision = 0
  @Published var canvasFocusRevision = 0
  private(set) var samplingInput: CGImage?
  private var editRegionLock: NormalRect?
  var overviewURL: URL?
  let overviewCache = OverviewCache()
  var overviewBackendID: String?
  var overviewInputGamma: Double?
  /// The roll's previews, one for every holder load (`RollPreviews.swift`): the first the project's
  /// overview. The one on the light table (`activePreview`) is the one the overview's properties
  /// above are; the others as they were when it last was. Empty for a roll of files of their own.
  var previews = [Preview]()
  var activePreview = 0
  /// Previews' copies at most 2200 pixels across, by index, as `overview` is the shown one's.
  var previewCopies = [Int: CGImage]()
  /// The preview whose holder is on the scanner: the last made, else (a roll opened) its last.
  var loadedPreview: Int?
  /// A preview made over a roll with frames, waiting for 加到这一卷 / 存成新的一卷 / 不保留.
  @Published var pendingPreview: PendingPreview?
  /// What the bar under the light table asks of the preview just made, while it asks.
  @Published var previewDecision: PreviewDecision?
  /// A roll folder let go (`discardNewRoll`): into the Trash. Tests take it away themselves.
  var discardRollFolder: (URL) -> Void = { try? FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
  /// Frames to scan of a roll of several previews, some not on the holder on the scanner: scan only
  /// those that are, the holder put back, or none. Tests answer for the user.
  var askPutBack: (_ off: Int, _ others: [Int], _ loaded: Int, _ on: Int) -> PutBackChoice = { off, others, loaded, on in
    let alert = NSAlert()
    let where_ = others.map { "第 \($0 + 1) 次" }.joined(separator: "、")
    alert.messageText = "有 \(off) 张在\(where_)预览的片夹上"
    alert.informativeText = "扫描仪上现在是第 \(loaded + 1) 次预览的那一条。要扫\(where_)的，先把那一条放回片夹，放的位置和预览时一样。"
    if others.count == 1 { alert.addButton(withTitle: "已放回第 \(others[0] + 1) 次的那一条，扫描") }
    if on > 0 { alert.addButton(withTitle: "只扫扫描仪上的 \(on) 张") }
    alert.addButton(withTitle: "取消")
    let answer = alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
    var choices = [PutBackChoice]()
    if others.count == 1 { choices.append(.putBack) }
    if on > 0 { choices.append(.onScanner) }
    choices.append(.cancel)
    return choices.indices.contains(answer) ? choices[answer] : .cancel
  }
  /// The pass under way, and the box it covers in the overview.
  private var currentScan: [UUID]?
  private var currentScanRect: NormalRect?
  /// Why a pass that came back could not be kept, for the message the batch stops with.
  private var receiveError: String?
  private var currentScanReceivedFile = false
  private var scanBatchID = UUID()
  private var activeScanDPI = 2400
  private var scanStarted: Date?
  private var cancelRequested = false
  private var revision = 0
  /// The render last asked for, as the render queue may read it.
  private let wantedLock = NSLock()
  private var wantedRevision = 0
  private func isCurrent(_ token: Int) -> Bool {
    wantedLock.lock()
    defer { wantedLock.unlock() }
    return wantedRevision == token
  }
  /// The queues that render drain their autorelease pool after each block (`.workItem`): left to
  /// drain when the queue fell idle, Core Image's buffers of a pass over the roll, a frame a block,
  /// stayed until the pass ended, and a 46-frame copy roll opened went from 0.3 to 7.2 GB (4.3 now).
  let renderQueue = DispatchQueue(label: "epscan.render", qos: .userInitiated, autoreleaseFrequency: .workItem)
  /// Exports, one frame after another, beside the previews: on the render queue a roll's export
  /// held every preview back until it was done, about 1.4 s a 61-megapixel frame.
  private let exportQueue = DispatchQueue(label: "epscan.export", qos: .userInitiated, autoreleaseFrequency: .workItem)
  /// The library's small positives are written one after another, never two to one file at once.
  private static let libraryWrites = DispatchQueue(label: "epscan.library-writes", qos: .utility)
  private var renderWork: DispatchWorkItem?
  private var cancellables = Set<AnyCancellable>()
  private var quitAfterScan = false
  /// A contact sheet waiting for its 1200 dpi scans; the batch's own resolution while it runs.
  private var pendingSheet: (ids: [UUID], url: URL, format: ExportFormat)?
  private var batchDPI: Int?
  /// Scans of this batch to export as positives when it ends.
  private var autoExportIDs = [UUID]()
  private(set) var rollSlopesRevision = 0
  private var rollPrintRevision = 0
  private var exportsRunning = 0
  /// The main window's three modules, in the order a roll goes through them: capturing it (the
  /// scanner, the camera or files), taking the orange mask off, and repairing light leaks.
  /// The library first, where rolls are kept and started; then the modules, numbered in the order
  /// a roll goes through them.
  enum Page: String, CaseIterable {
    case library = "库", capture = "采集", convert = "去色罩", leak = "去漏光"
    var number: String {
      switch self {
      case .library, .leak: return ""
      case .capture: return "①"
      case .convert: return "②"
      }
    }
    /// Its name with its number, as the switcher and the menu show it.
    var title: String { number.isEmpty ? rawValue : "\(number) \(rawValue)" }
  }
  /// ② 去色罩 and ③ 调色: one workspace, the same picture, strip and light table, with the step's
  /// controls. ② takes the negative to a positive (the film, its base, the frame's extent, the copy
  /// light's crosstalk and flat field, dust); ③ grades it (white balance, tones, levels, colour,
  /// curves, sharpening) and exports it. 去漏光 lies between them, for the frames that need it:
  /// it works on the picture as ② leaves it, and its repair comes back into ③ (`LeakFix`).
  enum ConvertStep: String { case demask, grade }
  @Published var convertStep = ConvertStep.demask {
    didSet {
      // Each step's own tools on the picture: ②'s crops and base, ③'s grey pickers.
      guard convertStep != oldValue else { return }
      preferences.lastStep = convertStep.rawValue
      if convertStep == .demask, [.neutral, .shadowNeutral, .curve, .curvePick, .crop].contains(tool) { tool = .select }
      // The crop is each step's own: ②'s the frame's extent on the film, ③'s the picture's (`composing`).
      if convertStep == .grade, [.crop, .region, .base].contains(tool) { tool = .select }
      // ② shows the frames de-masked only, ③ graded: the picture, the table and the strip again.
      if page == .convert {
        refresh()
        updateDemaskThumbnails()
      }
    }
  }
  /// Clipping shown on the single view (J): what the screen shows white in red, black in blue.
  @Published var showClipping = false {
    didSet { if showClipping != oldValue { status = showClipping ? "显示溢出：红色是纯白，蓝色是纯黑 · J 关掉" : "不显示溢出"; refresh() } }
  }
  /// ③'s grading off on the single view (\), as Lightroom's before and after: the picture as ②
  /// leaves it, until shown again.
  @Published var showBefore = false {
    didSet { if showBefore != oldValue { status = showBefore ? "调色前：② 去色罩的结果 · \\ 回到调色后" : "调色后"; refresh() } }
  }
  /// The single view shows ③'s before (`showBefore`): only in ③.
  var showsBefore: Bool { showBefore && page == .convert && convertStep == .grade }
  /// ② shows the frame as de-masking leaves it: ③'s grading as new but for its white balance,
  /// which is 原片 (levels automatic, nothing else), no light-leak repair, no sharpening.
  var showsDemasked: Bool { page == .convert && convertStep == .demask }
  /// The frame as ② shows it. Its white balance is 原片, as ③ has it when 原片 is chosen (the user's
  /// word, 2026-12-13): the calibrated neutral while a calibration is in use, else the base alone
  /// out, a slide's own colour. Until then it was ③'s new 自动, which ② never looked for gray
  /// pixels for, so it stayed at the old 自动: without a calibration, each channel's black lined
  /// up, a cast that was neither ③'s 原片 nor its 自动 (roll 7514's frame 32 came out purple).
  static func demasked(_ f: FilmFrame) -> FilmFrame {
    var d = f
    // Its ends found its own way, as ③ finds them (`Adjustments.ends`).
    let ends = d.adjustments.ends
    d.adjustments.takeGrading(from: Adjustments())
    d.adjustments.ends = ends
    d.adjustments.leakFix = nil
    // 原片, as `setBalanceMode(.asShot)` leaves the section: nothing balanced past the conversion's
    // own neutral, which is the calibration's where one is in use (the conversion's profile).
    d.adjustments.autoWhiteBalance = false
    d.adjustments.bareAsShot = balancesLayers(d.adjustments) ? true : nil
    return d
  }
  /// The frame as the picture shows it now: in ②, and in ③ showing its before (`showsBefore`),
  /// de-masked only.
  func asShown(_ f: FilmFrame) -> FilmFrame { showsDemasked || showsBefore ? Self.demasked(f) : f }
  /// ②'s film strip (and a copy roll's table in ②): each frame de-masked only, small, made while ②
  /// is shown, kept by what it is made from.
  @Published private(set) var demaskThumbnails = [UUID: CGImage]() {
    // A copy roll's table in ② is laid out from them, as they come.
    didSet { if onSheetPage && !showsNegative && showsDemasked { refresh() } }
  }
  private var demaskThumbnailKeys = [UUID: String]()
  /// What each of them was made from but for how its frame faced, and how it faced.
  private var demaskThumbnailFacing = [UUID: (unfaced: String, facing: Facing)]()
  func updateDemaskThumbnails() {
    let ids = Set(frames.map(\.id))
    if demaskThumbnails.keys.contains(where: { !ids.contains($0) }) {
      demaskThumbnails = demaskThumbnails.filter { ids.contains($0.key) }
      demaskThumbnailKeys = demaskThumbnailKeys.filter { ids.contains($0.key) }
      demaskThumbnailFacing = demaskThumbnailFacing.filter { ids.contains($0.key) }
    }
    guard showsDemasked, overview != nil || frames.contains(where: { $0.sourcePath != nil }) else { return }
    let p = conversionProfile
    // Each frame's key: what it is made from but for how it faces, and how it faces, one
    // `analysisKey` a frame (two a frame took 16 ms of each turn of a roll of 12).
    let keyed = frames.map { f -> (frame: FilmFrame, key: String, unfaced: String, facing: Facing) in
      var plain = Self.demasked(f)
      let facing = plain.adjustments.facing
      plain.adjustments = plain.adjustments.unfaced
      let unfaced = analysisKey(plain, everything: true)
      return (f, unfaced + "|facing \(facing.rotation) \(facing.mirrored)", unfaced, facing)
    }
    // Those not made as they are now, nor on their way.
    var wanted = keyed.filter { demaskThumbnailKeys[$0.frame.id] != $0.key && demaskPending[$0.frame.id] != $0.key }
    // Turned or mirrored only: the picture it had, turned, at once (a roll of copies turned with
    // 整卷一起转 was converted again a frame at a time).
    if !wanted.isEmpty {
      var refaced = [UUID: CGImage]()
      wanted = wanted.filter { w in
        let id = w.frame.id
        guard let had = demaskThumbnails[id], let was = demaskThumbnailFacing[id], was.unfaced == w.unfaced,
          let turned = ImagePipeline.shared.refaced(had, from: was.facing, to: w.facing)
        else { return true }
        refaced[id] = turned
        demaskThumbnailKeys[id] = w.key
        demaskThumbnailFacing[id] = (w.unfaced, w.facing)
        // One still on its way, made as the frame faced before, is not shown when it comes.
        demaskPending[id] = nil
        return false
      }
      if !refaced.isEmpty { demaskThumbnails.merge(refaced) { _, new in new } }
    }
    // On a queue of their own, behind nothing and ahead of nothing the render queue does (the
    // single frame, a flat measured, the strip's own positives): a frame a step.
    for w in wanted {
      let (f, key, unfaced, facing) = (w.frame, w.key, w.unfaced, w.facing)
      demaskPending[f.id] = key
      demaskQueue.async { [weak self] in
        guard let self else { return }
        let d = Self.demasked(f)
        let positive = (try? self.source(for: d, maxDimension: 480)).flatMap { try? ImagePipeline.shared.preview($0, settings: d.adjustments, profile: p) }
        DispatchQueue.main.async {
          // Asked for last, else made from what the frame no longer is.
          guard self.demaskPending[f.id] == key else { return }
          self.demaskPending[f.id] = nil
          guard let positive else { return }
          self.demaskThumbnails[f.id] = positive
          self.demaskThumbnailKeys[f.id] = key
          self.demaskThumbnailFacing[f.id] = (unfaced, facing)
        }
      }
    }
  }
  private var demaskPending = [UUID: String]()
  private let demaskQueue = DispatchQueue(label: "local.epscan.demask-thumbnails", qos: .utility, autoreleaseFrequency: .workItem)
  /// The switcher's stops, in the order a roll goes through them: three steps after the library.
  /// 去漏光 is not one of them but ②'s last part, for the frames that need it: while it is open ②
  /// stays lit, its segment reading 「② 去色罩 › 去漏光」.
  enum Station: Int, CaseIterable {
    case library, capture, demask, grade
    var title: String {
      switch self {
      case .library: return "库"
      case .capture: return "① 采集"
      case .demask: return "② 去色罩"
      case .grade: return "③ 调色"
      }
    }
  }
  var station: Station {
    get {
      switch page {
      case .library: return .library
      case .capture: return .capture
      case .leak: return .demask
      case .convert: return convertStep == .demask ? .demask : .grade
      }
    }
    set {
      switch newValue {
      case .library: page = .library
      case .capture: page = .capture
      case .demask: convertStep = .demask; page = .convert
      case .grade: convertStep = .grade; page = .convert
      }
    }
  }
  /// The page a window opens on: the library, to start a new project, open one or import; the
  /// modules wait for one (`hasProject`). The self-test starts its models on ②, whose conversion
  /// most of it looks at; ① shows the raw picture (`showsOriginal`).
  static var firstPage = opensOn
  /// Whether a roll opened shows its first frame alone (单张): so in the app; the tests' models
  /// open theirs on the light table, as they were written for.
  static var opensRollsSingle = true
  /// Where the app opens, whatever a test starts its models on.
  static let opensOn = Page.library
  @Published var page = AppModel.firstPage {
    didSet {
      // ① with the scanner: looked for again if it was not ready (switched on after the app).
      if page == .capture, captureSource == .scanner { scanner.recheck() }
      // The pickers belong to taking the mask off.
      // The modules work on a project: until one is new, opened or imported, the library it is.
      if page != .library, !hasProject {
        page = .library
        return
      }
      // The base can be picked while capturing too (to set the lights by); the grey pickers, the
      // curves' picker and the de-masking region are ②'s and ③'s.
      if page == .capture, [CanvasTool.neutral, .shadowNeutral, .region, .curvePick, .heal].contains(tool) { tool = .select }
      // The library shows no picture: the canvas's look changes with the module it shows next,
      // against the one it showed last, so ① → 库 → ① renders nothing again.
      guard page != .library else { return }
      let shown = canvasPage
      canvasPage = page
      // Module ① shows the raw picture, ② the converted one: across, the picture is another.
      if (shown == .capture) != (page == .capture) {
        exposureReading = nil
        baseBalance = nil
        refresh()
        if showsOriginal { updateRawThumbnails() }
      }
      // Out of ①, the converted frame comes up (from the live view, the canvas with it).
      if shown == .capture, page != .capture { announceAutoBase() }
      if showsDemasked { updateDemaskThumbnails() }
    }
  }
  /// The module the canvas showed last, the library passed over; what it shows while the library
  /// is up, so a picture rendered then is the one to come back to.
  /// Opening on the library, it is ②: what is opened from there is converted first.
  private(set) var canvasPage = AppModel.firstPage == .library ? .convert : AppModel.firstPage
  /// Module ① shows each picture as it came, the raw file's readings in a linear response, nothing
  /// inverted or taken off; converting it is module ②'s (`ImagePipeline.original`).
  var showsOriginal: Bool { canvasPage == .capture }
  /// The picture is shown as read, not converted: the raw one in module ①, or the negative where
  /// chosen in ②.
  var showsNegative: Bool { showNegative || showsOriginal }
  /// How the single frame's raw picture was exposed, while module ① shows it.
  @Published private(set) var exposureReading: ExposureReading?
  /// How the film base reads in each channel of the raw picture shown in ①, for setting the light.
  @Published private(set) var baseBalance: BaseBalance?
  /// Where module ① takes pictures from.
  enum CaptureSource: String, CaseIterable {
    case scanner = "V850 扫描", camera = "A7R IV 翻拍"
    /// The name on its tab where the whole one does not fit.
    var short: String {
      switch self {
      case .scanner: return "V850"
      case .camera: return "A7R IV"
      }
    }
  }
  @Published var captureSource = CaptureSource.scanner
  /// Module ① with the camera: the pictures taken looked at, as a contact sheet or one at a time
  /// as the scanner's are, instead of the live view.
  @Published var reviewingShots = false
  /// Module ① shows the camera's live view.
  var liveViewShown: Bool { page == .capture && captureSource == .camera && !reviewingShots }
  /// The library tab's rolls, search and filter, kept while other modules are shown.
  let shelf = LibraryShelf()
  /// 新建工程 was chosen: a project with nothing in it yet, whose folder the first preview, picture
  /// or import makes.
  @Published private(set) var projectStarted = false
  /// There is a project to work on, new, opened or imported (or begun by a picture or preview as it
  /// came): the modules open only then, the window starting on the library.
  var hasProject: Bool { projectStarted || sessionURL != nil || !frames.isEmpty }
  /// The page shows the open roll's frames and works on them: ① or ②.
  var onRollModule: Bool { page == .capture || page == .convert }
  /// ① with the scanner and nothing on its light table yet: a new roll, before its first preview.
  var emptyScannerTable: Bool {
    page == .capture && captureSource == .scanner && !singleView && frames.isEmpty && overview == nil && scanner.previewSoFar == nil
  }
  /// The presets table is open.
  @Published var showPresets = false
  /// The preset the presets table selects when it opens next (the calibration panel's 「管理…」).
  @Published var presetsFocus: String?
  /// Counted up by 设置…: the window opens module ①'s left panel, where the settings are.
  @Published var settingsRequests = 0
  /// The window about updates is open.
  @Published var showUpdates = false
  /// The keyboard shortcuts sheet is open (⌘/).
  @Published var showShortcuts = false
  /// Keeps a copy in Applications up to date; started with the app.
  lazy var updater = Updater(preferences: preferences)
  /// A newer version found at launch: the update window opened once nothing else is up in
  /// `windows` (a sheet, an alert, a modal panel would keep it out), looked at again `every` second
  /// while something is, `tries` times. Not over a window already showing it.
  func announceUpdate(windows: @escaping () -> [NSWindow] = { NSApp.windows }, every: TimeInterval = 1, tries: Int = 300) {
    guard !showUpdates else { return }
    let shown = windows().filter { $0.isVisible && $0.sheetParent == nil }
    let free = !shown.isEmpty && shown.allSatisfy { $0.attachedSheet == nil } && NSApplication.shared.modalWindow == nil && errorText == nil
    if free { showUpdates = true; return }
    guard tries > 1 else { return }
    DispatchQueue.main.asyncAfter(deadline: .now() + every) { [weak self] in
      self?.announceUpdate(windows: windows, every: every, tries: tries - 1)
    }
  }
  /// What the window observes: the model's changes, fewer while a slider is dragged.
  lazy var windowGate = WindowGate(self)
  /// When the frame's settings were changed last and the time before (`change`).
  private var changedAt = (previous: CFTimeInterval(0), last: CFTimeInterval(0))
  /// A slider is being dragged, or a key held: the frame's settings changed twice within a
  /// slider's step, the last just now.
  var adjustingContinuously: Bool {
    let now = CACurrentMediaTime()
    return now - changedAt.last < Self.slideStep && changedAt.last - changedAt.previous < Self.slideStep
  }
  /// The 去漏光 page, made when it is first shown.
  var leak: LeakLab {
    get {
      if let madeLeak { return madeLeak }
      let lab = makeLeakLab()
      madeLeak = lab
      return lab
    }
    set {
      newValue.kept = { [weak self] j in self?.leakJobKept(j) }
      madeLeak = newValue
      findLeakJobs()
    }
  }
  private var madeLeak: LeakLab?
  /// The 去漏光 page if it has been made, without making it: making it reads the saved API key
  /// from the Keychain (`LeakCredentials.restore`), which may ask the user.
  var leakIfMade: LeakLab? { madeLeak }
  /// Where 去漏光 keeps its jobs, without making the page for it.
  var leakRoot: URL { madeLeak?.root ?? LeakLab.defaultRoot }
  /// The open roll's frames with a kept 去漏光 job, found when the roll opens and as jobs are
  /// written: ③ points to those whose repair it does not use yet.
  @Published var leakJobs = [UUID: LeakLab.FrameJob]()
  /// New previews and imports create their project folders here.
  @Published private(set) var libraryURL: URL
  let preferences: Preferences
  var selectedIndex: Int? { frames.firstIndex { $0.id == selectedID } }
  var selected: FilmFrame? { selectedIndex.map { frames[$0] } }
  var settings: Adjustments { selected?.adjustments ?? Adjustments() }
  var isWorking: Bool {
    scanner.busy || scanBatch.isActive || currentScan != nil || exporting || detectingFrames || stitching
  }
  var scanProgressLabel: String { scanBatch.label(frameProgress: scanner.progress) }
  var scanProgressFraction: Double { scanBatch.fraction(frameProgress: scanner.progress) }
  var activityStatus: String {
    scanBatch.isActive ? scanProgressLabel : (scanner.busy ? scanner.status : status)
  }
  var enabledCount: Int { frames.filter(\.enabled).count }
  var hasScanTargets: Bool { frames.contains { $0.enabled && $0.sourcePath == nil } }
  /// The frame's crop or base edited on its surroundings as they lie (the frames placed when
  /// capturing, either step's base).
  var editingSingle: Bool { singleView && ((tool == .crop && !composing) || tool == .base) }
  /// The crop under way (`Adjustments.composition`), as Lightroom's in Develop: the picture shown
  /// turned in its own box, the box kept upright over it; dragged outside it, the picture turns.
  /// One crop for ② and ③ (from 0.26.20; ② had its own, of the frame's extent on the film): it
  /// only frames the picture, the de-masking reads the frame's extent (`FilmFrame.rect`) as it is.
  var composing: Bool { singleView && tool == .crop && page == .convert && selected != nil }
  /// The crop key takes the frame to its picture to crop it, as Lightroom's opens Develop: in ③,
  /// and in ② wherever the frames are pictures of their own or one is shown alone; on a holder's
  /// preview in ② it draws new frames instead.
  var cropOpensFrame: Bool { page == .convert && (convertStep == .grade || singleView || onSheetPage) }
  /// The frame's crop and straightening as ③'s crop found them, for Esc to go back to, as Lightroom's
  /// Esc in its crop overlay (return keeps them).
  private(set) var cropStart: (frame: UUID, angle: Double?, composition: NormalRect?)?
  /// Esc while ③'s crop is under way: its crop and straightening back to as they were when it began,
  /// as one edit (⌘Z brings them again).
  func cancelComposition() {
    defer { cropStart = nil }
    guard composing, let start = cropStart, let frame = selected, start.frame == frame.id else { return }
    let s = frame.adjustments
    guard s.angle != start.angle || s.composition != start.composition else { return }
    change("取消裁切", separate: true) { ($0.angle, $0.composition) = (start.angle, start.composition) }
    updateThumbnails()
    status = "已取消这次裁切：回到按「裁切」之前的样子 · ⌘Z 撤销"
  }
  /// What lies outside the box while ③'s crop is under way, as Lightroom's overlays (O).
  enum CropOverlay: String, CaseIterable { case thirds = "三分", grid = "网格", golden = "黄金分割", diagonal = "对角线", none = "不显示" }
  @Published var cropOverlay = CropOverlay.thirds
  func nextCropOverlay() {
    let all = CropOverlay.allCases
    cropOverlay = all[(all.firstIndex(of: cropOverlay)! + 1) % all.count]
    status = "裁切叠加：" + cropOverlay.rawValue + " · O 换下一种"
  }
  /// Quarter turns clockwise the light table shows the overview with. Lying across only when the
  /// holder stands upright; turned the way most frames are turned to stand up, and clockwise when
  /// none are: as film lies in the V850's holder, a frame shot across then stands upright (every
  /// frame turned in this computer's projects so far was turned clockwise).
  /// A page laid out from frames of their own lies upright, as it is printed.
  var contactTurn: Int {
    guard !onSheetPage else { return 0 }
    let picture = scanner.previewSoFar ?? displayed
    guard !singleView, preferences.contactLandscape, let d = picture, d.height > d.width else { return 0 }
    // A preview being read is the next roll's, whose frames are not known yet: clockwise, as a new
    // roll's turn out.
    guard scanner.previewSoFar == nil else { return 1 }
    let turns = contactFrames.map { (($0.adjustments.rotation % 4) + 4) % 4 }
    return turns.filter { $0 == 3 }.count > turns.filter { $0 == 1 }.count ? 3 : 1
  }
  /// The light table shows the film mirrored when most frames are, as the strips would lie flipped.
  var contactMirrored: Bool {
    guard !onSheetPage, scanner.previewSoFar == nil else { return false }
    let frames = contactFrames
    return !singleView && frames.filter { $0.adjustments.flipHorizontal == true }.count * 2 > frames.count
  }
  /// The frame the scanner is reading now, and how far it has got.
  var scanningFrames: [FilmFrame] { (currentScan ?? []).compactMap { id in frames.first { $0.id == id } } }
  /// The box the scanner is reading now, over one frame or a row of them.
  var scanningRect: NormalRect? { currentScan == nil ? nil : currentScanRect }
  /// Rows are scanned together only over the 48-bit interface, whose timing was measured.
  var scansRows: Bool { preferences.rowScanning && scanner.backendID == "epson2-linear-v1" }
  private var bytesPerPixel: Double { Double(max(8, scanner.bits) * 3) / 8 }
  /// How the batch's frames would be scanned at `dpi`.
  func scanPasses(_ targets: [FilmFrame], dpi: Int) -> [[FilmFrame]] {
    ScanPasses.group(targets, physicalMM: physicalMM, dpi: dpi, bytesPerPixel: bytesPerPixel, rows: scansRows)
  }
  /// Where a point of the overview is shown in single view, normalised to the picture there.
  func singleViewPoint(_ p: CGPoint) -> CGPoint? {
    guard singleView, let frame = selected else { return nil }
    let region = canvasRegion ?? frame.rect
    let raw = CGPoint(x: (p.x - region.x) / region.width, y: (p.y - region.y) / region.height)
    return ImageGeometry.display(raw, settings: frame.adjustments, aspect: shownAspect(frame))
  }
  /// The frame's width over its height as it lies, which its straightening turns about, when the
  /// single view shows it straightened: not while its crop or base is edited, when the picture is
  /// its surroundings as they lie, with the kept part outlined.
  func shownAspect(_ frame: FilmFrame) -> Double? {
    guard abs(frame.adjustments.angle ?? 0) > 0.0001 || frame.adjustments.composition != nil, !editingSingle else { return nil }
    return frameAspect(frame)
  }
  /// While the straightening is being changed, and a moment after: the canvas lays a grid over
  /// the picture to line a horizon or an edge up with.
  @Published private(set) var straightening = false
  private var straighteningToken = 0
  /// The selected frame's straightening as the screen shows it: clockwise positive, mirrored or not.
  var screenAngle: Double { (settings.angle ?? 0) * (settings.flipHorizontal == true ? -1 : 1) }
  /// The selected frame's crop in ③ (`Adjustments.composition`) as the screen shows it, turned by
  /// quarters and mirrored with the frame.
  var screenComposition: NormalRect? { settings.composition.map { ImageGeometry.transform($0, settings: settings) } }
  /// Turns the selected frame about its middle to `degrees` clockwise on the screen, cut to the
  /// largest rectangle of its shape inside; ③'s crop, where there is one, kept on the picture as
  /// Lightroom keeps it, of its shape about its middle, smaller where it would reach past.
  func straighten(_ degrees: Double, named name: String = "拉直") {
    let a = (clamp(degrees, -45, 45) * 100).rounded() / 100 * (settings.flipHorizontal == true ? -1 : 1)
    let aspect = selected.flatMap(frameAspect)
    change(name) {
      $0.angle = abs(a) < 0.005 ? nil : a
      if let o = $0.composition, let aspect { $0.composition = ImageGeometry.shrunk(o, degrees: a, aspect: aspect) }
      $0.regionFollowsCrop = true
    }
    cropChanged()
    showStraighteningGrid()
  }
  /// ③'s crop of the selected frame, an upright box of its turned picture (`Adjustments.composition`),
  /// made to fit; the whole of the largest of the picture's shape is none.
  func setComposition(_ box: NormalRect?) {
    guard let frame = selected, let aspect = frameAspect(frame) else { return }
    let degrees = frame.adjustments.angle ?? 0
    var o = box.map { ImageGeometry.shrunk($0, degrees: degrees, aspect: aspect) }
    // Of no size to speak of, a slip: the box as it was.
    if let b = o, b.width < 0.02 || b.height < 0.02 { return }
    // The largest of the picture's shape, as with none: none, so it follows the angle as before.
    let kept = ImageGeometry.composed(nil, degrees: degrees, aspect: aspect) ?? .full
    if let b = o, abs(b.x - kept.x) < 1e-4, abs(b.y - kept.y) < 1e-4, abs(b.width - kept.width) < 1e-4, abs(b.height - kept.height) < 1e-4 { o = nil }
    guard o != frame.adjustments.composition else { return }
    change("裁切") { ($0.composition, $0.regionFollowsCrop) = (o, true) }
    updateThumbnails()
    cropChanged()
  }
  /// After a crop changed: what reads the frames' crops while their regions follow them, the roll's
  /// slope estimate and a print the roll shares, read again; for the selected frame alone, only
  /// while its region follows its crop.
  func cropChanged(selectedOnly: Bool = true) {
    if selectedOnly, settings.analysisRegion != nil { return }
    updateRollSlopes()
    if settings.printsWithRoll { updateRollPrint() }
  }
  /// `box` (nil, the largest of its shape) of the part `from` of a frame's file turned by `degrees`,
  /// as the box showing the same of the film from the part `to` turned the same; the aspects are
  /// each part's width over its height. Turned about their own middles by one angle the two differ
  /// by a shift, so the box stays upright.
  static func movedComposition(_ box: NormalRect?, degrees: Double, from: NormalRect, fromAspect: Double, to: NormalRect, toAspect: Double) -> NormalRect {
    let o = ImageGeometry.composed(box, degrees: degrees, aspect: fromAspect) ?? .full
    let corners = [CGPoint(x: o.x, y: o.y), CGPoint(x: o.x + o.width, y: o.y + o.height)].map { q -> CGPoint in
      let p = ImageGeometry.turned(q, degrees: degrees, aspect: fromAspect, inverse: true)
      let inFile = CGPoint(x: from.x + Double(p.x) * from.width, y: from.y + Double(p.y) * from.height)
      let r = CGPoint(x: (Double(inFile.x) - to.x) / to.width, y: (Double(inFile.y) - to.y) / to.height)
      return ImageGeometry.turned(r, degrees: degrees, aspect: toAspect)
    }
    let (a, b) = (corners[0], corners[1])
    return NormalRect(x: Double(min(a.x, b.x)), y: Double(min(a.y, b.y)), width: Double(abs(b.x - a.x)), height: Double(abs(b.y - a.y)))
  }
  /// `box` as a frame keeps its crop: made to fit its picture turned by `degrees`; none where it is
  /// the largest of the picture's shape, so it follows the angle.
  static func storedComposition(_ box: NormalRect, degrees: Double, aspect: Double) -> NormalRect? {
    let o = ImageGeometry.shrunk(box, degrees: degrees, aspect: aspect)
    let kept = ImageGeometry.composed(nil, degrees: degrees, aspect: aspect) ?? .full
    let near = abs(o.x - kept.x) < 1e-4 && abs(o.y - kept.y) < 1e-4 && abs(o.width - kept.width) < 1e-4 && abs(o.height - kept.height) < 1e-4
    return near ? nil : o
  }
  /// `r`'s width over its height, `r` a part of frame `f`'s picture as its extent is.
  func aspect(of r: NormalRect, in f: FilmFrame) -> Double? {
    guard let whole = frameAspect(f), f.rect.width > 0, f.rect.height > 0, r.height > 0 else { return nil }
    return whole / (f.rect.width / f.rect.height) * (r.width / r.height)
  }
  /// A picture a file each cut to part of its file in ② before the two crops were one (or by
  /// pasting it): its whole picture may be cropped again once its extent is.
  var canRestoreRange: Bool { selected.map(Self.rangeRestorable) ?? false }
  static func rangeRestorable(_ f: FilmFrame) -> Bool {
    f.sourcePath != nil && !f.rect.covers(f.pictureArea ?? .full)
  }
  /// How many of the roll's pictures `restoreRange(roll: true)` would open up.
  var rangesToRestore: Int { frames.filter(Self.rangeRestorable).count }
  /// The frame's extent back to its whole picture, its crop kept where it is on the film: the
  /// crop may then take in what lay outside, and the de-masking reads the whole picture (less its
  /// outer 5%, inside the film's edge), so the colours may move a little. `roll`, every such
  /// picture of the roll, as one edit.
  func restoreRange(roll: Bool = false) {
    guard !isWorking else { return }
    let targets = roll ? frames.indices.filter { Self.rangeRestorable(frames[$0]) } : selectedIndex.map { canRestoreRange ? [$0] : [] } ?? []
    guard !targets.isEmpty else { return }
    recordEdit("还原范围", key: UUID().uuidString)
    var done = 0
    for i in targets {
      let f = frames[i], whole = f.pictureArea ?? .full, degrees = f.adjustments.angle ?? 0
      guard let fromAspect = frameAspect(f), let toAspect = aspect(of: whole, in: f) else { continue }
      let box = Self.movedComposition(f.adjustments.composition, degrees: degrees, from: f.rect, fromAspect: fromAspect, to: whole, toAspect: toAspect)
      frames[i].rect = whole
      frames[i].adjustments.composition = Self.storedComposition(box, degrees: degrees, aspect: toAspect)
      frames[i].adjustments.regionFollowsCrop = true
      done += 1
    }
    updateRollBase()
    updateRollSlopes()
    refresh()
    updateThumbnails()
    saveProject()
    status = (roll ? "\(done) 张的画面范围还原到整张" : "画面范围还原到整张")
      + "：裁切不变，可以裁到原来的范围以外；片基、白平衡和色阶改按整张读，颜色可能变一点 · ⌘Z 撤销"
  }
  /// The crop and straightening back to none, as Lightroom's 复位 of its crop.
  func resetComposition() {
    guard settings.composition != nil || settings.angle != nil else { return }
    change("还原裁切") { ($0.composition, $0.angle) = (nil, nil) }
    updateThumbnails()
    status = "裁切和拉直还原：整幅画面"
  }
  /// The box ③'s crop shows of the selected frame's turned picture: its own, else the largest of
  /// the picture's shape. In the picture's own orientation, before the quarter turns and mirror.
  var compositionBox: NormalRect {
    guard let frame = selected, let aspect = frameAspect(frame) else { return .full }
    let degrees = frame.adjustments.angle ?? 0
    return ImageGeometry.composed(frame.adjustments.composition, degrees: degrees, aspect: aspect) ?? .full
  }
  /// The selected frame's exported size with `o` as its crop in ③.
  func pixels(ofComposition o: NormalRect) -> CGSize? {
    guard var f = selected else { return nil }
    f.adjustments.composition = o
    return exportPixels(f)
  }
  /// The crop's long side and short swapped about its middle (X, as in Lightroom), as large as fits.
  func swapCompositionOrientation() {
    guard let frame = selected, let aspect = frameAspect(frame) else { return }
    let o = compositionBox
    // In pixels its width is o.width × aspect to o.height; swapped, as tall as it was wide.
    let w = o.height / aspect, h = o.width * aspect
    let cx = o.x + o.width / 2, cy = o.y + o.height / 2
    let swapped = NormalRect(x: cx - w / 2, y: cy - h / 2, width: w, height: h)
    setComposition(ImageGeometry.shrunk(swapped, degrees: frame.adjustments.angle ?? 0, aspect: aspect))
    status = "裁切横竖互换 · X"
  }
  /// The next drag over the crop draws a line along something that should be level or upright,
  /// a horizon or a wall, and the frame is straightened by it.
  @Published var levelling = false
  /// Straightens by a line drawn over the frame as it lies, `dx` and `dy` on the screen: level
  /// when it runs nearer across, upright when nearer up and down.
  func straighten(along dx: Double, _ dy: Double) {
    levelling = false
    guard hypot(dx, dy) > 0 else { return }
    let a = atan2(dy, dx) * 180 / .pi
    // Turned back by its tilt: a line falling to the right is turned anticlockwise.
    straighten(-(a - 90 * (a / 90).rounded()))
  }
  func showStraighteningGrid() {
    straighteningToken += 1
    let token = straighteningToken
    straightening = true
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
      guard let self, self.straighteningToken == token else { return }
      self.straightening = false
    }
  }
  func frameAspect(_ frame: FilmFrame) -> Double? {
    guard let mm = frameMM(frame), mm.width > 0, mm.height > 0 else { return nil }
    return Double(mm.width / mm.height)
  }
  /// One line on the canvas while a tool is active: where to click, and how to leave it.
  var toolHint: String? {
    switch tool {
    case .select: return nil
    case .crop:
      if composing {
        if levelling { return "沿地平线、墙边或建筑竖线拖一条线，松手即按它拉直 · Esc 取消这次裁切" }
        return "拖动四角和边裁切 · 框外拖动旋转 · ⌥ 拖一条线拉直 · X 横竖互换 · O 换叠加 · 回车完成 · Esc 取消"
      }
      if singleView && levelling { return "沿地平线、墙边或建筑竖线拖一条线，松手即按它拉直 · Esc 退出" }
      return singleView ? "拖动四角裁切 · 方向键微调 · [ ] 拉直 0.1°（⇧ 1°） · ⌥ 拖一条线拉直 · 回车完成 · Esc 退出" : "在接触表上拖出新的画框 · Esc 退出"
    case .region:
      return singleView ? "在画面里拖出青色的去色罩区域：片基估计、白平衡和色阶只看这里 · 拖边、角或框内调整 · ⌫ 跟随画面 · 回车完成 · Esc 退出" : "进入单张后框选去色罩区域 · Esc 退出"
    case .base: return "点未曝光的橙色片基（片间或片边），不要点景物或片夹；琥珀色是自动找到的片基 · Esc 退出"
    case .neutral: return "点画面中应为中性灰的地方：灰卡、白墙、水泥 · Esc 退出"
    case .shadowNeutral: return "点阴影里应为中性的地方：背光的水泥、路面、石头，白墙的阴影；阴影冷暖和阴影色调随之设定 · Esc 退出"
    case .calibrate:
      return "点选中性灰：灰卡、白墙、水泥等均匀处 · 已取 \(calibrationPoints.count) 个"
        + (calibrationPoints.isEmpty ? "" : " · ⌫ 撤回上一点") + " · Esc 结束"
    case .dust:
      return singleView
        ? "点一处灰尘去掉它；点已标出的圆圈，去掉的留下、留下的去掉 · Esc 退出"
        : "进入单张后点灰尘 · Esc 退出"
    case .heal:
      return singleView
        ? "点一下或涂一笔去掉它 · 拖实线移动、拖虚线换取样处 · / 自动换一处 · [ ] 大小（⇧ 羽化） · ⌥ 点或 ⌫ 删掉 · Esc 退出"
        : "进入单张后点一下或涂一笔 · Esc 退出"
    case .curve:
      let page = curveState.parametric ? "参数曲线上它所在的那段影调" : ["RGB", "红色", "绿色", "蓝色"][curveState.channel] + "曲线上它所在的那一段"
      return singleView
        ? "在照片上按住要调的地方，往上拖提亮、往下拖压暗\(page) · Esc 退出"
        : "进入单张后在照片上按住要调的地方上下拖 · Esc 退出"
    case .curvePick:
      let page = curveState.parametric ? "RGB" : CurveEditor.names[curveState.channel]
      return preferences.curvePick == .point
        ? "点照片上的一处，在 \(page) 曲线上它所在的地方加一个控制点（照片不变），再到「曲线」里拖 · 可以接着点 · Esc 退出"
        : "点照片里本来应该是灰的地方：R、G、B 曲线各加一个点，让它在这个亮度上变灰，两端不动 · 别的亮度可以再点 · Esc 退出"
    case .it8:
      let n = it8Marks.count, undo = n > 0 ? " · ⌫ 撤回上一点" : ""
      guard n < IT8Layout.marks.count else { return "6 个点已就位 · 检查色块位置后点「生成标定」" + undo + " · Esc 退出" }
      return "点 \(IT8Layout.marks[n]) 的中心（第 \(n + 1) / \(IT8Layout.marks.count) 个）" + undo + " · Esc 退出"
    }
  }
  var canvasCrop: NormalRect? {
    guard let region = canvasRegion, let selected else { return nil }
    return ImageGeometry.transform(
      selected.rect.relative(to: region), settings: selected.adjustments)
  }
  /// Back to the picture fitting the canvas; `animated`, gliding there, as from 「适合」.
  func fitView(animated: Bool = false) {
    viewportRevision += 1
    if animated, singleView, let glideZoom { return glideZoom(1, nil) }
    if zoom != 1 { zoom = 1 } else { zoomChanged?() }
  }
  func focusCanvas() { canvasFocusRevision += 1 }
  /// The frame before or after the selected one, in the roll's order: in single view, and on the
  /// light table, where the page turns with it.
  func canNavigate(_ offset: Int) -> Bool {
    guard let i = selectedIndex else { return false }
    return frames.indices.contains(i + offset)
  }
  func navigate(_ offset: Int) {
    guard canNavigate(offset), let i = selectedIndex else { return }
    select(frames[i + offset].id)
    focusCanvas()
  }
  /// The part of the single frame's picture the de-masking reads while its region follows the
  /// picture: inside the film's edge where the crop takes some in (`ToneAnalysis.followed`), else
  /// the crop's or the whole picture's all but the outer 5% (`ToneAnalysis.followedPart`). In the
  /// picture as cropped, normalised from its top left, unturned.
  var followedRegion: CGRect { toneAnalysis?.followedPart?.cg ?? FilmCanvasView.followRegion }
  /// A frame cropped before 0.26.25 whose region follows the picture: its whole picture read, not
  /// its crop (`Adjustments.regionFollowsCrop`), until its crop is changed or 跟随画面 pressed.
  static func readsWholePicture(_ f: FilmFrame) -> Bool {
    let a = f.adjustments
    return a.analysisRegion == nil && a.regionFollowsCrop != true && (a.composition != nil || abs(a.angle ?? 0) > 0.0001)
  }
  /// The de-masking region of the selected frame (`Adjustments.analysisRegion`), in its picture's
  /// crop; nil follows the picture. Too small a box to read (under 3% either way) is left out.
  func setAnalysisRegion(_ region: NormalRect?) {
    guard selected != nil else { return }
    if let r = region, r.width < 0.03 || r.height < 0.03 { return }
    // Kept as given inside the picture; cut to it only where it reaches past.
    let r = region.map { NormalRect.full.contains($0) ? $0 : NormalRect($0.cg) }
    // 跟随画面 on a frame cropped before 0.26.25: its region follows the crop from now on.
    guard r != settings.analysisRegion || (r == nil && settings.regionFollowsCrop != true) else { return }
    change(r == nil ? "去色罩区域跟随画面" : "去色罩区域") {
      $0.analysisRegion = r
      if r == nil { $0.regionFollowsCrop = true }
    }
    updateRollSlopes()
    updateThumbnails()
    // A roll printed as one reads every frame's region.
    if settings.printsWithRoll { updateRollPrint() }
    status = r.map { String(format: "去色罩区域：画面的 %.0f%%，片基估计、白平衡和色阶只看这里", $0.width * $0.height * 100) }
      ?? "去色罩区域跟随画面裁切：只看裁切以内，去掉四边 5%；裁切里带着片边（片基、齿孔、边字）时只看片边以内"
  }
  func useTool(_ value: CanvasTool) {
    // A black and white negative has no grey to pick: its three channels are one (N, the menu).
    if value == .neutral || value == .shadowNeutral, settings.isMonochrome {
      status = "黑白负片没有白平衡：三个通道当一层读，本来就是中性灰"
      return
    }
    // ③'s crop begun or ended: its picture is made again (the whole frame, or cropped), while the
    // window's update for the tool (some 160 ms) held the main thread; the picture came some
    // 250 ms after the key. Now the picture first, cross-fading in, and the window after it.
    let composes = value == .crop && cropOpensFrame && selected != nil
    if composes != composing { windowGate.deferThisTurn(upTo: 0.4) }
    // A tool of the other step takes the window there, rather than working in a step not its own.
    if page == .convert, let step = value.step, step != convertStep {
      convertStep = step
      status = value.rawValue + (step == .grade ? "在 ③ 调色" : "在 ② 去色罩")
    }
    // The crop opens the frame, as Lightroom's crop opens Develop: on the frame's own picture; with
    // no frame chosen there is none to crop.
    if value == .crop, cropOpensFrame {
      guard let f = selected else { return }
      // Begun now (not again from within): what Esc goes back to.
      if tool != .crop || cropStart?.frame != f.id { cropStart = (f.id, f.adjustments.angle, f.adjustments.composition) }
      singleView = true
    }
    let editing = editingSingle, willEdit = singleView && ((value == .crop && page != .convert) || value == .base)
    if editing != willEdit { viewWillChange?(.edit(entering: willEdit)) }
    if value != tool { editRegionLock = nil }
    if value != .crop { (levelling, cropStart) = (false, nil) }
    tool = value
    if value == .neutral || value == .shadowNeutral || value == .calibrate || value == .it8 || value == .dust || value == .heal || value == .region || value == .curvePick { singleView = selected != nil }
    if value == .base || value == .crop { fitView() }
    focusCanvas()
    refresh()
  }
  /// The crop's shape, as Lightroom's 长宽比 offers: free, the frame's own, or a ratio (the long
  /// side over the short, the crop's own orientation kept). Kept while cropping, a corner, an
  /// edge or a new box dragged keep to it.
  enum CropRatio: String, CaseIterable, Identifiable {
    case free = "自由", original = "原比例", square = "1:1", twoThree = "2:3", threeFour = "3:4", fourFive = "4:5", sixSeven = "6:7", wide = "16:9"
    var id: String { rawValue }
    var long: Double? {
      switch self {
      case .free, .original: return nil
      case .square: return 1
      case .twoThree: return 1.5
      case .threeFour: return 4.0 / 3
      case .fourFive: return 1.25
      case .sixSeven: return 7.0 / 6
      case .wide: return 16.0 / 9
      }
    }
  }
  @Published var cropRatio = CropRatio.free
  /// The ratio the crop keeps to, long over short in the picture's pixels; nil, free.
  var cropLong: Double? {
    // The frame's own shape, not ③'s crop's.
    if cropRatio == .original, let s = selected.flatMap({ f -> CGSize? in
      var whole = f
      whole.adjustments.composition = nil
      return exportPixels(whole)
    }) {
      return Double(max(s.width, s.height) / max(1, min(s.width, s.height)))
    }
    return cropRatio.long
  }
  /// The shown picture's width over its height, its pixels as the crop's 0–1 lie on it.
  var cropAspect: Double? { displayed.map { Double($0.width) / Double(max(1, $0.height)) } }
  /// `r` (0–1 of the picture shown) made the largest box of the ratio inside it, about its middle,
  /// in its own orientation.
  static func fitted(_ r: CGRect, long: Double, aspect: Double) -> CGRect {
    let w = Double(r.width) * aspect, h = Double(r.height)   // in units of the picture's height
    let target = w >= h ? long : 1 / long
    var (nw, nh) = (w, h)
    if w / h > target { nw = h * target } else { nh = w / target }
    let width = CGFloat(nw / aspect), height = CGFloat(nh)
    return CGRect(x: r.midX - width / 2, y: r.midY - height / 2, width: width, height: height)
  }
  /// A ratio chosen: the crop is that shape at once, the largest inside it as it is.
  func setCropRatio(_ ratio: CropRatio) {
    cropRatio = ratio
    // The crop: the largest of the shape inside the box, about its middle, kept on the picture.
    if page == .convert, let frame = selected, let aspect = frameAspect(frame) {
      guard let long = cropLong else { return }
      let o = compositionBox
      let fit = Self.fitted(o.cg, long: long, aspect: aspect)
      setComposition(ImageGeometry.shrunk(NormalRect(fit), degrees: frame.adjustments.angle ?? 0, aspect: aspect))
      return
    }
    guard let long = cropLong, let crop = canvasCrop, let aspect = cropAspect else { return }
    commitSingleCrop(NormalRect(Self.fitted(crop.cg, long: long, aspect: aspect)))
  }
  func commitSingleCrop(_ rect: NormalRect) {
    guard let region = canvasRegion, let selected, !isWorking else { return }
    let raw = ImageGeometry.transform(rect, settings: selected.adjustments, inverse: true)
    setRect(selected.id, rect: NormalRect(raw.mapped(into: region).cg))
  }
  func resetCrop() {
    guard let selected else { return }
    setRect(selected.id, rect: selected.initialRect ?? selected.scanRect ?? selected.rect)
  }
  func adjustCropEdge(_ edge: Int, delta: Double) {
    guard var r = canvasCrop else { return }
    switch edge {
    case 0:
      let end = r.x + r.width
      r.x = clamp(r.x + delta, 0, end - 0.03)
      r.width = end - r.x
    case 1:
      let end = r.y + r.height
      r.y = clamp(r.y + delta, 0, end - 0.03)
      r.height = end - r.y
    case 2: r.width = clamp(r.width + delta, 0.03, 1 - r.x)
    default: r.height = clamp(r.height + delta, 0.03, 1 - r.y)
    }
    commitSingleCrop(r)
  }
  /// The neutral point (and an old version's neutral) let go, the white balance
  /// back to the app's: automatic for a negative, a slide's own colour for a slide. Nothing is
  /// worked out anew, the automatic balance always follows the frame; warmth, tint and the base
  /// stay.
  func clearBalanceSamples() {
    change("清除取样") {
      // A slide goes back to its own colour, its channels' contrast as it was; a negative to the scene's.
      $0.autoWhiteBalance = !$0.isSlide
      $0.neutralSample = nil
      $0.neutralPicked = nil
      $0.slideContrast = nil
    }
    status = settings.isSlide ? "已清除取样 · 回到反转片本来的颜色" : "已清除取样 · 回到自动白平衡"
  }
  /// The frames on the light table's page shown: laid out from their own files, or on the holder.
  var contactFrames: [FilmFrame] {
    if onSheetPage { return sheetPageFrames }
    // A preview not yet kept has no frames on it.
    if pendingPreview != nil { return [] }
    let own = Set(sheetFrames.map(\.id))
    // A roll of several previews: those on the one shown.
    return frames.filter { !own.contains($0.id) && previewIndex(of: $0) == activePreview }
  }
  init(libraryURL: URL, scanner: ScannerController = ScannerController(), preferences: Preferences = Preferences()) {
    self.libraryURL = libraryURL
    self.scanner = scanner
    self.preferences = preferences
    // ② or ③, as last worked in.
    convertStep = ConvertStep(rawValue: preferences.lastStep ?? "") ?? .demask
    exportType = preferences.exportFormat.rawValue
    profiles = FilmProfile.builtins + preferences.customProfiles
    ImagePipeline.shared.films = profiles
    preferences.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(
      in: &cancellables)
    scanner.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(
      in: &cancellables)
    // The preview coming in goes on the light table, out of the single view.
    scanner.$previewSoFar.sink { [weak self] picture in
      guard let self, picture != nil, self.singleView else { return }
      self.singleView = false
      DispatchQueue.main.async { self.refresh() }
    }.store(in: &cancellables)
    scanner.onFailure = { [weak self] message in
      guard let self else { return }
      if self.scanBatch.isActive {
        self.stopScanBatch(message: message)
      } else if !self.cancelRequested {
        self.errorText = message
      }
    }
    scanner.onOverview = { [weak self] cg, size, dpi in
      self?.receiveOverview(cg, size: size, dpi: dpi)
    }
    scanner.onScan = { [weak self] url in self?.receiveScan(url) }
    scanner.onFinished = { [weak self] error in self?.finishScan(error) }
    watchMemory()
  }
  deinit { memoryWatch?.cancel() }
  func start() {
    scanner.start()
    updateMCP()
    updater.onLaunchFind = { [weak self] _ in self?.announceUpdate() }
    updater.start()
  }

  // MARK: Assistant (MCP)

  /// Takes an assistant's tool calls while `preferences.mcpEnabled`.
  let mcp = MCPServer()
  @Published private(set) var mcpStatus = "关闭"
  func updateMCP() {
    guard preferences.mcpEnabled else {
      mcp.stop()
      mcpStatus = "关闭"
      return
    }
    mcp.model = self
    mcp.onCall = { [weak self] name in
      let time = Date().formatted(date: .omitted, time: .shortened)
      DispatchQueue.main.async { self?.mcpStatus = "已连接 · 最近一次：\(name)（\(time)）" }
    }
    do {
      try mcp.start()
      if !mcpStatus.hasPrefix("已连接") { mcpStatus = "已开启 · 等待 AI 助手连接" }
    } catch {
      mcpStatus = "无法开启：\(error.localizedDescription)"
    }
  }
  /// How an assistant starts this app's MCP server.
  var mcpCommand: String { Bundle.main.executablePath ?? "/Applications/Film Through.app/Contents/MacOS/EpsonScanPlus" }
  /// Changes where new projects go. The open project and existing ones stay where they are.
  func setLibrary(_ url: URL) {
    libraryURL = url
    preferences.libraryPath = url.standardizedFileURL == Preferences.defaultLibraryURL.standardizedFileURL ? nil : url.path
    status = "新工程将保存到 \(Self.shownPath(url))"
  }
  /// A folder as the window writes it: one in the home folder from 「~」, as the Finder does, not
  /// from the account's name. The window shots set it to the library a new install has.
  static var shownPath: (URL) -> String = { ($0.path as NSString).abbreviatingWithTildeInPath }
  func chooseLibrary() {
    let panel = NSOpenPanel()
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.canCreateDirectories = true
    panel.prompt = "存储到此文件夹"
    panel.directoryURL = libraryURL
    guard panel.runModal() == .OK, let url = panel.url else { return }
    guard FileManager.default.isWritableFile(atPath: url.path) else {
      errorText = "无法写入「\(url.lastPathComponent)」，请选择其他文件夹。"
      return
    }
    setLibrary(url)
  }
  /// Measures a scanned resolution target and keeps the result as the scanner's sharpening profile.
  func importSharpeningTarget() {
    guard !measuringTarget else { return }
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.tiff, .png]
    panel.message = "选择分辨率标靶的扫描文件，建议用你最常用的最高 dpi 扫描"
    guard panel.runModal() == .OK, let url = panel.url else { return }
    measuringTarget = true
    sharpeningMessage = "正在测量 \(url.lastPathComponent)…"
    DispatchQueue.global(qos: .userInitiated).async {
      do {
        let profile = try TargetMeasurement.measure(url)
        DispatchQueue.main.async {
          self.measuringTarget = false
          self.sharpeningMessage = nil
          self.preferences.sharpening = profile
          self.refresh()
        }
      } catch {
        DispatchQueue.main.async {
          self.measuringTarget = false
          self.sharpeningMessage = error.localizedDescription
        }
      }
    }
  }
  func removeSharpeningProfile() {
    preferences.sharpening = nil
    sharpeningMessage = nil
    refresh()
  }
  /// New projects save as `Session.epscan`; one opened from a file of another name saves back to
  /// that file rather than being joined by a second copy.
  static let projectFile = "Session.epscan"
  private(set) var projectFileName = AppModel.projectFile
  /// 新建工程: the open roll saved, staying in the library, and the window emptied; the next preview,
  /// import or camera picture starts a roll of its own, whose folder is made then, so a new project
  /// left unused leaves no empty roll behind.
  /// 新建工程 from the library or the menu: the window emptied (`newProject`), and from the library
  /// on to ① to preview or shoot the new roll.
  func startNewProject() {
    guard !isWorking else { return }
    newProject()
    projectStarted = true
    if page == .library { page = .capture }
  }
  /// 新建工程 from the library or the menu asks first, in a sheet, which film the roll is, negative
  /// or slide, and its format (as last chosen), so ① previews and copies it as that film and ② and
  /// ③ convert it so from the first picture.
  @Published var askingNewProject = false
  func askNewProject() {
    guard !isWorking else { return }
    askingNewProject = true
  }
  /// The sheet's 开始: the new project begun (`startNewProject`), then its film, kind and format
  /// set, after the open roll is saved as it was.
  func beginNewProject(profile p: FilmProfile, filmName name: String? = nil, reversal: Bool, format f: FilmFormat, edges: PictureEdges = .auto) {
    askingNewProject = false
    guard !isWorking else { return }
    startNewProject()
    // The film's own name, kept with the roll, where it converts as another preset (the generic one).
    filmName = FilmCalibration.film(name ?? p.name)
    profile = p
    useCalibration = true
    (chartSlopes, chartColour) = (false, false)
    preferences.scanReversal = reversal
    startsAsSlides = reversal
    // A black and white film from the shelf: its roll read as one layer from its first picture.
    startsAsMonochrome = !reversal && monochromeFilm
    format = f
    filmEdges = edges
    status = "新建工程：\(filmName) · \(reversal ? "反转片" : "负片") · 画幅 \(f.rawValue)" + (edges == .auto ? "" : " · \(edges.summary)") + "；下一次预览、导入或拍摄存进新的一卷"
  }
  /// What an export's {film} is: a data sheet's own id where the roll is that film, else the roll's
  /// film name made short, as the catalog has its stock (「Fujifilm Velvia 50」 → velvia50), so a
  /// film converted as the generic preset is not named 「generic」, nor one calibrated here by its
  /// preset's id (「ektar100-copy-7e8733」 → ektar100).
  var exportFilmKey: String {
    let film = FilmCalibration.film(filmName)
    if profile.id != "generic", profile.offsets == nil, FilmProfile.builtins.contains(where: { $0.id == profile.id }),
      FilmCatalog.fold(film) == FilmCatalog.fold(FilmCalibration.film(profile.name)) { return profile.id }
    let short = FilmCatalog.stock(named: film)?.stock ?? film
    let key = FilmCatalog.fold(short).filter { $0.isLetter || $0.isNumber }
    return key.isEmpty ? profile.id : key
  }
  /// The name an export of `frame` would take, for the output panel to show.
  func exportName(for frame: FilmFrame?) -> String {
    let stem = ExportNaming.name(preferences.exportNameTemplate, film: exportFilmKey, name: FilmCalibration.film(filmName),
      frame: Self.exportFrameName(frame?.name ?? "01"), roll: sessionURL?.lastPathComponent ?? "",
      date: frame.flatMap { Self.created(Self.exportSource($0, overview: overviewURL?.path ?? "")) } ?? Date())
    return stem + "." + (ExportFormat(rawValue: exportType) ?? .tiff).fileExtension
  }
  /// A frame's name as an export's file name has it: letters, digits, - and _, at most 40.
  static func exportFrameName(_ name: String) -> String {
    String(name.map { ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") ? $0 : "_" }.prefix(40))
  }
  /// The picture an export of `f` comes from: its scan or copy, else the preview.
  static func exportSource(_ f: FilmFrame, overview: String) -> String {
    f.hasFullResolution ? (f.scanPath ?? f.sourcePath ?? "") : overview
  }
  /// When a file was made, for an export's {date}.
  static func created(_ path: String) -> Date? {
    (try? FileManager.default.attributesOfItem(atPath: path))?[.creationDate] as? Date
  }
  /// ②'s film section opened the shelf to change the open roll's film.
  @Published var changingFilm = false
  /// The shelf's 换上 for the open roll: its preset, the film's own name, negative or slide and its
  /// format, one step of ⌘Z where the window groups the edits (each is undone with the others).
  func applyFilm(profile p: FilmProfile, filmName name: String, reversal: Bool, format f: FilmFormat, edges: PictureEdges? = nil) {
    changingFilm = false
    guard !isWorking else {
      status = "正在扫描、翻拍或导出：完成后再从胶片架换胶片"
      return
    }
    // One step of ⌘Z, the edits grouped by the window's event or not: the name alone or the
    // format alone is undone too.
    let grouping = undoManager.map { !$0.groupsByEvent } ?? false
    if grouping { undoManager?.beginUndoGrouping() }
    defer {
      // Named while its group is open: a group closed with none open names nothing (and throws).
      if let undoManager, undoManager.groupingLevel > 0 { undoManager.setActionName("换胶片") }
      if grouping { undoManager?.endUndoGrouping() }
    }
    recordEdit("换胶片", key: "换胶片 \(UUID().uuidString)")
    // What the shelf shows is what the roll takes: a film's data sheet, or a calibration of it,
    // each its own choice there (0.19.3 took this session's calibration for a film picked, so
    // picking the film's data sheet on a calibrated roll changed nothing).
    let film = FilmCalibration.film(name)
    if p.id != profile.id || p != profile { chooseProfile(p) }
    if filmName != film {
      filmName = film
      saveProject()
    }
    // The format first: a preview's frames are found again by it when the kind changes.
    setFormat(f)
    if let edges { setFilmEdges(edges) }
    // A roll with nothing in it yet: its first copy or import comes in as the kind chosen.
    if frames.isEmpty {
      startsAsSlides = reversal
      preferences.scanReversal = reversal
    }
    if reversal != reversalRoll { setReversal(reversal) }
    // Changed to a black and white film, or from one: the roll read as it.
    let blackWhite = !reversal && monochromeFilm
    if frames.isEmpty { startsAsMonochrome = blackWhite }
    if blackWhite != monochromeRoll { setMonochrome(blackWhite) }
    status = "这一卷换成 \(name) · \(reversal ? "反转片" : "负片") · 画幅 \(f.rawValue)" + (filmEdges == .auto ? "" : " · \(filmEdges.summary)")
  }
  /// The roll's film format, from the new-project sheet, ①'s 规格 or ②'s film section: a scan's
  /// frames are found by it, and a copy's size on the film, so the loupe's field and the export's
  /// dpi, follows it (`formatDPI`). Kept with the roll.
  func setFormat(_ f: FilmFormat) {
    guard f != format else { return }
    // An edit of its own: undone, the format goes back (and an edit undone past it keeps it).
    recordEdit("画幅")
    format = f
    refresh()
    saveProject()
  }
  /// Whether the roll's copies take in the film's edge: 不带, each crop is the picture (no edge
  /// looked for, its short side the picture's 24 or 56 mm); 带边字、齿孔, across the film the crop
  /// is the film's 35 or 61.5 mm, the picture found inside the edge; 自动, the edge looked for.
  func setFilmEdges(_ e: PictureEdges) {
    guard e != filmEdges else { return }
    recordEdit("片边")
    filmEdges = e
    refresh()
    updateThumbnails()
    saveProject()
  }
  /// A roll moved to the Trash, its folder whole (its originals, decoded pictures, exports and
  /// project), from where Finder's 放回原处 brings it back. The roll open is closed first, the
  /// window emptied and back on the library.
  func trashRoll(_ folder: URL) throws {
    guard !isWorking else { throw DeskError.message("扫描、翻拍或导出进行时不能删除一卷。") }
    let target = folder.standardizedFileURL
    if sessionURL?.standardizedFileURL == target {
      newProject()
      projectStarted = false
      page = .library
    }
    try FileManager.default.trashItem(at: target, resultingItemURL: nil)
    status = "已把「\(target.lastPathComponent)」移到废纸篓：在废纸篓里右键「放回原处」可以拿回来"
  }
  func newProject() {
    guard !isWorking else { return }
    let had = sessionURL != nil && !frames.isEmpty
    saveProject()
    sessionURL = nil
    // The last roll's last picture is not this one's: its focus check and base cast go with it.
    forgetLastShot()
    rollName = ""
    rollNotes = ""
    quietChecks = []
    rollSource = nil
    singleView = false
    frames = []
    thumbnails = [:]
    exportStamps = [:]
    gradeSnapshots = [:]
    tablePrint = nil
    selectedID = nil
    clearEdits()
    overview = nil
    overviewURL = nil
    overviewBackendID = nil
    overviewInputGamma = 1
    forgetPreviews()
    pendingShift = []
    startsAsSlides = nil
    // A new roll is a negative until said otherwise, whatever the last one was.
    preferences.scanReversal = false
    sourceSummary = ""
    status = (had ? "上一卷已存进库 · " : "") + "新建工程：下一次预览、导入或拍摄存进新的一卷"
    refresh()
  }
  func makeSession() throws -> URL {
    if let sessionURL { return sessionURL }
    projectFileName = Self.projectFile
    let formatter = DateFormatter()
    formatter.dateFormat = "yyyy-MM-dd_HHmmss"
    let root = libraryURL.appendingPathComponent(
      formatter.string(from: Date()) + "_" + UUID().uuidString.prefix(4))
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    sessionURL = root
    return root
  }
  func requestPreview() {
    guard !isWorking else { return }
    // Over a roll with frames, the preview is asked about once it is made (`previewDecision`): added
    // to the roll as its next holder load, a new roll, or let go; until 0.23.6 it was always a new
    // roll, asked about first. A preview not yet kept gives way to the new one.
    pendingPreview = nil
    previewDecision = nil
    cancelRequested = false
    // From the library (⇧⌘P), the preview comes in on ①'s light table.
    if page == .library { page = .capture }
    // The preview shows on the light table as it is read.
    if singleView { singleView = false }
    scanner.previewDPI = preferences.previewDPI
    scanner.preview()
  }
  func receiveOverview(_ cg: CGImage, size: CGSize, dpi: Double) {
    // Over a roll with frames on a holder: shown, and asked about (`addPendingPreview`,
    // `pendingAsNewRoll`, `discardPendingPreview`).
    if canAddPreview {
      saveProject()
      pendingPreview = PendingPreview(
        image: cg, working: overviewWorkingCopy(ImagePipeline.shared.scaled(cg, maxDimension: 2200), backend: scanner.backendID),
        mm: size, dpi: dpi, backend: scanner.backendID, inputGamma: scanner.captureInputGamma)
      previewDecision = .addOrNew
      singleView = false
      showNegative = false
      status = "预览好了：加到这一卷、存成新的一卷，还是不保留？"
      refresh()
      return
    }
    beginRoll(with: cg, size: size, dpi: dpi)
    if sessionURL != nil { previewDecision = .keepNew }
  }
  /// A new roll begun by a preview: its overview, its frames found on it.
  func beginRoll(with cg: CGImage, size: CGSize, dpi: Double) {
    do {
      forgetPreviews()
      sessionURL = nil
      frames = []
      thumbnails = [:]
      tablePrint = nil
      selectedID = nil
      rollName = ""
      rollNotes = ""
      quietChecks = []
      rollSlopeEstimate = nil
      useCalibration = true
      (chartSlopes, chartColour) = (false, false)
      rollFlats = []
      exportStamps = [:]
      gradeSnapshots = [:]
      rollSource = nil
      clearEdits()
      let root = try makeSession()
      // Uncompressed: a 600 dpi preview writes in a tenth of a second, as PNG it takes two.
      let url = root.appendingPathComponent("overview.tif")
      try ImagePipeline.shared.saveTIFF(cg, to: url, dpi: Int(dpi))
      overviewCache.keep(cg, for: url)
      // Frame detection, statistics and the contact view work on at most 2200 px, as when a
      // project is opened; crops of single frames come from the full resolution.
      overview = overviewWorkingCopy(ImagePipeline.shared.scaled(cg, maxDimension: 2200), backend: scanner.backendID)
      overviewURL = url
      physicalMM = size
      overviewDPI = dpi
      overviewBackendID = scanner.backendID
      overviewInputGamma = scanner.captureInputGamma
      previews = shownPreview.map { [$0] } ?? []
      loadedPreview = 0
      singleView = false
      showNegative = false
      sourceSummary = "透扫预览 · \(Int(dpi)) dpi"
      // The frames found come in on the light table, which stays.
      detectFrames()
    } catch { errorText = error.localizedDescription }
  }
  /// Finds the frames on the overview, as negatives or, with `reversal`, slides (the roll's film
  /// unless said: the next preview's choice when there are none yet).
  func detectFrames(reversal: Bool? = nil) {
    guard let overview, !isWorking else { return }
    let reversal = reversal ?? reversalRoll
    // A roll of several previews: only the frames of the one shown are found again.
    let several = previewCount > 1, holderShown = activePreview
    if frames.contains(where: { $0.hasFullResolution && (!several || previewIndex(of: $0) == holderShown) }) {
      let a = NSAlert()
      a.messageText = "重新识别画面？"
      a.informativeText = "当前裁切和逐张调整将被替换，原始文件仍保留在工程文件夹中。"
      a.addButton(withTitle: "重新识别")
      a.addButton(withTitle: "取消")
      guard a.runModal() == .alertFirstButtonReturn else { return }
    }
    rendering = true
    detectingFrames = true
    status = "正在识别画面…"
    let size = physicalMM
    let format = format
    let importedPath = frames.first?.sourcePath
    let inputGamma = overviewInputGamma
    // A black and white negative's film has no orange mask to be found by.
    let monochrome = !reversal && (startsAsMonochrome ?? monochromeFilm)
    renderQueue.async {
      var found = FrameDetector.detect(overview, physicalMM: size, format: format, reversal: reversal, monochrome: monochrome)
      if importedPath == nil, let inputGamma {
        for i in found.indices { found[i].adjustments.inputGamma = inputGamma }
      }
      if reversal { for i in found.indices { found[i].adjustments.setReversal(true) } }
      if monochrome { for i in found.indices { found[i].adjustments.setMonochrome(true) } }
      if let path = importedPath {
        let info = ImagePipeline.shared.info(URL(fileURLWithPath: path))
        for i in found.indices {
          found[i].sourcePath = path
          found[i].scanDPI = Int(info.dpi > 0 ? info.dpi : 2400)
          found[i].sourceBits = info.bits
        }
      }
      DispatchQueue.main.async {
        self.clearEdits()
        if several {
          // The other previews' frames stay; this one's are numbered on from those of the previews
          // before it, and lie between them and those after.
          let onHolder = { (f: FilmFrame) in f.sourcePath == nil }
          let before = self.frames.filter { onHolder($0) && self.previewIndex(of: $0) < holderShown }
          let after = self.frames.filter { !onHolder($0) || self.previewIndex(of: $0) > holderShown }
          var next = (before.compactMap { Int($0.name) }.max() ?? 0) + 1
          for i in found.indices {
            found[i].preview = holderShown == 0 ? nil : holderShown
            if holderShown > 0 {
              found[i].name = String(format: "%02d", next)
              next += 1
            }
          }
          var all = before + found + after
          Self.renumberRepeats(&all)
          self.frames = all
        } else {
          self.frames = found
        }
        self.selectedID = found.first?.id
        self.detectingFrames = false
        self.tool = .select
        self.editRegionLock = nil
        self.fitView()
        self.focusCanvas()
        self.rendering = false
        self.status = found.isEmpty ? "没有识别到画面，可用「画框」手动选择" : "识别到 \(found.count) 张 · 拖动边角可微调"
        self.updateRollBase()
        self.updateRollSlopes()
        self.refresh()
        self.updateThumbnails()
        self.saveProject()
      }
    }
  }
  func select(_ id: UUID) {
    // Its picture made ahead (`prepareAhead`): the window's update for it waits until the picture,
    // put on the canvas in `showPreparedNow`, has gone to the screen.
    if selectedID != id, preparedHolds(for: id) { windowGate.deferThisTurn(upTo: 0.06) }
    // On the light table, the update for the frame waits for its curves' histograms, worked out
    // off the main thread (`tableHistograms`), so that they come with it; nothing to wait for, it
    // goes on as soon as the turn is committed.
    let onTable = selectedID != id && !singleView
    if onTable { windowGate.deferThisTurn(upTo: 0.05) }
    if selectedID != id {
      fitView()
      editRegionLock = nil
    }
    // A frame of a file of its own lies on a page of the contact sheet, read from its file: the
    // holder's picture stays the holder's.
    selectedID = id
    refresh()
    if onTable && !tableHistogramsPending { windowGate.releaseDeferred() }
  }
  func setRect(_ id: UUID, rect: NormalRect) {
    guard let i = frames.firstIndex(where: { $0.id == id }), rect.width > 0.005, rect.height > 0.005
    else { return }
    let old = frames[i].rect
    guard
      abs(old.x - rect.x) + abs(old.y - rect.y) + abs(old.width - rect.width)
        + abs(old.height - rect.height) > 0.000001
    else { return }
    recordEdit("画面范围", key: "画面范围-\(id)")
    if frames[i].scanPath != nil && frames[i].scanRect == nil { frames[i].scanRect = old }
    if frames[i].initialRect == nil { frames[i].initialRect = old }
    frames[i].rect = rect
    status = frames[i].needsRescan ? "范围超出原始扫描 · 需重新扫描，原文件仍保留" : "裁切已更新 · 原始文件未改动"
    updateRollBase()
    refresh()
    saveProject()
    updateThumbnails()
  }
  /// Crops copy shots to their pictures, inside the frame's edges and straightened by them: the
  /// selected one, or with `roll` every one of the roll. Each is checked against the roll's others
  /// (copied at one magnification, its pictures are about one size), so for one frame the four
  /// either side of it are looked at too. One edit, undone together; the files are left as they
  /// are. `done` is told what it did.
  func autoCrop(roll: Bool, done: ((String) -> Void)? = nil) {
    let copies = frames.filter(isSinglePicture)
    let finish = { (said: String) in
      self.status = said
      done?(said)
    }
    guard !isWorking else { return finish("正在处理别的，稍后再自动裁切") }
    let targets: [FilmFrame], looked: [FilmFrame]
    if roll {
      targets = copies
      looked = copies
    } else {
      guard let selected, let i = copies.firstIndex(where: { $0.id == selected.id }) else {
        return finish("自动裁切用于翻拍或单独导入的照片（一个文件一张）")
      }
      targets = [selected]
      looked = Array(copies[max(0, i - 4)...min(copies.count - 1, i + 4)])
    }
    guard !targets.isEmpty else { return finish("这一卷没有翻拍的照片可以自动裁切") }
    status = targets.count > 1 ? "正在找 \(targets.count) 张的画面边…" : "正在找画面的边…"
    let project = sessionURL
    renderQueue.async {
      let pipe = ImagePipeline.shared
      let edges = FrameEdges.agreeing(looked.map { f in (try? self.edgeSource(for: f, maxDimension: 1600)).flatMap { $0 }.flatMap(pipe.frameEdges) })
      var crops = [UUID: PictureCrop]()
      for (f, e) in zip(looked, edges) { crops[f.id] = e.flatMap { pipe.crop($0) } }
      DispatchQueue.main.async {
        guard self.sessionURL == project else { return }
        // Each one a step of its own, however soon after the last.
        self.recordEdit("自动裁切", key: UUID().uuidString)
        var cropped = [FilmFrame](), missed = [String]()
        for f in targets {
          guard let i = self.frames.firstIndex(where: { $0.id == f.id }) else { continue }
          guard let crop = crops[f.id] else {
            missed.append(self.frames[i].name)
            continue
          }
          // The crop, the frame's extent left as it is: the picture inside the edges found, as the
          // extent cut to them and turned showed it before 0.26.20; its region follows it.
          let frame = self.frames[i], degrees = crop.angle ?? 0
          guard let toAspect = self.frameAspect(frame), let fromAspect = self.aspect(of: crop.rect, in: frame) else {
            missed.append(frame.name)
            continue
          }
          let box = Self.movedComposition(nil, degrees: degrees, from: crop.rect, fromAspect: fromAspect, to: frame.rect, toAspect: toAspect)
          self.frames[i].adjustments.angle = crop.angle
          self.frames[i].adjustments.composition = Self.storedComposition(box, degrees: degrees, aspect: toAspect)
          self.frames[i].adjustments.regionFollowsCrop = true
          cropped.append(self.frames[i])
        }
        if !cropped.isEmpty {
          self.refresh()
          self.saveProject()
          self.updateThumbnails()
          self.cropChanged(selectedOnly: false)
        }
        let not = missed.isEmpty ? "" : "第 " + missed.joined(separator: "、") + " 张没找到片框的边"
        if cropped.isEmpty {
          finish(not + " · 可用「裁切」手动裁切")
        } else if targets.count == 1, let f = cropped.first {
          let turn = f.adjustments.angle.map { String(format: "拉直 %+.2f°", $0) } ?? "画面是正的"
          finish("已自动裁切 · \(turn) · ⌘Z 撤销 · 原文件未改动")
        } else {
          finish("已自动裁切 \(cropped.count) 张" + (not.isEmpty ? "" : " · " + not) + " · ⌘Z 撤销 · 原文件未改动")
        }
      }
    }
  }
  /// The name a new frame takes: one past the highest number in the roll (or its count, if
  /// higher), so a frame added after some were deleted never takes the name of one still there.
  var nextFrameName: String { Self.frameName(after: frames) }
  static func frameName(after frames: [FilmFrame]) -> String {
    String(format: "%02d", max(frames.compactMap { Int($0.name) }.max() ?? 0, frames.count) + 1)
  }
  /// Gives each frame whose name an earlier frame of the roll already has the next free number, in
  /// the roll's order: what was renamed, from and to.
  @discardableResult static func renumberRepeats(_ frames: inout [FilmFrame]) -> [(from: String, to: String)] {
    var seen = Set<String>(), renamed = [(from: String, to: String)]()
    for i in frames.indices {
      guard seen.contains(frames[i].name) else { seen.insert(frames[i].name); continue }
      let to = frameName(after: frames)
      renamed.append((frames[i].name, to))
      frames[i].name = to
      seen.insert(to)
    }
    return renamed
  }
  func addFrame(_ rect: NormalRect) {
    guard rect.width > 0.008, rect.height > 0.008 else { return }
    recordEdit("添加画面")
    var f = FilmFrame(name: nextFrameName, rect: rect, format: format.rawValue)
    if let selected, let path = selected.sourcePath {
      f.sourcePath = path
      f.scanDPI = selected.scanDPI
      f.sourceBits = selected.sourceBits
    } else if activePreview > 0 {
      // Drawn on the preview shown, of a roll of several.
      f.preview = activePreview
    }
    frames.append(f)
    selectedID = f.id
    tool = .select
    updateRollBase()
    updateRollSlopes()
    refresh()
    updateThumbnails()
    saveProject()
  }
  /// The delete key: while points are being picked it takes back the last one, and never removes
  /// the frame they are picked on.
  func deletePressed() {
    switch tool {
    case .region: setAnalysisRegion(nil)
    case .it8: undoIT8Mark()
    case .heal: if let id = healSelected { deleteHeal(id) }
    case .calibrate:
      if calibrationPoints.isEmpty, resumableCalibration != nil { resumeCalibration() }
      guard !calibrationPoints.isEmpty else { return }
      calibrationPoints.removeLast()
      status = "已撤回一个中性点 · 还有 \(calibrationPoints.count) 个"
    default: removeSelected()
    }
  }
  func removeSelected() {
    if multiSelected { return remove(selectionIDs) }
    guard let id = selectedID else { return }
    remove(id)
  }
  /// Takes several frames out of the roll as one edit; the frame after the first of them is shown.
  func remove(_ ids: Set<UUID>) {
    guard !isWorking, let first = frames.firstIndex(where: { ids.contains($0.id) }) else { return }
    let count = frames.filter { ids.contains($0.id) }.count
    recordEdit("删除 \(count) 张画面")
    for id in ids { thumbnails[id] = nil }
    let gone = Set(frames.filter { ids.contains($0.id) }.compactMap(\.sourcePath))
    frames.removeAll { ids.contains($0.id) }
    picturesGone(gone)
    alsoSelected = []
    if Self.numberedInOrder(frames) { Self.renumber(&frames) }
    if let shown = selectedID, ids.contains(shown) { selectedID = frames.isEmpty ? nil : frames[min(first, frames.count - 1)].id }
    status = "已删除 \(count) 张画面 · ⌘Z 撤销"
    pruneTiles()
    updateRollBase()
    updateRollSlopes()
    refresh()
    saveProject()
  }
  /// Takes a frame out of the roll, an edit ⌘Z undoes; its files stay in the roll's folder. Taken
  /// while selected, the one after it is selected in its place, or for the last the one before.
  func remove(_ id: UUID) {
    guard let i = frames.firstIndex(where: { $0.id == id }), !isWorking else { return }
    recordEdit("删除画面")
    thumbnails[id] = nil
    let gone = frames[i].sourcePath
    frames.remove(at: i)
    picturesGone(Set(gone.map { [$0] } ?? []))
    // Pictures a file each are numbered again from 01, in their order; a scan's frames keep the
    // numbers of their places in the holder.
    if Self.numberedInOrder(frames) { Self.renumber(&frames) }
    if selectedID == id { selectedID = frames.isEmpty ? nil : frames[min(i, frames.count - 1)].id }
    pruneTiles()
    updateRollBase()
    updateRollSlopes()
    refresh()
    saveProject()
  }
  /// After frames of pictures a file each are deleted (`paths`, their files): a picture no frame
  /// shows any more is not shown either. The last shot's focus check and base cast go with it; the
  /// roll's overview, its first picture (a camera's, an import's), becomes the next picture's, or
  /// none is shown with none left. Until 0.23.7, every picture deleted, the first stayed on the
  /// table and in 上一张, raw from the sensor and green. The files stay, and ⌘Z brings the frames back.
  func picturesGone(_ paths: Set<String>) {
    guard !paths.isEmpty else { return }
    let shown = Set(frames.compactMap(\.sourcePath))
    if let shot = lastCapture?.path, paths.contains(shot), !shown.contains(shot) { forgetLastShot() }
    guard let url = overviewURL, paths.contains(url.path), !shown.contains(url.path) else { return }
    if let next = frames.first(where: { $0.sourcePath != nil }), let path = next.sourcePath {
      overviewURL = URL(fileURLWithPath: path)
      overview = try? ImagePipeline.shared.load(URL(fileURLWithPath: path), maxDimension: 2200)
    } else {
      // Kept as the project's overview to save it by; not shown, and the next picture taken or
      // imported is the roll's first (`CameraIngest`).
      overview = nil
      displayed = nil
    }
    tablePrint = nil
  }
  /// Whether a roll's frames are numbered in their order: pictures a file each (a camera's, an
  /// import's). A scan's frames are numbered by their places in the holder.
  static func numberedInOrder(_ frames: [FilmFrame]) -> Bool { !frames.isEmpty && frames.allSatisfy { $0.sourcePath != nil } }
  /// The roll's frames numbered 01, 02, … in their order; the names that changed, from and to.
  @discardableResult static func renumber(_ frames: inout [FilmFrame]) -> [(from: String, to: String)] {
    var changed = [(from: String, to: String)]()
    for i in frames.indices {
      let name = String(format: "%02d", i + 1)
      if frames[i].name != name { changed.append((frames[i].name, name)); frames[i].name = name }
    }
    return changed
  }
  /// Frame `id` moved to where frame `target` is (the frames between step aside), as one edit; the
  /// roll numbered again from 01 in its new order.
  func moveFrame(_ id: UUID, to target: UUID) {
    guard id != target, !isWorking, let from = frames.firstIndex(where: { $0.id == id }),
      let to = frames.firstIndex(where: { $0.id == target })
    else { return }
    recordEdit("调整顺序", key: UUID().uuidString)
    let moving = frames.remove(at: from)
    frames.insert(moving, at: to)
    let renumbered = Self.numberedInOrder(frames)
    if renumbered { Self.renumber(&frames) }
    status = renumbered ? "已移到第 \(frames[to].name) 张的位置，整卷从 01 重新编号" : "第 \(moving.name) 张已移到这里"
    updateRollBase()
    refresh()
    saveProject()
  }
  func setEnabled(_ id: UUID, enabled: Bool) {
    guard !isWorking, let i = frames.firstIndex(where: { $0.id == id }),
      frames[i].enabled != enabled
    else { return }
    recordEdit(enabled ? "勾选" : "取消勾选", key: "勾选-\(id)")
    frames[i].enabled = enabled
    saveProject()
    focusCanvas()
  }
  /// Stars (0 clears), a flag (1 picked, −1 rejected, 0 clears; the same again takes it off) or a
  /// colour label (the same again takes it off) for the frames chosen, or the one shown; one edit,
  /// as Lightroom's keys 0–5, P, X and 6–9 set them.
  func setRating(_ stars: Int) { mark("星级") { $0.rating = stars == 0 ? nil : min(5, max(1, stars)) } }
  func setFlag(_ flag: Int) {
    let same = (selection.first?.flag ?? 0) == flag
    mark(flag == 1 ? "留用" : flag == -1 ? "不要" : "取消旗标") { $0.flag = flag == 0 || same ? nil : flag }
  }
  func setLabel(_ label: FrameLabel?) {
    let same = label != nil && selection.first?.label == label?.rawValue
    mark("颜色标签") { $0.label = same ? nil : label?.rawValue }
  }
  private func mark(_ name: String, _ change: (inout FilmFrame) -> Void) {
    let ids = Set(selection.map(\.id))
    guard !isWorking, !ids.isEmpty else { return }
    // Pressed again quickly on the same frames, one step (3 then 4 stars); on other frames, as when
    // culling with P, →, P, a step of their own.
    recordEdit(name, key: name + ids.map(\.uuidString).sorted().joined())
    for i in frames.indices where ids.contains(frames[i].id) { change(&frames[i]) }
    let f = frames.first { ids.contains($0.id) }
    status = (ids.count > 1 ? "所选的 \(ids.count) 张：" : "第 \(f?.name ?? "") 张：") + (f.map(Self.markWords) ?? "")
    saveProject()
  }
  /// Marks set outright on `ids`, as the assistant's set_marks asks, one edit a call: `stars` 0 and `flag`
  /// 0 take theirs off (1 picked, −1 rejected), `label` −1 takes it off; nil leaves that mark.
  func setMarks(_ ids: Set<UUID>, stars: Int? = nil, flag: Int? = nil, label: Int? = nil) {
    guard !isWorking, !ids.isEmpty, stars != nil || flag != nil || label != nil else { return }
    // Each call its own step, not run together with the one just before as a slider's are.
    recordEdit("星级、旗标和标签", key: "星级、旗标和标签-\(UUID())")
    for i in frames.indices where ids.contains(frames[i].id) {
      if let stars { frames[i].rating = stars == 0 ? nil : min(5, max(1, stars)) }
      if let flag { frames[i].flag = flag == 0 ? nil : flag > 0 ? 1 : -1 }
      if let label { frames[i].label = FrameLabel(rawValue: label)?.rawValue }
    }
    let f = frames.first { ids.contains($0.id) }
    status = (ids.count > 1 ? "\(ids.count) 张：" : "第 \(f?.name ?? "") 张：") + (f.map(Self.markWords) ?? "")
    saveProject()
  }
  /// Lightroom's 按旗标 / 按星级 / 按颜色标签选择: the frames a choice by their marks takes.
  enum MarkChoice: Hashable {
    case picked, unflagged, rejected, stars(Int), label(FrameLabel)
    func takes(_ f: FilmFrame) -> Bool {
      switch self {
      case .picked: return f.flag == 1
      case .unflagged: return f.flag == nil
      case .rejected: return f.flag == -1
      case .stars(let n): return (f.rating ?? 0) >= n
      case .label(let l): return f.label == l.rawValue
      }
    }
    var name: String {
      switch self {
      case .picked: return "留用的"
      case .unflagged: return "没有旗标的"
      case .rejected: return "不要的"
      case .stars(let n): return String(repeating: "★", count: n) + (n < 5 ? " 及以上的" : "的")
      case .label(let l): return l.name + "色标签的"
      }
    }
    /// As the menus list them: the flags, the stars, the labels.
    static let groups: [[MarkChoice]] = [[.picked, .unflagged, .rejected], (1...5).map { .stars($0) }, FrameLabel.allCases.map { .label($0) }]
  }
  /// The frames `choice` takes chosen together: the frame shown stays shown when it is one of them,
  /// else the first of them is; with none, the selection stays and the status line says so.
  func selectMarked(_ choice: MarkChoice) {
    let found = frames.filter(choice.takes)
    guard let first = found.first else {
      status = "这一卷没有\(choice.name)画面"
      return
    }
    choose(found, showing: found.contains { $0.id == selectedID } ? selectedID ?? first.id : first.id)
    status = "选中了\(choice.name) \(found.count) 张" + (found.count > 1 ? " · ⌘E 导出所选的" : "")
  }
  /// Every frame of the roll chosen, the frame shown kept: ⌘A, as Lightroom's 全选.
  func selectAllFrames() {
    guard let shown = selectedID ?? frames.first?.id else { return }
    choose(frames, showing: shown)
    status = "选中了全部 \(frames.count) 张"
  }
  /// Back to the frame shown alone: ⌘D, as Lightroom's 全不选.
  func selectOnlyShown() {
    if !alsoSelected.isEmpty { alsoSelected = [] }
  }
  private func choose(_ these: [FilmFrame], showing shown: UUID) {
    // Selecting another frame lets go of those chosen with the last, so they are chosen after it.
    if shown != selectedID { select(shown) }
    alsoSelected = Set(these.map(\.id)).subtracting([shown])
  }
  /// A frame's marks in words: stars, flag, label.
  static func markWords(_ f: FilmFrame) -> String {
    let parts = [f.rating.map { String(repeating: "★", count: $0) }, f.flag.map { $0 > 0 ? "留用" : "不要" },
      f.label.flatMap(FrameLabel.init(rawValue:)).map { $0.name + "色标签" }].compactMap { $0 }
    return parts.isEmpty ? "没有星级、旗标和标签" : parts.joined(separator: " · ")
  }
  func setAllEnabled(_ enabled: Bool) {
    guard !isWorking, !frames.isEmpty else { return }
    recordEdit(enabled ? "全部勾选" : "全部不勾选")
    for i in frames.indices { frames[i].enabled = enabled }
    saveProject()
    focusCanvas()
    status = enabled ? "已勾选全部 \(frames.count) 张 · 用于扫描 / 导出" : "已取消全部勾选 · 当前照片仍保留"
  }
  /// `name` is the edit as the Edit menu shows it; steps of one control are undone together, unless
  /// `separate` (an assistant's calls, each one step however quickly they come).
  func change(_ name: String = "调整", separate: Bool = false, syncing: Bool = true, _ mutation: (inout Adjustments) -> Void) {
    guard let i = selectedIndex else { return }
    let before = frames[i].adjustments
    // Before anything is set, so the window's gate knows this step for one of a drag's.
    changedAt = (changedAt.last, CACurrentMediaTime())
    if separate { lastEdit = nil }
    let key = "\(name)-\(frames[i].id)"
    if let lastEdit, lastEdit.key == key, Date().timeIntervalSince(lastEdit.at) < 1 { cancelPictureFade() }
    recordEdit(name, key: key)
    // The roll's measured base belongs to the film, so even a reset keeps it.
    let rollBase = frames[i].adjustments.rollBase, rollSlopes = frames[i].adjustments.rollSlopes
    let picked = frames[i].adjustments.rollBasePicked
    mutation(&frames[i].adjustments)
    frames[i].adjustments.rollBase = rollBase
    frames[i].adjustments.rollSlopes = rollSlopes
    frames[i].adjustments.rollBasePicked = picked
    if syncing, autoSync, multiSelected, page == .convert { syncChosen(from: i, before: before) }
    refresh()
    // A drag's steps saved once it stops: a copy roll's project is near a megabyte, some 17 ms a save.
    if adjustingContinuously { saveProjectAfterDrag() } else { saveProject() }
  }
  /// Lightroom's 自动同步: with several frames chosen, what an edit of the frame shown changes goes
  /// to the others chosen too, setting for setting, as it now is on the frame shown (not by how far
  /// it moved); the rest of theirs stays. On for the session, off when the app opens.
  @Published var autoSync = false
  /// Settings auto sync leaves each frame's own, as 同步 and 粘贴 do: the roll's measured base, how
  /// the frame faces, where its de-masking reads and its leak repair.
  static let ownSettings: Set<String> = ["rollBase", "rollSlopes", "rollBasePicked", "rollBaseFrom", "rotation", "angle", "composition",
    "flipHorizontal", "analysisRegion", "leakFix"]
  /// Readings of a picture, which mean the same on another only through the same flat field and unmixing.
  static let pictureReadings: Set<String> = ["base", "basePicked", "neutralSample", "neutralPicked"]
  /// The settings the edit of frame `i` changed, from `before`, given to the other frames chosen.
  /// Compared by their saved names, so a setting a newer version adds is synced as well.
  private func syncChosen(from i: Int, before: Adjustments) {
    let after = frames[i].adjustments
    guard after != before, let was = Self.fields(before), let now = Self.fields(after) else { return }
    func same(_ a: Any?, _ b: Any?) -> Bool {
      switch (a, b) {
      case (nil, nil): return true
      case let (x?, y?): return (x as? NSObject)?.isEqual(y) ?? false
      default: return false
      }
    }
    let changed = Set(was.keys).union(now.keys).filter { !Self.ownSettings.contains($0) && !same(was[$0], now[$0]) }
    guard !changed.isEmpty else { return }
    let shown = frames[i]
    for j in frames.indices where j != i && selectionIDs.contains(frames[j].id) {
      let keys = frames[j].flatID == shown.flatID && frames[j].crosstalk == shown.crosstalk ? changed : changed.subtracting(Self.pictureReadings)
      guard !keys.isEmpty, var theirs = Self.fields(frames[j].adjustments) else { continue }
      for k in keys { theirs[k] = now[k] }
      if var synced = Self.adjustments(theirs) {
        // A neutral found in this frame's picture is its own: the other looks in its own.
        if synced.autoNeutral != frames[j].adjustments.autoNeutral, synced.autoNeutral?.reading != nil { synced.autoNeutral = .pending }
        if synced != frames[j].adjustments { frames[j].adjustments = synced }
      }
    }
    // Their thumbnails once a drag stops: made on the render queue, they would hold up the picture's.
    syncedThumbnails?.cancel()
    if adjustingContinuously {
      let later = DispatchWorkItem { [weak self] in self?.updateThumbnails() }
      syncedThumbnails = later
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: later)
    } else {
      updateThumbnails()
    }
  }
  private var syncedThumbnails: DispatchWorkItem?
  /// A frame's settings by their saved names, and back.
  static func fields(_ a: Adjustments) -> [String: Any]? {
    (try? JSONEncoder().encode(a)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
  }
  static func adjustments(_ fields: [String: Any]) -> Adjustments? {
    (try? JSONSerialization.data(withJSONObject: fields)).flatMap { try? JSONDecoder().decode(Adjustments.self, from: $0) }
  }
  /// The save a slider's drag waits for: 0.4 s after its last step, unless something saves first.
  private var pendingSave: DispatchWorkItem?
  private func saveProjectAfterDrag() {
    pendingSave?.cancel()
    let save = DispatchWorkItem { [weak self] in self?.saveProject() }
    pendingSave = save
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: save)
  }
  /// The tone and colour settings back to their defaults. How the file is encoded, which way the
  /// frame faces and the roll's own estimates are not settings, so they stay.
  /// The inspector's sections that a ⟲ in their title sets back on their own, as Capture One's
  /// tools do: the rest of the frame left as it is.
  enum AdjustmentPart: String, CaseIterable { case balance = "白平衡", tone = "影调", levels = "色阶", colour = "色彩", mixer = "混色器", grading = "色彩分级" }
  /// `a` with `part` as a new frame has it: a slide keeps its own colour (auto white balance off),
  /// a copy shot its colour noise reduction; everything else, the roll's switches among it, as it is.
  static func reset(_ part: AdjustmentPart, of a: Adjustments, copyShot: Bool) -> Adjustments {
    var r = a, fresh = Adjustments.newFrame
    if a.isSlide { fresh.setReversal(true) }
    if a.isMonochrome { fresh.setMonochrome(true) }
    switch part {
    case .balance:
      (r.autoWhiteBalance, r.bareAsShot) = (fresh.autoWhiteBalance, nil)
      (r.warmth, r.tint, r.shadowWarmth, r.shadowTint) = (fresh.warmth, fresh.tint, nil, nil)
      (r.neutralSample, r.neutralPicked) = (nil, nil)
      // 自动 as a new frame's: the gray pixels', found again.
      r.autoNeutral = .pending
    case .tone:
      (r.exposure, r.contrast, r.highlights, r.pressHighlights, r.shadows) = (fresh.exposure, fresh.contrast, nil, nil, nil)
      (r.whites, r.blacks) = (nil, nil)
    case .levels:
      (r.autoLevels, r.levels, r.ends, r.printLevels) = (fresh.autoLevels, nil, 2, nil)
    case .colour:
      (r.saturation, r.softEnds, r.colourNoise) = (fresh.saturation, nil, copyShot ? 1 : nil)
      (r.texture, r.clarity, r.dehaze, r.vibrance) = (nil, nil, nil, nil)
    case .mixer:
      r.mixer = nil
    case .grading:
      r.grading = nil
    }
    return r
  }
  /// The selected frame's `part` differs from a new frame's: its ⟲ shows.
  func isChanged(_ part: AdjustmentPart) -> Bool {
    guard let f = selected else { return false }
    return Self.reset(part, of: f.adjustments, copyShot: f.sensorRead == true) != f.adjustments
  }
  /// One section of the selected frame back as a new frame has it; ⌘Z brings it back.
  func reset(_ part: AdjustmentPart) {
    guard let f = selected, isChanged(part) else { return }
    let copyShot = f.sensorRead == true
    change("恢复" + part.rawValue, separate: true) { $0 = Self.reset(part, of: $0, copyShot: copyShot) }
    status = "「\(part.rawValue)」已恢复默认 · ⌘Z 撤销"
  }
  /// 重置: the frame's settings of `scope` as a new picture's (the window's key: its step's alone).
  func resetAdjustments(_ scope: SettingsScope = .all) {
    // The faders move back to their defaults, as the picture fades to it.
    withAnimation(Liquid.settle) { resettingAdjustments(scope) }
    fadeInNextPicture()
  }
  private func resettingAdjustments(_ scope: SettingsScope) {
    let reset = { (a: inout Adjustments) in
      var fresh = a
      Self.resetAll(&fresh)
      a.take(scope, from: fresh)
    }
    let what = scope == .grading ? "调色" : scope == .demasking ? "去色罩" : "调整"
    if multiSelected { return changeSelection("重置所选的 \(selection.count) 张的" + what, reset) }
    change("重置" + what, reset)
  }
  /// The settings the window's 重置, 同步 and 粘贴 act on: the step's own.
  var stepScope: SettingsScope {
    guard page == .convert else { return .all }
    return convertStep == .grade ? .grading : .demasking
  }
  /// What a scope's settings are called, as the keys say them.
  static func scopeName(_ scope: SettingsScope) -> String {
    switch scope {
    case .all: return "调整"
    case .grading: return "调色"
    case .demasking: return "去色罩"
    }
  }
  /// The same change to every frame chosen, as one edit; the roll's measured base kept, as `change`
  /// keeps it.
  func changeSelection(_ name: String, _ mutation: (inout Adjustments) -> Void) {
    let ids = selectionIDs
    guard !ids.isEmpty else { return }
    recordEdit(name)
    for i in frames.indices where ids.contains(frames[i].id) {
      let a = frames[i].adjustments
      mutation(&frames[i].adjustments)
      (frames[i].adjustments.rollBase, frames[i].adjustments.rollSlopes, frames[i].adjustments.rollBasePicked) = (a.rollBase, a.rollSlopes, a.rollBasePicked)
    }
    status = name + " · ⌘Z 撤销"
    refresh()
    updateThumbnails()
    saveProject()
  }
  /// How a frame saved before 0.23.15 has its ends found (`Adjustments.ends`): as now (2) where
  /// its tones were left as they came, as before (1) where any was set by hand on how it looked
  /// then: its exposure, highlights, shadows, whites or blacks, 色阶's automatic ends or levels,
  /// or curves. So it keeps how it looks (levels set in 0.23.14 on the old ends, on the new ones
  /// cut half a frame to white).
  static func endsForSaved(_ a: Adjustments) -> Int {
    let touched = a.exposure != 0 || a.whites != nil || a.blacks != nil || a.pressHighlights != nil || a.highlights != nil
      || a.shadows != nil || !a.autoLevels || a.levels?.normalized != nil || (a.curves.map { !$0.isIdentity } ?? false)
    return touched ? 1 : 2
  }
  /// A frame's settings back to a new frame's: what the picture is, how it faces, and the roll's
  /// own switches kept.
  static func resetAll(_ a: inout Adjustments) {
    let kept = a
    a = Adjustments.newFrame
    a.inputGamma = kept.inputGamma
    a.inputIsNegative = kept.inputIsNegative
    // Which film it is, not a setting: a slide comes back a slide, its own colour kept.
    if kept.isSlide { a.setReversal(true) }
    if kept.isMonochrome { a.setMonochrome(true) }
    a.rotation = kept.rotation
    a.flipHorizontal = kept.flipHorizontal
    a.angle = kept.angle
    // Part of the picture, as the crop is: reset on its own (跟随画面).
    (a.analysisRegion, a.regionFollowsCrop) = (kept.analysisRegion, kept.regionFollowsCrop)
    // How the picture was read, not a setting: a copy shot keeps its colour noise reduction.
    a.colourNoise = kept.colourNoise
    // The roll's print is the roll's, not this frame's.
    (a.sharedBalance, a.sharedLevels, a.rollPrint) = (kept.sharedBalance, kept.sharedLevels, kept.rollPrint)
    // A repair of this picture, done in 去漏光 and taken out there.
    a.leakFix = kept.leakFix
  }

  // MARK: Undo

  /// The window's: edits to the frames and the film preset are undone from the Edit menu.
  weak var undoManager: UndoManager?
  private struct EditState {
    var frames: [FilmFrame], selectedID: UUID?, profile: FilmProfile, filmName: String, useCalibration: Bool, rollFlats: [FlatProfile]
    var format: FilmFormat, startsAsSlides: Bool?, filmEdges: PictureEdges
    var chartSlopes = false, chartColour = false
  }
  private var lastEdit: (key: String, at: Date)?
  private var editState: EditState { EditState(
    frames: frames, selectedID: selectedID, profile: profile, filmName: filmName, useCalibration: useCalibration,
    rollFlats: rollFlats, format: format, startsAsSlides: startsAsSlides, filmEdges: filmEdges, chartSlopes: chartSlopes, chartColour: chartColour)
  }
  /// Called before an edit. Repeats of one control within a second, a fader being dragged, are one step.
  func recordEdit(_ name: String, key: String? = nil, filmName shown: String? = nil) {
    guard let undoManager, !undoManager.isUndoing, !undoManager.isRedoing else { return }
    let key = key ?? name, now = Date()
    defer { lastEdit = (key, now) }
    if let lastEdit, lastEdit.key == key, now.timeIntervalSince(lastEdit.at) < 1, undoManager.canUndo { return }
    // Without event grouping (tests, the command line) each edit is a group of its own.
    let grouping = !undoManager.groupsByEvent
    if grouping { undoManager.beginUndoGrouping() }
    var state = editState
    if let shown { state.filmName = shown }
    undoManager.registerUndo(withTarget: self) { $0.restore(state, name: name) }
    undoManager.setActionName(name)
    if grouping { undoManager.endUndoGrouping() }
  }
  private func restore(_ state: EditState, name: String) {
    let undoing = undoManager?.isUndoing == true
    let current = editState
    undoManager?.registerUndo(withTarget: self) { $0.restore(current, name: name) }
    undoManager?.setActionName(name)
    lastEdit = nil
    fadeInNextPicture()
    // What the user edits comes back. Scans, and the film base and slopes the app measures, stay
    // as they are now; a removed frame comes back, an added one goes.
    frames = state.frames.map { old in
      guard var f = frames.first(where: { $0.id == old.id }) else { return old }
      // A base picked for the roll is the user's own, so it goes back with the edits.
      let picked = f.adjustments.rollBasePicked == true || old.adjustments.rollBasePicked == true
      // How its pixels are read goes back too; the base the app measured is read again with it.
      let measured = f.adjustments.rollBase.map { Crosstalk.moved($0, from: f.crosstalk, to: old.crosstalk) }
      let rollBase = picked ? old.adjustments.rollBase : measured ?? old.adjustments.rollBase
      let rollSlopes = f.adjustments.rollSlopes ?? old.adjustments.rollSlopes
      (f.name, f.rect, f.initialRect, f.enabled, f.format) = (old.name, old.rect, old.initialRect, old.enabled, old.format)
      (f.rating, f.flag, f.label) = (old.rating, old.flag, old.label)
      if let read = f.edgeBase?.base { f.edgeBase?.base = Crosstalk.moved(read, from: f.crosstalk, to: old.crosstalk) }
      // Read through another flat field, the edges are looked at again.
      if f.flatField != old.flatField { f.edgeBase = nil }
      f.crosstalk = old.crosstalk
      f.flatField = old.flatField
      f.flatID = old.flatID
      f.dust = old.dust
      f.heals = old.heals
      f.adjustments = old.adjustments
      (f.adjustments.rollBase, f.adjustments.rollSlopes) = (rollBase, rollSlopes)
      return f
    }
    selectedID = state.selectedID.flatMap { id in frames.contains { $0.id == id } ? id : nil } ?? frames.first?.id
    (chartSlopes, chartColour) = (state.chartSlopes, state.chartColour)
    (profile, filmName, useCalibration, rollFlats) = (state.profile, state.filmName, state.useCalibration, state.rollFlats)
    (format, startsAsSlides, filmEdges) = (state.format, state.startsAsSlides, state.filmEdges)
    editRegionLock = nil
    status = (undoing ? "已撤销：" : "已重做：") + name
    updateRollBase()
    updateRollSlopes()
    refresh()
    updateThumbnails()
    saveProject()
    measureEdgeBases()
  }
  /// A new preview, frame list or scan: earlier edits no longer apply to what is there.
  func clearEdits() {
    undoManager?.removeAllActions(withTarget: self)
    lastEdit = nil
  }
  /// Measures the film base between the frames on the current overview and shares it with
  /// them. Only for overviews whose values match the frames' scans: this app's 48-bit
  /// previews, or an imported strip the frames are cut from. Other frames keep theirs.
  /// A base picked once and shared with the roll stays as it is, and reaches the frames of its
  /// roll that came after it.
  func updateRollBase() {
    // Each preview's frames, by that preview: a roll of several holder loads has one each.
    for k in 0..<max(1, previewCount) {
      guard let picture = workingCopy(k), let p = preview(k) else { continue }
      // A picture with the copy light's crosstalk taken out no longer reads as the overview does.
      let onOverview = frames.indices.filter {
        frames[$0].adjustments.rollBasePicked != true && frames[$0].crosstalk == nil
          && (frames[$0].sourcePath == nil ? previewIndex(of: frames[$0]) == k && p.backend == "epson2-linear-v1"
            : k == 0 && frames[$0].sourcePath == overviewURL?.path)
      }
      if !onOverview.isEmpty {
        let base = ImagePipeline.shared.rollBase(picture, frames: onOverview.map { frames[$0] })
        for i in onOverview { frames[i].adjustments.rollBase = base }
      }
    }
    // Pictures a file each, as a camera takes them: the unexposed film at their own edges, or where
    // a picture's edges show none, that of the nearest one in the roll whose do (shot under the
    // light as it was set then). A base picked for the roll, below, comes first.
    for i in frames.indices where frames[i].adjustments.rollBasePicked != true {
      if let from = edgeBaseSource(i), let edge = frames[from].edgeBase?.base {
        frames[i].adjustments.rollBase = base(edge, readOn: frames[from], as: frames[i])
      } else if isSinglePicture(frames[i]), frames[i].edgeBase != nil {
        // Its edges looked at, and neither they nor its roll's give one any more (the crosstalk
        // taken out, say): none, not the last it had, which still read as measured (until 0.22.6).
        frames[i].adjustments.rollBase = nil
      }
    }
    // Shared only with the frames on the same flat field: another flat is another setup.
    for group in Self.rollGroups(frames, poolPictures: true) {
      for flat in Set(group.map { $0.flatID ?? "" }) {
        let alike = group.filter { ($0.flatID ?? "") == flat }
        guard let picked = alike.first(where: { $0.adjustments.rollBasePicked == true }), let shared = picked.adjustments.rollBase else { continue }
        // As read where it was picked, at that picture's exposure.
        let source = frames.first { $0.id == picked.adjustments.rollBaseFrom }
        let reference = source?.adjustments.base ?? shared, readOn = source ?? picked
        let ids = Set(alike.map(\.id))
        for i in frames.indices where ids.contains(frames[i].id) && frames[i].adjustments.rollBasePicked != true {
          frames[i].adjustments.rollBase = base(reference, readOn: readOn, as: frames[i])
          frames[i].adjustments.rollBasePicked = true
          frames[i].adjustments.rollBaseFrom = picked.adjustments.rollBaseFrom
        }
      }
    }
  }
  /// A linear copy's exposure (EXIF shutter × ISO / f-number², from its camera file); nil for a
  /// scan, an encoded file, or one whose exposure is not known.
  func linearExposure(_ f: FilmFrame) -> Double? {
    guard f.sensorRead == true, abs(f.adjustments.inputGamma - 1) < 1e-6, let path = f.sourcePath else { return nil }
    return copyExposure(PhotoInfo.file(for: f)?.path ?? path)
  }
  /// `base`, read on `from`, as it reads on `to`: a linear copy's every reading goes with its
  /// exposure, so a stop more on `to` reads its unexposed film twice as bright. Until 0.22.6 a base
  /// borrowed from another picture or shared from one was taken as read, and a picture shot a stop
  /// apart was 0.3 D off on every channel: a red or blue cast a calibrated preset could not take out.
  /// Either exposure unknown, as read.
  func base(_ base: RGB, readOn from: FilmFrame, as to: FilmFrame) -> RGB {
    guard from.id != to.id, let e0 = linearExposure(from), let e1 = linearExposure(to), e0 > 0, e1 > 0 else { return base }
    let k = min(16, max(1.0 / 16, e1 / e0))
    guard abs(k - 1) > 0.01 else { return base }
    return RGB(base.values.map { min(1, $0 * k) })
  }
  /// Whether the frame is a picture a file each, as a camera or an import of single pictures gives.
  func isSinglePicture(_ f: FilmFrame) -> Bool {
    guard let path = f.sourcePath else { return false }
    return frames.lazy.filter { $0.sourcePath == path }.count == 1
  }
  /// The frame whose edges give frame `i` its base: its own, or the nearest picture of its roll (read
  /// alike) whose edges show the base. Where three or more show one, a reading no other picture
  /// shares the colour of (within 4% in red and blue against green) is passed over: more likely the
  /// holder or the picture than the film, while a light balanced again shows in the pictures after.
  /// Nil when none does, or the frame is not a picture a file each.
  func edgeBaseSource(_ i: Int) -> Int? {
    guard frames.indices.contains(i), isSinglePicture(frames[i]) else { return nil }
    let mine = frames[i]
    // Read alike: the same encoding, crosstalk and flat field (edges are where flats differ most),
    // and not a blank frame.
    let blanks = blankFrameIDs
    let alike = frames.indices.filter {
      frames[$0].edgeBase?.base != nil && isSinglePicture(frames[$0])
        && frames[$0].adjustments.inputGamma == mine.adjustments.inputGamma && frames[$0].sourceBits == mine.sourceBits
        && frames[$0].flatID == mine.flatID && frames[$0].crosstalk == mine.crosstalk && !blanks.contains(frames[$0].id)
    }
    func colour(_ j: Int) -> (Double, Double) {
      let b = frames[j].edgeBase?.base ?? .one
      return (log(b.r / b.g), log(b.b / b.g))
    }
    let trusted = alike.count < 3 ? alike : alike.filter { j in
      alike.contains { k in k != j && abs(colour(k).0 - colour(j).0) < 0.04 && abs(colour(k).1 - colour(j).1) < 0.04 }
    }
    if trusted.contains(i) { return i }
    return trusted.min { abs($0 - i) < abs($1 - i) }
  }
  /// Where the frame's film base comes from, as the panel says it.
  func baseSource(_ f: FilmFrame) -> String {
    if f.adjustments.base != nil { return "片基来自手动取样" }
    if f.adjustments.rollBasePicked == true { return "片基来自整卷共用的手动取样" }
    if let i = frames.firstIndex(where: { $0.id == f.id }), let from = edgeBaseSource(i) {
      return from == i ? "片基来自这一张片边的未曝光片基" : "这一张片边没找到片基，用第 \(frames[from].name) 张片边的"
    }
    if f.adjustments.rollBase != nil { return "片基来自整卷片间未曝光区" }
    return isSinglePicture(f) && f.edgeBase != nil ? "片边没找到未曝光片基，按本张最薄的片区估计" : "片基按本张最薄的片区估计"
  }
  /// Where the frame's film base comes from, in a few words: the strip over the single frame.
  func baseShort(_ f: FilmFrame) -> String {
    let s = f.adjustments
    var text: String
    if s.base != nil {
      text = "手动取样"
    } else if s.rollBasePicked == true {
      text = "整卷共用的手动取样"
    } else if let i = frames.firstIndex(where: { $0.id == f.id }), let from = edgeBaseSource(i) {
      text = from == i ? "本张片边" : "第 \(frames[from].name) 张片边"
    } else if s.rollBase != nil {
      text = "整卷片间"
    } else {
      text = "本张最透处估计"
    }
    return text
  }
  /// How the frame's white balance is set, in a few words, as the conversion takes them (a picked
  /// grey, a balance set by hand, a calibrated preset's neutral, auto, the roll's), and the colour
  /// laid over it after.
  func balanceShort(_ f: FilmFrame, withOffsets: Bool = true) -> String {
    let s = f.adjustments
    // A calibrated neutral in the conversion: the roll's calibration, chosen and in use (to 0.27.0
    // it said so whenever one was chosen, 用标定 off too).
    let calibrated = conversionProfile.offsets != nil && s.inputIsNegative && !s.isSlide
    // One layer, grey by its film: nothing balanced, nothing laid over it.
    if s.isMonochrome { return "黑白负片 · 中性" }
    var parts = [String]()
    if s.neutralSample != nil {
      parts.append("取样中性灰")
    } else if s.autoWhiteBalance && s.balancesByGrays && s.sharedBalance != true {
      // While they are looked for (a fraction of a second), 自动 as it shows until then.
      switch s.autoNeutral {
      case .some(.found): parts.append("自动 · 灰像素")
      case .some(.none): parts.append(calibrated ? "自动 · 没找到灰像素，按标定的中性" : "自动 · 没找到灰像素")
      default: parts.append(calibrated ? "标定预设的中性" : "自动")
      }
    } else if calibrated {
      parts.append(s.autoWhiteBalance ? "标定预设的中性" : "原片 · 标定预设的中性")
    } else if s.autoWhiteBalance {
      parts.append(s.sharedBalance == true ? "自动 · 整卷同一" : "自动")
    } else {
      parts.append(s.isSlide ? "原片 · 片子本来的颜色" : "原片 · 不配平")
    }
    guard withOffsets else { return parts.joined(separator: " · ") }
    if abs(s.warmth) > 0.005 { parts.append(String(format: "冷暖 %+.2f", s.warmth)) }
    if abs(s.tint) > 0.005 { parts.append(String(format: "绿洋红 %+.2f", s.tint)) }
    if abs(s.shadowWarmthAmount) > 0.005 { parts.append(String(format: "阴影冷暖 %+.2f", s.shadowWarmthAmount)) }
    if abs(s.shadowTintAmount) > 0.005 { parts.append(String(format: "阴影色调 %+.2f", s.shadowTintAmount)) }
    return parts.joined(separator: " · ")
  }
  /// Shows on the single frame where its film base was read at its edges.
  @Published var showBaseAreas = false
  /// The frame whose automatic base is marked on the single view for a moment (`announceAutoBase`).
  @Published var baseFlash: BaseFlash?
  /// A line over the picture for a few seconds (`noteOnCanvas`).
  @Published var canvasNote: String?
  /// The note `announceAutoBase` last put over the picture, so that it takes back only its own.
  private var baseNote: String?
  private func baseNoteOnCanvas(_ text: String) {
    baseNote = text
    noteOnCanvas(text)
  }
  /// Shows `text` over the picture for `seconds`, unless another note takes its place.
  func noteOnCanvas(_ text: String, seconds: Double = 4) {
    canvasNote = text
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
      if self?.canvasNote == text { self?.canvasNote = nil }
    }
  }
  /// As an uncropped picture with the automatic base comes up on its own (opened, its edges just
  /// looked at, back from the live view, or set back to 自动): where the base was read at its
  /// edges, marked for three seconds and faded; or, where its edges showed none, a note saying
  /// whose it uses instead, or that the picture's own clearest film stands in. What was shown for
  /// the frame before goes, so nothing lingers over another frame or the light table.
  /// `keepingOthers` when the edges' look comes in on its own later: it takes back only the note it
  /// put up itself, not one shown since for something done (the wand's 「自动调整 · …」, which a late
  /// look used to wipe a moment after it came up).
  func announceAutoBase(keepingOthers: Bool = false) {
    baseFlash = nil
    if !keepingOthers || canvasNote == baseNote { canvasNote = nil }
    let r = selected?.rect
    guard singleView, !liveViewShown, let f = selected,
      let i = frames.firstIndex(where: { $0.id == f.id }), isSinglePicture(f), f.adjustments.inputIsNegative,
      f.adjustments.base == nil, f.adjustments.rollBasePicked != true, let look = f.edgeBase, let r,
      abs(r.x) < 1e-3, abs(r.y) < 1e-3, abs(r.width - 1) < 1e-3, abs(r.height - 1) < 1e-3
    else { return }
    guard let from = edgeBaseSource(i) else {
      return baseNoteOnCanvas("片边上没找到片基，按画面里最透的地方估计 · 可按 B 手动取")
    }
    guard from == i else {
      let why = look.base == nil ? "这张片边上没找到片基" : "这张片边上的片基和别的张颜色对不上"
      return baseNoteOnCanvas("\(why)，用第 \(frames[from].name) 张片边的")
    }
    let flash = BaseFlash(id: f.id, start: CACurrentMediaTime())
    baseFlash = flash
    DispatchQueue.main.asyncAfter(deadline: .now() + BaseFlash.hold + BaseFlash.fade) { [weak self] in
      if self?.baseFlash == flash { self?.baseFlash = nil }
    }
  }
  /// The frame's dust marked on the single view: filled spots ringed, kept ones dotted. Switched
  /// in the toolbar (除尘标出) and in the 除尘 section (标出), and remembered.
  var showDust: Bool {
    get { preferences.showDustMarks }
    set { preferences.showDustMarks = newValue }
  }
  /// What the dust search is doing, while it runs.
  @Published var dustSearch: String?
  /// 修复's brush for the next spot (`HealBrush`), and the spot chosen on the canvas.
  @Published var healBrush = HealBrush()
  @Published var healSelected: UUID?
  /// 显示斑点 (Lightroom's Visualize Spots, A): the picture as its fine detail alone, white on
  /// black, so dust and scratches stand out; and how much of it shows, 0 the strongest only.
  @Published var healVisualize = false
  @Published var healVisualizeLevel = 0.5
  /// What 同步修复 is doing, while it runs.
  @Published var healSync: String?
  /// The picture's file, whole and small, as it reads for the edge base: crosstalk taken out as
  /// the frame has it.
  private func edgeSource(for frame: FilmFrame, maxDimension: Int = 800) throws -> CGImage? {
    guard let path = frame.sourcePath else { return nil }
    let image = try ImagePipeline.shared.load(URL(fileURLWithPath: path), maxDimension: maxDimension)
    return ImagePipeline.shared.corrected(image, crosstalk: frame.crosstalk, flat: frame.flatField)
  }
  /// What a look at a picture's edges found, and how the picture was read for it.
  struct EdgeLook {
    var id: UUID
    var crosstalk: Crosstalk?
    var flat: FlatField?
    var found: EdgeBase
  }
  /// Looks at the edges of `frames`, each read as it is now; `bare`, by frame, the light's own
  /// colour where its flat comes from a blank frame (`bareLight(of:)`).
  func lookAtEdges(_ frames: [FilmFrame], bare: [UUID: RGB] = [:]) -> [EdgeLook] {
    frames.compactMap { f in
      (try? edgeSource(for: f)).flatMap { $0 }.map {
        EdgeLook(id: f.id, crosstalk: f.crosstalk, flat: f.flatField, found: ImagePipeline.shared.edgeBase($0, bare: bare[f.id]))
      }
    }
  }
  /// The light as frame `f` reads it where no film lies, when it is divided by a blank frame's flat.
  func bareLight(of f: FilmFrame) -> RGB? {
    guard f.flatField != nil else { return nil }
    return flatProfile(of: f)?.bareLight(f.crosstalk)
  }
  /// Keeps what the looks found for the pictures still waiting for it, then converts with it. A look
  /// at a reading the picture no longer has is let go: with the crosstalk turned off and on again
  /// while it ran, the base it read with the crosstalk in would be divided into pictures read with
  /// it out (a roll of Portra on the copy stand went 49% too light in red, its shadows maroon), and
  /// the look begun on the new reading would find its place taken.
  func takeEdgeLooks(_ looks: [EdgeLook]) {
    for look in looks {
      guard let i = frames.firstIndex(where: { $0.id == look.id }), frames[i].edgeBase == nil,
        frames[i].crosstalk == look.crosstalk, frames[i].flatField == look.flat
      else { continue }
      frames[i].edgeBase = look.found
    }
    updateRollBase()
    updateRollSlopes()
    refresh()
    updateThumbnails()
    saveProject()
    if let id = selectedID, looks.contains(where: { $0.id == id }) { announceAutoBase(keepingOthers: true) }
  }
  /// Looks for the unexposed film at the edges of the roll's pictures not yet looked at, apart from
  /// the main thread, then converts with what it found. `wait` looks before returning.
  func measureEdgeBases(wait: Bool = false) {
    // A slide has no mask to divide by: nothing at its edges to look for.
    let blanks = blankFrameIDs
    // Copies of the picture alone (片边 不带) have no rebate round them to read.
    guard filmEdges != .picture else { return }
    // A base read before bare light was told from film by its colour, and of the light's colour:
    // the sprocket holes, looked at again (a roll of Phoenix II had every frame's base off them).
    for i in frames.indices where frames[i].edgeBase?.bareKnown != true {
      if let b = frames[i].edgeBase?.base, let light = bareLight(of: frames[i]), EdgeBase.lightColoured(b, light) { frames[i].edgeBase = nil }
    }
    let pending = frames.filter { $0.edgeBase == nil && isSinglePicture($0) && $0.adjustments.inputIsNegative && !blanks.contains($0.id) }
    guard !pending.isEmpty else { return }
    let bare = Dictionary(uniqueKeysWithValues: pending.compactMap { f in bareLight(of: f).map { (f.id, $0) } })
    let project = sessionURL
    let apply = { (looks: [EdgeLook]) in
      guard self.sessionURL == project else { return }
      self.takeEdgeLooks(looks)
    }
    if wait { apply(lookAtEdges(pending, bare: bare)) } else { renderQueue.async { let r = self.lookAtEdges(pending, bare: bare); DispatchQueue.main.async { apply(r) } } }
  }
  /// The frames taken together as one roll: the scanned frames; each file holding several frames,
  /// an imported strip, on its own; and the pictures that are a file each, as a camera takes them,
  /// each apart (the roll's print, its shared balance and levels), or with `poolPictures` those
  /// read alike (input gamma, bit depth) together (the slope estimate, a film base shared).
  static func rollGroups(_ frames: [FilmFrame], poolPictures: Bool) -> [[FilmFrame]] {
    var perFile = [String: Int]()
    for path in frames.compactMap(\.sourcePath) { perFile[path, default: 0] += 1 }
    func key(_ f: FilmFrame) -> String {
      guard let path = f.sourcePath else { return "scanned" }
      if perFile[path, default: 0] > 1 || !poolPictures { return "file " + path }
      // Read alike: a camera RAW read off its sensor apart from one the system's RAW engine read (a
      // compressed one: the camera's colour matrix in it), and with its crosstalk taken out apart
      // from one without (until 0.22.6 they were pooled).
      return "pictures γ\(f.adjustments.inputGamma) \(f.sourceBits ?? 0)-bit" + (f.sensorRead == true ? " sensor" : "") + (f.crosstalk != nil ? " unmixed" : "")
    }
    var order = [String](), groups = [String: [FilmFrame]]()
    for f in frames {
      let k = key(f)
      if groups[k] == nil { order.append(k) }
      groups[k, default: []].append(f)
    }
    return order.map { groups[$0]! }
  }
  /// 全卷斜率估计: the roll's channel slopes are estimated across all its frames (`rollGroups`,
  /// pictures a file each read alike together) and used where the preset is not calibrated; off,
  /// the calibration, else the data sheet.
  var estimatesSlopes: Bool { rollSlopeEstimate ?? estimatesSlopesByDefault }
  /// On for every roll (the user's call, 2026-11-14): its slopes come from its own frames, and the
  /// data sheet's only where they cannot be estimated. Pictures imported a file each are estimated
  /// in their groups read alike (`rollGroups`).
  var estimatesSlopesByDefault: Bool { true }
  /// The roll has pictures read from a camera's sensor, which can have the copy light's crosstalk
  /// taken out; and whether they have.
  var hasSensorPictures: Bool { frames.contains { $0.sensorRead == true } }
  var crosstalkRemoved: Bool { rollMix != nil }
  /// The RGB light's crosstalk the roll's pictures from the sensor are read through; nil under a
  /// white light (翻拍灯 白光), where they are read as the sensor read them, or a slide in its
  /// camera's colour.
  var rollMix: Crosstalk? { frames.first { $0.sensorRead == true && $0.crosstalk != nil && $0.crosstalk?.camera == nil }?.crosstalk }
  /// How frame `f`'s pixels are read from the sensor under the roll's copy light, divided by the
  /// flat `flatID` names: through `mix`, an RGB light's crosstalk; under a white light (nil), a
  /// slide in its camera's colour (`cameraReading`), a negative as the sensor read it, its base
  /// dividing out the light and the sensor's balance alike. Nil for a picture not from a sensor.
  func reading(for f: FilmFrame, mix: Crosstalk?, flatID: String?) -> Crosstalk? {
    guard f.sensorRead == true else { return nil }
    if let mix { return mix }
    return f.adjustments.isSlide ? cameraReading(for: f, flatID: flatID) : nil
  }
  /// A slide under a white light, read in its camera's colour (`CameraColour.reading`): white at the
  /// light as the blank frame of its flat field `flatID` reads it, else at D65. Nil for a camera
  /// not in the table.
  func cameraReading(for f: FilmFrame, flatID asked: String?) -> Crosstalk? {
    guard let model = f.camera ?? CameraColour.model(of: originalCapture(f)) else { return nil }
    // A stitched frame's white is its tiles' flat's, which it is already divided by.
    let flatID = f.stitch.map { $0.flatID } ?? asked
    let profile = flatID.flatMap { id in id == Self.noFlat ? nil : rollFlats.first { $0.id == id } }
    if let profile, let white = CameraColour.white(cells: profile.cells) {
      return CameraColour.reading(model: model, white: white, whiteName: "平场「\(profile.name)」的灯光")
    }
    return CameraColour.reading(model: model, white: nil, whiteName: "日光 D65（没有平场）")
  }
  /// The roll's 去串色 not as its calibrated preset was made with: its slopes and neutral then hold
  /// for another reading of the same film, and the colour drifts with the brightness. What to do,
  /// or nil when they agree, are not known, or the calibration is not in use.
  var calibrationReadingMismatch: String? {
    guard hasSensorPictures, useCalibration, profile.offsets != nil, let unmixed = profile.readsUnmixed, unmixed != crosstalkRemoved else { return nil }
    return unmixed
      ? "这个预设标定时去串色是开着的，这一卷关着：斜率和中性对不上，颜色会随亮度偏。打开去串色，或换用不去串色标定的预设。"
      : "这个预设标定时没有去串色，这一卷开着：斜率和中性对不上，颜色会随亮度偏。关掉去串色，或换用去串色标定的预设。"
  }
  /// The roll is reversal film, slides; with no frames yet, what the next preview is set to.
  var reversalRoll: Bool { frames.isEmpty ? (startsAsSlides ?? preferences.scanReversal) : frames.contains { $0.adjustments.isSlide } }
  /// The roll's film a black and white negative, as the film shelf knows it.
  var monochromeFilm: Bool { FilmCatalog.stock(named: filmName)?.kind == .blackWhite }
  /// A black and white negative roll: its frames read as one layer (`Adjustments.monochrome`); an
  /// empty roll as chosen for it, else as its film is.
  var monochromeRoll: Bool {
    guard !reversalRoll else { return false }
    return frames.isEmpty ? (startsAsMonochrome ?? monochromeFilm) : frames.contains { $0.adjustments.isMonochrome }
  }
  /// The film an empty roll was set to be read as black and white, or not; nil, as its film is.
  var startsAsMonochrome: Bool?
  /// Which film the roll is, as ① and ② offer it: colour negative, black and white negative, slide.
  enum RollKind: String, CaseIterable, Identifiable {
    case colour = "彩色负片", monochrome = "黑白负片", slide = "反转片"
    var id: String { rawValue }
  }
  var rollKind: RollKind { reversalRoll ? .slide : monochromeRoll ? .monochrome : .colour }
  func setRollKind(_ kind: RollKind) {
    guard !isWorking else { return }
    startsAsMonochrome = kind == .monochrome
    switch kind {
    case .slide: setReversal(true)
    case .colour, .monochrome:
      if reversalRoll { setReversal(false) }
      setMonochrome(kind == .monochrome)
    }
  }
  /// The roll read as black and white negative film, or as colour, as one edit.
  func setMonochrome(_ on: Bool) {
    guard !isWorking else { return }
    let affected = frames.indices.filter { frames[$0].adjustments.isMonochrome != on && frames[$0].adjustments.inputIsNegative }
    guard !affected.isEmpty else { return }
    recordEdit(on ? "黑白负片" : "彩色负片")
    for i in affected { frames[i].adjustments.setMonochrome(on) }
    status = (on ? "按黑白负片转换：一层银盐，出中性灰" : "按彩色负片转换") + " · \(affected.count) 张"
    updateRollBase()
    updateRollSlopes()
    refresh()
    updateThumbnails()
    saveProject()
  }
  /// What the new-project sheet said the roll is, negative or slide: its first copy or import
  /// follows it (the scanner's previews follow `scanReversal`, which the sheet sets too). Nil for a
  /// roll begun otherwise, or opened: its pictures then come in as negatives until switched.
  private(set) var startsAsSlides: Bool?
  /// The roll read as slides, or as negatives again, as one edit, from the scanner's panel or the
  /// film section; the next preview follows, and pictures copied into the roll after. Frames only
  /// found on the scanner's overview, none scanned yet, are found again as this film shows them: a
  /// slide is where light comes through, not where the orange mask is.
  func setReversal(_ on: Bool) {
    preferences.scanReversal = on
    guard !isWorking else { return }
    // Only a scanner's overview is looked at for frames; a copy roll's first picture is no holder.
    if overview != nil, rollSource != .camera, frames.allSatisfy({ $0.sourcePath == nil && !$0.hasFullResolution }) {
      detectFrames(reversal: on)
      return
    }
    let affected = frames.indices.filter { frames[$0].adjustments.isSlide != on }
    guard !affected.isEmpty else { return }
    recordEdit(on ? "反转片" : "负片")
    // Under a white light a slide is read in its camera's colour, a negative as the sensor read it.
    let mix = rollMix
    for i in affected {
      frames[i].adjustments.setReversal(on)
      if mix == nil, frames[i].sensorRead == true {
        let to = reading(for: frames[i], mix: nil, flatID: frames[i].flatID)
        if to != frames[i].crosstalk { relight(i, crosstalk: to, flatID: frames[i].flatID) }
      }
    }
    status = (on ? "按反转片转换" : "按负片转换") + " · \(affected.count) 张"
    updateRollBase()
    updateRollSlopes()
    refresh()
    updateThumbnails()
    saveProject()
    measureEdgeBases()
  }
  /// Takes the copy light's crosstalk out of the roll's pictures read from the sensor, or puts it
  /// back, as one edit; the roll's next pictures, and the next roll's, follow. What was read off
  /// the pictures (a base picked, the grey and the white picked, the roll's base) is read again
  /// as the pictures now are: the same light mixed it, so it comes out of a reading as out of a
  /// pixel.
  ///
  /// The light as last calibrated on the stand gives the crosstalk; before it has been, the crosstalk
  /// measured from the IT8 target. Flats come from blank frames. A reading is put back as
  /// it was lit (the old flat field), mixed again, and taken through the new: a base picked where it
  /// was picked, the others (a grey, a white, the roll's base) taken at the frame's middle. The bases
  /// at the edges are looked for again.
  ///
  /// Off is a white light (翻拍灯 白光): negatives as the sensor read them, slides in their
  /// camera's colour (`reading(for:mix:flatID:)`).
  func removeCrosstalk(_ on: Bool) {
    let light = preferences.lightCalibration
    let mix: Crosstalk? = on ? light?.crosstalk ?? .measured : nil
    func to(_ f: FilmFrame) -> Crosstalk? { reading(for: f, mix: mix, flatID: f.flatID) }
    // A picture divided by a blank frame keeps it, read the new way.
    func flatTo(_ f: FilmFrame) -> FlatField? { resolvedFlat(f.flatID, crosstalk: to(f)) }
    let affected = frames.indices.filter { frames[$0].sensorRead == true && (frames[$0].crosstalk != to(frames[$0]) || frames[$0].flatField != flatTo(frames[$0])) }
    preferences.removeCrosstalk = on
    guard !affected.isEmpty, !isWorking else { return }
    recordEdit(on ? "翻拍灯：RGB 三色" : "翻拍灯：白光")
    var flattened = false, coloured = 0
    for i in affected {
      flattened = flattened || flatTo(frames[i]) != nil
      let target = to(frames[i])
      if target?.camera != nil { coloured += 1 }
      relight(i, crosstalk: target, flatID: frames[i].flatID)
    }
    reshareRollBases()
    status = on ? (!flattened ? "已去掉翻拍光源的串色 · \(affected.count) 张" : "已去掉翻拍光源的串色和明暗不匀 · \(affected.count) 张")
      : "翻拍灯：白光 · \(affected.count) 张" + (coloured > 0 ? "，其中 \(coloured) 张反转片按相机的色彩读" : "，按传感器读数")
    updateRollBase()
    updateRollSlopes()
    refresh()
    updateThumbnails()
    saveProject()
    measureEdgeBases()
  }
  /// Frame `i` read through `crosstalk` and the flat field `flatID` names (nil: the copy light's,
  /// with its crosstalk, or none; `resolvedFlat`) from now on: the one place a frame's flat field is
  /// set. What was read off it is read again as it now is: put back as it was lit (its old flat
  /// field), mixed again, and taken through the new; a base picked where it was picked, a grey where
  /// it was picked (the frame's middle when that is not known), the roll's base at the middle. Its
  /// edges are looked at again.
  /// A slide in its camera's colour takes its white from the flat: with another flat, another white.
  func relight(_ i: Int, crosstalk given: Crosstalk?, flatID asked: String?) {
    // A stitched frame's tiles were divided by their flat field before they were put together: it
    // takes none of its own (and no blank's grid spans it).
    let flatID = frames[i].stitch == nil ? asked : nil
    let to = given?.camera != nil ? cameraReading(for: frames[i], flatID: flatID) ?? given : given
    let flatTo = resolvedFlat(flatID, crosstalk: to)
    let from = frames[i].crosstalk, flatFrom = frames[i].flatField
    func moved(_ v: RGB?, at p: CGPoint) -> RGB? { v.map { Self.relit($0, at: p, from: (from, flatFrom), to: (to, flatTo)) } }
    let a = frames[i].adjustments
    frames[i].adjustments.base = moved(a.base, at: basePlace(frames[i]))
    frames[i].adjustments.rollBase = moved(a.rollBase, at: cropMiddle(frames[i]))
    frames[i].adjustments.neutralSample = moved(a.neutralSample, at: a.neutralPicked.map(Self.centre) ?? cropMiddle(frames[i]))
    // 自动's gray pixels lie all over the picture: looked for again through the new reading.
    if a.autoNeutral?.reading != nil { frames[i].adjustments.autoNeutral = .pending }
    frames[i].crosstalk = to
    frames[i].flatID = flatID
    frames[i].flatField = flatTo
    frames[i].edgeBase = nil
  }
  /// A reading taken at `inFile` (normalised in the frame's picture), read through `from`'s crosstalk
  /// and flat field, as it reads through `to`'s.
  static func relit(_ v: RGB, at inFile: CGPoint, from: (Crosstalk?, FlatField?), to: (Crosstalk?, FlatField?)) -> RGB {
    let lit = FlatField.moved(v, at: inFile, from: from.1, to: nil)
    return FlatField.moved(Crosstalk.moved(lit, from: from.0, to: to.0), at: inFile, from: nil, to: to.1)
  }
  static func centre(_ r: NormalRect) -> CGPoint { CGPoint(x: r.x + r.width / 2, y: r.y + r.height / 2) }
  /// The space `basePicked` is kept in, within the frame's picture: a camera's or imported picture
  /// whole (as `contextSource` shows it while the base is picked), a scan as cropped.
  static func basePickSpace(_ f: FilmFrame) -> NormalRect { f.sourcePath != nil ? .full : f.rect }
  /// `picked` (kept in `basePickSpace`) in the picture as shown, `shown` of the frame's picture.
  static func basePickShown(_ picked: NormalRect, frame f: FilmFrame, shown: NormalRect) -> NormalRect {
    picked.mapped(into: basePickSpace(f)).relative(to: shown)
  }
  /// The part of the frame's picture the single view shows, which its marks are placed by: its
  /// surroundings while the crop or the base is edited (`canvasRegion`), else its crop.
  func shownRegion(_ f: FilmFrame) -> NormalRect { canvasRegion ?? f.rect }
  /// The middle of the frame as cropped, in its picture.
  func cropMiddle(_ f: FilmFrame) -> CGPoint { Self.centre(f.rect) }
  /// Where frame `f`'s base was picked, in its picture: picking shows a camera's or imported
  /// picture whole (`contextSource`), a scan as cropped.
  func basePlace(_ f: FilmFrame) -> CGPoint {
    guard let picked = f.adjustments.basePicked else { return cropMiddle(f) }
    if f.sourcePath != nil { return Self.centre(picked) }
    let c = Self.centre(picked), crop = f.rect
    return CGPoint(x: crop.x + c.x * crop.width, y: crop.y + c.y * crop.height)
  }
  /// The flat field a frame read through `crosstalk` is divided by: the roll's flat `flatID` names,
  /// read alike; none without one, or with 应用平场 switched off.
  func resolvedFlat(_ flatID: String?, crosstalk: Crosstalk?) -> FlatField? {
    guard let flatID, flatID != Self.noFlat else { return nil }
    return rollFlats.first { $0.id == flatID }?.variant(crosstalk)
  }
  /// What the copy light's correction is now, for the panels.
  var lightDescription: String {
    guard let light = preferences.lightCalibration else { return "现在用的是 2026-10-29 用 IT8 色卡测的串色矩阵。" }
    let leak = light.crosstalk.largestLeak, names = ["红", "绿", "蓝"]
    return String(format: "现在用的是 %@ 标定的串色矩阵：%@灯漏进%@通道 %.0f%%。",
      light.date.formatted(date: .abbreviated, time: .shortened), names[leak.light], names[leak.channel], leak.share * 100)
  }
  /// Switches 全卷斜率估计 for the roll: its slopes estimated across its frames, or the
  /// calibration's, else the data sheet's.
  func setRollSlopeEstimate(_ on: Bool) {
    guard on != estimatesSlopes else { return }
    rollSlopeEstimate = on
    status = on ? "全卷斜率估计：没有标定时按整卷画面估计通道斜率" : "全卷斜率估计关掉：斜率按标定，没有时按数据表"
    saveProject()
    updateRollSlopes()
  }
  /// Shares the film base picked on this frame (the leader, or a frame's edge) with its roll, for
  /// rolls without gaps between the frames to measure it in, as a camera's or pictures imported
  /// a file each. Frames with a base picked of their own keep it.
  func shareFilmBase() {
    guard !isWorking, let f = selected, let base = f.adjustments.base else { return }
    recordEdit("整卷共用片基")
    // The frames on the same flat field and crosstalk: another flat is another setup.
    let group = (Self.rollGroups(frames, poolPictures: true).first { $0.contains { $0.id == f.id } } ?? [f])
      .filter { $0.flatID == f.flatID && $0.crosstalk == f.crosstalk }
    let ids = Set(group.map(\.id))
    for i in frames.indices where ids.contains(frames[i].id) {
      frames[i].adjustments.rollBase = self.base(base, readOn: f, as: frames[i])
      frames[i].adjustments.rollBasePicked = true
      frames[i].adjustments.rollBaseFrom = f.id
    }
    status = "第 \(f.name) 张取的片基已用于整卷 \(group.count) 张"
    refresh()
    saveProject()
    // The film's toe bends from a measured base, so the estimate is taken again.
    updateRollSlopes()
  }
  /// Back to the film base measured between the frames, where there is one.
  func unshareFilmBase() {
    guard !isWorking, frames.contains(where: { $0.adjustments.rollBasePicked == true }) else { return }
    recordEdit("取消整卷片基")
    for i in frames.indices where frames[i].adjustments.rollBasePicked == true {
      frames[i].adjustments.rollBase = nil
      frames[i].adjustments.rollBasePicked = nil
      frames[i].adjustments.rollBaseFrom = nil
    }
    updateRollBase()
    status = "已取消整卷片基"
    refresh()
    saveProject()
    updateRollSlopes()
  }
  /// Each frame turns from its own orientation, so portrait frames stay portrait.
  func turn(clockwise: Bool) {
    guard selectedIndex != nil else { return }
    viewWillChange?(.orient(turns: clockwise ? 1 : -1, mirror: false))
    orient(clockwise ? "顺时针旋转 90°" : "逆时针旋转 90°") { $0.turn(clockwise: clockwise) }
  }
  /// The mirror corrects how the whole strip lay in the holder, so syncing sets one value.
  func toggleMirror() {
    guard selectedIndex != nil else { return }
    let mirrored = settings.flipHorizontal != true
    viewWillChange?(.orient(turns: 0, mirror: true))
    orient(mirrored ? "水平镜像" : "取消水平镜像") { $0.flipHorizontal = mirrored }
  }
  /// The contact view's keys: always the whole roll, whether or not single view syncs.
  func turnRoll(clockwise: Bool) {
    guard !frames.isEmpty else { return }
    viewWillChange?(.orient(turns: clockwise ? 1 : -1, mirror: false))
    orient(clockwise ? "顺时针旋转 90°" : "逆时针旋转 90°", roll: true) { $0.turn(clockwise: clockwise) }
  }
  /// Most of the roll's frames mirrored: what the contact view's mirror key shows and takes back,
  /// on a page laid out from files of their own too, where the table itself is not mirrored.
  var rollMirrored: Bool { frames.filter { $0.adjustments.flipHorizontal == true }.count * 2 > frames.count }
  /// What the light table's mirror key shows and takes back: the frames chosen, when more than one
  /// is, else the roll.
  var tableMirrored: Bool {
    guard multiSelected else { return rollMirrored }
    let chosen = selection
    return chosen.filter { $0.adjustments.flipHorizontal == true }.count * 2 > chosen.count
  }
  func mirrorRoll() {
    guard !frames.isEmpty else { return }
    let mirrored = !tableMirrored
    viewWillChange?(.orient(turns: 0, mirror: true))
    orient(mirrored ? "水平镜像" : "取消水平镜像", roll: true) { $0.flipHorizontal = mirrored }
  }
  /// Turns or mirrors the frames chosen when more than one is, from the single view or the light
  /// table (the roll synced in the single view stays the whole roll); else the light table's keys
  /// the whole roll, and the single view's the frame shown, or every frame synced.
  private func orient(_ action: String, roll: Bool = false, _ mutation: (inout Adjustments) -> Void) {
    recordEdit(action)
    if multiSelected && (roll || !syncOrientation) {
      let ids = selectionIDs
      for i in frames.indices where ids.contains(frames[i].id) { mutation(&frames[i].adjustments) }
      status = "已对所选的 \(ids.count) 张\(action)"
    } else if syncOrientation || roll {
      guard !frames.isEmpty else { return }
      for i in frames.indices { mutation(&frames[i].adjustments) }
      status = "已对全部 \(frames.count) 张\(action)"
    } else {
      guard let i = selectedIndex else { return }
      mutation(&frames[i].adjustments)
    }
    refresh()
    updateThumbnails()
    saveProject()
  }
  /// 同步: the frame shown's settings to the frames chosen with it, when more than one is, else to
  /// the roll.
  func syncSettings() { multiSelected ? applyToRoll(only: selectionIDs, scope: stepScope) : applyToRoll(scope: stepScope) }
  /// The frame shown's settings to every frame of the roll, or only to `only`, each keeping how it
  /// faces, its crop's region and what was read off its own picture.
  func applyToRoll(only: Set<UUID>? = nil, scope: SettingsScope = .all) {
    guard let s = selected else { return }
    let what = Self.scopeName(scope)
    give(s, to: only, edit: (only == nil ? "同步" + what + "到本卷" : "同步" + what + "到所选"), scope: scope)
    status = only.map { "已同步\(what)到所选的 \($0.count) 张" } ?? "已同步\(what)到本卷"
  }
  /// 选择性同步, Lightroom's 同步设置 dialog: the frame shown's `groups` of the step only, to the
  /// frames chosen with it or, with one chosen, to the roll.
  func syncSettings(only groups: Set<SettingsGroup>) {
    guard let s = selected, !isWorking else { return }
    let scope = stepScope
    let given = SettingsGroup.of(scope).filter(groups.contains)
    guard !given.isEmpty else { return }
    let only: Set<UUID>? = multiSelected ? selectionIDs : nil
    let what = given.count <= 3 ? given.map(\.name).joined(separator: "、") : "\(given.count) 项\(Self.scopeName(scope))"
    give(s, to: only, edit: "选择性同步" + Self.scopeName(scope), scope: scope, groups: groups)
    status = "已把第 \(s.name) 张的\(what)同步到" + (only.map { "所选的 \($0.count) 张" } ?? "本卷") + " · ⌘Z 撤销"
  }
  /// 选择性同步's sheet is up: the paste sheet, from the frame shown.
  @Published var choosingSync = false
  /// 拷贝调整 and 粘贴调整, as Lightroom's: the frame shown's settings kept, to be given later to the
  /// frames chosen then (or the frame shown), from this roll or another opened since.
  @Published private(set) var copiedSettings: FilmFrame?
  func copySettings() {
    guard let s = selected else { return }
    copiedSettings = s
    status = "已拷贝第 \(s.name) 张的调整 · ⇧⌘V 粘贴到所选的画面"
  }
  /// Where 粘贴调整 goes: the frames chosen, or the frame shown.
  var pasteTargets: Set<UUID> { multiSelected ? selectionIDs : Set(selectedID.map { [$0] } ?? []) }
  /// 粘贴: the copied frame's settings of `scope`, or, chosen in 选择性粘贴, only its `groups`.
  func pasteSettings(_ scope: SettingsScope = .all, only groups: Set<SettingsGroup>? = nil) {
    guard let copied = copiedSettings, !isWorking else { return }
    let ids = pasteTargets
    guard !ids.isEmpty else { return }
    let what = Self.scopeName(scope)
    if let groups {
      let given = SettingsGroup.of(scope).filter(groups.contains)
      guard !given.isEmpty else { return }
      give(copied, to: ids, edit: "选择性粘贴" + what, scope: scope, groups: groups)
      let named = given.count <= 3 ? given.map(\.name).joined(separator: "、") : "\(given.count) 项\(what)"
      status = "已把第 \(copied.name) 张的\(named)粘贴到 \(ids.count) 张 · ⌘Z 撤销"
      return
    }
    give(copied, to: ids, edit: "粘贴" + what, scope: scope)
    status = "已把第 \(copied.name) 张的\(what)粘贴到 \(ids.count) 张 · ⌘Z 撤销"
  }
  /// The frame shown before this one, for 粘贴上一张 (Lightroom's 上一张 / Previous).
  private(set) var previousID: UUID?
  var previousFrame: FilmFrame? { previousID.flatMap { id in frames.first { $0.id == id } } }
  /// 粘贴上一张 (⌥⌘V): the frame shown before this one gives its settings of `scope`, as 粘贴 does,
  /// to the frame shown or those chosen; nothing copied first.
  func pastePrevious(_ scope: SettingsScope = .all) {
    guard let from = previousFrame, !isWorking else { return }
    let ids = pasteTargets.subtracting([from.id])
    guard !ids.isEmpty else { return }
    let what = Self.scopeName(scope)
    give(from, to: ids, edit: "粘贴上一张的" + what, scope: scope)
    status = "已把上一张（第 \(from.name) 张）的\(what)粘贴到" + (ids.count == 1 ? "这张" : "所选的 \(ids.count) 张") + " · ⌘Z 撤销"
  }
  /// 存为调色预设's sheet is up: the paste sheet, from the frame shown, with a name.
  @Published var savingGradingPreset = false
  /// The groups a 调色预设 may hold: ③'s but the roll's shared balance and levels, the roll's own.
  static var presetGroups: [SettingsGroup] { SettingsGroup.of(.grading).filter { $0 != .rollShared && !$0.optIn } }
  /// A frame's grading as a preset keeps it: without the grey picked on its own picture, which is
  /// no grey on another, so a balance picked there goes as automatic with its warmth and tint.
  static func presetGrading(_ a: Adjustments) -> Adjustments {
    var p = a
    (p.neutralSample, p.neutralPicked) = (nil, nil)
    p.autoNeutral = Adjustments.carried(p.autoNeutral)
    return p
  }
  /// The frame shown's grading, of `groups`, kept as the preset `name` (one of that name replaced).
  func saveGradingPreset(named name: String, groups: Set<SettingsGroup>) {
    guard let s = selected else { return }
    let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    let kept = Self.presetGroups.filter(groups.contains)
    guard !name.isEmpty, !kept.isEmpty else { return }
    let replaced = preferences.gradingPresets.contains { $0.name == name }
    var list = preferences.gradingPresets.filter { $0.name != name }
    list.append(GradingPreset(name: name, groups: kept.map(\.rawValue), adjustments: Self.presetGrading(s.adjustments)))
    preferences.gradingPresets = list
    let what = kept.count <= 3 ? kept.map(\.name).joined(separator: "、") : "\(kept.count) 项调色"
    status = (replaced ? "已替换调色预设「\(name)」：" : "已存为调色预设「\(name)」：") + what
  }
  /// A 调色预设 given to the frame shown, or to all those chosen, as one edit: its groups only.
  func applyGradingPreset(_ p: GradingPreset) {
    guard selected != nil, !isWorking else { return }
    let groups = p.settingsGroups
    let apply = { (a: inout Adjustments) in for g in groups { g.take(&a, from: p.adjustments) } }
    let name = "调色预设「\(p.name)」"
    if multiSelected {
      let n = selection.count
      changeSelection(name, apply)
      status = "已套用\(name)到所选的 \(n) 张 · ⌘Z 撤销"
    } else {
      change(name, separate: true, syncing: false, apply)
      status = "已套用\(name) · ⌘Z 撤销"
    }
  }
  func deleteGradingPreset(_ p: GradingPreset) {
    preferences.gradingPresets.removeAll { $0.id == p.id }
    status = "已删除调色预设「\(p.name)」"
  }
  /// 选择性粘贴's sheet is up.
  @Published var choosingPaste = false
  /// What 选择性粘贴 lists for `scope`: its groups, 其他调色 only when `from` (the copied frame) has
  /// some, 画面 only when `frame` (the frame listed) is a picture a file each.
  func pasteGroups(_ scope: SettingsScope, from: Adjustments? = nil, frame: FilmFrame? = nil) -> [SettingsGroup] {
    let copied = from ?? copiedSettings?.adjustments ?? Adjustments()
    let source = frame ?? copiedSettings
    return SettingsGroup.of(scope).filter {
      ($0 != .otherGrading || $0.isSet(in: copied)) && ($0 != .frameCrop || source?.sourcePath != nil)
        && ($0 != .basePoint || copied.basePicked != nil)
    }
  }
  /// The groups ticked when the sheet opens: as last time, a group not seen before ticked, but those
  /// given only when chosen (`SettingsGroup.optIn`, the crops), which are ticked once chosen: kept
  /// in the same list as "+" and their name.
  var pasteChosen: Set<SettingsGroup> {
    get {
      Set(SettingsGroup.allCases.filter { g in
        g.optIn ? preferences.pasteLeftOut.contains("+" + g.rawValue) : !preferences.pasteLeftOut.contains(g.rawValue)
      })
    }
    set {
      preferences.pasteLeftOut = Set(SettingsGroup.allCases.compactMap { g in
        g.optIn ? (newValue.contains(g) ? "+" + g.rawValue : nil) : (newValue.contains(g) ? nil : g.rawValue)
      })
    }
  }
  /// 粘贴片基取点 (in ②): the copied frame's base picked by hand, as a place, each frame's base read
  /// again there. To the frames chosen, or the frame shown.
  func pasteBasePoint() {
    guard copiedSettings?.adjustments.basePicked != nil, stepScope == .demasking, !isWorking else { return }
    pasteSettings(.demasking, only: [.basePoint])
  }
  /// Frame `f`'s film base read at `place` (kept in `basePickSpace`: a camera's or imported picture
  /// whole, a scan as cropped), as a base picked there by hand is: the mean of a small window about
  /// its middle, of the picture as read (through its crosstalk and flat field). Nil off the picture
  /// or unreadable.
  func baseReading(_ f: FilmFrame, at place: NormalRect) -> RGB? {
    let picture = f.sourcePath != nil ? (try? contextSource(for: f).image) : (try? source(for: f, maxDimension: 2000))
    guard let picture else { return nil }
    let r = ImagePipeline.shared.samples(picture, maxDimension: 2000)
    let x = Int((place.x + place.width / 2) * Double(r.width)), y = Int((place.y + place.height / 2) * Double(r.height))
    guard x >= 0, y >= 0, x < r.width, y < r.height else { return nil }
    let radius = max(1, min(3, Int(Double(min(r.width, r.height)) * 0.006)))
    var sum = [0.0, 0.0, 0.0], n = 0.0
    for dy in -radius...radius {
      for dx in -radius...radius {
        let p = r.pixel(min(max(0, x + dx), r.width - 1), min(max(0, y + dy), r.height - 1)).values
        for c in 0..<3 { sum[c] += p[c] }
        n += 1
      }
    }
    return RGB(sum.map { $0 / n })
  }
  /// 粘贴裁切: the copied frame's crop alone, as its step has it: in ③ its crop and straightening, in
  /// ② its 画面 (a picture a file each) and 去色罩区域. To the frames chosen, or the frame shown.
  func pasteCrop() {
    guard copiedSettings != nil, !isWorking else { return }
    pasteSettings(stepScope, only: stepScope == .demasking ? [.crop, .region] : [.crop])
  }
  /// `s`'s settings to every frame of the roll, or only to `only`, as one edit, each frame keeping
  /// how it faces, its crop's region and what was read off its own picture; of `scope`, and when
  /// `groups` are given, only those of it.
  private func give(_ s: FilmFrame, to only: Set<UUID>?, edit: String, scope: SettingsScope = .all, groups: Set<SettingsGroup>? = nil) {
    recordEdit(edit)
    var reframed = false
    for i in frames.indices where only?.contains(frames[i].id) ?? true {
      let own = frames[i].adjustments
      frames[i].adjustments.take(scope, from: s.adjustments)
      // The groups left out, each as the frame had it.
      if let groups {
        for g in SettingsGroup.of(scope) where !groups.contains(g) { g.take(&frames[i].adjustments, from: own) }
      }
      // How each faces is its own: turned, straightened and mirrored as it was.
      frames[i].adjustments.rotation = own.rotation
      frames[i].adjustments.angle = own.angle
      frames[i].adjustments.flipHorizontal = own.flipHorizontal
      frames[i].adjustments.rollBase = own.rollBase
      frames[i].adjustments.rollSlopes = own.rollSlopes
      frames[i].adjustments.rollBasePicked = own.rollBasePicked
      frames[i].adjustments.rollBaseFrom = own.rollBaseFrom
      // Readings of the picture are read through its flat field: a frame on another keeps its own.
      if frames[i].flatID != s.flatID || frames[i].crosstalk != s.crosstalk {
        (frames[i].adjustments.base, frames[i].adjustments.basePicked) = (own.base, own.basePicked)
        (frames[i].adjustments.neutralSample, frames[i].adjustments.neutralPicked) = (own.neutralSample, own.neutralPicked)
      }
      // Where each frame's de-masking reads lies on its own picture, as its crop does: its own
      // unless chosen (`SettingsGroup.region`); so is ③'s crop (`.crop`). ②'s 画面, a picture a file
      // each's crop of it, goes to another such only when chosen (`.frameCrop`).
      frames[i].adjustments.analysisRegion = own.analysisRegion
      frames[i].adjustments.regionFollowsCrop = own.regionFollowsCrop
      frames[i].adjustments.composition = own.composition
      if let groups {
        if groups.contains(.frameCrop), scope != .grading, frames[i].id != s.id, frames[i].sourcePath != nil, s.sourcePath != nil,
          frames[i].rect != s.rect
        {
          if frames[i].initialRect == nil { frames[i].initialRect = frames[i].rect }
          frames[i].rect = s.rect
          reframed = true
        }
        if groups.contains(.region), scope != .grading {
          (frames[i].adjustments.analysisRegion, frames[i].adjustments.regionFollowsCrop) = (s.adjustments.analysisRegion, s.adjustments.regionFollowsCrop)
        }
        // The base picked by hand, read again on this frame where it was picked: its own exposure,
        // flat field and crosstalk, not the picked frame's.
        if groups.contains(.basePoint), scope != .grading, frames[i].id != s.id, let place = s.adjustments.basePicked,
          let reading = baseReading(frames[i], at: place)
        {
          (frames[i].adjustments.base, frames[i].adjustments.basePicked) = (reading, place)
        }
        // The crop is both steps' (`composing`).
        if groups.contains(.crop) { SettingsGroup.crop.take(&frames[i].adjustments, from: s.adjustments) }
      }
      // A light-leak repair belongs to its own picture.
      frames[i].adjustments.leakFix = own.leakFix
      // So does a neutral found in its gray pixels: one pasted from another is looked for in its own.
      if frames[i].id != s.id, frames[i].adjustments.autoNeutral != own.autoNeutral, frames[i].adjustments.autoNeutral?.reading != nil {
        frames[i].adjustments.autoNeutral = .pending
      }
    }
    if reframed { updateRollBase() }
    refresh()
    updateThumbnails()
    saveProject()
  }
  /// The newest preset calibrated on this scanner from `film`, used without having to pick it. A copy
  /// roll takes none: a copy-stand preset holds for one copy session, the camera and lights set up
  /// once, so the session's other rolls pick it from the menu.
  func calibrated(for film: FilmProfile) -> FilmProfile? {
    guard !copyStandRoll, film.offsets == nil else { return nil }
    return profiles.last {
      $0.offsets != nil && $0.name.hasSuffix(" · V850") && FilmCalibration.calibratedFrom($0).name == film.name
    }
  }
  /// The copy session a preset calibrated on this roll is named after: when the roll was shot, from
  /// its folder ("2026-10-30_194132_…"), else now.
  var copyBatch: String {
    let parts = (sessionURL?.lastPathComponent ?? "").split(separator: "_")
    if parts.count >= 2, parts[0].count == 10, parts[1].count == 6, parts[1].allSatisfy(\.isNumber) {
      return "\(parts[0]) \(parts[1].prefix(2)):\(parts[1].dropFirst(2).prefix(2))"
    }
    let now = DateFormatter()
    now.locale = Locale(identifier: "en_US_POSIX")
    now.dateFormat = "yyyy-MM-dd HH:mm"
    return now.string(from: Date())
  }
  /// The roll was copied on the camera stand, not scanned: its neutral points make a copy-stand preset.
  var copyStandRoll: Bool { rollSource == .camera || frames.contains { $0.sensorRead == true } }
  func chooseProfile(_ p: FilmProfile) {
    recordEdit("胶片预设")
    fadeInNextPicture()
    // A preset chosen again: its points are where calibrating it begins, even after 「清除」.
    declinedCalibration = nil
    // The roll stays its film: a preset for it, calibrated or not, leaves its name as it is; one for
    // another film takes the roll to that film. The generic preset is no film's.
    if let film = Self.film(of: p) {
      if FilmCatalog.fold(film) != FilmCatalog.fold(rollFilm) { filmName = film }
    } else if filmName.isEmpty { filmName = p.name }
    if filmName != rollFilm { filmName = rollFilm }
    profile = p
    // A preset chosen is used whole, its calibration with it.
    useCalibration = true
    updateRollSlopes()
    refresh()
    updateThumbnails()
    saveProject()
  }
  /// The roll's film as it is called, past what a preset's name added to it (rolls saved before
  /// 0.19.2 took the name of the calibrated preset chosen for them).
  var rollFilm: String { FilmCalibration.film(filmName) }
  /// The film a preset is for: its data sheet's, or the film a calibrated one is named after. nil for
  /// the generic preset and one calibrated from it before calibrations took their roll's film name.
  static func film(of p: FilmProfile) -> String? {
    if p.id == "generic" { return nil }
    let film = FilmCalibration.film(p.name)
    return film == "本机标定胶片" || film == FilmProfile.builtins.first(where: { $0.id == "generic" })?.name ? nil : film
  }
  /// 全卷斜率估计 converts this roll: with the calibration in use the slopes are its own, and the
  /// estimate is only shown beside them.
  var slopeEstimateApplies: Bool { !(profile.offsets != nil && useCalibration) }
  /// Calibrated for how this roll is read: on the copy stand in this copy session, else on this scanner.
  func calibratedHere(_ p: FilmProfile) -> Bool {
    guard p.offsets != nil else { return false }
    return copyStandRoll ? p.name.hasSuffix(" · 翻拍 · \(copyBatch)") : p.name.hasSuffix(" · V850")
  }
  /// Whether `p` is one of the roll's film's presets, as the preset menu lists them first: its data
  /// sheet's, those calibrated for it, the generic one, and on this roll one calibrated from no known film.
  func isRollFilmPreset(_ p: FilmProfile) -> Bool {
    if p.id == "generic" || p.id == profile.id { return true }
    if let film = Self.film(of: p) { return FilmCatalog.fold(film) == FilmCatalog.fold(rollFilm) }
    return calibratedHere(p)
  }
  var rollPresets: [FilmProfile] { profiles.filter(isRollFilmPreset) }
  var otherPresets: [FilmProfile] { profiles.filter { !isRollFilmPreset($0) } }
  /// The preset `film` converts with on this roll, chosen as a film (from the shelf or by name):
  /// the newest calibrated for it here (in this copy session, or on this scanner), else `fallback`,
  /// its data sheet's or the generic one.
  /// The newest preset calibrated here (in this copy session, or on this scanner) for `film`.
  func calibration(for film: String) -> FilmProfile? {
    profiles.last { p in calibratedHere(p) && Self.film(of: p).map { FilmCatalog.fold($0) == FilmCatalog.fold(film) } == true }
  }
  /// What calibrating here names the preset: after the roll's film (on the copy stand with its copy
  /// session), so it is listed with the film; after the preset's film when the roll has none.
  var calibrationName: String {
    let copy = copyStandRoll, film = rollFilm
    if !film.isEmpty, film != FilmProfile.builtins.first(where: { $0.id == "generic" })?.name {
      return FilmCalibration.name(film: film, copyStand: copy, batch: copy ? copyBatch : nil)
    }
    return FilmCalibration.name(basedOn: profile, copyStand: copy, batch: copy ? copyBatch : nil)
  }
  /// What the roll converts with: its preset, or with the preset's calibration switched off the
  /// film it was calibrated from (`uncalibrated`).
  var conversionProfile: FilmProfile {
    var p = useCalibration || profile.offsets == nil ? profile : Self.uncalibrated(profile, among: profiles)
    // The chart shot on the roll's film, as 色卡 chose: its slopes (where no calibration is in use)
    // before the estimate, its colour matrix.
    if chartSlopes || chartColour, let chart = chartFilm {
      if chartSlopes, p.offsets == nil, chart.chartMeasured == true { (p.slopes, p.chartFirst) = (chart.slopes, true) }
      if chartColour, let m = chart.colorMatrix { p.colourInUse = m }
    }
    return p
  }
  /// The built-in film with a chart shot on it (`FilmProfile.chartMeasured`, `colorMatrix`) the roll
  /// is: its preset's film, or the film it was calibrated from, or the roll's film by name.
  var chartFilm: FilmProfile? {
    func charted(_ f: FilmProfile) -> Bool { f.offsets == nil && (f.chartMeasured == true || f.colorMatrix != nil) }
    let root = FilmCalibration.calibratedFrom(profile), film = FilmCalibration.film(filmName)
    return FilmProfile.builtins.first { charted($0) && ($0.id == profile.id || $0.id == root.id || $0.name == root.name || $0.name == film) }
  }
  /// 色卡's two switches for the roll, each a step of the undo history.
  func setChartSlopes(_ on: Bool) {
    guard on != chartSlopes, chartFilm?.chartMeasured == true else { return }
    recordEdit(on ? "用色卡斜率" : "不用色卡斜率")
    chartSlopes = on
    status = on ? "按色卡实测的斜率转换（先于全卷斜率估计）" : "不用色卡斜率：" + (estimatesSlopes ? "按全卷斜率估计" : "按预设")
    updateRollSlopes()
    refresh()
    updateThumbnails()
    saveProject()
  }
  func setChartColour(_ on: Bool) {
    guard on != chartColour, chartFilm?.colorMatrix != nil else { return }
    recordEdit(on ? "用色卡颜色矩阵" : "不用色卡颜色矩阵")
    chartColour = on
    status = on ? "按色卡拟合的颜色矩阵转换：灰不变，颜色按色卡转" : "不用色卡颜色矩阵"
    refresh()
    updateThumbnails()
    saveProject()
  }
  /// The film a calibrated preset was made from, as the presets hold it: its data sheet's slopes
  /// when it has one, with no neutral and no toe, so the roll's own estimate comes first again and
  /// auto white balance meets the channels' blacks. The generic preset when that film is gone.
  static func uncalibrated(_ p: FilmProfile, among profiles: [FilmProfile]) -> FilmProfile {
    guard p.offsets != nil else { return p }
    let root = FilmCalibration.calibratedFrom(p)
    let generic = FilmProfile.builtins.first { $0.id == "generic" }!
    return (profiles + FilmProfile.builtins).first { $0.id == root.id && $0.offsets == nil } ?? generic
  }
  /// Converts the roll with its calibrated preset, or as the film it was calibrated from; the
  /// preset stays as it is, chosen for the roll.
  func setUseCalibration(_ on: Bool) {
    guard on != useCalibration, profile.offsets != nil else { return }
    recordEdit(on ? "用标定" : "不用标定")
    useCalibration = on
    let film = Self.uncalibrated(profile, among: profiles)
    // Its 原片 frames had the calibration's neutral; without it they are balanced as 自动.
    let balanced = balanceUncalibrated()
    status = on ? "按「\(profile.name)」的标定转换" : "这一卷先不用标定：按 \(film.name) 转换" + (estimatesSlopes ? "，有全卷斜率估计时按它的斜率" : "的数据表")
      + (balanced > 0 ? "；\(balanced) 张原片改成自动（按灰像素）" : "")
    updateRollSlopes()
    refresh()
    updateThumbnails()
    saveProject()
  }
  /// Estimates channel slopes across each roll (`rollGroups`) and shares them with its frames, with
  /// 全卷斜率估计 on; off, clears them. They come after a calibrated preset, before the data sheet.
  /// Why the roll's slopes could not be estimated, by frame (`ImagePipeline.rollSlopeEstimate`).
  @Published private(set) var rollSlopesWhy = [UUID: String]()
  /// What the roll's check reads of each frame, from the same pass (`RollCheck`).
  @Published var frameFigures = [UUID: FrameFigures]()
  func updateRollSlopes(completion: (() -> Void)? = nil) {
    let snapshot = frames, film = conversionProfile, green = film.slopes.g, toe = film.toe, on = estimatesSlopes, blanks = blankFrameIDs
    let preview = (overview.map { "\(ObjectIdentifier($0).hashValue)" } ?? "-") + "|" + (overviewURL?.path ?? "-"), rollFormat = format
    rollSlopesRevision += 1
    let token = rollSlopesRevision
    estimateLock.withLock { estimateLatest = token }
    estimateQueue.async { [weak self] in
      guard let self else { return }
      var result = [UUID: RGB?](), why = [UUID: String](), figures = [UUID: FrameFigures]()
      func figure(_ f: FilmFrame, _ e: ImagePipeline.EdgeRatios) {
        figures[f.id] = FrameFigures(darkest: e.darkest, clearer: e.clearer, own: e.own.map { RGB(r: $0.r, g: 1, b: $0.b) },
          measuredBase: (f.adjustments.base ?? f.adjustments.rollBase) != nil)
      }
      // Slides have no layers' contrast to estimate: their dyes are the picture.
      // Blank frames have no film on them: no layers' contrast to measure.
      let groups = Self.rollGroups(snapshot, poolPictures: true).map({ $0.filter { $0.adjustments.inputIsNegative && !blanks.contains($0.id) } })
      let ids = Set(snapshot.map(\.id))
      self.keptEdges = self.keptEdges.filter { ids.contains($0.key) }
      let keys = on ? Dictionary(groups.joined().map { f in
        (f.id, Self.edgesKey(f, flare: self.flareOffset(f), preview: preview, format: rollFormat))
      }, uniquingKeysWith: { a, _ in a }) : [:]
      // Read from their files (a roll opened the first time, a base shared), the frames counted on
      // the bar once it takes more than half a second; from memory it is too quick to show.
      let started = Date(), total = keys.filter { self.keptEdges[$0.key]?.key != $0.value }.count
      var read = 0, shown = false
      func hideBar() {
        guard shown else { return }
        DispatchQueue.main.async { if self.positivesLoading?.what == "读取原图" { self.positivesLoading = nil } }
      }
      for members in groups where !members.isEmpty {
        guard on else {
          for f in members { result[f.id] = .some(nil) }
          continue
        }
        var edges = [ImagePipeline.EdgeRatios](), counted = [Adjustments]()
        for f in members {
          // A newer estimate wanted (another region drawn, a base picked): this one is left to it.
          guard self.estimateLock.withLock({ self.estimateLatest == token }) else {
            hideBar()
            return DispatchQueue.main.async { self.afterNewestEstimate(completion) }
          }
          guard let key = keys[f.id] else { continue }
          if let kept = self.keptEdges[f.id], kept.key == key {
            edges.append(kept.edges)
            counted.append(f.adjustments)
            figure(f, kept.edges)
            continue
          }
          let found = autoreleasepool { () -> ImagePipeline.EdgeRatios? in
            (try? self.source(for: f, maxDimension: 600)).map { ImagePipeline.shared.edgeRatios($0, settings: f.adjustments) }
          }
          read += 1
          if total >= 2 && Date().timeIntervalSince(started) > 0.5 {
            shown = true
            let progress = LoadProgress(done: read, total: total, what: "读取原图")
            DispatchQueue.main.async { if token == self.rollSlopesRevision { self.positivesLoading = progress } }
          }
          guard let found else { continue }
          self.keptEdges[f.id] = (key, found)
          edges.append(found)
          counted.append(f.adjustments)
          figure(f, found)
        }
        // The toe only bends from a measured film base, as in the conversion.
        let measured = counted.allSatisfy { ($0.base ?? $0.rollBase) != nil }
        let estimate = ImagePipeline.shared.rollSlopeEstimate(edges, greenSlope: green, toe: measured ? toe : nil)
        for f in members {
          result[f.id] = .some(estimate.slopes)
          if let reason = estimate.why { why[f.id] = reason }
        }
      }
      let wasShown = shown
      DispatchQueue.main.async {
        if wasShown, self.positivesLoading?.what == "读取原图" { self.positivesLoading = nil }
        // A newer estimate is on its way: the caller goes on once that one is in (until 0.23.8 at
        // once, its slopes not yet on the frames).
        guard token == self.rollSlopesRevision else { return self.afterNewestEstimate(completion) }
        self.rollSlopesWhy = why
        if self.frameFigures != figures { self.frameFigures = figures }
        // All at once: each change of `frames` is published (and its didSet runs), a dozen a roll.
        var all = self.frames, changed = false
        for i in all.indices {
          if let slopes = result[all[i].id], all[i].adjustments.rollSlopes != slopes {
            all[i].adjustments.rollSlopes = slopes
            changed = true
          }
        }
        if changed { self.frames = all }
        // The same as saved (a roll opened again): nothing to convert, show or save again.
        if changed {
          self.refresh()
          self.updateThumbnails()
          self.saveProject()
          // New slopes put the roll's exposures elsewhere: its print with them.
          self.updateRollPrint()
        }
        completion?()
        let waiting = self.estimateWaiters
        self.estimateWaiters = []
        waiting.forEach { $0() }
      }
    }
  }
  /// Callers of an estimate a newer one took the place of, told when the newest is in.
  private var estimateWaiters = [() -> Void]()
  private func afterNewestEstimate(_ completion: (() -> Void)?) {
    if let completion { estimateWaiters.append(completion) }
  }
  /// The roll's slope estimate runs on a queue of its own, not the render queue: a base picked or a
  /// region drawn shows at once, with the slopes before, and again if they changed. Each frame's
  /// edges are kept by what they were read from (`edgesKey`), so only the frames changed are read
  /// again (until 0.23.8 every frame of the roll was, and the frame shown waited behind them all).
  let estimateQueue = DispatchQueue(label: "epscan.estimate", qos: .userInitiated, autoreleaseFrequency: .workItem)
  /// Each frame's edges as last read for the estimate; only on `estimateQueue`.
  private var keptEdges = [UUID: (key: String, edges: ImagePipeline.EdgeRatios)]()
  /// The estimate asked for last, read from `estimateQueue` so an older one stops early.
  private let estimateLock = NSLock()
  private var estimateLatest = 0
  /// What a frame's edges for the estimate are read from: its pixels as read (files, crop, turns,
  /// the copy light's fall-off and unmixing, dust, the scanner's levels and flare), the part read
  /// and the base they are taken against. Not its print, balance or slopes.
  static func edgesKey(_ frame: FilmFrame, flare: RGB?, preview: String, format: FilmFormat) -> String {
    var f = frame
    (f.name, f.enabled) = ("", true)
    let flat = f.flatField.map { "\($0.width)x\($0.height)-\($0.values.reduce(0, +))" } ?? "-"
    f.flatField = nil
    let a = frame.adjustments
    var kept = Adjustments()
    (kept.inputGamma, kept.inputIsNegative, kept.reversal, kept.monochrome, kept.filmEdges) = (a.inputGamma, a.inputIsNegative, a.reversal, a.monochrome, a.filmEdges)
    (kept.base, kept.rollBase, kept.analysisRegion) = (a.base, a.rollBase, a.analysisRegion)
    (kept.rotation, kept.flipHorizontal, kept.angle) = (a.rotation, a.flipHorizontal, a.angle)
    // The crop, read while the region follows it (`ImagePipeline.followedCrop`).
    if a.analysisRegion == nil, a.regionFollowsCrop == true { (kept.regionFollowsCrop, kept.composition) = (true, a.composition) }
    f.adjustments = kept
    // Its dust and repairs hashed, as the analysis key has them (`spotsKey`).
    let spots = spotsKey(f.dust, f.heals)
    (f.dust, f.heals) = (nil, nil)
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    // Unencodable, it matches nothing.
    let frameKey = (try? encoder.encode(f)).map { String(decoding: $0, as: UTF8.self) + spots } ?? UUID().uuidString
    return [frameKey, flat, flare.map { "\($0.values)" } ?? "-", preview, "\(format)"].joined(separator: "|")
  }
  /// The selected frame has others in its roll to share a white balance or levels with: a scan's
  /// frames, a strip file's; a picture that is a file each is a roll of its own.
  var selectedSharesRoll: Bool {
    guard let selected else { return false }
    return (Self.rollGroups(frames, poolPictures: false).first { $0.contains { $0.id == selected.id } }?.count ?? 1) > 1
  }
  /// One white balance for the selected frame's roll, `on` or off for every frame of it; one edit.
  func setSharedBalance(_ on: Bool) {
    setShared(on ? "整卷同一白平衡" : "每张单独白平衡", on) { $0.sharedBalance = on ? true : nil }
  }
  /// 自动白色 / 黑色 for the selected frame (`ImagePipeline.autoEnds`): its brightest 0.1% just at
  /// white and its darkest just at black, from the tones the single view last counted; one edit.
  /// 自动白色、黑色 (the AI's auto_whites_blacks), from 0.24.3 色阶's 自动 set to 按最亮、最暗的通道:
  /// the brightest channel's lightest to white and the darkest's darkest to black, as the frame changes.
  func autoWhitesBlacks() {
    guard selected != nil else { return }
    change("自动：按最亮、最暗的通道", separate: true) { $0.endsWay = .old }
    status = "色阶的自动：按最亮、最暗的通道 · ⌘Z 撤销"
  }
  func setSharedLevels(_ on: Bool) {
    setShared(on ? "整卷同一色阶" : "每张单独色阶", on) { $0.sharedLevels = on ? true : nil }
  }
  private func setShared(_ name: String, _ on: Bool, _ apply: (inout Adjustments) -> Void) {
    guard let selected else { return }
    let roll = Self.rollGroups(frames, poolPictures: false).first { $0.contains { $0.id == selected.id } } ?? [selected]
    let ids = Set(roll.map(\.id))
    recordEdit(name)
    for i in frames.indices where ids.contains(frames[i].id) { apply(&frames[i].adjustments) }
    status = on ? name + "：按整卷一起统计…" : name
    if on {
      updateRollPrint()
    } else {
      refresh()
      updateThumbnails()
      saveProject()
    }
  }
  /// The print of every roll printed as one, from its frames together, apart from the main thread.
  func updateRollPrint(completion: (() -> Void)? = nil) {
    let snapshot = frames, p = conversionProfile, blanks = blankFrameIDs
    rollPrintRevision += 1
    let token = rollPrintRevision
    guard snapshot.contains(where: { $0.adjustments.printsWithRoll }) else {
      completion?()
      return
    }
    renderQueue.async {
      var result = [UUID: RollPrint?]()
      for group in Self.rollGroups(snapshot, poolPictures: false) where group.contains(where: { $0.adjustments.printsWithRoll }) {
        // Blank frames print as nothing: left out of the roll's print.
        let members = group.filter { !blanks.contains($0.id) }
        guard !members.isEmpty else { continue }
        let inputs = members.compactMap { f in
          (try? self.source(for: f, maxDimension: 600)).map { (image: $0, settings: f.adjustments) }
        }
        let print = ImagePipeline.shared.rollPrint(inputs, profile: p)
        for f in members { result[f.id] = .some(print) }
      }
      DispatchQueue.main.async {
        guard token == self.rollPrintRevision else {
          completion?()
          return
        }
        var changed = false
        for i in self.frames.indices {
          if let print = result[self.frames[i].id], self.frames[i].adjustments.rollPrint != print {
            self.frames[i].adjustments.rollPrint = print
            changed = true
          }
        }
        if let s = self.selected?.adjustments, s.printsWithRoll {
          let what = [s.sharedBalance == true ? "白平衡" : nil, s.sharedLevels == true ? "黑白两端" : nil].compactMap { $0 }.joined(separator: "和")
          self.status = "整卷 \(result.count) 张共用一个\(what)"
        }
        if changed {
          self.refresh()
          self.updateThumbnails()
          self.saveProject()
        }
        completion?()
      }
    }
  }
  func importProfile() {
    let p = NSOpenPanel()
    p.allowedContentTypes = [.json]
    p.allowsMultipleSelection = false
    guard p.runModal() == .OK, let url = p.url else { return }
    do {
      let profile = try JSONDecoder().decode(FilmProfile.self, from: Data(contentsOf: url))
      try profile.validate()
      keepProfile(profile)
      chooseProfile(profile)
    } catch { errorText = error.localizedDescription }
  }
  /// Adds a preset to the list and to settings, replacing one with the same ID.
  func keepProfile(_ profile: FilmProfile) {
    preferences.customProfiles.removeAll { $0.id == profile.id }
    preferences.customProfiles.append(profile)
    profiles = FilmProfile.builtins + preferences.customProfiles
  }
  func exportProfile(_ profile: FilmProfile) {
    let panel = NSSavePanel()
    panel.allowedContentTypes = [.json]
    panel.nameFieldStringValue = profile.id + ".json"
    guard panel.runModal() == .OK, let url = panel.url else { return }
    do {
      let e = JSONEncoder()
      e.outputFormatting = [.prettyPrinted, .sortedKeys]
      try e.encode(profile).write(to: url, options: .atomic)
    } catch { errorText = error.localizedDescription }
  }
  /// The picked neutrals' frames all have their base measured, so the data sheet's toe can be used.
  var calibrationMeasured: Bool {
    calibrationPoints.allSatisfy { point in
      frames.first { $0.id == point.frame }.map { ($0.adjustments.base ?? $0.adjustments.rollBase) != nil } ?? false
    }
  }
  /// The line the picked neutrals make, as the preset would be made from them; nil while they make none.
  var calibrationFit: FilmCalibration.Fit? {
    try? FilmCalibration.fit(calibrationPoints, greenSlope: profile.slopes.g, curve: calibrationMeasured ? profile.dataSheetToe : nil)
  }
  /// The neutral points the preset in use was calibrated from, from what it kept of each (presets
  /// made before it kept that only say where): what the 3D view shows while none are picked.
  var presetNeutralPoints: [NeutralPoint] {
    // Let go of with 「清除」: calibrating starts from none.
    guard declinedCalibration != profile.id else { return [] }
    return (profile.spots ?? []).compactMap { s in
      guard let value = s.value, let base = s.base else { return nil }
      return NeutralPoint(frame: s.frame, value: value, base: base, gamma: s.gamma ?? 1, at: CGPoint(x: s.x, y: s.y),
        name: frames.first { $0.id == s.frame }?.name ?? s.name, reading: s.reading)
    }
  }
  /// Their line, fitted as the preset was.
  var presetNeutralFit: FilmCalibration.Fit? {
    try? FilmCalibration.fit(presetNeutralPoints, greenSlope: profile.slopes.g, curve: calibrationMeasured ? profile.dataSheetToe : nil)
  }
  /// Solves this scanner's preset for the current film from the picked neutral points, keeps it
  /// and applies it to the project. The current preset supplies the film and the green slope.
  /// The points as their frames read now, for making the preset: each one's reading moved from the
  /// crosstalk and flat field it came through to its frame's (`relit`, as a change of crosstalk moves
  /// a picked base), and its base the one the frame converts with now. Picked over a while, with the
  /// base picked again or the light calibrated anew between, they are all read one way (the user's
  /// call, 2026-11-14). A point on a frame not in this roll, or whose flat field is gone, stays as
  /// it was read; `kept` counts them.
  func uniformPoints(_ points: [NeutralPoint]) -> (points: [NeutralPoint], kept: Int) {
    var bases = [UUID: RGB](), kept = 0
    let out = points.map { p -> NeutralPoint in
      guard let f = frames.first(where: { $0.id == p.frame }) else { kept += 1; return p }
      var q = p
      if let r = p.reading, let at = p.at, r.crosstalk != f.crosstalk || r.flatID != f.flatID {
        let from = resolvedFlat(r.flatID, crosstalk: r.crosstalk)
        if r.flatID == nil || r.flatID == Self.noFlat || from != nil {
          q.value = Self.relit(p.value, at: at, from: (r.crosstalk, from), to: (f.crosstalk, f.flatField))
          q.reading = PointReading(crosstalk: f.crosstalk, flatID: f.flatID)
        } else {
          kept += 1
          return p
        }
      }
      if bases[f.id] == nil, let small = try? source(for: f, maxDimension: 600) {
        bases[f.id] = ImagePipeline.shared.analyze(small, settings: f.adjustments, profile: profile).base
      }
      if let base = bases[f.id] { q.base = base }
      return q
    }
    return (out, kept)
  }
  /// `keepPicking`: made as points are picked, the picker stays on for the next.
  func makeScannerPreset(keepPicking: Bool = false) {
    do {
      let measured = calibrationMeasured
      // All read one way: as their frames read now.
      let (points, kept) = uniformPoints(calibrationPoints)
      let fit = try FilmCalibration.fit(points, greenSlope: profile.slopes.g, curve: measured ? profile.dataSheetToe : nil)
      let copy = copyStandRoll
      // How the points' frames were read: the slopes hold for that reading.
      let readings = Set(points.compactMap { p in frames.first { $0.id == p.frame }.map { $0.crosstalk != nil } })
      // Where they were picked and what was read there, kept with the preset: marked on their
      // frames, and taken up again to add points to (`resumeCalibration`).
      let spots = points.compactMap { p in
        p.at.map { at in
          CalibrationSpot(
            frame: p.frame, name: frames.first { $0.id == p.frame }?.name ?? p.name ?? "?", x: at.x, y: at.y,
            value: p.value, base: p.base, gamma: p.gamma, reading: p.reading)
        }
      }
      let made = FilmCalibration.profile(
        from: fit, basedOn: profile, points: points.count,
        scanner: copy ? (camera.model.isEmpty ? "A7R IV" : camera.model) : scanner.name, copyStand: copy,
        unmixed: readings.count == 1 ? readings.first : nil, spots: spots.isEmpty ? nil : spots, batch: copy ? copyBatch : nil,
        named: calibrationName)
      try made.validate()
      // What it replaces: this copy session's preset for the film, or the one taken up again.
      let replaced = (copy ? preferences.customProfiles.last { $0.offsets != nil && $0.name == made.name } : nil)
        ?? resumedCalibration.flatMap { id in preferences.customProfiles.first { $0.id == id } }
      // Calibrating a copy session again replaces its preset, so the menu holds one for each session;
      // points added to a preset taken up again replace that one. Projects that used the old one
      // keep their own copy.
      if copy { preferences.customProfiles.removeAll { $0.offsets != nil && $0.name == made.name } }
      if let resumed = resumedCalibration { preferences.customProfiles.removeAll { $0.offsets != nil && $0.id == resumed } }
      keepProfile(made)
      calibrationPoints = []
      resumedCalibration = nil
      showCalibrationPoints = true
      if tool == .calibrate && !keepPicking { tool = .select }
      chooseProfile(made)
      // Made again under the same name, it says so: the menu shows the same name as before.
      let before = replaced.map { old -> String in
        let parts = old.publication.components(separatedBy: " · ")
        return parts.count >= 4 ? "\(parts[2]) 用 \(parts[3])生成的" : "之前的"
      }
      status = String(
        format: "%@ · R %.3f · G %.3f · B %.3f · 残差 %.3f D",
        before.map { "已更新预设「\(made.name)」，替换了\($0)那一个（用过它的卷各自留着副本）" } ?? "已生成预设「\(made.name)」",
        fit.slopes.r, fit.slopes.g, fit.slopes.b, fit.residual)
        + (kept > 0 ? " · \(kept) 个点在别的卷上或平场已不在，按取点时的读数算" : "")
    } catch { errorText = error.localizedDescription }
  }
  /// The points picked cleared, or, with none, the preset's own let go: calibrating starts from
  /// no points, not from the preset's again, until another preset is chosen.
  func clearCalibration() {
    if calibrationPoints.isEmpty ? resumableCalibration != nil : resumedCalibration == profile.id { declinedCalibration = profile.id }
    calibrationPoints = []
    resumedCalibration = nil
    if tool == .calibrate { useTool(.select) }
  }
  /// The preset whose points 「清除」 let go of, this session.
  private var declinedCalibration: String?
  /// Point `i` of the list (`calibrationRows`) taken out; one of the preset's takes its points up
  /// first, so making the preset again replaces it without that one.
  func removeCalibrationPoint(at i: Int) {
    if calibrationPoints.isEmpty, resumableCalibration != nil { resumeCalibration() }
    guard calibrationPoints.indices.contains(i) else { return }
    calibrationPoints.remove(at: i)
    status = "去掉了中性点 \(i + 1)，还有 \(calibrationPoints.count) 个 · 点「完成取点」重新生成"
  }
  /// The neutral points as the calibration panel lists them: those being picked, else those the
  /// preset in use was made from; with each one's frame, its green density above the base, and
  /// how far it lies off the line through them all (red or blue, the larger), where known.
  var calibrationRows: [(frame: UUID, name: String, green: Double?, off: Double?)] {
    let picking = !calibrationPoints.isEmpty
    let points = picking ? calibrationPoints : presetNeutralPoints
    let fit = picking ? calibrationFit : presetNeutralFit
    func name(_ frame: UUID, _ kept: String?) -> String { frames.first { $0.id == frame }?.name ?? kept ?? "?" }
    // A preset from before it kept each point's reading: where they were, without figures.
    if !picking, declinedCalibration != profile.id, let spots = profile.spots, points.count < spots.count {
      return spots.map { (frame: $0.frame, name: name($0.frame, $0.name), green: nil, off: nil) }
    }
    return points.map { p in
      (frame: p.frame, name: name(p.frame, p.name), green: p.density[1],
       off: fit.map { f in p.misfit(slopes: f.slopes, offsets: f.offsets, toe: f.toe).map(abs).max() ?? 0 })
    }
  }
  /// The calibrated preset whose points were taken up again (`resumeCalibration`): making the
  /// preset then replaces it.
  private(set) var resumedCalibration: String?
  /// How many points the calibrated preset in use was made from, when none are being picked and
  /// they can be taken up again: it says where they were, and making it again here gives the same
  /// preset — on the copy stand this copy session's (another session's, chosen from the menu, stays
  /// as it is), else this scanner's.
  var resumableCalibration: Int? {
    guard calibrationPoints.isEmpty, declinedCalibration != profile.id, whyNotTakenUp(profile) == nil else { return nil }
    return profile.spots?.count
  }
  /// Why the calibration preset `p` was made from cannot be taken up on the roll open; nil when it
  /// can: a calibrated preset that says where its points were, and, made again here, the same one.
  func whyNotTakenUp(_ p: FilmProfile) -> String? {
    guard p.offsets != nil else { return "只有本机或翻拍标定的预设才有中性点。" }
    guard let spots = p.spots, !spots.isEmpty else { return "这个预设没有记下中性点在哪里。" }
    guard !(frames.isEmpty && sessionURL == nil) else { return "先打开一卷。" }
    let copy = p.publication.hasPrefix("翻拍标定")
    if copy != copyStandRoll {
      return copy ? "这是翻拍的预设，要在翻拍的卷里接着标定。" : "这是扫描仪的预设，要在扫描的卷里接着标定。"
    }
    if copy && !p.name.hasSuffix(" · 翻拍 · \(copyBatch)") {
      return "这是另一次翻拍的预设，要在那次翻拍的卷里接着标定；在这一卷生成会用这一卷的名字。"
    }
    return nil
  }
  /// Takes up `p`'s calibration on the roll open, from the presets table: the roll converts with
  /// `p`, its points come back, and the picker is on for more.
  func takeUpCalibration(_ p: FilmProfile) {
    guard whyNotTakenUp(p) == nil, calibrationPoints.isEmpty else { return }
    if profile.id != p.id { chooseProfile(p) }
    resumeCalibration()
    useTool(.calibrate)
  }
  /// Takes up the calibration the preset in use was made from: its points back as picked, to add
  /// more to and make the preset again, which then replaces it. A point the preset kept only the
  /// spot of (presets from 0.11.1 and before) is read again there, when its frame is in this roll,
  /// with the base that frame converts with; one on another roll's frame is left out, and said so.
  func resumeCalibration() {
    guard resumableCalibration != nil, let spots = profile.spots else { return }
    let pipe = ImagePipeline.shared
    var read = [UUID: (samples: Samples, base: RGB)]()
    var points = [NeutralPoint](), missing = 0
    for s in spots {
      let at = CGPoint(x: s.x, y: s.y)
      if let value = s.value, let base = s.base {
        points.append(NeutralPoint(frame: s.frame, value: value, base: base, gamma: s.gamma ?? 1, at: at, name: frames.first { $0.id == s.frame }?.name ?? s.name,
          reading: s.reading))
        continue
      }
      guard let frame = frames.first(where: { $0.id == s.frame }) else { missing += 1; continue }
      let crop = frame.rect
      let x = (s.x - crop.x) / max(1e-9, crop.width), y = (s.y - crop.y) / max(1e-9, crop.height)
      guard (0...1).contains(x), (0...1).contains(y) else { missing += 1; continue }
      if read[frame.id] == nil {
        guard let source = try? self.source(for: frame, maxDimension: 2000),
          let small = try? self.source(for: frame, maxDimension: 600)
        else { missing += 1; continue }
        let analysed = pipe.analyze(small, settings: frame.adjustments, profile: profile).base
        read[frame.id] = (pipe.samples(source, maxDimension: 2000), analysed)
      }
      guard let (r, base) = read[frame.id] else { missing += 1; continue }
      let px = Int(x * Double(r.width)), py = Int(y * Double(r.height))
      let radius = max(1, min(3, Int(Double(min(r.width, r.height)) * 0.006)))
      var sum = [0.0, 0.0, 0.0], n = 0.0
      for dy in -radius...radius {
        for dx in -radius...radius {
          let v = r.pixel(px + dx, py + dy).values
          for c in 0..<3 { sum[c] += v[c] }
          n += 1
        }
      }
      points.append(NeutralPoint(
        frame: frame.id, value: RGB(sum.map { $0 / n }), base: base, gamma: frame.adjustments.inputGamma, at: at, name: frame.name,
        reading: PointReading(crosstalk: frame.crosstalk, flatID: frame.flatID)))
    }
    calibrationPoints = points
    resumedCalibration = points.isEmpty ? nil : profile.id
    showCalibrationPoints = true
    status = "接着「\(profile.name)」标定：已取 \(points.count) 个中性点"
      + (missing > 0 ? " · 另有 \(missing) 个在别的卷或画面外，读不回来，没有算进去" : "")
      + " · 再点选中性灰加点，然后点「完成取点」重新生成"
  }

  // MARK: Scanner calibration (IT8)

  /// The target's reference data, while a scan of it is marked and measured.
  @Published var it8Reference: IT8Reference?
  /// Points clicked on the selected frame, in 0–1 of its raw image, in `IT8Layout.marks` order.
  @Published var it8Marks = [CGPoint]()
  /// The overview as statistics and the contact view use it: a 48-bit preview loses its stray light.
  func overviewWorkingCopy(_ image: CGImage, backend: String?) -> CGImage {
    guard backend == "epson2-linear-v1", preferences.removeFlare, let offset = preferences.scannerCalibration?.offset else { return image }
    return ImagePipeline.shared.removingFlare(offset, from: image)
  }
  func importIT8Reference() {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.plainText, .text]
    panel.message = "选择与色卡批号一致的 IT8.7/1 参考文件（如 MONT45.2022.07.txt）"
    guard panel.runModal() == .OK, let url = panel.url else { return }
    do {
      let text = try String(contentsOf: url, encoding: .isoLatin1)
      it8Reference = try IT8Reference.parse(text, name: url.deletingPathExtension().lastPathComponent)
      status = "已读入参考文件「\(it8Reference!.name)」· \(it8Reference!.batch)"
    } catch { errorText = error.localizedDescription }
  }
  func startIT8Marking() {
    guard it8Reference != nil, selected != nil else { return }
    it8Marks = []
    useTool(.it8)
    status = "在色卡上依次点：\(IT8Layout.marks.joined(separator: "、"))"
  }
  func undoIT8Mark() {
    guard !it8Marks.isEmpty else { return }
    it8Marks.removeLast()
  }
  /// Measures the scanner on the selected frame, a scan of the target, from the six points.
  func measureIT8() {
    guard let reference = it8Reference, let frame = selected, it8Marks.count == IT8Layout.marks.count else { return }
    do {
      let readings = try IT8Layout.sample(try source(for: frame, full: true, raw: true), marks: it8Marks)
      let result = try ScannerCalibration.measure(readings, reference: reference)
      // A copy of the target measures the copy stand, kept with the exposure it was taken at.
      if frame.sensorRead == true, frame.adjustments.inputGamma == 1, let path = frame.sourcePath {
        let exposure = PhotoInfo.exposure(PhotoInfo.file(for: frame) ?? URL(fileURLWithPath: path))
        preferences.copyFlare = CopyFlare(calibration: result, exposure: exposure)
        it8Marks = []
        useTool(.select)
        reapplyScannerCalibration()
        status = String(
          format: "已标定翻拍杂散光 · R %.2f%% · G %.2f%% · B %.2f%% · 灰阶误差 %.3f → %.3f D",
          result.flare.r * 100, result.flare.g * 100, result.flare.b * 100, result.grayErrorBefore, result.grayError)
          + (exposure == nil ? " · 这张没有曝光信息，扣不了：请用相机原片" : "")
        return
      }
      preferences.scannerCalibration = result
      it8Marks = []
      useTool(.select)
      reapplyScannerCalibration()
      status = String(
        format: "已标定扫描仪 · 杂散光 R %.2f%% · G %.2f%% · B %.2f%% · 灰阶误差 %.3f → %.3f D",
        result.flare.r * 100, result.flare.g * 100, result.flare.b * 100, result.grayErrorBefore, result.grayError)
    } catch { errorText = error.localizedDescription }
  }
  func removeScannerCalibration() {
    preferences.scannerCalibration = nil
    reapplyScannerCalibration()
  }
  /// The open project read again, so every frame, the film base and the thumbnails take the
  /// calibration in or out.
  func reapplyScannerCalibration() {
    guard let project = sessionURL?.appendingPathComponent(projectFileName), FileManager.default.fileExists(atPath: project.path)
    else { return }
    saveProject()
    let keep = selectedID
    loadProject(project)
    if let keep, frames.contains(where: { $0.id == keep }) { select(keep) }
  }
  /// `maxDimension` overrides the preview size, for statistics that need less. `raw` leaves the
  /// scanner's stray light in, for measuring it.
  func source(for frame: FilmFrame, full: Bool = false, maxDimension: Int? = nil, raw: Bool = false) throws -> CGImage {
    let image = healed(dustFilled(try uncorrectedSource(for: frame, full: full, maxDimension: maxDimension), frame), frame)
    return raw ? image : corrected(image, frame, scan: Self.readsScan(frame))
  }
  /// What dust is looked for on: the frame's pixels as read, its dust not filled, and a copy shot's
  /// not unmixed. The unmix is pixel by pixel, so the spots found fill the unmixed frame where they
  /// are; but it takes a third of blue out of green, and a speck, which reads densest in blue, comes
  /// out up to half fainter in green and under the grain there (three copies of the author's: 6 / 21 /
  /// 9 found unmixed, 17 / 28 / 16 not).
  func dustFreeSource(for frame: FilmFrame, full: Bool, maxDimension: Int? = nil) throws -> CGImage {
    var mixed = frame
    mixed.crosstalk = nil
    mixed.flatField = nil
    return try uncorrectedSource(for: mixed, full: full, maxDimension: maxDimension)
  }
  /// Whether a frame's pixels come from its own scan, rather than the preview or an imported file.
  static func readsScan(_ frame: FilmFrame) -> Bool { frame.sourcePath == nil && frame.scanPath != nil && frame.hasFullResolution }
  /// A scan put on its preview's scale, then its stray light taken out, in one step.
  private func corrected(_ image: CGImage, _ frame: FilmFrame, scan: Bool) -> CGImage {
    let levels = scan ? frame.levels.flatMap { $0.usable ? $0 : nil } : nil
    let flare = flareOffset(frame)
    guard levels != nil || flare != nil else { return image }
    let scale = levels?.scale ?? RGB(r: 1, g: 1, b: 1), bias = levels?.bias ?? RGB(r: 0, g: 0, b: 0)
    let f = flare ?? RGB(r: 0, g: 0, b: 0)
    return ImagePipeline.shared.leveled(image, scale: scale, bias: RGB((0..<3).map { bias.values[$0] - f.values[$0] }))
  }
  /// Whether a frame's scan can be put on its preview's scale: this app's linear scans, against
  /// a 48-bit preview of the same holder.
  func canRegister(_ frame: FilmFrame) -> Bool {
    Self.readsScan(frame) && preview(previewIndex(of: frame))?.backend == "epson2-linear-v1" && frame.adjustments.inputGamma == 1
  }
  /// Measures a scan against the preview; `unmeasured` when its levels cannot be told apart.
  func measureLevels(_ frame: FilmFrame) -> LevelRegistration? {
    guard canRegister(frame), let path = frame.scanPath, let url = previewURL(of: frame),
      let scan = try? ImagePipeline.shared.loadDecoded(URL(fileURLWithPath: path)), let preview = try? overviewCache.image(url)
    else { return nil }
    return LevelRegistration.measure(scan: scan, footprint: frame.captureRect, preview: preview, region: frame.rect) ?? .unmeasured
  }
  /// Scans in a project from before 0.4.9 have no measured levels; they are measured against the
  /// preview once, then the frames are converted again. `wait` measures before returning.
  func registerMissingLevels(wait: Bool = false) {
    let pending = frames.filter { $0.levels == nil && canRegister($0) }
    guard !pending.isEmpty else { return }
    let project = sessionURL
    let measure = { pending.compactMap { f in self.measureLevels(f).map { (f.id, $0) } } }
    let apply = { (results: [(UUID, LevelRegistration)]) in
      guard self.sessionURL == project else { return }
      for (id, levels) in results { if let i = self.frames.firstIndex(where: { $0.id == id }) { self.frames[i].levels = levels } }
      let aligned = results.filter { $0.1.usable }.count
      self.status = "已把 \(aligned) 张正式扫描对齐到预览" + (aligned < results.count ? " · \(results.count - aligned) 张无法对齐，保持原样" : "")
      self.saveProject()
      self.updateRollSlopes()
      self.refresh()
      self.updateThumbnails()
    }
    if wait { apply(measure()) } else { renderQueue.async { let r = measure(); DispatchQueue.main.async { apply(r) } } }
  }
  /// The stray light to take out of a frame's readings: this app's linear scans and previews, while
  /// a scanner calibration is in use. Imported files and older 24-bit scans keep what they read.
  func flareOffset(_ frame: FilmFrame) -> RGB? {
    guard preferences.removeFlare, frame.adjustments.inputGamma == 1 else { return nil }
    // This app's linear scans: the scanner's, as measured.
    if frame.sourcePath == nil { return preferences.scannerCalibration?.offset }
    // A copy read from the sensor: the copy stand's, at the copy's own exposure.
    guard frame.sensorRead == true, let copy = preferences.copyFlare, let path = frame.sourcePath else { return nil }
    // The camera's file has the exposure; the decoded TIFF beside it has no EXIF (until 0.22.4 the
    // flare was never taken off for that).
    return copy.offset(at: copyExposure(PhotoInfo.file(for: frame)?.path ?? path))
  }
  /// Each copy's exposure from its EXIF, read once.
  private var copyExposures = [String: Double?]()
  private let copyExposureLock = NSLock()
  /// Also from the export's queue.
  /// A copy's exposure as if read from its EXIF, for tests.
  func setCopyExposure(_ path: String, _ value: Double?) { copyExposureLock.withLock { copyExposures[path] = value } }
  /// The copies' exposures read ahead, all at once (`copyExposure` reads each once, as asked for:
  /// a roll of copies opened read a dozen camera files one after another on the main thread, some
  /// 90 ms, before the roll showed). Read off the main thread as a roll opens from the library.
  func readCopyExposures(_ frames: [FilmFrame]) {
    let paths = Set(frames.filter { $0.sensorRead == true && $0.sourcePath != nil }.compactMap { f in PhotoInfo.file(for: f)?.path ?? f.sourcePath })
    let unknown = copyExposureLock.withLock { Array(paths.filter { !copyExposures.keys.contains($0) }) }
    DispatchQueue.concurrentPerform(iterations: unknown.count) { i in _ = copyExposure(unknown[i]) }
  }
  func copyExposure(_ path: String) -> Double? {
    if let known = copyExposureLock.withLock({ copyExposures[path] }) { return known }
    let read = PhotoInfo.exposure(URL(fileURLWithPath: path))
    copyExposureLock.withLock { copyExposures[path] = read }
    return read
  }
  /// Files read to render from, at a size, kept so that a slider dragged over a frame does not
  /// read its 300 MB TIFF again each step (a quarter of a second, more the first time): the last
  /// few, never a full-resolution one, which the zoom keeps on its own.
  ///
  /// At full resolution the file is decoded once into memory: left to be read as it is drawn,
  /// Core Image reads it again for each tile it renders, and a 60-megapixel frame took 11 s to
  /// analyse and 11 more to render, against well under a second each decoded.
  private let readLock = NSLock()
  private var read = [(key: String, image: CGImage)]()
  ///
  /// With `crosstalk` and `flat`, the copy light's crosstalk and then its fall-off are taken out as
  /// the file is read, so whatever is measured on the picture measures it without.
  private func load(_ url: URL, maxDimension: Int?, crosstalk: Crosstalk? = nil, flat: FlatField? = nil) throws -> CGImage {
    let pipe = ImagePipeline.shared
    func unmixed(_ image: CGImage) -> CGImage { pipe.corrected(image, crosstalk: crosstalk, flat: flat) }
    guard let maxDimension else { return unmixed(try pipe.loadDecoded(url)) }
    let key = "\(url.path)@\(maxDimension)" + (crosstalk.map { "-\($0.m)" } ?? "")
      + (flat.map { "-flat\($0.width)x\($0.height)-\($0.values.reduce(0, +))" } ?? "")
    readLock.lock()
    // A read used again goes first again: the frame shown, read by each of its renders, stays
    // while a pass over the roll reads every other frame.
    let found = read.firstIndex { $0.key == key }
    let kept = found.map { read[$0].image }
    if let found, found > 0 { read.insert(read.remove(at: found), at: 0) }
    readLock.unlock()
    if let kept { return kept }
    let image = unmixed(try pipe.load(url, maxDimension: maxDimension))
    readLock.lock()
    read.removeAll { $0.key == key }
    read.insert((key, image), at: 0)
    // The frame shown and the two either side of it, read ahead, and the small copies the roll's
    // estimates read of every frame: kept by the memory they take, the newest first. Four kept
    // whatever their size, a copy session's 600-pixel reads pushed out the 3000-pixel frames
    // shown, and each pass decoded the 367 MB files again.
    trimReads(to: Self.readBudget)
    readLock.unlock()
    return image
  }
  /// The reads past `budget` let go, the least recently used first; the newest always kept
  /// (`readLock` held).
  private func trimReads(to budget: Int) {
    var bytes = 0
    var keep = 0
    for entry in read {
      bytes += entry.image.bytesPerRow * entry.image.height
      if keep > 0 && bytes > budget { break }
      keep += 1
    }
    read.removeLast(read.count - keep)
  }
  /// The memory the files read are kept in: a forty-eighth of the Mac's, 256 to 768 MB; 341 MB on
  /// 16 GB, the frame shown, the two either side of it and the roll's small copies. It was a
  /// sixteenth (1 GB on 16 GB, every frame of a 14-frame copy roll at 3000 pixels), when a frame
  /// missed was decoded from its 367 MB file again; it is read from its small copy now
  /// (`Proxies`), some 30 ms a frame. A frame switch, made ahead, is as quick (23 ms); a pass over
  /// a 14-frame roll takes 2.0 s rather than 1.6; 340 MB less is kept.
  nonisolated(unsafe) static var readBudget = min(max(Int(ProcessInfo.processInfo.physicalMemory / 48), 256 << 20), 768 << 20)
  /// The reads kept while the system is short of memory: the frame shown and little else.
  nonisolated(unsafe) static var pressedReadBudget = 96 << 20
  /// The system's memory pressure, watched for as long as the model is (`relieveMemory`).
  private var memoryWatch: DispatchSourceMemoryPressure?
  func watchMemory() {
    guard memoryWatch == nil else { return }
    let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
    source.setEventHandler { [weak self, weak source] in
      guard let self, let event = source?.data else { return }
      self.relieveMemory(critical: event.contains(.critical))
    }
    source.activate()
    memoryWatch = source
  }
  /// How many times the memory kept to be quicker was let go, for the self-test.
  private(set) var memoryRelieved = 0
  /// What the files read and kept take, for the self-test.
  var readKeptBytes: Int { readLock.withLock { read.reduce(0) { $0 + $1.image.bytesPerRow * $1.image.height } } }
  /// What is kept only to be quicker let go, the system being short of memory: on 16 GB with a
  /// browser and the app's roll open, what it kept was compressed and decompressed again to be
  /// used, slower than reading it again. Kept: the frame shown and what its render needs, the
  /// film strip's positives, the light table's page shown. With `critical`, the frame made ahead
  /// too.
  func relieveMemory(critical: Bool) {
    memoryRelieved += 1
    readLock.withLock { trimReads(to: Self.pressedReadBudget) }
    DustKept.shared.trim(to: 1)
    DustKept.heals.trim(to: 1)
    HealProgress.shared.trim(to: 1)
    overviewCache.trim(to: 1)
    if sheetPrints.count > 1 { sheetPrints.removeLast(sheetPrints.count - 1) }
    sheetAheadKey = nil
    if critical { prepareLock.withLock { (prepared, preparedRaw) = (nil, nil) } }
    // Core Image's own: its buffers and the pictures it holds for its renders. What is let go goes
    // back to the system at once, malloc's large cache being off (`LSEnvironment` in Info.plist;
    // `malloc_zone_pressure_relief` gave nothing back on macOS 27.2).
    renderQueue.async { ImagePipeline.shared.context.clearCaches() }
  }
  private func uncorrectedSource(for frame: FilmFrame, full: Bool, maxDimension: Int?) throws -> CGImage {
    if let path = frame.scanPath, frame.hasFullResolution {
      let raw = try load(URL(fileURLWithPath: path), maxDimension: full ? nil : maxDimension ?? 2200)
      return try ImagePipeline.shared.crop(raw, rect: frame.rect.relative(to: frame.captureRect))
    }
    if let path = frame.sourcePath {
      let image = try load(URL(fileURLWithPath: path), maxDimension: full ? nil : maxDimension ?? 3000, crosstalk: frame.crosstalk, flat: frame.flatField)
      return try ImagePipeline.shared.crop(image, rect: frame.rect)
    }
    guard let url = previewURL(of: frame) else { throw DeskError.message("尚无图像。") }
    // Cropped from the full resolution first, so each frame keeps all of a 600 dpi preview.
    let crop = try ImagePipeline.shared.crop(overviewCache.image(url), rect: frame.rect)
    let limit = full ? nil : maxDimension ?? 2200
    return limit.map { ImagePipeline.shared.scaled(crop, maxDimension: $0) } ?? crop
  }
  /// The size `source(for: frame, full: true)` gives, from its file's header, without reading the
  /// pixels; nil where only reading it would tell.
  func fullSourceSize(for frame: FilmFrame) -> CGSize? {
    let pipe = ImagePipeline.shared
    if let path = frame.scanPath, frame.hasFullResolution {
      return pipe.headerSize(URL(fileURLWithPath: path)).map { frame.rect.relative(to: frame.captureRect).pixels($0).size }
    }
    if let path = frame.sourcePath {
      return pipe.headerSize(URL(fileURLWithPath: path)).map { frame.rect.pixels($0).size }
    }
    return previewURL(of: frame).flatMap(pipe.headerSize).map { frame.rect.pixels($0).size }
  }
  func contextSource(for frame: FilmFrame) throws -> (image: CGImage, region: NormalRect) {
    let pipe = ImagePipeline.shared
    if let path = frame.sourcePath {
      let whole = try load(URL(fileURLWithPath: path), maxDimension: 3000, crosstalk: frame.crosstalk, flat: frame.flatField)
      // The file's picture only: a RAW's padded columns (`SensorMargin`) are no part of it and
      // showed round it as a barcode while the base was picked.
      guard let area = frame.pictureArea, area != .full else { return (whole, .full) }
      return (try pipe.crop(whole, rect: area), area)
    }
    if let path = frame.scanPath, frame.hasFullResolution {
      let scan = try load(URL(fileURLWithPath: path), maxDimension: 3000)
      return (corrected(scan, frame, scan: true), frame.captureRect)
    }
    guard let url = previewURL(of: frame) else { throw DeskError.message("尚无图像。") }
    let region = editRegionLock ?? frame.rect.expanded(by: 0.14)
    let context = pipe.scaled(try pipe.crop(overviewCache.image(url), rect: region), maxDimension: 3000)
    return (flareOffset(frame).map { pipe.removingFlare($0, from: context) } ?? context, region)
  }
  /// The loupe's key, as the tools' are: shows it on the picture, or puts it away.
  static let loupeShortcut = "z"
  /// Shows the loupe on the selected frame, or puts it away; `shown` sets it either way.
  func toggleLoupe(_ shown: Bool? = nil) {
    loupeCenter = nil
    preferences.showLoupe = shown ?? !preferences.showLoupe
  }
  /// The frame under the loupe from the frame's own pixels: on the light table as the contact view
  /// shows it, positive or raw (its scan, or the full-resolution preview); over the single frame
  /// as that view shows it, turned and mirrored, at full resolution.
  func loupeDetail(for frame: FilmFrame, single: Bool = false, pixels: Int = 2400, completion: @escaping (CGImage?) -> Void) {
    let positive = !showsNegative, original = showsOriginal, p = conversionProfile, gains = rawGains(frame)
    // A page laid out from files of their own shows each positive as the film strip has it,
    // turned, mirrored and straightened; the holder's preview, as the frame lies under its box.
    let asLaidOut = onSheetPage && sheetPageFrames.contains { $0.id == frame.id }
    // The positive as what lies under the lens shows it: in ② de-masked only, as its picture and
    // the table's (until 0.22.4 the lens showed ③'s grading there); over the single frame in ③'s
    // before (\) too.
    let shown = (single ? asShown(frame) : showsDemasked ? Self.demasked(frame) : frame).adjustments
    renderQueue.async {
      var image = try? self.source(for: frame, full: single, maxDimension: single ? nil : pixels)
      if original {
        // The raw picture: its readings as the file has them, nothing unmixed or filled, in the
        // white balance the table shows it in (日光 or 原样), so the lens matches what lies under it.
        image = (try? self.dustFreeSource(for: frame, full: single, maxDimension: single ? nil : pixels))
          .flatMap { ImagePipeline.shared.original($0, settings: frame.adjustments, oriented: single, gains: gains) }
      } else if single, let crop = image {
        image = ImagePipeline.shared.render(crop, settings: shown, profile: p, analysis: nil, negative: !positive)
      } else if positive, let crop = image {
        var s = shown
        if !asLaidOut {
          // Upright and as it lies, as in the contact print, so it lies under its frame box.
          s.rotation = 0
          s.flipHorizontal = nil
          s.angle = nil
        }
        image = try? ImagePipeline.shared.preview(crop, settings: s, profile: p)
      } else if let crop = image {
        // The negative as the table shows it, its base grey.
        image = ImagePipeline.shared.neutralNegative(crop, settings: frame.adjustments)
      }
      DispatchQueue.main.async { completion(image) }
    }
  }
  /// A copy's resolution as the roll's format gives it: its picture's short side, the 去色罩区域
  /// where one is set inside the crop (the picture without the rebate or the sprocket strips), as
  /// the format's (24 mm for 135, 56 mm for 120). Nil for 自动 and for frames that are not a
  /// camera's: their long side is then taken as the 36 mm of a 135 frame, as it always was.
  func formatDPI(_ frame: FilmFrame) -> Double? {
    guard frame.format == "翻拍", format.shortMM != nil, let path = frame.sourcePath else { return nil }
    let pixels = filePixels(path)
    return Self.formatDPI(crop: CGSize(width: frame.rect.width * pixels.width, height: frame.rect.height * pixels.height),
      region: frame.adjustments.analysisRegion, format: format, edges: filmEdges)
  }
  /// The same from the crop's size in pixels. A crop taking in the film's edge (`edges` 带) is the
  /// film's width across it: 35 mm on 135, its short side; 61.5 mm on 120, its short side for 6×7
  /// and 6×9 (and 120 of unknown length), its long one for 6×6 and 6×4.5, whose picture along the
  /// film, gaps and all, is shorter than the film is wide.
  static func formatDPI(crop: CGSize, region: NormalRect?, format: FilmFormat, edges: PictureEdges = .auto) -> Double? {
    guard let short = format.shortMM else { return nil }
    var (w, h) = (Double(crop.width), Double(crop.height))
    if let r = region {
      (w, h) = (w * r.width, h * r.height)
    } else if edges == .rebate, let film = format.filmWidthMM {
      let across = format == .six6 || format == .six45 ? max(w, h) : min(w, h)
      return across > 1 ? across / film * 25.4 : nil
    }
    let side = min(w, h)
    return side > 1 ? side / short * 25.4 : nil
  }
  /// A camera copy's magnification: the film's dpi as the roll's format gives it against the
  /// sensor's the copy is stored at; nil without a format, or for a scan.
  func copyMagnification(_ frame: FilmFrame) -> Double? {
    guard Sharpening.copyShots(frame) != nil, let film = formatDPI(frame), let sensor = frame.scanDPI, sensor > 0 else { return nil }
    return film / Double(sensor)
  }
  /// How strongly `frame` is sharpened: as set, else a copy's own default for its shots and
  /// magnification, else a scan's or an import's.
  func sharpeningStrength(_ frame: FilmFrame) -> Double {
    if let set = frame.adjustments.sharpening { return set }
    if let shots = Sharpening.copyShots(frame) { return Sharpening.copyDefault(shots, magnification: copyMagnification(frame)) }
    return Sharpening.strength(for: frame)
  }
  /// `frame` with its strength written in, for a render or an export off the main thread.
  func sharpened(_ frame: FilmFrame) -> FilmFrame {
    var f = frame
    f.adjustments.sharpening = sharpeningStrength(frame)
    return f
  }
  /// The dpi a frame's file is at: a copy's from the roll's format when given, else as stored.
  func pixelDPI(_ frame: FilmFrame) -> Double? {
    formatDPI(frame) ?? frame.scanDPI.flatMap { $0 > 0 ? Double($0) : nil }
  }
  /// A frame's size on the film, in millimetres, as it lies (before it is turned): its share of
  /// the bed for a scan, or a file's pixels at its dpi (a copy's from the roll's format, else its
  /// long side taken as 36 mm).
  func frameMM(_ frame: FilmFrame) -> CGSize? {
    guard let path = frame.sourcePath else {
      guard physicalMM.width > 0 else { return nil }
      return CGSize(width: frame.rect.width * physicalMM.width, height: frame.rect.height * physicalMM.height)
    }
    guard let dpi = pixelDPI(frame) else { return nil }
    let pixels = filePixels(path)
    guard pixels.width > 0 else { return nil }
    let mm = 25.4 / dpi
    return CGSize(width: frame.rect.width * pixels.width * mm, height: frame.rect.height * pixels.height * mm)
  }
  /// A file's size in pixels, read once.
  private var filePixelsRead = [String: CGSize]()
  func filePixels(_ path: String) -> CGSize {
    if let known = filePixelsRead[path] { return known }
    let info = ImagePipeline.shared.info(URL(fileURLWithPath: path))
    let size = CGSize(width: info.width, height: info.height)
    filePixelsRead[path] = size
    return size
  }
  /// A part of the single frame at its own resolution, for the canvas zoomed in past the picture
  /// it shows: `region` in that picture's normalised coordinates, rendered as the frame is now
  /// (`key`, the loupe's), turned and mirrored as it is shown.
  struct Detail {
    var key: String
    var region: NormalRect
    var image: CGImage
    /// Its pixels to the frame's own: 1 at its own resolution, less when the screen needed fewer.
    var scale = 1.0
    /// Matched to the window's screen on the render queue (`ScreenCopy`), for the zoomed view: left
    /// to the window server, it was matched on the main thread at every new part.
    var screen: CGImage? = nil
  }
  /// The selected frame at its own resolution, read once for all the parts zoomed into; only on
  /// the render queue.
  private var detailSource: (key: String, image: CGImage)?
  func releaseDetailSource() { renderQueue.async { self.detailSource = nil } }
  /// `region` of the single frame at its own resolution, rendered with the whole frame's analysis
  /// (its base, white balance and levels) so it matches the picture around it; with `across`, no
  /// finer than the whole picture `across` pixels wide. Nil until the frame has been analysed.
  func renderDetail(_ frame: FilmFrame, region: NormalRect, across: Double? = nil, forScreen: Bool = false, completion: @escaping (Detail?) -> Void) {
    // Never answered at once: an asker that asks again on an answer would never stop.
    let original = showsOriginal
    // The raw picture needs no analysis: nothing is taken off it.
    guard let analysis = original ? ToneAnalysis(base: .one, balance: .zero, low: 0, high: 1) : toneAnalysis else {
      return DispatchQueue.main.async { completion(nil) }
    }
    let negative = showsNegative || tool == .base, p = conversionProfile, key = loupeDetailKey(frame, single: true)
    // The raw picture as `ImagePipeline.original` has it: as a negative, with no base to divide by,
    // in the white balance the frame around it is shown in (日光), not green as the sensor read it.
    let gains = original ? rawGains(frame) : nil
    // As the picture around it: in ② de-masked only, in ③'s before (\) too. Until 0.22.4 it took
    // only the before, and zoomed in in ② showed the frame graded.
    var settings = (original ? frame : asShown(frame)).adjustments
    let clipping = showClipping && !original
    if original { (settings.base, settings.rollBase) = (nil, nil) }
    if curvesBypassed { settings.curves = nil }
    if levelsBypassed { settings.levels = nil }
    // Sharpened as the export is, at the frame's own resolution, where the picture is graded: zoomed
    // in is where sharpening is judged (until 0.22.6 the detail was not sharpened at all).
    let graded = !original && !negative && !showsDemasked && !showsBefore
    let sharpener = graded ? Sharpening.sharpener(preferences.sharpening, frame: sharpened(frame), maxDimension: nil) : nil
    renderQueue.async {
      let source = [frame.id.uuidString, "\(frame.rect)", frame.scanPath ?? "", frame.sourcePath ?? "", frame.dust?.signature ?? "", frame.heals?.signature ?? "", "\(original)",
        frame.flatField.map { "flat\($0.width)x\($0.height)-\($0.values.reduce(0, +))" } ?? "-", frame.crosstalk.map { "\($0.m)" } ?? "-",
        sharpener.map { "sharp \($0.radius) \($0.gamma) \($0.kernel)" } ?? "-"].joined(separator: "|")
      if self.detailSource?.key != source {
        self.detailSource = nil
        let read = try? original ? self.dustFreeSource(for: frame, full: true) : self.source(for: frame, full: true)
        self.detailSource = read.map { picture in (source, sharpener.flatMap { try? ImagePipeline.shared.sharpen(picture, with: $0) } ?? picture) }
      }
      var detail: Detail?
      // The whole frame as shown, straightened, turned and mirrored, of which only the part asked
      // for is worked out.
      if let full = self.detailSource?.image,
        let part = ImagePipeline.shared.render(full, region: region, across: across, settings: settings, profile: p,
          analysis: original ? nil : analysis, negative: negative, gains: gains)
      {
        let image = clipping ? ImagePipeline.shared.markClipping(part.image) : part.image
        detail = Detail(key: key, region: part.region, image: image, scale: part.scale,
          screen: forScreen ? ImagePipeline.shared.screenReady(image, space: ScreenCopy.space) : nil)
      }
      DispatchQueue.main.async { completion(detail) }
    }
  }
  /// Changes whenever the loupe's picture of `frame` would.
  func loupeDetailKey(_ frame: FilmFrame, single: Bool = false) -> String {
    // Keys sorted: without, the encoder's order is not promised, and the same frame could ask for
    // its picture again on every draw.
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    let settings = (try? encoder.encode(frame.adjustments)).map { $0.base64EncodedString() } ?? ""
    let shown = (single ? "single " : "table ") + "\(!showNegative) \(showsOriginal)" + (single && curvesBypassed ? " no curves" : "")
      + (single ? " sharpening \(preferences.sharpening.map { "\($0)" } ?? "-")" : "")
      + (single && showClipping ? " clipping" : "") + (single && showsBefore ? " before" : "") + (showsDemasked ? " demasked" : "")
      + (showsOriginal ? rawGains(frame).map { " gains \($0.values)" } ?? " as read" : "")
    return [frame.id.uuidString, "\(frame.rect)", frame.scanPath ?? "", shown, conversionProfile.id, settings, frame.dust?.signature ?? "", frame.heals?.signature ?? "",
      frame.flatField.map { "flat\($0.values.reduce(0, +))" } ?? "-", frame.crosstalk.map { "\($0.m)" } ?? "-"]
      .joined(separator: "|")
  }
  /// How far the picture's render has got, while it runs: the share done and the step under way.
  @Published private(set) var renderStep: (done: Double, label: String)?
  /// From the render queue, for the render still wanted. Given when the render began, a step that
  /// comes within a quarter of a second of it is left out: the progress plate shows only for a
  /// render that takes a while, and each step published redraws the window.
  private func step(_ done: Double, _ label: String, _ token: Int, since started: Date? = nil) {
    if let started, Date().timeIntervalSince(started) < 0.25 { return }
    DispatchQueue.main.async {
      guard self.revision == token, self.rendering else { return }
      self.renderStep = (done, label)
    }
  }
  /// A picture of the roll's own file, as the light table shows it, kept for the next time; only
  /// on the render queue.
  /// The luminance and channel histograms of a positive, 64 bins each, each scaled to its peak.
  /// The curves' histograms of a positive: its brightness and each channel, counted as they were
  /// before `curves`, the picture's printed with, which is the curves' own axis: so the curves lie
  /// over what they act on, and a value under the pointer finds its place among them. Where a curve
  /// runs flat, what it takes to one value is spread over the span that comes out there.
  static func histograms(_ image: CGImage, curves: ToneCurves? = nil) -> ([Double], [[Double]]) {
    let r = ImagePipeline.shared.raster(image, maxDimension: 250)
    let inverse = CurveInverse(curves)
    func bin(_ v: Double) -> Int { min(63, max(0, Int(v * 63))) }
    // A pixel's channel without the array `values` makes (three a pixel, most of the time here).
    func part(_ p: RGB, _ i: Int) -> Double { i == 0 ? p.r : i == 1 ? p.g : p.b }
    var hist = [Double](repeating: 0, count: 64)
    var channels = [[Double]](repeating: [Double](repeating: 0, count: 64), count: 3)
    for y in 0..<r.height {
      for x in 0..<r.width {
        let shown = r.pixel(x, y)
        let c = inverse?.input(shown) ?? shown
        let l = 0.2126 * c.r + 0.7152 * c.g + 0.0722 * c.b
        hist[bin(l)] += 1
        for i in 0..<3 {
          guard let inverse else {
            channels[i][bin(part(c, i))] += 1
            continue
          }
          let span = inverse.span(i, part(shown, i))
          let from = bin(span.lowerBound), to = bin(span.upperBound)
          for b in from...to { channels[i][b] += 1 / Double(to - from + 1) }
        }
      }
    }
    let maxBin = hist.max() ?? 1, maxChannel = channels.joined().max() ?? 1
    return (hist.map { $0 / max(1, maxBin) }, channels.map { $0.map { $0 / max(1, maxChannel) } })
  }
  func refresh() {
    let balanced = balanceUncalibrated()
    if balanced > 0 {
      status = "没有标定时原片不配平：\(balanced) 张改成自动（按灰像素）"
      updateThumbnails()
    }
    resolveAutoNeutrals()
    // A roll of several previews: the one of the page or the frame shown.
    followPreview()
    revision += 1
    let token = revision
    wantedLock.lock()
    wantedRevision = token
    wantedSingle = nil
    wantedLock.unlock()
    renderWork?.cancel()
    renderStep = nil
    guard singleView, let frame = selected else {
      canvasRegion = nil
      samplingInput = nil
      toneAnalysis = nil
      toneRange = nil
      // The curves' histograms, from the selected frame's positive as the filmstrip has it.
      if let picture = selected.flatMap({ thumbnails[$0.id] }) { tableHistograms(of: picture) }
      // A preview not yet kept, as it was read, with nothing on it.
      if let pending = pendingPreview {
        displayed = pending.working
        rendering = false
        return
      }
      // Frames of their own files (a camera's, imports) on a page laid out as a contact sheet:
      // positives from the film strip's, negatives read small from their files.
      if onSheetPage {
        // In ② the frames de-masked only, the strip's graded ones until they are made.
        let page = sheetPageFrames, positive = !showsNegative, original = showsOriginal, pages = contactPages.count
        let positives = showsDemasked ? thumbnails.merging(demaskThumbnails) { _, demasked in demasked } : thumbnails
        let aspects = page.map { sheetAspect($0, positive: positive) }
        let index = contactPage
        // Each tile as it is: the film strip's positive, else the frame's own conversion.
        let key = sheetKey(page, aspects: aspects, index: index, positive: positive, original: original, pages: pages, positives: positives)
        if let kept = tablePrint, kept.page == index, kept.positive == positive, tablePrintKey == key, positive {
          displayed = kept.image
          rendering = false
          return
        }
        // Laid out before, or ahead for the other step (`sheetAhead`): ② ↔ ③ shows it at once,
        // cross-fading with the panels, where it came a quarter to half a second after them.
        if positive, let hit = sheetPrints.first(where: { $0.key == key }) {
          displayed = hit.image
          tablePrint = (index, positive, hit.image)
          tablePrintKey = key
          rendering = false
          sheetAhead(page: page, aspects: aspects, index: index, pages: pages)
          return
        }
        // Back from the single frame, the page as it was until the new one is laid out.
        if let kept = tablePrint, kept.page == index, kept.positive == positive,
          displayed?.width != kept.image.width || displayed?.height != kept.image.height
        {
          displayed = kept.image
        }
        rendering = true
        let work = DispatchWorkItem { [weak self] in
          guard let self else { return }
          self.step(0.2, "排接触表", token)
          // On a global queue for positives, which drains no pool of its own between blocks.
          let (tiles, sheet) = autoreleasepool { () -> ([(name: String, image: CGImage?, aspect: CGFloat)], CGImage?) in
            let tiles = zip(page, aspects).map { f, aspect -> (name: String, image: CGImage?, aspect: CGFloat) in
              (f.name, positive ? positives[f.id]
                : original ? (try? self.dustFreeSource(for: f, full: false, maxDimension: 480)).flatMap { ImagePipeline.shared.original($0, settings: f.adjustments, oriented: false, gains: self.rawGains(f)) }
                : (try? self.source(for: f, maxDimension: 480)).map { ImagePipeline.shared.neutralNegative($0, settings: f.adjustments) }, aspect)
            }
            return (tiles, Self.composeSheet(tiles, pages: pages))
          }
          DispatchQueue.main.async {
            guard self.revision == token else { return }
            if let sheet {
              self.displayed = sheet
              self.tablePrint = (index, positive, sheet)
              self.tablePrintKey = key
              if positive {
                self.keepSheet(key, sheet, tiles: tiles.compactMap(\.image))
                self.sheetAhead(page: page, aspects: aspects, index: index, pages: pages)
              }
            }
            self.rendering = false
          }
        }
        renderWork = work
        // Positives are laid out from the strip's, reading no file: not behind the roll's estimate
        // on the render queue, which reads every frame the first time a roll opens.
        (positive ? DispatchQueue.global(qos: .userInitiated) : renderQueue).asyncAfter(deadline: .now() + 0.05, execute: work)
        return
      }
      // Frames that lie on the displayed overview; imports from other files are not on it.
      let onOverview = frames.filter {
        $0.sourcePath == nil ? previewIndex(of: $0) == activePreview : $0.sourcePath == overviewURL?.path
      }.map(asShown)
      guard !showsNegative, let overview, !onOverview.isEmpty else {
        displayed = overview
        rendering = false
        return
      }
      // The same frames, preset and preview as the print shown: it stands (another frame was
      // selected, or the single frame left), where it was printed again each time, a second for 18.
      // Upright and unstraightened, as `contactPrint` prints them: turning the roll on the table
      // turns the table, not the print, which was printed again each time all the same.
      let key = "print \(contactPage) \(activePreview) \(ObjectIdentifier(overview).hashValue)|" + onOverview.map { f -> String in
        var upright = f
        upright.adjustments = f.adjustments.unfaced
        upright.adjustments.angle = nil
        return analysisKey(upright, everything: true)
      }.joined(separator: "|")
      if let kept = tablePrint, kept.page == contactPage, kept.positive, tablePrintKey == key,
        kept.image.width == overview.width, kept.image.height == overview.height
      {
        displayed = kept.image
        rendering = false
        return
      }
      // Keep a previous print while re-rendering, so dragging a frame box does not flicker; back
      // from the single frame, the last print made.
      if displayed?.width != overview.width || displayed?.height != overview.height {
        let index = contactPage
        displayed = tablePrint.flatMap { $0.page == index && $0.positive && $0.image.width == overview.width && $0.image.height == overview.height ? $0.image : nil } ?? overview
      }
      let p = conversionProfile
      rendering = true
      let work = DispatchWorkItem { [weak self] in
        self?.step(0.3, "冲印接触表", token)
        let print = ImagePipeline.shared.contactPrint(overview, frames: onOverview, profile: p)
        DispatchQueue.main.async {
          guard let self, self.revision == token else { return }
          self.displayed = print ?? overview
          if let print {
            self.tablePrint = (self.contactPage, true, print)
            self.tablePrintKey = key
          }
          self.rendering = false
        }
      }
      renderWork = work
      renderQueue.asyncAfter(deadline: .now() + 0.07, execute: work)
      return
    }
    let edit = editingSingle
    if !edit { editRegionLock = nil }
    rendering = true
    singleAskedAt = (singleAskedAt.last, Date())
    var request = singleRequest(frame, token: token)
    // The frame a picture was made ahead for (`prepareAhead`): what it reads, to tell whether it holds.
    if preparedFor == frame.id { request.ready = request.original ? rawReadyKey(frame) : readyKey(request, frame) }
    showPreparedNow(request)
    wantedLock.lock()
    wantedSingle = request
    let queued = singleQueued
    singleQueued = true
    wantedLock.unlock()
    // At most one waits: it takes whatever was asked for last when its turn comes.
    if !queued { renderQueue.asyncAfter(deadline: .now() + 0.015) { [weak self] in self?.renderSingle() } }
  }
  /// The single frame's render of `frame` as the window now shows it.
  private func singleRequest(_ frame: FilmFrame, token: Int) -> SingleRender {
    // In ② the frame de-masked only, unsharpened; its strip picture not taken from it.
    let demasked = showsDemasked || showsBefore
    return SingleRender(
      token: token, frame: demasked ? Self.demasked(frame) : sharpened(frame), profile: conversionProfile, edit: editingSingle,
      negative: showsNegative || tool == .base, original: showsOriginal,
      bypassed: curvesBypassed, levelsOff: levelsBypassed && !demasked, sharpening: demasked ? nil : preferences.sharpening, previewDPI: Int(overviewDPI),
      analysisKey: analysisKey(asShown(frame)), overview: overview, demasked: demasked, sliding: sliding,
      looseKey: analysisKey(asShown(frame), loose: true), composing: composing, grays: demasked ? nil : graysForRender(frame))
  }
  /// Everything a single render of `frame` reads, as `r` asks for it: what a picture made ahead is kept by.
  private func readyKey(_ r: SingleRender, _ frame: FilmFrame) -> String {
    [analysisKey(asShown(frame), everything: true), "\(r.demasked) \(r.negative) \(r.edit) \(r.original) \(r.bypassed) \(r.levelsOff) \(r.composing)",
     String(describing: r.sharpening)].joined(separator: "|")
  }
  /// The single frame's render, as asked for (`wantedSingle`, under `wantedLock`).
  private struct SingleRender {
    let token: Int, frame: FilmFrame, profile: FilmProfile, edit: Bool, negative: Bool, original: Bool
    /// The curves left off for a while (`curvesBypassed`), and 色阶 (`levelsBypassed`).
    let bypassed: Bool
    let levelsOff: Bool
    let sharpening: SharpeningProfile?, previewDPI: Int, analysisKey: String
    /// The preview it may be cut from, kept with its analysis so the key's identity of it holds.
    let overview: CGImage?
    /// ②'s, de-masked only: not the frame's strip picture.
    var demasked = false
    /// Asked for while a slider is dragged (`sliding`).
    var sliding = false
    /// The analysis key without the saturation and vibrance (`analysisKey(loose:)`).
    var looseKey = ""
    /// ③'s crop under way: the picture turned in its whole box (`composing`).
    var composing = false
    /// The frame's gray pixels to look for as it is read, kept by this (`graysForRender`).
    var grays: String? = nil
    /// What a picture made ahead for it must be kept by to stand for it (`readyKey`).
    var ready: String? = nil
  }
  /// A frame's single picture made ahead, the one → (or ←) shows next (`prepareAhead`): read,
  /// analysed, converted, matched to the screen and measured, so that it shows as soon as it is
  /// asked for, where it was read and converted only then (some 0.2–0.4 s on a copy).
  private struct Prepared {
    let key: String, overview: CGImage?, source: CGImage, analysis: ToneAnalysis, output: CGImage, screen: CGImage?
    let measures: SingleMeasures
  }
  private typealias SingleMeasures = (hist: ([Double], [[Double]]), thumbnail: CGImage?, range: ToneRange?, levels: PrintLevelsInput?)
  /// Module ①'s raw picture made ahead the same way: read, shown as the sensor read it, its exposure
  /// and base read (`renderOriginal`).
  private struct PreparedRaw {
    let key: String, raw: CGImage, output: CGImage, exposure: ExposureReading?, balance: BaseBalance?
  }
  private var preparedRaw: PreparedRaw?
  /// The picture made ahead and the one being made, under `prepareLock`; made on a queue of their
  /// own, so a render asked for meanwhile never waits behind one it does not use.
  private let prepareLock = NSLock()
  private var prepared: Prepared?
  private var preparing: (key: String, done: DispatchGroup)?
  private let prepareQueue = DispatchQueue(label: "epscan.prepare", qos: .userInitiated, autoreleaseFrequency: .workItem)
  /// Main thread: the frame a picture is made ahead for, and the frame last shown, for which way
  /// the frames are being gone through.
  private var preparedFor: UUID?
  /// How many renders showed a picture made ahead, for the self-test.
  private(set) var preparedTaken = 0
  private var lastShownIndex: Int?
  private var goingBack = false
  /// When a single render last measured its picture (histograms, range; render queue only), and
  /// how often it does while a slider is dragged.
  private var measuredAt = Date.distantPast
  static let measureWhileSliding = 0.4
  /// The single render asked for last, not yet begun; a newer request, or another view, replaces it.
  private var wantedSingle: SingleRender?
  /// When the single frame's last two renders were asked for: within a slider's step of each other,
  /// and the last just now, a slider is being dragged over it (or the frames run through).
  private var singleAskedAt = (previous: Date.distantPast, last: Date.distantPast)
  private var sliding: Bool {
    let (previous, last) = singleAskedAt
    return Date().timeIntervalSince(last) < Self.slideStep && last.timeIntervalSince(previous) < Self.slideStep
  }
  static let slideStep = 0.12
  /// What the window shows beside the single frame's picture, as its newest renders left it: the
  /// film strip's copy, the histograms, the range, and the end of the render.
  private struct BesidePicture {
    var frame: FilmFrame
    var thumbnail: CGImage?
    var histograms: ([Double], [[Double]])?
    var range: ToneRange??
    var levelsHistogram: PrintLevelsInput??
    var finished: Int?
  }
  private var besidePicture: BesidePicture?
  private var besideShownAt = Date.distantPast
  private var catchingUp = false
  /// Shows what is beside the picture: at once, or while a slider is dragged twice a second and
  /// once it stops. Each showing updates the whole window, as long as the slider's own step: with
  /// one for every picture the slider followed the hand half as often as it did in 0.8.0, when no
  /// picture came until it stopped.
  private func catchUp() {
    guard let side = besidePicture else { return }
    if sliding && Date().timeIntervalSince(besideShownAt) < 0.5 {
      guard !catchingUp else { return }
      catchingUp = true
      DispatchQueue.main.asyncAfter(deadline: .now() + Self.slideStep / 2) { [weak self] in
        self?.catchingUp = false
        self?.catchUp()
      }
      return
    }
    besidePicture = nil
    besideShownAt = Date()
    if let thumbnail = side.thumbnail { thumbnails[side.frame.id] = thumbnail }
    // Another frame or the table shown since: the histograms and range are not its.
    if singleView, selectedID == side.frame.id {
      if let h = side.histograms {
        (histogram, channelHistograms) = h
        tableHistogramsOf = nil
      }
      if let r = side.range { toneRange = r }
      if let l = side.levelsHistogram, levelsHistogram != l { levelsHistogram = l }
    }
    if let token = side.finished, revision == token {
      rendering = false
      readAhead(around: side.frame, token: token)
    }
  }
  /// A single render is waiting on the render queue.
  private var singleQueued = false
  /// The newest single render on screen: one finishing after a newer one is not shown.
  private var shownSingle = 0
  /// The last single frame's analysis, by what it reads (render queue only). The print's own
  /// controls (exposure, contrast, colour, levels, curves, the turn) leave it as it was, so a
  /// slider dragged over them renders without analysing again.
  private var keptAnalysis: (key: String, overview: CGImage?, analysis: ToneAnalysis, source: CGImage, loose: String)?
  /// What a frame's analysis reads: its source (file, crop, corrections, the preview it is cut
  /// from), its settings without the print's own controls, the preset, and the scanner's flare.
  /// With `everything`, the print's controls too: what its whole conversion reads.
  ///
  /// `loose`, without the saturation and vibrance as well: they move only how far the highlights
  /// reach, so while one is dragged the analysis before stands in (`renderSingle`) and the frame is
  /// analysed again once it stops.
  func analysisKey(_ frame: FilmFrame, everything: Bool = false, loose: Bool = false) -> String {
    var f = frame
    (f.name, f.enabled) = ("", true)
    // The copy light's fall-off by its size and sum, as the files read are kept by.
    let flat = f.flatField.map { "\($0.width)x\($0.height)-\($0.values.reduce(0, +))" } ?? "-"
    f.flatField = nil
    if !everything {
      var s = f.adjustments
      (s.exposure, s.contrast, s.warmth, s.tint, s.shadowWarmth, s.shadowTint) = (0, 1, 0, 0, nil, nil)
      (s.shadows, s.highlights, s.pressHighlights, s.colourNoise, s.sharpening, s.curves) = (nil, nil, nil, nil, nil, nil)
      (s.levels, s.printLevels) = (nil, nil)
      (s.whites, s.blacks) = (nil, nil)
      // Lightroom's looks, after the conversion (`ImagePipeline.looks`): read by no analysis.
      // Vibrance is not one: it is in the conversion's saturation, whose reach the analysis measures.
      (s.texture, s.clarity, s.dehaze, s.mixer, s.grading) = (nil, nil, nil, nil, nil)
      if loose { (s.saturation, s.vibrance) = (1, nil) }
      // The crop and angle read only while the region follows the crop (`ImagePipeline.followedCrop`).
      let follows = s.analysisRegion == nil && s.regionFollowsCrop == true
      (s.rotation, s.flipHorizontal) = (0, nil)
      if !follows { (s.angle, s.composition) = (nil, nil) }
      f.adjustments = s
    }
    // Its dust and its repairs by a hash of all they hold, not written out: a copy's hundred or so
    // dust spots and its repairs' patches were most of the key, written out on the main thread for
    // every frame switch, slider step and strip picture (`spotsKey`).
    let spots = Self.spotsKey(f.dust, f.heals)
    (f.dust, f.heals) = (nil, nil)
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    // Unencodable, it matches nothing.
    let frameKey = (try? encoder.encode(f)).map { String(decoding: $0, as: UTF8.self) + spots } ?? UUID().uuidString
    let profileKey = writtenProfile(conversionProfile, encoder)
    let flare = flareOffset(frame).map { "\($0.values)" } ?? "-"
    // The preview the frame lies on, and its copy as read: of a roll of several, its own.
    let k = previewIndex(of: frame)
    let copy = (k == activePreview ? overview : previewCopies[k]).map { "\(ObjectIdentifier($0).hashValue)" } ?? "-"
    return [frameKey, flat, profileKey, flare, previewURL(of: frame)?.path ?? "-", copy].joined(separator: "|")
  }
  /// The preset as the analysis key writes it, written once for each preset in place of each time:
  /// the same for every frame of the roll until the preset, its calibration or its slopes change.
  private func writtenProfile(_ p: FilmProfile, _ encoder: JSONEncoder) -> String {
    if let kept = profileWrittenLock.withLock({ profileWritten }), kept.profile == p { return kept.text }
    // Unencodable, it matches nothing.
    guard let data = try? encoder.encode(p) else { return UUID().uuidString }
    let text = String(decoding: data, as: UTF8.self)
    profileWrittenLock.withLock { profileWritten = (p, text) }
    return text
  }
  private let profileWrittenLock = NSLock()
  private var profileWritten: (profile: FilmProfile, text: String)?
  /// A frame's dust and repairs in the analysis key: every field of each, hashed (FNV-1a, 64 bits),
  /// so the key changes whenever writing them out would have changed it.
  static func spotsKey(_ dust: DustState?, _ heals: [HealSpot]?) -> String {
    var hash: UInt64 = 0xcbf2_9ce4_8422_2325
    func bits(_ v: UInt64) {
      hash ^= v
      hash = hash &* 0x0000_0100_0000_01b3
    }
    func number(_ d: Double) { bits(d.bitPattern) }
    func whole(_ i: Int) { bits(UInt64(bitPattern: Int64(i))) }
    func text(_ s: String) {
      for byte in s.utf8 { bits(UInt64(byte)) }
      bits(0xff)
    }
    func flag(_ b: Bool?) { bits(b == nil ? 2 : b! ? 1 : 0) }
    if let dust {
      flag(dust.on)
      text(dust.sensitivity?.rawValue ?? "-")
      whole(dust.spots.count)
      for s in dust.spots {
        text(s.id.uuidString)
        for v in [s.box.x, s.box.y, s.box.width, s.box.height] { number(v) }
        whole(s.columns)
        whole(s.rows)
        text(s.bits)
        flag(s.kept)
        flag(s.marked)
      }
    } else {
      bits(4)
    }
    if let heals {
      whole(heals.count)
      for s in heals {
        text(s.id.uuidString)
        text(s.mode.rawValue)
        whole(s.path.count)
        for p in s.path { number(Double(p.x)); number(Double(p.y)) }
        for v in [s.radius, s.feather, s.opacity, Double(s.shift.x), Double(s.shift.y)] { number(v) }
        if let f = s.field {
          for v in [f.scaleX, f.scaleY, f.left, f.top] { number(v) }
          whole(f.width)
          whole(f.height)
          bits(f.key)
          whole(f.offsets.count)
        } else {
          bits(5)
        }
        whole(s.seed ?? Int.min)
        text(s.copiedFrom?.uuidString ?? "-")
        if let r = s.sampleArea { for v in [r.minX, r.minY, r.width, r.height] { number(Double(v)) } } else { bits(3) }
      }
    } else {
      bits(6)
    }
    return "|spots:" + String(hash, radix: 16)
  }
  private var singleWaiting: Bool {
    wantedLock.lock()
    defer { wantedLock.unlock() }
    return singleQueued
  }
  /// On the render queue: the single frame's picture, its histograms and range, for the request
  /// asked for last. Throttled rather than put off: while a slider moves, each render begins as the
  /// one before ends, and every one newer than the picture shown is shown, so it follows the hand.
  private func renderSingle() {
    wantedLock.lock()
    let wanted = wantedSingle
    wantedSingle = nil
    singleQueued = false
    wantedLock.unlock()
    guard let r = wanted else { return }
    let started = Date(), rollFormat = format
    if r.original {
      renderOriginal(r, started: started)
      return
    }
    // What the analysis reads unchanged (a print control dragged): the analysis kept stands.
    let kept = keptAnalysis.flatMap { $0.overview === r.overview ? $0 : nil }
    let keeps = kept?.key == r.analysisKey, keepsLoosely = r.sliding && kept?.loose == r.looseKey
    // 自动 waiting for the frame's gray pixels: looked for here, as it is read, so that it shows once,
    // balanced by them (`rendersGrays`).
    let ready = takePrepared(r)
    // Asked for once: taken, or no longer what the frame reads.
    if r.ready != nil {
      let id = r.frame.id, taken = ready != nil
      DispatchQueue.main.async {
        if taken { self.preparedTaken += 1 }
        if self.preparedFor == id { self.preparedFor = nil }
      }
    }
    var looked = r.frame
    if let key = r.grays, ready == nil, !keeps, !keepsLoosely {
      self.step(0.05, "找灰像素", r.token, since: started)
      let (found, read) = findGrays(looked, profile: r.profile)
      if read { looked.adjustments.autoNeutral = found.map { Adjustments.AutoNeutral.found($0.reading) } ?? Adjustments.AutoNeutral.none }
      let id = looked.id
      DispatchQueue.main.async { self.keepRenderedGrays(id, found: found, read: read, key: key) }
    }
    let frame = looked, p = r.profile, edit = r.edit, negative = r.negative, token = r.token, bypassed = r.bypassed
      do {
        // What the analysis reads unchanged (a print control dragged), the picture read for it
        // too: some 20 ms a step on a copy, read and cropped again.
        let cropped: CGImage
        let analysis: ToneAnalysis
        // While the saturation or vibrance is dragged, the analysis before, its highlights' reach
        // a step behind (some 90 ms a step on a copy); the frame is analysed again once it stops.
        var approximate = false
        if let ready {
          (cropped, analysis) = (ready.source, ready.analysis)
          keptAnalysis = (r.analysisKey, r.overview, analysis, cropped, r.looseKey)
        } else if keeps, let kept {
          (cropped, analysis) = (kept.source, kept.analysis)
        } else if keepsLoosely, let kept {
          (cropped, analysis) = (kept.source, kept.analysis)
          approximate = true
        } else {
          self.step(0.05, frame.sourcePath != nil || Self.readsScan(frame) ? "读取原图" : "读取预览", token, since: started)
          cropped = try self.source(for: frame)
          self.step(0.4, "分析片基、白平衡和色阶", token, since: started)
          analysis = ImagePipeline.shared.analyze(cropped, settings: frame.adjustments, profile: p)
          keptAnalysis = (r.analysisKey, r.overview, analysis, cropped, r.looseKey)
        }
        let behind = approximate
        self.step(0.6, negative ? "显示负片" : "冲印正片", token, since: started)
        let context = edit ? try self.contextSource(for: frame) : nil
        let input = context?.image ?? cropped
        // Its surroundings as they lie while the crop or base is edited, with the kept part outlined.
        var shownSettings = frame.adjustments
        if edit { (shownSettings.angle, shownSettings.composition) = (nil, nil) }
        // ③'s crop under way: the picture turned in its whole box, for the canvas to lay the box on.
        if r.composing { shownSettings.composition = .full }
        if bypassed { shownSettings.curves = nil }
        if r.levelsOff { shownSettings.levels = nil }
        // The kernel follows the size the source was loaded at, as in source(for:) and contextSource(for:).
        let loaded = edit ? 3000 : (frame.sourcePath != nil ? 3000 : 2200)
        let sharpener = negative || r.demasked ? nil : Sharpening.sharpener(r.sharpening, frame: frame, maxDimension: loaded)
        let output: CGImage
        if let ready {
          output = ready.output
          ScreenCopy.keep(ready.screen, of: output)
        } else {
          guard
            let made = ImagePipeline.shared.render(
              input, settings: shownSettings, profile: p, analysis: analysis, negative: negative,
              sharpener: sharpener)
          else { throw DeskError.message("无法生成预览") }
          output = made
          ScreenCopy.keep(ImagePipeline.shared.screenReady(output, space: ScreenCopy.space), of: output)
        }
        // A newer request already waiting: this picture now, histograms and range with that one.
        // While a slider is dragged they show twice a second (`catchUp`), so they are measured no
        // more often: some 50 ms a picture on a copy. Once it stops, the last picture is measured.
        let measuredLately = Date().timeIntervalSince(self.measuredAt) < Self.measureWhileSliding
        let measured = !self.singleWaiting && !(r.sliding && measuredLately)
        if measured { self.measuredAt = Date() }
        let unmeasured = !measured && r.sliding
        // The picture first, what is measured beside it after: 50 ms sooner on a copy.
        if measured {
          let early = output
          DispatchQueue.main.async {
            guard token > self.shownSingle, self.singleView, self.selectedID == frame.id, edit == self.editingSingle, r.composing == self.composing,
              negative == (self.showsNegative || self.tool == .base), !self.showsOriginal
            else { return }
            self.shownCurves = negative ? nil : shownSettings.curves
            self.shownFrameID = frame.id
            self.showOnCanvas(self.canvasPicture(early, shownSettings, negative: negative))
          }
        }
        self.step(0.9, "直方图", token, since: started)
        // The histograms, the film strip's copy (no larger than it is ever shown) and the range,
        // with what shows white or black counted on the picture itself where it is only the frame.
        func measure() -> SingleMeasures {
          // Not while ③'s crop is under way: that picture is the whole turned frame, and kept for the
          // strip it stayed there uncropped once the light table was gone back to.
          measureSingle(output, cropped: cropped, frame: frame, shown: shownSettings, profile: p, analysis: analysis, negative: negative,
            edit: edit, keepsThumbnail: !edit && !negative && !bypassed && !r.levelsOff && !r.demasked && !r.composing)
        }
        let measures = measured ? (ready?.measures ?? measure()) : nil
        let hist = measures?.hist, thumbnail = measures?.thumbnail, range = measures?.range
        // Left unmeasured while the slider moved, and nothing newer asked for once it has stopped:
        // the last picture measured then, as it is, without making it again.
        if unmeasured && !behind {
          self.renderQueue.asyncAfter(deadline: .now() + Self.slideStep + 0.02) { [weak self] in
            guard let self, self.isCurrent(token) else { return }
            self.measuredAt = Date()
            let late = measure()
            DispatchQueue.main.async {
              guard self.revision == token, self.singleView, self.selectedID == frame.id else { return }
              var side = self.besidePicture ?? BesidePicture(frame: frame)
              side.frame = frame
              if let thumbnail = late.thumbnail { side.thumbnail = thumbnail }
              side.histograms = late.hist
              side.range = .some(late.range)
              side.levelsHistogram = .some(late.levels)
              self.besidePicture = side
              self.catchUp()
            }
          }
        }
        var pixels = CGSize(width: input.width, height: input.height)
        if frame.hasFullResolution, let path = frame.scanPath ?? frame.sourcePath {
          let info = ImagePipeline.shared.info(URL(fileURLWithPath: path))
          pixels =
            frame.scanPath != nil
            ? frame.rect.relative(to: frame.captureRect).pixels(
              CGSize(width: info.width, height: info.height)
            ).size
            : frame.rect.pixels(CGSize(width: info.width, height: info.height)).size
        }
        // A copy's dpi as the roll's format gives it.
        let copyDPI = frame.format == "翻拍" ? Self.formatDPI(crop: pixels, region: frame.adjustments.analysisRegion, format: rollFormat) : nil
        let fileDPI = copyDPI.map { Int($0.rounded()) } ?? frame.scanDPI
        // As the picture shows it: a frame turned a quarter has its sides the other way round, as
        // the export's size says (6321 × 6376 under the picture read 6376 × 6321 in 输出).
        let turnedQuarter = ((frame.adjustments.rotation % 4) + 4) % 2 == 1
        let (across, down) = turnedQuarter ? (pixels.height, pixels.width) : (pixels.width, pixels.height)
        let summary =
          "\(Int(across)) × \(Int(down)) · \(frame.hasFullResolution ? (fileDPI.map{String($0)+" dpi"} ?? "源图") : r.previewDPI >= 600 ? "\(r.previewDPI) dpi 预览" : "低清预览")"
          + (Self.readsScan(frame) && frame.levels?.usable == true ? " · 已对齐预览" : "")
        DispatchQueue.main.async {
          // The newest asked for ends the render, shown or not.
          let newest = self.revision == token
          // Newer than the picture shown, and of what is still shown: the frame, alone, as it is
          // looked at (edited or not, negative or not).
          guard token > self.shownSingle, self.singleView, self.selectedID == frame.id, edit == self.editingSingle, r.composing == self.composing,
            negative == (self.showsNegative || self.tool == .base), !self.showsOriginal
          else {
            if newest { self.rendering = false }
            return
          }
          self.shownSingle = token
          self.shownCurves = negative ? nil : shownSettings.curves
          self.shownFrameID = frame.id
          self.showOnCanvas(self.canvasPicture(output, shownSettings, negative: negative))
          // Only what changed is set, as setting published state updates the window even to the same.
          if self.canvasRegion != context?.region { self.canvasRegion = context?.region }
          self.samplingInput = input
          if self.toneAnalysis != analysis { self.toneAnalysis = analysis }
          if edit { self.editRegionLock = context?.region }
          if self.sourceSummary != summary { self.sourceSummary = summary }
          // What the window shows beside the picture follows it when it can (`catchUp`).
          // Another frame's left waiting keeps its film-strip copy.
          if let left = self.besidePicture, left.frame.id != frame.id {
            if let thumbnail = left.thumbnail { self.thumbnails[left.frame.id] = thumbnail }
            self.besidePicture = nil
          }
          var side = self.besidePicture ?? BesidePicture(frame: frame)
          side.frame = frame
          if let thumbnail { side.thumbnail = thumbnail }
          if let hist { side.histograms = hist }
          if measured { side.range = .some(range) }
          if measured { side.levelsHistogram = .some(measures?.levels) }
          if newest { side.finished = token }
          self.besidePicture = side
          self.catchUp()
          // What it measured beside the picture is here: the window's update held for it goes on.
          self.windowGate.releaseDeferred()
          // Analysed a step behind while the slider moved: made again once it has stopped, if
          // nothing newer came.
          if behind, newest {
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.slideStep + 0.02) { [weak self] in
              guard let self, self.revision == token, !self.sliding else { return }
              self.refresh()
            }
          }
        }
      } catch {
        DispatchQueue.main.async {
          guard self.revision == token else { return }
          self.errorText = error.localizedDescription
          self.rendering = false
        }
      }
  }
  /// The histograms, the film strip's copy (no larger than it is ever shown) and the range of a
  /// single picture, with what shows white or black counted on the picture itself where it is only
  /// the frame.
  private func measureSingle(_ output: CGImage, cropped: CGImage, frame: FilmFrame, shown: Adjustments, profile p: FilmProfile,
    analysis: ToneAnalysis, negative: Bool, edit: Bool, keepsThumbnail: Bool) -> SingleMeasures
  {
    let hist = Self.histograms(output, curves: negative ? nil : shown.curves)
    // 色阶's input: the picture through the conversion up to the levels, as shown, small and
    // unclipped (`PrintLevelsInput`), for its histogram, its eyedroppers and its 自动.
    var levels: PrintLevelsInput?
    if !negative {
      let small = ImagePipeline.shared.scaled(cropped, maxDimension: 400)
      levels = ImagePipeline.shared.levelsInput(small, settings: shown, profile: p, analysis: analysis, maxDimension: 400).map { PrintLevelsInput($0) }
    }
    let thumbnail = keepsThumbnail ? ImagePipeline.shared.scaled(output, maxDimension: Self.thumbnailDimension) : nil
    var range = negative ? nil : ImagePipeline.shared.toneRange(cropped, settings: frame.adjustments, profile: p, analysis: analysis)
    if !edit, range != nil {
      (range!.atWhite, range!.atBlack) = ImagePipeline.shared.screenShares(output)
      range!.screen = ImagePipeline.shared.screenCounts(output)
    }
    return (hist, thumbnail, range, levels)
  }
  /// Main thread, as the frame is asked for: its picture made ahead (`prepareAhead`), if it is made
  /// already, put on the canvas at once and sent to the screen, rather than after the window has
  /// been updated for the new frame (some 60–80 ms with ③'s sections open, the picture waiting
  /// behind it until then). Left where it is for the render, which takes it and does the rest as
  /// before (the same picture, so the canvas is not given it again).
  private func showPreparedNow(_ r: SingleRender) {
    guard let key = r.ready, !r.original, !r.edit, !r.composing, singleView else { return }
    let ready = prepareLock.withLock { () -> Prepared? in
      guard let made = prepared, made.key == key, made.overview === r.overview else { return nil }
      return made
    }
    guard let ready else { return }
    var shown = r.frame.adjustments
    if r.bypassed { shown.curves = nil }
    if r.levelsOff { shown.levels = nil }
    ScreenCopy.keep(ready.screen, of: ready.output)
    shownCurves = r.negative ? nil : shown.curves
    shownFrameID = r.frame.id
    showOnCanvas(canvasPicture(ready.output, shown, negative: r.negative))
    preparedShownEarly += 1
  }
  /// How many frames' pictures went on the canvas before the window caught up (`showPreparedNow`).
  private(set) var preparedShownEarly = 0
  /// The picture made ahead let go of, as if none had been: for the tests of a frame whose own
  /// picture is still to be made.
  func forgetMadeAhead() {
    prepareLock.withLock { (prepared, preparedRaw, preparing) = (nil, nil, nil) }
    preparedFor = nil
  }
  /// Whether the frame `id` about to be chosen in the single view has its picture made ahead, done
  /// and still what it reads now (`readyKey`), so that `showPreparedNow` will show it: only then
  /// is the window's update held for it. A stale one is not shown, and the film strip's picture of
  /// the frame stands in at once, as it did.
  private func preparedHolds(for id: UUID) -> Bool {
    guard singleView, !showsOriginal, !editingSingle, !composing, preparedFor == id, let frame = frames.first(where: { $0.id == id }) else { return false }
    let made = prepareLock.withLock { prepared.map { ($0.key, $0.overview) } }
    guard let made, made.1 === overview else { return false }
    return made.0 == readyKey(singleRequest(frame, token: 0), frame)
  }
  /// On the render queue: the picture made ahead for `r`, if it is what `r` reads, waited for while
  /// it is still being made (it is further on than a render begun now).
  private func takePrepared(_ r: SingleRender) -> Prepared? {
    guard let key = r.ready else { return nil }
    let making = prepareLock.withLock { preparing?.key == key ? preparing?.done : nil }
    if let making { _ = making.wait(timeout: .now() + 2) }
    return prepareLock.withLock {
      guard let ready = prepared, ready.key == key, ready.overview === r.overview else { return nil }
      prepared = nil
      return ready
    }
  }
  /// After the frame shown is rendered: the next frame the way they are being gone through made
  /// ahead (`Prepared`), the one on the other side read from its file. Not while a slider moves, a
  /// crop or region is edited, or for a frame whose 自动 still waits for its gray pixels (the
  /// finder's, kept by them, would not hold).
  private func readAhead(around frame: FilmFrame, token: Int) {
    guard singleView, let i = frames.firstIndex(where: { $0.id == frame.id }) else { return }
    // Which way the frames are gone through, from every frame shown, quick runs too (a frame passed
    // over in one left the way as it was before it, and the frame behind was made ahead).
    if let last = lastShownIndex, last != i { goingBack = i < last }
    lastShownIndex = i
    // Frames run through quickly: the one they stop at, once they have.
    if sliding {
      DispatchQueue.main.asyncAfter(deadline: .now() + Self.slideStep + 0.02) { [weak self] in
        guard let self, self.revision == token, self.selectedID == frame.id, !self.sliding else { return }
        self.readAhead(around: frame, token: token)
      }
      return
    }
    let ahead = goingBack ? i - 1 : i + 1, behind = goingBack ? i + 1 : i - 1
    if frames.indices.contains(ahead) { prepareAhead(frames[ahead]) }
    let around = [behind].filter(frames.indices.contains).map { frames[$0] }, raw = showsOriginal
    renderQueue.async { [weak self] in
      for f in around {
        guard let self, self.isCurrent(token) else { return }
        _ = raw ? try? self.dustFreeSource(for: f, full: false) : try? self.source(for: f)
      }
    }
  }
  private func prepareAhead(_ next: FilmFrame) {
    guard !sliding, !editingSingle, !composing else { return }
    if showsOriginal { return prepareRawAhead(next) }
    guard !(Self.findsAutoNeutrals && Self.wantsAutoNeutral(next)) else { return }
    var r = singleRequest(next, token: 0)
    (r.sliding, r.grays) = (false, nil)
    let key = readyKey(r, next)
    preparedFor = next.id
    let group = DispatchGroup()
    let begun = prepareLock.withLock { () -> Bool in
      guard prepared?.key != key, preparing?.key != key else { return false }
      group.enter()
      preparing = (key, group)
      // One kept at a time: some 100 MB on a copy.
      (prepared, preparedRaw) = (nil, nil)
      return true
    }
    guard begun else { return }
    prepareQueue.async { [weak self] in
      guard let self else { return group.leave() }
      let made = self.makeAhead(r, key: key)
      self.prepareLock.withLock {
        if self.preparing?.key == key {
          self.preparing = nil
          self.prepared = made
        }
      }
      group.leave()
    }
  }
  /// The film strip's frame under the pointer, in the single view: once the pointer has stayed on
  /// it a moment (`hoverDwell`), its picture is made ahead as the next frame's is (`prepareAhead`),
  /// so that a click on it shows it as soon as → would the next one, where a jump read and
  /// converted it only then (some 0.15 s on a copy). One is kept at a time: off the strip again
  /// without a click, the frame beside the one shown is made ahead again, as it was.
  func stripHover(_ id: UUID, inside: Bool) {
    hoverWork?.cancel()
    if inside {
      stripHovered = id
      guard singleView, id != selectedID else { return }
      let work = DispatchWorkItem { [weak self] in
        guard let self, self.stripHovered == id, self.singleView, id != self.selectedID,
          let frame = self.frames.first(where: { $0.id == id })
        else { return }
        self.prepareAhead(frame)
        self.hoverPrepared += 1
      }
      hoverWork = work
      DispatchQueue.main.asyncAfter(deadline: .now() + Self.hoverDwell, execute: work)
    } else if stripHovered == id {
      stripHovered = nil
      guard singleView, let shown = selected, preparedFor != nil, preparedFor != neighbourAhead(of: shown) else { return }
      let token = revision
      let work = DispatchWorkItem { [weak self] in
        guard let self, self.stripHovered == nil, self.revision == token, !self.rendering, self.selectedID == shown.id else { return }
        self.readAhead(around: shown, token: token)
      }
      hoverWork = work
      DispatchQueue.main.asyncAfter(deadline: .now() + Self.hoverDwell, execute: work)
    }
  }
  /// How long the pointer stays on a frame of the strip before its picture is made: passing over
  /// frames on the way to another starts nothing.
  static let hoverDwell = 0.1
  private var stripHovered: UUID?
  private var hoverWork: DispatchWorkItem?
  /// How many hovered frames had their picture made ahead, for the self-test.
  private(set) var hoverPrepared = 0
  /// The frame `readAhead` makes ahead beside `frame`, the way the frames are being gone through.
  private func neighbourAhead(of frame: FilmFrame) -> UUID? {
    guard let i = frames.firstIndex(where: { $0.id == frame.id }) else { return nil }
    let ahead = goingBack ? i - 1 : i + 1
    return frames.indices.contains(ahead) ? frames[ahead].id : nil
  }
  /// Whether frame `id`'s picture is the one made ahead, done and still what it reads: a click on
  /// it now shows it at once (`preparedHolds`). For the self-test.
  func madeAhead(_ id: UUID) -> Bool { preparedHolds(for: id) }
  /// What module ①'s raw picture of `frame` reads, for one made ahead to stand for it.
  private func rawReadyKey(_ frame: FilmFrame) -> String {
    analysisKey(frame, everything: true) + "|raw|\(String(describing: rawGains(frame)))"
  }
  private func prepareRawAhead(_ next: FilmFrame) {
    let key = rawReadyKey(next), gains = rawGains(next)
    preparedFor = next.id
    let group = DispatchGroup()
    let begun = prepareLock.withLock { () -> Bool in
      guard preparedRaw?.key != key, preparing?.key != key else { return false }
      group.enter()
      preparing = (key, group)
      (prepared, preparedRaw) = (nil, nil)
      return true
    }
    guard begun else { return }
    prepareQueue.async { [weak self] in
      guard let self else { return group.leave() }
      let wanted = { self.prepareLock.withLock { self.preparing?.key == key } }
      var made: PreparedRaw?
      if wanted(), let raw = try? self.dustFreeSource(for: next, full: false), wanted(),
        let output = ImagePipeline.shared.original(raw, settings: next.adjustments, oriented: true, gains: gains)
      {
        made = PreparedRaw(key: key, raw: raw, output: output, exposure: ImagePipeline.shared.exposure(raw), balance: self.baseBalance(of: next, raw: raw))
      }
      self.prepareLock.withLock {
        if self.preparing?.key == key {
          self.preparing = nil
          self.preparedRaw = made
        }
      }
      group.leave()
    }
  }
  /// On the render queue: ①'s raw picture made ahead for `r`, as `takePrepared`.
  private func takePreparedRaw(_ r: SingleRender) -> PreparedRaw? {
    guard let key = r.ready, !r.edit else { return nil }
    let making = prepareLock.withLock { preparing?.key == key ? preparing?.done : nil }
    if let making { _ = making.wait(timeout: .now() + 2) }
    return prepareLock.withLock {
      guard let ready = preparedRaw, ready.key == key else { return nil }
      preparedRaw = nil
      return ready
    }
  }
  /// On `prepareQueue`: `r`'s picture as `renderSingle` makes it, given up as soon as another is wanted.
  private func makeAhead(_ r: SingleRender, key: String) -> Prepared? {
    let wanted = { self.prepareLock.withLock { self.preparing?.key == key } }
    let frame = r.frame, p = r.profile
    guard wanted(), let cropped = try? source(for: frame), wanted() else { return nil }
    let analysis = ImagePipeline.shared.analyze(cropped, settings: frame.adjustments, profile: p)
    guard wanted() else { return nil }
    var shown = frame.adjustments
    if r.bypassed { shown.curves = nil }
    if r.levelsOff { shown.levels = nil }
    let loaded = frame.sourcePath != nil ? 3000 : 2200
    let sharpener = r.negative || r.demasked ? nil : Sharpening.sharpener(r.sharpening, frame: frame, maxDimension: loaded)
    guard let output = ImagePipeline.shared.render(cropped, settings: shown, profile: p, analysis: analysis, negative: r.negative, sharpener: sharpener),
      wanted()
    else { return nil }
    let screen = ImagePipeline.shared.screenReady(output, space: ScreenCopy.space)
    let measures = measureSingle(output, cropped: cropped, frame: frame, shown: shown, profile: p, analysis: analysis, negative: r.negative,
      edit: false, keepsThumbnail: !r.negative && !r.bypassed && !r.levelsOff && !r.demasked)
    return Prepared(key: key, overview: r.overview, source: cropped, analysis: analysis, output: output, screen: screen, measures: measures)
  }
  /// Module ①'s single frame: the raw picture in a linear response (`ImagePipeline.original`) and
  /// how it was exposed; nothing analysed, converted or measured beside it.
  private func renderOriginal(_ r: SingleRender, started: Date) {
    let frame = r.frame, edit = r.edit, token = r.token
    let ready = takePreparedRaw(r)
    if r.ready != nil {
      let id = frame.id, taken = ready != nil
      DispatchQueue.main.async {
        if taken { self.preparedTaken += 1 }
        if self.preparedFor == id { self.preparedFor = nil }
      }
    }
    do {
      step(0.05, "读取原图", token, since: started)
      let raw = try ready?.raw ?? dustFreeSource(for: frame, full: false)
      let context = edit ? try contextSource(for: frame) : nil
      var shown = frame.adjustments
      if edit { (shown.angle, shown.composition) = (nil, nil) }
      let balance = ready.map { $0.balance } ?? baseBalance(of: frame, raw: raw)
      guard let output = ready?.output ?? ImagePipeline.shared.original(context?.image ?? raw, settings: shown, oriented: true, gains: rawGains(frame)) else {
        throw DeskError.message("无法生成预览")
      }
      let exposure = ready.map { $0.exposure } ?? ImagePipeline.shared.exposure(raw)
      DispatchQueue.main.async {
        let newest = self.revision == token
        guard token > self.shownSingle, self.singleView, self.selectedID == frame.id, edit == self.editingSingle, r.composing == self.composing, self.showsOriginal else {
          if newest { self.rendering = false }
          return
        }
        self.shownSingle = token
        self.shownCurves = nil
        self.shownFrameID = frame.id
        self.showOnCanvas(output)
        // The base can be picked here too, on the film as the sensor read it.
        self.samplingInput = context?.image ?? raw
        if self.canvasRegion != context?.region { self.canvasRegion = context?.region }
        if edit { self.editRegionLock = context?.region }
        if self.exposureReading != exposure { self.exposureReading = exposure }
        if self.baseBalance != balance { self.baseBalance = balance }
        if newest { self.rendering = false }
        // The next raw picture read ahead, as ② and ③ make theirs.
        if newest, !edit { self.readAhead(around: frame, token: token) }
      }
    } catch {
      DispatchQueue.main.async {
        guard self.revision == token else { return }
        self.errorText = error.localizedDescription
        self.rendering = false
      }
    }
  }
  /// The film base's reading in `raw` (the frame's pixels as the sensor read them, cropped): where
  /// it was picked by hand, else where the app found it at the frame's edges, else the brightest film.
  func baseBalance(of frame: FilmFrame, raw: CGImage) -> BaseBalance? {
    let crop = frame.rect
    func inCrop(_ a: NormalRect) -> CGRect {
      CGRect(x: (a.x - crop.x) / crop.width, y: (a.y - crop.y) / crop.height, width: a.width / crop.width, height: a.height / crop.height)
    }
    let edges = (frame.edgeBase?.base != nil ? frame.edgeBase?.areas ?? [] : []).map(inCrop)
      .filter { $0.intersects(CGRect(x: 0, y: 0, width: 1, height: 1)) }
    let picked = frame.adjustments.basePicked.map { p in frame.sourcePath != nil ? inCrop(p) : p.cg }
    // Picked by hand (in ① or ②): that spot, which is what the lights are set by.
    if let picked, frame.adjustments.base != nil {
      return ImagePipeline.shared.baseBalance(raw, areas: [picked.insetBy(dx: -0.004, dy: -0.004)], source: "手动取样")
    }
    return edges.isEmpty
      ? ImagePipeline.shared.baseBalance(raw, areas: picked.map { [$0.insetBy(dx: -0.004, dy: -0.004)] } ?? [], source: picked == nil ? "最亮的胶片" : "手动取样")
      : ImagePipeline.shared.baseBalance(raw, areas: edges, source: "片边")
  }
  /// The gains ① shows a camera's raw picture with, for the screen only: its file is not white
  /// balanced, and a sensor reads green about twice as strongly as red and blue, so the raw
  /// picture as read is green. 日光 shows it in daylight white balance (`BaseBalance.daylight`),
  /// as the camera's live view and Capture One show it, green as read: a base the light makes grey
  /// in daylight looks grey. Nil for scans (the scanner balances to its lamp), imports, or with
  /// 原样 chosen. The exposure and the base readings stay the sensor's own.
  func rawGains(_ frame: FilmFrame) -> RGB? {
    guard preferences.balanceRawView, frame.sensorRead == true else { return nil }
    return BaseBalance.daylight
  }
  /// The film base's balance in the last picture taken, for the camera page, where ① shows the
  /// live view: read once the picture's edges have been looked at.
  @Published private(set) var lastShotBalance: LastShotBalance?
  /// Another roll begun or opened: the picture taken last was another roll's.
  func forgetLastShot() {
    lastCapture = nil
    lastShotBalance = nil
  }
  struct LastShotBalance: Equatable {
    var frame: String
    var balance: BaseBalance
  }
  /// After the edges of frame `id` are looked at (on the render queue) and what they found is set
  /// (on the main thread), its base read on the render queue.
  func updateLastShotBalance(_ id: UUID) {
    renderQueue.async {
      DispatchQueue.main.async {
        guard let f = self.frames.first(where: { $0.id == id }), f.adjustments.inputGamma == 1 else { return }
        self.renderQueue.async {
          let balance = (try? self.dustFreeSource(for: f, full: false, maxDimension: 800)).flatMap { self.baseBalance(of: f, raw: $0) }
          DispatchQueue.main.async {
            if let balance { self.lastShotBalance = LastShotBalance(frame: f.name, balance: balance) }
          }
        }
      }
    }
  }
  /// 原样 or 日光 for ①'s raw pictures; the strip's made again.
  func setBalanceRawView(_ on: Bool) {
    guard preferences.balanceRawView != on else { return }
    preferences.balanceRawView = on
    rawThumbnailKeys = [:]
    updateRawThumbnails()
    refresh()
  }
  /// The longest side of a film strip positive: the strip, a contact sheet page and the library
  /// show them far smaller, and a 61-megapixel copy kept whole was 24 MB a frame.
  static let thumbnailDimension = 1600
  /// The positives for the film strip, as they are now. Each frame is kept by what its conversion
  /// reads, so only the frames that changed are converted again; a pass asked for while another
  /// runs replaces it, going on from what is kept; and the passes go a frame at a time, so the
  /// single frame's render, asked for meanwhile, comes in between.
  /// Module ①'s film strip: each frame's raw picture, small, as `ImagePipeline.original` shows it,
  /// made while ① is shown and kept until the frame is read or cut otherwise.
  @Published private(set) var rawThumbnails = [UUID: CGImage]()
  private var rawThumbnailKeys = [UUID: String]()
  /// What a frame's raw picture in the strip is made from.
  static func rawThumbnailKey(_ f: FilmFrame, balanced: Bool = false) -> String {
    let a = f.adjustments
    let base = balanced ? "\(f.edgeBase?.areas ?? []) \(a.basePicked.map { "\($0)" } ?? "-") \(a.isSlide)" : "as read"
    return [f.id.uuidString, "\(f.rect)", f.scanPath ?? "", f.sourcePath ?? "", "\(a.rotation) \(a.flipHorizontal == true) \(a.angle ?? 0) \(a.inputGamma)", base].joined(separator: "|")
  }
  func updateRawThumbnails() {
    let ids = Set(frames.map(\.id))
    if rawThumbnails.keys.contains(where: { !ids.contains($0) }) {
      rawThumbnails = rawThumbnails.filter { ids.contains($0.key) }
      rawThumbnailKeys = rawThumbnailKeys.filter { ids.contains($0.key) }
    }
    let balanced = preferences.balanceRawView
    let wanted = frames.filter { rawThumbnailKeys[$0.id] != Self.rawThumbnailKey($0, balanced: balanced) }
    guard showsOriginal, !wanted.isEmpty else { return }
    renderQueue.async { [weak self] in
      guard let self else { return }
      let made = wanted.compactMap { f -> (UUID, String, CGImage)? in
        // 480 pixels, as ②'s: sharp still in a strip dragged taller.
        guard let raw = try? self.dustFreeSource(for: f, full: false, maxDimension: 480),
          let small = ImagePipeline.shared.original(raw, settings: f.adjustments, oriented: true, gains: self.rawGains(f))
        else { return nil }
        return (f.id, Self.rawThumbnailKey(f, balanced: balanced), small)
      }
      DispatchQueue.main.async {
        for (id, key, small) in made {
          self.rawThumbnails[id] = small
          self.rawThumbnailKeys[id] = key
        }
      }
    }
  }
  /// The positives the library kept of the roll in `folder`, small, shown at once in the strip and
  /// on the light table, each replaced as its frame is converted: a roll of 61-megapixel copy
  /// shots reads 370 MB a frame before its first positive.
  private func showKeptPositives(_ folder: URL) {
    let cache = RollLibrary.cacheFolder(for: folder)
    var kept = [UUID: CGImage]()
    for f in frames {
      let url = cache.appendingPathComponent(f.id.uuidString + ".jpg")
      guard let src = CGImageSourceCreateWithURL(url as CFURL, nil), let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else { continue }
      kept[f.id] = image
    }
    keptPositivesShown = kept
    thumbnails = kept
  }
  func updateThumbnails() {
    if showsOriginal { updateRawThumbnails() }
    if showsDemasked { updateDemaskThumbnails() }
    guard overview != nil else { return }
    thumbnailRevision += 1
    // Each frame's picture by what it is made from but for how it faces, and that facing: one
    // key read a frame, as before.
    let unfaced = Dictionary(frames.map { f -> (UUID, String) in
      var plain = f
      plain.adjustments = f.adjustments.unfaced
      return (f.id, analysisKey(plain, everything: true))
    }, uniquingKeysWith: { a, _ in a })
    // The frame shown alone last: its own render comes first, rather than after its strip copy is
    // converted (some 80 ms on a copy; 自动 chosen waited for it).
    let ordered = singleView ? frames.filter { $0.id != selectedID } + frames.filter { $0.id == selectedID } : frames
    let request = ThumbnailPass(
      token: thumbnailRevision, frames: ordered, profile: conversionProfile,
      keys: Dictionary(frames.map { f in
        let facing = f.adjustments.facing
        return (f.id, (unfaced[f.id] ?? "") + "|facing \(facing.rotation) \(facing.mirrored)")
      }, uniquingKeysWith: { a, _ in a }),
      unfaced: unfaced)
    wantedLock.lock()
    wantedThumbnails = request
    let queued = thumbnailsQueued
    thumbnailsQueued = true
    wantedLock.unlock()
    if !queued { renderQueue.async { [weak self] in self?.thumbnailPass() } }
  }
  private final class ThumbnailPass {
    let token: Int, profile: FilmProfile, keys: [UUID: String]
    /// Each frame's key but for how it faces: a frame only turned or mirrored is the picture it
    /// had, turned.
    let unfaced: [UUID: String]
    var pending: ArraySlice<FilmFrame>
    var result = [UUID: CGImage]()
    /// The frames converted, of those that had to be.
    var done = 0, total = 0
    /// When it began and last showed what it had made, and what it has made since.
    let started = Date()
    var shownAt = Date()
    var unshown = [UUID: CGImage]()
    init(token: Int, frames: [FilmFrame], profile: FilmProfile, keys: [UUID: String], unfaced: [UUID: String]) {
      (self.token, self.profile, self.keys, self.unfaced, pending) = (token, profile, keys, unfaced, frames[...])
    }
  }
  private var thumbnailRevision = 0
  static let thumbnailsShownEvery = 0.25
  /// The pass asked for last, not yet begun (`wantedLock`).
  private var wantedThumbnails: ThumbnailPass?
  private var thumbnailsQueued = false
  /// Each frame's positive by what it was converted from (render queue only).
  private var keptThumbnails = [UUID: (key: String, unfaced: String, facing: Facing, image: CGImage)]()
  /// What the curves' histograms on the light table were worked out from last: the selected
  /// frame, its strip positive (and what that was made from but for how it faces), the curves.
  /// The table's every refresh worked them out again, some 15 ms on the main thread at each turn
  /// of the roll, and again for the positive turned, whose tones are the same.
  private var tableHistogramsOf: (frame: UUID, picture: CGImage, unfaced: String?, curves: ToneCurves?)?
  /// The curves' histograms of `picture`, the selected frame's strip positive, on the light table.
  func tableHistograms(of picture: CGImage) {
    guard let f = selected else { return }
    let curves = f.adjustments.curves
    let unfaced = keptThumbnails[f.id].flatMap { $0.image === picture ? $0.unfaced : nil }
    if let was = tableHistogramsOf, was.frame == f.id, was.curves == curves,
      was.picture === picture || (unfaced != nil && was.unfaced == unfaced)
    {
      tableHistogramsOf = (f.id, picture, unfaced, curves)
      if tableHistogramsPending { tableHistogramsToken += 1; tableHistogramsPending = false }
      return
    }
    tableHistogramsOf = (f.id, picture, unfaced, curves)
    // 色阶 is the single view's: its input is read there.
    levelsHistogram = nil
    // Worked out off the main thread (some 15–40 ms of it at each frame chosen on the table), the
    // window's update for the frame held for them (`select`), so that they come in it.
    tableHistogramsToken += 1
    tableHistogramsPending = true
    let token = tableHistogramsToken, id = f.id
    histogramQueue.async { [weak self] in
      let made = Self.histograms(picture, curves: curves)
      DispatchQueue.main.async {
        guard let self, self.tableHistogramsToken == token else { return }
        self.tableHistogramsPending = false
        if self.selectedID == id, !self.singleView { (self.histogram, self.channelHistograms) = made }
        self.windowGate.releaseDeferred()
      }
    }
  }
  private let histogramQueue = DispatchQueue(label: "epscan.table-histograms", qos: .userInitiated, autoreleaseFrequency: .workItem)
  /// The table's histograms asked for last, and whether they are still being worked out.
  private var tableHistogramsToken = 0
  private(set) var tableHistogramsPending = false
  private var thumbnailsWaiting: Bool {
    wantedLock.lock()
    defer { wantedLock.unlock() }
    return thumbnailsQueued
  }
  private func thumbnailPass() {
    wantedLock.lock()
    let wanted = wantedThumbnails
    wantedThumbnails = nil
    thumbnailsQueued = false
    wantedLock.unlock()
    guard let pass = wanted else { return }
    // Those to convert: not kept as they are now, nor only turned or mirrored from what is kept.
    pass.total = pass.pending.filter { f in
      pass.keys[f.id].map { keptThumbnails[f.id]?.key != $0 } ?? false && keptThumbnails[f.id]?.unfaced != pass.unfaced[f.id]
    }.count
    // The bar comes once the pass has taken a while (`thumbnailStep`): one of some 40 ms a frame,
    // the roll's slopes changed, flashed it.
    thumbnailStep(pass)
  }
  /// One frame of `pass`, then the next on the queue's turn; a newer pass asked for takes over.
  private func thumbnailStep(_ pass: ThumbnailPass) {
    guard !thumbnailsWaiting else { return }
    guard let f = pass.pending.popFirst() else {
      keptThumbnails = keptThumbnails.filter { pass.keys[$0.key] != nil }
      let result = pass.result
      DispatchQueue.main.async {
        guard pass.token == self.thumbnailRevision else { return }
        self.thumbnails = result
        self.keptPositivesShown = [:]
        if self.positivesLoading != nil { self.positivesLoading = nil }
      }
      return
    }
    if let key = pass.keys[f.id], let unfaced = pass.unfaced[f.id] {
      if let kept = keptThumbnails[f.id], kept.key == key {
        pass.result[f.id] = kept.image
      } else if let kept = keptThumbnails[f.id], kept.unfaced == unfaced,
        let turned = ImagePipeline.shared.refaced(kept.image, from: kept.facing, to: f.adjustments.facing)
      {
        // Only turned or mirrored: the picture it had, turned, in some milliseconds, shown with
        // the rest of the pass at its end, the strip and the table laid out once.
        keptThumbnails[f.id] = (key, unfaced, f.adjustments.facing, turned)
        pass.result[f.id] = turned
      } else if let input = try? source(for: f),
        let positive = try? ImagePipeline.shared.preview(input, settings: f.adjustments, profile: pass.profile)
      {
        let small = ImagePipeline.shared.scaled(positive, maxDimension: Self.thumbnailDimension)
        keptThumbnails[f.id] = (key, unfaced, f.adjustments.facing, small)
        pass.result[f.id] = small
        pass.done += 1
        pass.unshown[f.id] = small
        // Shown as they come rather than when the whole roll is done, but at most every quarter
        // second: each showing updates the whole window, and a frame at a time a roll's slopes
        // changed (12 copies, some 40 ms each) updated it a dozen times running. The bar only for a
        // pass that takes a while.
        let now = Date()
        if now.timeIntervalSince(pass.shownAt) >= Self.thumbnailsShownEvery {
          pass.shownAt = now
          let batch = pass.unshown, token = pass.token
          pass.unshown = [:]
          let progress = pass.total >= 2 && now.timeIntervalSince(pass.started) > 0.5 ? LoadProgress(done: pass.done, total: pass.total) : nil
          DispatchQueue.main.async {
            guard token == self.thumbnailRevision else { return }
            if batch.contains(where: { self.thumbnails[$0.key] !== $0.value }) { self.thumbnails.merge(batch) { _, new in new } }
            if let progress, self.positivesLoading != progress { self.positivesLoading = progress }
          }
        }
      }
    }
    renderQueue.async { [weak self] in self?.thumbnailStep(pass) }
  }
  func sample(_ point: CGPoint) {
    guard let i = selectedIndex, !rendering else { return }
    if tool == .dust {
      if singleView { markDust(at: point) }
      return
    }
    if tool == .curvePick {
      if singleView { pickOnCurves(at: point) }
      return
    }
    if tool == .it8 {
      guard singleView, it8Marks.count < IT8Layout.marks.count else { return }
      it8Marks.append(ImageGeometry.raw(point, settings: frames[i].adjustments, aspect: shownAspect(frames[i])))
      status = it8Marks.count < IT8Layout.marks.count
        ? "下一个：\(IT8Layout.marks[it8Marks.count]) 的中心" : "6 个点已就位 · 检查色块位置后点「生成标定」"
      return
    }
    let input: CGImage
    if singleView {
      guard let samplingInput else { return }
      input = samplingInput
    } else {
      guard let overview else { return }
      input = overview
    }
    let r = ImagePipeline.shared.samples(input, maxDimension: 2000)
    let pt = singleView ? ImageGeometry.raw(point, settings: frames[i].adjustments, aspect: shownAspect(frames[i])) : point
    let x = Int(pt.x * Double(r.width))
    let y = Int(pt.y * Double(r.height))
    var sum = [Double](repeating: 0, count: 3)
    var n = 0.0
    // A large fixed 7×7 window can mix a thin film-base strip with image content.
    let radius = max(1, min(3, Int(Double(min(r.width, r.height)) * 0.006)))
    for dy in -radius...radius {
      for dx in -radius...radius {
        let p = r.pixel(x + dx, y + dy).values
        for c in 0..<3 { sum[c] += p[c] }
        n += 1
      }
    }
    let color = RGB(sum.map { $0 / n })
    if tool == .calibrate {
      // Keep the tool for the next point. The base is the one this frame converts with.
      guard singleView, let analysis = toneAnalysis else { return }
      let crop = frames[i].rect
      let point = NeutralPoint(
        frame: frames[i].id, value: color,
        base: analysis.base,
        gamma: frames[i].adjustments.inputGamma,
        at: CGPoint(x: crop.x + pt.x * crop.width, y: crop.y + pt.y * crop.height), name: frames[i].name,
        reading: PointReading(crosstalk: frames[i].crosstalk, flatID: frames[i].flatID))
      // Added to the calibration in use, made here: its points first.
      if calibrationPoints.isEmpty, resumableCalibration != nil { resumeCalibration() }
      calibrationPoints.append(point)
      let span = calibrationPoints.map { $0.density[1] }
      status = String(
        format: "已取 %d 个中性点 · 本点绿色密度 %.2f · 跨度 %.2f D", calibrationPoints.count, point.density[1],
        (span.max() ?? 0) - (span.min() ?? 0))
      // The picture stays as it was while points are picked; 「完成取点」 makes the preset.
      if calibrationPoints.count >= 3, (span.max() ?? 0) - (span.min() ?? 0) >= FilmCalibration.minimumSpan {
        status += " · 够了就点「完成取点」生成预设"
      }
      // A base only estimated from the frame's clearest film is denser than the film's own: the
      // point's density, and the preset's slopes and neutral with it, lean by it.
      if (frames[i].adjustments.base ?? frames[i].adjustments.rollBase) == nil {
        status += " · 这张的片基只是按最透处估计的，标定会跟着偏：先在片边或片头取片基，或在片边看得到片基的画面上取点"
      }
      return
    }
    if tool == .base {
      // Read in the picture shown (the frame's surroundings while the base is picked), kept as
      // `basePicked` is read: a scan's was kept in its surroundings and read in its crop.
      let at = singleView
        ? NormalRect(x: pt.x - Double(radius) / Double(r.width), y: pt.y - Double(radius) / Double(r.height),
          width: Double(2 * radius + 1) / Double(r.width), height: Double(2 * radius + 1) / Double(r.height))
          .mapped(into: shownRegion(frames[i])).relative(to: Self.basePickSpace(frames[i]))
        : nil
      setFilmBase(color, at: at)
    } else if tool == .shadowNeutral {
      guard singleView else { return }
      setShadowNeutral(repairedReading(color, at: pt, frame: frames[i]))
    } else if tool == .neutral {
      // Where in the picture: the grey is picked on the frame as cropped; as repaired, the picture
      // ③ grades.
      let crop = frames[i].rect
      setNeutral(singleView ? repairedReading(color, at: pt, frame: frames[i]) : color, at: singleView
        ? NormalRect(x: crop.x + (pt.x - Double(radius) / Double(r.width)) * crop.width, y: crop.y + (pt.y - Double(radius) / Double(r.height)) * crop.height,
          width: Double(2 * radius + 1) / Double(r.width) * crop.width, height: Double(2 * radius + 1) / Double(r.height) * crop.height)
        : nil)
    }
    // The picked balance comes in as a whole, not as a fader's steps.
    fadeInNextPicture()
    tool = .select
    refresh()
  }
  /// A reading of the negative as the frame's light-leak repair leaves it at `pt` (0–1 of the
  /// picture as the conversion reads it): what ③'s grey pickers take, so a grey picked where a leak
  /// was repaired is grey in the repaired picture. The reading as it is without a repair.
  func repairedReading(_ color: RGB, at pt: CGPoint, frame f: FilmFrame) -> RGB {
    let s = f.adjustments
    guard s.inputIsNegative, let fix = s.leakFix, let field = LeakFixStore.shared.field(fix), let analysis = toneAnalysis else { return color }
    let slopes = ImagePipeline.slopes(s, conversionProfile).slopes.values, toe = ImagePipeline.toe(s, conversionProfile).values
    let at = field.sample(Double(pt.x), Double(pt.y))
    return RGB((0..<3).map { c in
      let base = max(0.0001, analysis.base.values[c])
      let d = log10(base / max(0.000001, color.values[c])) * s.inputGamma
      let e = FilmToe.exposure(d / slopes[c], width: toe[c])
      return base / pow(10, FilmToe.density(at.a[c] * e + at.d[c], width: toe[c]) * slopes[c] / s.inputGamma)
    })
  }
  /// The film base from a reading of unexposed film. One edit to undo, whether picked on the
  /// canvas or by an assistant. The white balance stays as it was: automatic follows the new base,
  /// a grey picked is still that grey. (Until 0.22.4 picking the base turned 自动 off and let the
  /// grey go, which left a negative balanced by nothing, green under sunlight, with no switch
  /// left to show it once 自动 became a key.)
  func setFilmBase(_ color: RGB, at place: NormalRect? = nil) {
    change("取片基") {
      $0.base = color
      $0.basePicked = place
    }
    status = "已取片基"
    // The roll's slopes read each frame against its base: this one is read again (until 0.23.10 a
    // base picked left the estimate as it was, read against the base before).
    updateRollSlopes()
    updateThumbnails()
  }
  /// Back to the automatic base (the roll's from between the frames or the film's edge, else the
  /// frame's thinnest film), the roll's slopes estimated again with it; `announce` flashes where
  /// it is read now (`announceAutoBase`).
  func useAutoBase(announce: Bool = true) {
    change("自动片基") {
      $0.base = nil
      $0.basePicked = nil
    }
    updateRollSlopes()
    if announce { announceAutoBase() }
  }
  /// The white balance's three, as Lightroom's 白平衡 menu has them (原片 / 自动 / 自定义):
  /// - 原片: the film as its conversion gives it, nothing taken from the scene: a negative by its
  ///   base alone, with a calibrated preset its neutral; a slide its own colour.
  /// - 自动: estimated from the picture (a negative's channels' blacks aligned; a slide's channels
  ///   each stretched from its darkest to its brightest, for a faded or cast slide).
  /// - 自定义: a grey picked, or 冷暖 / 绿洋红 moved off either. Chosen from 自动, the gray pixels'
  ///   grey is kept as one picked, the colour as it was; with none to keep, the grey picker.
  /// 原片 and 自动 set 冷暖 and 绿 / 洋红 to 0 and let a grey go, as Lightroom's menu sets its
  /// temperature and tint; 阴影冷暖 / 阴影色调 and the base stay.
  enum BalanceMode: String, CaseIterable, Identifiable {
    case asShot = "原片", auto = "自动", custom = "自定义"
    var id: String { rawValue }
  }
  /// A negative converted with a preset that has a neutral of its own: its 原片 is that neutral.
  /// 自动 is the picture's gray pixels', looked for near it (`GrayPixelNeutral`); on a frame from
  /// before 0.23.3 (`Adjustments.autoNeutral` nil) it is still that neutral, as 原片.
  var balancesByCalibration: Bool { conversionProfile.offsets != nil && settings.inputIsNegative && !settings.isSlide }
  /// Where the selected colour negative's white balance stands against 原片, in 冷暖's and
  /// 绿 / 洋红's own units, as the balance its 自动, grey or 原片 gives (`ToneAnalysis.balance`, against
  /// 原片's: the calibrated neutral, or none) would read on those sliders. The sliders show this plus
  /// what they add (the user's call, 2026-11-14: 自动 and a grey picked leave them where they put the
  /// frame, not at 0, so the frames can be compared). A slide's the same way, its 自动 or grey being
  /// each channel's gain on its light (`slideBalanceReading`; until 0.26.16 a slide's read 0 on any
  /// of them). Nil for black and white or a positive file, and while the frame is not yet analysed.
  var balanceBase: (warmth: Double, tint: Double)? {
    let s = settings
    guard let a = toneAnalysis else { return nil }
    if s.isSlide && !s.isMonochrome { return Self.slideBalanceReading(a, exposure: s.exposure) }
    guard Self.balancesLayers(s) else { return nil }
    let ref = conversionProfile.offsets.map { o in RGB(o.values.map { -$0 }) } ?? .zero
    return Self.balanceReading(a.balance, against: ref, low: a.low, high: a.high)
  }
  /// A slide's balance (`a`'s gain and black on each channel's light, 原片 being neither) as 冷暖
  /// and 绿 / 洋红 would make it from 原片: the light the balance prints as a mid grey (`at`, on the
  /// screen's scale), printed without the balance, and the shift the sliders add to the print
  /// (`Kernels.toned`) that brings its three channels back together. A gain multiplies a slide's
  /// light while the sliders add to its encoded print, so the two meet exactly at that grey only,
  /// near it elsewhere. The frame's ends as the balance has them, those of 原片 lying close by (both
  /// print as light as 自动).
  static func slideBalanceReading(_ a: ToneAnalysis, exposure: Double, at mid: Double = 0.5) -> (warmth: Double, tint: Double) {
    let span = max(a.high - a.low, 0.000001), scale = pow(2, exposure), encode = 1 / ImagePipeline.slideEncoding
    let light = a.low + span * pow(mid, 1 / encode) / scale
    let plain = (0..<3).map { c -> Double in
      let read = (light - a.balance.values[c]) / max(a.gain.values[c], 0.000001)
      let t = (read - a.low) / span * scale
      return (t < 0 ? -1 : 1) * pow(abs(t), encode)
    }
    let d = plain.map { mid - $0 }
    return ((d[0] - d[2]) / 0.24, (d[0] + d[2] - 2 * d[1]) / 0.30)
  }
  /// A balance in log exposure, against `reference`, as 冷暖 and 绿 / 洋红 would shift the print to
  /// make it (`Kernels.toned`: each 1 of 冷暖 takes red up and blue down 0.12 of the print, each 1 of
  /// 绿 / 洋红 red and blue up 0.05 and green down 0.10), the frame's levels (`low` to `high`, its
  /// whole print) taking log exposure to the print. What all three channels share is no colour.
  static func balanceReading(_ balance: RGB, against reference: RGB, low: Double, high: Double) -> (warmth: Double, tint: Double) {
    let span = max(0.05, high - low)
    let q = (0..<3).map { (balance.values[$0] - reference.values[$0]) / span }
    return ((q[0] - q[2]) / 0.24, (q[0] + q[2] - 2 * q[1]) / 0.30)
  }
  /// 原片 on a colour negative with no calibrated neutral in use: chosen there, it balances nothing
  /// (`Adjustments.bareAsShot`); with one, it is that neutral.
  var asShotIsBare: Bool { !balancesByCalibration && Self.balancesLayers(settings) }
  /// A colour negative: its three layers balanced by a neutral.
  static func balancesLayers(_ a: Adjustments) -> Bool { a.inputIsNegative && !a.isSlide && !a.isMonochrome }
  /// 原片 on a colour negative is the calibrated neutral. With none in use (no calibrated preset, or
  /// its calibration switched off) it balances nothing, and the frame takes the film's and the copy
  /// light's cast (a roll copied under the RGB light came out green-blue, red 0.22 log short); so
  /// such frames are balanced as 自动, by their gray pixels, their warmth and tint kept (the user's
  /// call, 2026-11-14, frames from before too). Run before each conversion, so whatever brought
  /// 原片 there (the calibration switched off, another preset, a paste, an old roll opened) is
  /// undone with the edit that did it.
  /// How many frames it balanced so.
  @discardableResult func balanceUncalibrated() -> Int {
    guard conversionProfile.offsets == nil else { return 0 }
    // Not one chosen so by hand (from 0.26.25, at the user's word): the base alone taken out.
    let asShot = frames.indices.filter { i in
      let a = frames[i].adjustments
      return Self.balancesLayers(a) && !a.autoWhiteBalance && a.neutralSample == nil && a.bareAsShot != true
    }
    for i in asShot {
      frames[i].adjustments.autoWhiteBalance = true
      if frames[i].adjustments.autoNeutral == nil { frames[i].adjustments.autoNeutral = .pending }
    }
    return asShot.count
  }
  var balanceMode: BalanceMode {
    let s = settings
    if s.neutralSample != nil || s.warmth != 0 || s.tint != 0 || s.slideContrast != nil { return .custom }
    return s.autoWhiteBalance && (s.balancesByGrays || !balancesByCalibration) ? .auto : .asShot
  }
  /// 自动 as it was before gray pixels: a frame of an older roll left as it was graded, until 自动
  /// is chosen again.
  var balanceIsOldAuto: Bool {
    let s = settings
    return balanceMode == .auto && s.autoNeutral == nil && s.inputIsNegative && !s.isSlide && !s.isMonochrome
  }
  func setBalanceMode(_ chosen: BalanceMode) {
    guard selected != nil else { return }
    // 原片 on a colour negative without a calibrated neutral balances nothing: kept as chosen
    // (`Adjustments.bareAsShot`), not balanced as 自动 as one that came there otherwise is.
    let mode = chosen
    switch mode {
    case .custom:
      let s = settings
      guard balanceMode != .custom else {
        status = "自定义白平衡：取中性灰，或拖冷暖、绿 / 洋红"
        return
      }
      // 自动 by the gray pixels found: that grey kept as one picked (where, not known), so the
      // colour and the sliders stay as they are and the menu reads 自定义; it is no longer looked
      // for again when the picture changes. Not where the roll's one balance stands in for it.
      let rollBalanced = s.sharedBalance == true && conversionProfile.offsets == nil && !s.isSlide
      if s.autoWhiteBalance, s.balancesByGrays, !rollBalanced, let grey = s.autoNeutral?.reading {
        change("白平衡 · 自定义") { ($0.neutralSample, $0.neutralPicked) = (grey, nil) }
        status = "自定义白平衡：定在自动找到的灰上，之后不再随画面重找 · 可以再取中性灰，或拖冷暖、绿 / 洋红"
        updateThumbnails()
        return
      }
      // Nothing of its own to keep (原片, or 自动 with no grey found): the grey picker, to set one.
      useTool(.neutral)
      status = "自定义白平衡：点画面中应为灰色的地方（N），或拖冷暖、绿 / 洋红"
    case .asShot, .auto:
      let auto = mode == .auto
      let s = settings
      // 自动 on a colour negative or a slide is the gray pixels': chosen on an older frame, it
      // starts using them.
      let grays = auto && !s.isMonochrome && (s.inputIsNegative || s.isSlide)
      // Chosen on an older frame, either one also keeps the frame as light as 自动 from then on
      // (`Adjustments.balanceKeepsLightness`).
      let bare = !auto && asShotIsBare ? true : nil
      // 原片 puts the whole section at zero (the user's word, 2026-12-05): the shadows' warmth and
      // tint too. 自动 leaves those, which go on top of it.
      let shadowsSet = s.shadowWarmth != nil || s.shadowTint != nil
      guard s.autoWhiteBalance != auto || s.neutralSample != nil || s.warmth != 0 || s.tint != 0 || s.slideContrast != nil
        || s.autoNeutral == nil || s.bareAsShot != bare || (!auto && shadowsSet) else { return }
      change("白平衡 · " + mode.rawValue) {
        $0.autoWhiteBalance = auto
        $0.bareAsShot = bare
        ($0.neutralSample, $0.neutralPicked) = (nil, nil)
        ($0.warmth, $0.tint, $0.slideContrast) = (0, 0, nil)
        if !auto { ($0.shadowWarmth, $0.shadowTint) = (nil, nil) }
        if grays || $0.autoNeutral == nil { $0.autoNeutral = .pending }
      }
      status = grays && s.isSlide ? "白平衡：自动，按画面里接近灯光白的灰像素；找不到时是片子本来的颜色"
        : grays ? "白平衡：自动，按画面里的灰像素 · 冷暖、绿 / 洋红回到它定下的位置"
        : auto ? "白平衡：自动 · 冷暖、绿 / 洋红回到它定下的位置"
        : balancesByCalibration ? "白平衡：原片，标定预设记下的中性 · 这一栏都归零"
        : settings.isSlide ? "白平衡：原片，片子本来的颜色 · 这一栏都归零" : "白平衡：原片，只除片基，不按画面配平，胶片和翻拍灯的偏色都留着 · 这一栏都归零"
      updateThumbnails()
    }
  }
  /// Auto white balance on a reading of something that should be grey: the grey sets the
  /// balance, and auto stays on to fit each channel's contrast where the preset leaves that to it.
  func setNeutral(_ color: RGB, at place: NormalRect? = nil) {
    change("中性点") {
      $0.neutralSample = color
      $0.neutralPicked = place
      $0.autoWhiteBalance = true
      $0.bareAsShot = nil
      // Picked on an older frame: as light as 自动 from then on (`Adjustments.balanceKeepsLightness`).
      if $0.autoNeutral == nil { $0.autoNeutral = .pending }
    }
    status = "已按中性点自动白平衡"
    updateThumbnails()
  }
  /// The shadow warmth and shadow tint that make a reading of something grey in shadow come out
  /// grey (`ImagePipeline.shadowBalance`), as one edit. False, with the reason in the status, where
  /// the point is too dark or too light for the dark tones' controls to reach.
  @discardableResult
  func setShadowNeutral(_ color: RGB) -> Bool {
    // A slide: the light grey picked and this dark one set each channel's contrast, so both come
    // out grey (`Adjustments.slideContrast`): a cross-processed or faded slide's cast that changes
    // with brightness, which a balance's gain and offset cannot take out.
    if settings.isSlide {
      guard let light = settings.neutralSample else {
        status = "反转片：先用「中性灰」点一处亮的中性灰，再用「阴影中性」点一处暗的，三个通道的反差一起定"
        return false
      }
      guard let k = Self.slideContrast(light: light, dark: color, gamma: settings.inputGamma) else {
        status = "两个中性点太接近（亮暗至少要差一档），或者有一个通道在暗处读不出来：换一处更暗、但不是全黑的中性点"
        return false
      }
      change("通道反差") {
        $0.slideContrast = k
        ($0.shadowWarmth, $0.shadowTint) = (nil, nil)
      }
      status = String(format: "已按亮、暗两个中性点定通道反差：红 %.2f、蓝 %.2f（绿为 1），亮处和暗处的灰都是灰", k.r, k.b)
      updateThumbnails()
      return true
    }
    guard let analysis = toneAnalysis,
      let found = ImagePipeline.shadowBalance(color, settings: settings, profile: conversionProfile, analysis: analysis)
    else {
      status = "这一点太暗或太亮，阴影冷暖和阴影色调够不着：点亮度在暗部到中间调之间的阴影"
      return false
    }
    change("阴影中性点") {
      $0.shadowWarmthAmount = (found.warmth * 100).rounded() / 100
      $0.shadowTintAmount = (found.tint * 100).rounded() / 100
    }
    status = String(format: "已按阴影中性点配平阴影：阴影冷暖 %+.2f、阴影色调 %+.2f", settings.shadowWarmthAmount, settings.shadowTintAmount)
      + (found.reached ? "" : "（已到滑块的一端，还没完全中性）")
    updateThumbnails()
    return true
  }
  /// The power each channel of a slide's light is raised to, green 1, so that a light neutral and a
  /// dark one (encoded readings, `gamma` their encoding) both come out grey: the slope of each
  /// channel's log light against green's between them. Nil where they lie under a stop apart in
  /// green, a channel barely changes between them, or the answer is past a third or three times.
  static func slideContrast(light: RGB, dark: RGB, gamma: Double) -> RGB? {
    let g = max(0.1, gamma)
    let l = light.values.map { log(max(1e-6, pow(max(0, $0), g))) }, d = dark.values.map { log(max(1e-6, pow(max(0, $0), g))) }
    let green = l[1] - d[1]
    guard green >= log(2.0) else { return nil }
    var k = [1.0, 1.0, 1.0]
    for c in [0, 2] {
      let span = l[c] - d[c]
      guard span > 0.1 else { return nil }
      k[c] = green / span
      guard k[c] > 0.33, k[c] < 3 else { return nil }
    }
    return RGB(r: (k[0] * 1000).rounded() / 1000, g: 1, b: (k[2] * 1000).rounded() / 1000)
  }
  func scanEnabled() {
    guard !isWorking else { return }
    startScanBatch(frames.filter { $0.enabled && $0.sourcePath == nil }.map(\.id))
  }
  /// The toolbar's and menu's scans. A batch first shows what it will take; a single frame only
  /// when the disk is too full for it.
  func requestScanEnabled() {
    guard !isWorking else { return }
    var targets = frames.filter { $0.enabled && $0.sourcePath == nil }
    guard !targets.isEmpty else { return }
    // A batch that stopped part way, run again: those already scanned at this resolution are
    // asked about, not scanned again unasked (until 0.22.4 they were).
    let scanned = targets.filter { $0.hasFullResolution && $0.scanDPI == dpi }
    if !scanned.isEmpty {
      switch askRescan(scanned.count, targets.count, dpi) {
      case .none: return
      case .all: break
      case .rest: targets = targets.filter { f in !scanned.contains { $0.id == f.id } }
      }
      guard !targets.isEmpty else { return }
    }
    let plan = scanPlan(targets)
    guard (targets.count == 1 && plan.fits) || confirmScan(plan, "扫描 \(plan.frames) 张 · \(plan.dpi) dpi？", "开始扫描") else { return }
    startScanBatch(targets.map(\.id))
  }
  func requestScanSelected() {
    guard let selected, !isWorking else { return }
    if selected.sourcePath == nil {
      let plan = scanPlan([selected])
      guard plan.fits || confirmScan(plan, "扫描第 \(selected.name) 张 · \(plan.dpi) dpi？", "开始扫描") else { return }
    }
    scanSelected()
  }
  /// Some of the frames ticked already scanned at this resolution: scan the rest, all again, or
  /// none. Tests answer for the user.
  enum RescanChoice { case rest, all, none }
  var askRescan: (_ scanned: Int, _ ticked: Int, _ dpi: Int) -> RescanChoice = { scanned, ticked, dpi in
    let alert = NSAlert()
    if scanned == ticked {
      alert.messageText = "勾选的 \(ticked) 张都已经按 \(dpi) dpi 扫过"
      alert.informativeText = "再扫一遍会换掉它们的原图（旧的留在工程的 Originals 里）。"
      alert.addButton(withTitle: "全部重扫")
      alert.addButton(withTitle: "取消")
      return alert.runModal() == .alertFirstButtonReturn ? .all : .none
    }
    alert.messageText = "勾选的 \(ticked) 张里有 \(scanned) 张已经按 \(dpi) dpi 扫过"
    alert.informativeText = "只扫没扫过的 \(ticked - scanned) 张，或者全部重扫。"
    alert.addButton(withTitle: "只扫没扫过的 \(ticked - scanned) 张")
    alert.addButton(withTitle: "全部重扫")
    alert.addButton(withTitle: "取消")
    switch alert.runModal() {
    case .alertFirstButtonReturn: return .rest
    case .alertSecondButtonReturn: return .all
    default: return .none
    }
  }
  /// Asks before a scan, with the plan's summary; true starts it. Tests answer for the user.
  var confirmScan: (ScanPlan, String, String) -> Bool = { plan, title, button in
    let answer = AppModel.scanAlert(plan, title: title, button: button).runModal()
    return answer == (plan.fits ? .alertFirstButtonReturn : .alertSecondButtonReturn)
  }
  static func scanAlert(_ plan: ScanPlan, title: String, button: String) -> NSAlert {
    let alert = NSAlert()
    alert.messageText = plan.fits ? title : "磁盘空间不足"
    alert.informativeText = plan.summary
    if plan.fits {
      alert.addButton(withTitle: button)
      alert.addButton(withTitle: "取消")
    } else {
      // Not enough room: cancelling is the default.
      alert.alertStyle = .critical
      alert.addButton(withTitle: "取消")
      alert.addButton(withTitle: "仍然扫描")
    }
    return alert
  }
  /// What scanning these frames would take at `dpi` (the chosen resolution by default).
  func scanPlan(_ targets: [FilmFrame], dpi planDPI: Int? = nil, forSheet: Bool = false) -> ScanPlan {
    let dpi = planDPI ?? self.dpi
    return ScanPlan.make(
      scanPasses(targets, dpi: dpi), physicalMM: physicalMM, dpi: dpi, bitsPerChannel: max(8, scanner.bits),
      export: preferences.autoExport && !forSheet ? preferences.exportFormat : nil,
      speed: preferences.scanSpeed[ScanPlan.speedKey(backend: scanner.backendID, dpi: dpi)],
      available: Self.availableBytes(at: libraryURL))
  }
  /// Free space on the volume the library is on, from its nearest folder that exists.
  static func availableBytes(at url: URL) -> Double? {
    var folder = url
    while !FileManager.default.fileExists(atPath: folder.path) && folder.pathComponents.count > 1 {
      folder.deleteLastPathComponent()
    }
    return (try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
      .volumeAvailableCapacityForImportantUsage.map(Double.init)
  }
  func scanSelected() {
    guard let id = selectedID, !isWorking else { return }
    guard selected?.sourcePath == nil else {
      errorText = "导入的图像已是原始文件，无需重新扫描。"
      return
    }
    startScanBatch([id])
  }
  /// `dpi` overrides the selected resolution for this batch only.
  private func startScanBatch(_ ids: [UUID], dpi batchDPI: Int? = nil) {
    guard !ids.isEmpty else { return }
    // A preview not yet kept is of the holder on the scanner now, not of the frames.
    guard pendingPreview == nil else {
      errorText = "先决定刚才的预览：加到这一卷、存成新的一卷，还是不保留。"
      return
    }
    // A roll of several previews: only frames of the holder on the scanner, or of one put back.
    guard let ids = scannableOnHolder(ids) else { return }
    previewDecision = nil
    if scanner.backendID == "epson2-linear-v1" && overviewBackendID != scanner.backendID {
      errorText = "使用 48-bit 接口前请重新预览，建立匹配的扫描坐标与线性片基。预览完在下面选「存成新的一卷」，旧工程和原图仍保留。"
      return
    }
    self.batchDPI = batchDPI
    let targets = ids.compactMap { id in frames.first { $0.id == id } }
    scanQueue = scanPasses(targets, dpi: batchDPI ?? dpi).map { $0.map(\.id) }
    scanBatchID = UUID()
    scanBatch = ScanBatchProgress(total: ids.count)
    scanBatch.startedAt = Date()
    scanBatch.plannedSeconds = scanPlan(targets, dpi: batchDPI ?? dpi).seconds
    cancelRequested = false
    errorText = nil
    nextScan()
  }
  private func nextScan() {
    guard scanBatch.phase == .running, !scanQueue.isEmpty, !scanner.busy,
      currentScan == nil
    else { return }
    let ids = scanQueue.removeFirst()
    let pass = ids.compactMap { id in frames.first { $0.id == id } }
    guard !pass.isEmpty, pass.count == ids.count else {
      stopScanBatch(message: "待扫描的画面已不存在。")
      return
    }
    let rect = ScanPasses.union(pass)
    do {
      let root = try makeSession()
      let raw = root.appendingPathComponent("Originals")
      try FileManager.default.createDirectory(at: raw, withIntermediateDirectories: true)
      currentScan = ids
      currentScanRect = rect
      currentScanReceivedFile = false
      receiveError = nil
      scanBatch.beginFrame(count: ids.count)
      activeScanDPI = batchDPI ?? dpi
      scanStarted = Date()
      let captureRect: NormalRect
      if scanner.backendID == "epson2-linear-v1" {
        captureRect = NormalRect(x: rect.x * physicalMM.width / scanner.physicalMM.width,
          y: rect.y * physicalMM.height / scanner.physicalMM.height,
          width: rect.width * physicalMM.width / scanner.physicalMM.width,
          height: rect.height * physicalMM.height / scanner.physicalMM.height)
      } else { captureRect = rect }
      let name = pass.count == 1 ? pass[0].name : "row-" + pass.map(\.name).joined(separator: "-")
      try scanner.scan(
        rect: captureRect, dpi: activeScanDPI, directory: raw,
        name: "\(name)_\(activeScanDPI)dpi_\(UUID().uuidString.prefix(6))")
    } catch {
      stopScanBatch(message: error.localizedDescription)
    }
  }
  private func finishScan(_ error: Error?) {
    guard scanBatch.isActive else { return }  // A driver can report the same failure twice.
    if let error {
      stopScanBatch(message: error.localizedDescription)
      return
    }
    guard currentScan != nil else { return }
    guard currentScanReceivedFile else {
      stopScanBatch(message: receiveError ?? "驱动结束扫描，但没有返回可读取的图像文件。")
      return
    }
    let scanned = currentScan ?? []
    currentScan = nil
    currentScanRect = nil
    currentScanReceivedFile = false
    scanBatch.completeFrame()
    if cancelRequested { scanBatch.stop(cancelled: true) }
    status = scanBatch.summary
    saveProject()
    // The scan itself stays a raw negative. Its positive is exported when the batch ends, once the
    // roll estimate has taken the new scans in, so the file matches what the app shows. Scans
    // made for a contact sheet only feed the sheet.
    if preferences.autoExport, pendingSheet == nil { autoExportIDs += scanned }
    guard scanBatch.isActive else {
      endBatch()
      return
    }
    let batchID = scanBatchID
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
      guard let self, self.scanBatchID == batchID else { return }
      self.nextScan()
    }
  }
  private func stopScanBatch(message: String? = nil) {
    scanQueue = []
    currentScan = nil
    currentScanRect = nil
    currentScanReceivedFile = false
    scanBatch.stop(cancelled: cancelRequested)
    status = scanBatch.summary
    if let message, !cancelRequested {
      errorText = message
      status += " · " + message
    }
    saveProject()
    endBatch()
  }
  /// A finished batch hands its scans to a waiting contact sheet; a stopped one drops it.
  /// Either way the new scans refine the roll's slope estimate, and then go to Exports.
  private func endBatch() {
    batchDPI = nil
    // New scans are bound to the frames as they are now.
    if scanBatch.completed > 0 { clearEdits() }
    let exports = autoExportIDs
    autoExportIDs = []
    if scanBatch.completed > 0 { updateRollSlopes { [weak self] in self?.exportScans(exports) } }
    if !exports.isEmpty { status += " · 正在导出正片到 Exports…" }
    guard let sheet = pendingSheet else { return }
    pendingSheet = nil
    if scanBatch.phase == .completed {
      composeContactSheet(ids: sheet.ids, to: sheet.url, format: sheet.format)
    } else {
      status += " · 接触表未生成"
    }
  }
  /// Exports finished scans as positives into the project's Exports folder.
  private func exportScans(_ ids: [UUID]) {
    let items = frames.filter { ids.contains($0.id) }
    guard !items.isEmpty, let root = sessionURL else { return }
    export(items: items, to: root.appendingPathComponent("Exports"))
  }
  private func receiveScan(_ url: URL) {
    guard let ids = currentScan, let rect = currentScanRect else { return }
    let pass = ids.compactMap { id in frames.firstIndex { $0.id == id } }
    guard pass.count == ids.count else { return }
    let info = ImagePipeline.shared.info(url)
    guard info.width > 0, info.height > 0, info.bits > 0 else { return }
    // Where the scanner actually read, in the overview's coordinates.
    let footprint = scanner.actualScanAreaMM.map {
      NormalRect(x: $0.minX / physicalMM.width, y: $0.minY / physicalMM.height,
        width: $0.width / physicalMM.width, height: $0.height / physicalMM.height)
    } ?? rect
    var originals = [UUID: (path: String, rect: NormalRect)]()
    if pass.count == 1 {
      originals[ids[0]] = (url.path, footprint)
    } else {
      do {
        originals = try Self.split(url, footprint: footprint, frames: pass.map { frames[$0] }, dpi: activeScanDPI)
        try? FileManager.default.removeItem(at: url)
      } catch {
        // The pass stays on disk; nothing is lost, the batch stops.
        receiveError = "无法把整行扫描分成每张的原始文件：\(error.localizedDescription)。整行扫描保留在 Originals。"
        return
      }
    }
    currentScanReceivedFile = true
    // Frames whose scan does not line up with the preview (`LevelRegistration`): the film moved.
    var unmatched = [String]()
    for i in pass {
      guard let original = originals[frames[i].id] else { continue }
      frames[i].scanPath = original.path
      frames[i].scanRect = original.rect
      frames[i].sourcePath = nil
      frames[i].scanDPI = activeScanDPI
      frames[i].sourceBits = info.bits
      // Each scan on the preview's scale, whatever levels the scanner chose for its window.
      frames[i].levels = measureLevels(frames[i])
      if let levels = frames[i].levels, !levels.usable { unmatched.append(frames[i].name) }
    }
    if let started = scanStarted {
      let predicted = ScanTiming.seconds(
        widthMM: rect.width * physicalMM.width, heightMM: rect.height * physicalMM.height, dpi: activeScanDPI,
        bytesPerPixel: Double(info.bits * 3) / 8)
      preferences.recordScan(backend: scanner.backendID, dpi: activeScanDPI, seconds: Date().timeIntervalSince(started), predicted: predicted)
      scanStarted = nil
    }
    let names = pass.map { frames[$0].name }
    status = (names.count == 1 ? "第 \(names[0]) 张" : "第 \(names.joined(separator: "、")) 张（一次扫完）") + "扫描完成 · \(info.bits*3)-bit 原始负片已存入 Originals"
      + (preferences.autoExport && pendingSheet == nil ? " · 整批扫完后正片导出到 Exports" : " · 正片在 ② 去色罩用「导出」导出")
    if !unmatched.isEmpty {
      errorText = "第 \(unmatched.joined(separator: "、")) 张的扫描和预览对不上：胶片可能在片夹里动过，裁切会偏、颜色不在这一卷的标尺上。最好重新预览，再扫这几张。"
    }
    saveProject()
    if let selectedID, ids.contains(selectedID) { refresh() }
    updateThumbnails()
  }
  /// Cuts a pass over several frames into each frame's own original, as if it had been scanned
  /// alone: the frame's box rounded out to whole pixels of the pass, the pixels as read, in an
  /// uncompressed TIFF next to the pass. Returns each frame's file and where it lies.
  static func split(_ url: URL, footprint: NormalRect, frames: [FilmFrame], dpi: Int) throws -> [UUID: (path: String, rect: NormalRect)] {
    let pass = try ImagePipeline.shared.loadDecoded(url)
    let w = Double(pass.width), h = Double(pass.height)
    var result = [UUID: (path: String, rect: NormalRect)]()
    for frame in frames {
      let r = frame.rect
      let x0 = max(0, floor((r.x - footprint.x) / footprint.width * w)), x1 = min(w, ceil((r.x + r.width - footprint.x) / footprint.width * w))
      let y0 = max(0, floor((r.y - footprint.y) / footprint.height * h)), y1 = min(h, ceil((r.y + r.height - footprint.y) / footprint.height * h))
      guard x1 - x0 >= 2, y1 - y0 >= 2, let crop = pass.cropping(to: CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)) else {
        throw DeskError.message("第 \(frame.name) 张不在这次扫描范围内")
      }
      let out = url.deletingLastPathComponent().appendingPathComponent("\(frame.name)_\(dpi)dpi_\(UUID().uuidString.prefix(6)).tiff")
      try ImagePipeline.shared.saveTIFF(crop, to: out, dpi: dpi)
      result[frame.id] = (out.path, NormalRect(
        x: footprint.x + x0 / w * footprint.width, y: footprint.y + y0 / h * footprint.height,
        width: (x1 - x0) / w * footprint.width, height: (y1 - y0) / h * footprint.height))
    }
    return result
  }
  func cancel() {
    scanQueue = []
    cancelRequested = true
    scanBatch.requestCancellation()
    if scanBatch.isActive && !scanner.busy { stopScanBatch() }
    if scanner.busy { scanner.cancel() }
  }
  /// Quitting mid-scan cancels, then waits until the helper has drained the transfer and
  /// released USB, so nothing else opens the scanner while it is still moving.
  /// Returns false when the app can quit at once.
  func finishScanBeforeQuit(then quit: @escaping () -> Void) -> Bool {
    guard scanner.busy, scanner.finishesScanBeforeQuit else { return false }
    guard !quitAfterScan else { return true }
    quitAfterScan = true
    cancel()
    scanner.status = "扫完这一张并保存后退出，请勿关闭扫描仪或打开其他扫描程序…"
    scanner.$busy.first { !$0 }.receive(on: DispatchQueue.main).sink { _ in quit() }
      .store(in: &cancellables)
    return true
  }
  func importImages() {
    guard !isWorking else { return }
    let panel = NSOpenPanel()
    // Camera RAWs too (Sony's ARW and the others the camera path reads), by type and by extension.
    panel.allowedContentTypes = [.tiff, .png, .jpeg, .rawImage] + Self.rawExtensions.sorted().compactMap { UTType(filenameExtension: $0) }
    panel.allowsMultipleSelection = true
    guard panel.runModal() == .OK else { return }
    importChosen(panel.urls)
  }
  /// Files chosen to import, from the panel.
  func importChosen(_ urls: [URL]) {
    let fromLibrary = page == .library, before = sessionURL
    importURLs(urls)
    // From the library the new roll opens as a roll from it does, in ②; from ① it stays there. An
    // import refused (RAW mixed with others) leaves the roll that was open, and the library.
    if fromLibrary, let now = sessionURL, now != before { page = .convert }
  }
  func importURLs(_ urls: [URL]) {
    guard let first = urls.first else { return }
    let raws = urls.filter { Self.rawExtensions.contains($0.pathExtension.lowercased()) }
    if !raws.isEmpty {
      guard raws.count == urls.count else {
        errorText = "RAW 和 TIFF、PNG、JPEG 请分开导入：RAW 会导成一卷翻拍，像相机联机拍的一样读；其余的导成一卷导入的照片。"
        return
      }
      importRAWs(urls)
      return
    }
    do {
      sessionURL = nil
      rollName = ""
      rollNotes = ""
      quietChecks = []
      rollSlopeEstimate = nil
      useCalibration = true
      (chartSlopes, chartColour) = (false, false)
      rollFlats = []
      exportStamps = [:]
      gradeSnapshots = [:]
      rollSource = nil
      let root = try makeSession()
      let src = root.appendingPathComponent("Originals")
      try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
      clearEdits()
      frames = []
      thumbnails = [:]
      tablePrint = nil
      for (idx, url) in urls.enumerated() {
        let dest = src.appendingPathComponent("\(idx+1)_" + url.lastPathComponent)
        try FileManager.default.copyItem(at: url, to: dest)
        let info = ImagePipeline.shared.info(dest)
        var f = FilmFrame(name: String(format: "%02d", idx + 1), rect: .full, format: "导入")
        f.sourcePath = dest.path
        f.scanDPI = Int(info.dpi > 0 ? info.dpi : Double(dpi))
        f.sourceBits = info.bits
        // A new roll the sheet said is slides imports them as slides.
        if startsAsSlides == true { f.adjustments.setReversal(true) } else if monochromeRoll { f.adjustments.setMonochrome(true) }
        frames.append(f)
        if idx == 0 {
          forgetPreviews()
          overviewURL = dest
          overview = try ImagePipeline.shared.load(dest, maxDimension: 2200)
          overviewDPI = info.dpi > 0 ? info.dpi : Double(dpi)
          physicalMM = CGSize(
            width: Double(info.width) / overviewDPI * 25.4,
            height: Double(info.height) / overviewDPI * 25.4)
        }
      }
      selectedID = frames.first?.id
      singleView = true
      showNegative = false
      status = "导入 \(urls.count) 张 · \(first.lastPathComponent)"
      refresh()
      updateThumbnails()
      updateRollSlopes()
      saveProject()
      measureEdgeBases()
    } catch { errorText = error.localizedDescription }
  }
  /// Camera RAWs from elsewhere (a card, another program's tethered captures) as a new copy roll,
  /// read as the camera's own pictures are: copied into the roll's Captures folder in name order,
  /// then each decoded into Decoded, an uncompressed ARW straight from the sensor with the copy
  /// light's crosstalk taken out as last chosen, and added as the roll's next frame.
  func importRAWs(_ urls: [URL]) {
    do {
      try startCameraRoll()
      guard let root = sessionURL else { return }
      singleView = true
      showNegative = false
      let folder = root.appendingPathComponent("Captures")
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      let ordered = urls.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
      status = "导入 \(ordered.count) 张 RAW：正在复制…"
      // Off the main thread: a hundred megabytes each, from another disk perhaps. Each decode is
      // queued after the copies, in order, so the frames are numbered as the files are.
      Self.captureQueue.async {
        for url in ordered {
          let dest = Self.unused(folder.appendingPathComponent(url.lastPathComponent))
          do {
            try FileManager.default.copyItem(at: url, to: dest)
            DispatchQueue.main.async { self.decodeCapture(dest, root: root) }
          } catch {
            DispatchQueue.main.async { self.errorText = "复制不了 \(url.lastPathComponent)：\(error.localizedDescription)" }
          }
        }
      }
    } catch { errorText = error.localizedDescription }
  }
  /// The ticked frames, or the ones chosen: the frame shown and those chosen with it (`alsoSelected`).
  func exportImages(all: Bool) {
    exportImages(all ? frames.filter(\.enabled) : selection)
  }
  /// Frames chosen together with the one shown, to be exported at once: ⌘-click adds a frame or
  /// takes it away, ⇧-click takes the run from the frame shown to the one clicked, and a plain click
  /// goes back to the one frame. The frame shown stays as it is.
  @Published var alsoSelected = Set<UUID>()
  /// The frames chosen, in the roll's order: the one shown and those chosen with it.
  var selection: [FilmFrame] { frames.filter { $0.id == selectedID || alsoSelected.contains($0.id) } }
  /// More than one frame chosen: turning, mirroring, ticking, deleting, resetting and syncing act on
  /// them all, as in Lightroom.
  var multiSelected: Bool { selection.count > 1 }
  var selectionIDs: Set<UUID> { Set(selection.map(\.id)) }
  /// Every frame chosen ticked: what the menus' tick for the chosen frames shows and takes back.
  var selectionEnabled: Bool { selection.allSatisfy(\.enabled) }
  /// Ticks the frames chosen, or unticks them, as one edit.
  func setSelectionEnabled(_ enabled: Bool) {
    let ids = selectionIDs
    guard !isWorking, frames.contains(where: { ids.contains($0.id) && $0.enabled != enabled }) else { return }
    recordEdit(enabled ? "勾选所选" : "取消勾选所选")
    for i in frames.indices where ids.contains(frames[i].id) { frames[i].enabled = enabled }
    status = (enabled ? "已勾选" : "已取消勾选") + "所选的 \(ids.count) 张"
    saveProject()
    focusCanvas()
  }
  /// What exporting the chosen frames is called where it is offered.
  var exportSelectionTitle: String { selection.count > 1 ? "导出所选的 \(selection.count) 张…" : "导出当前…" }
  /// Exporting the chosen frames with no panel, into the output tab's folder, as it is offered.
  var quickExportTitle: String {
    let what = selection.count > 1 ? "所选的 \(selection.count) 张" : "当前这张"
    guard let folder = exportFolder else { return "直接导出" + what }
    return "直接导出" + what + "到「" + (exportsIntoRoll ? "本卷 Exports" : folder.lastPathComponent) + "」"
  }
  /// A click on a frame (the film strip, the light table) with `modifiers`: true when it chose
  /// frames with ⌘ or ⇧, which leaves the frame shown; false when the frame is to be opened, the
  /// frames chosen with the last one let go. Control-click is the Mac's right click, so ⌘ adds.
  func choose(_ id: UUID, modifiers: NSEvent.ModifierFlags) -> Bool {
    let adding = modifiers.contains(.command), running = modifiers.contains(.shift)
    guard adding || running, let shown = selectedID, let b = frames.firstIndex(where: { $0.id == id }) else {
      // A plain click, or no frame shown yet: back to the one frame, which is opened.
      if !alsoSelected.isEmpty { alsoSelected = [] }
      return false
    }
    // The frame shown stays chosen.
    guard id != shown else { return true }
    if adding {
      if alsoSelected.contains(id) { alsoSelected.remove(id) } else { alsoSelected.insert(id) }
    } else if let a = frames.firstIndex(where: { $0.id == shown }) {
      alsoSelected = Set(frames[min(a, b)...max(a, b)].map(\.id)).subtracting([shown])
    }
    return true
  }
  /// Frames among `items` with only their preview so far: asked about first. Return cancels (until
  /// 0.22.4 it exported the previews); the scanner's can be ticked and scanned in ① instead.
  /// True goes on to export.
  private func previewsMayGo(_ items: [FilmFrame]) -> Bool {
    let previews = items.filter { !$0.hasFullResolution }
    guard !previews.isEmpty else { return true }
    let scannable = previews.filter { $0.sourcePath == nil }
    let alert = NSAlert()
    alert.messageText = "包含 \(previews.count) 张还没正式扫描的画面"
    alert.informativeText = "它们只有低清预览，导出不会多出细节。要成片，先在 ① 采集里扫描它们。"
    alert.addButton(withTitle: "取消")
    alert.addButton(withTitle: "仍然导出预览")
    if !scannable.isEmpty { alert.addButton(withTitle: "勾选它们，去 ① 扫描") }
    switch alert.runModal() {
    case .alertSecondButtonReturn:
      return true
    case .alertThirdButtonReturn:
      for f in scannable { setEnabled(f.id, enabled: true) }
      page = .capture
      captureSource = .scanner
      status = "已勾选还没正式扫描的 \(scannable.count) 张：点「扫描勾选」扫描（已经扫过的会先问）"
      return false
    default:
      return false
    }
  }
  /// Exports `items` into a folder chosen with the format, as 导出当前 does.
  func exportImages(_ items: [FilmFrame]) {
    guard !items.isEmpty, !isWorking else { return }
    guard previewsMayGo(items) else { return }
    let panel = NSOpenPanel()
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.canCreateDirectories = true
    panel.prompt = "导出到此文件夹"
    panel.directoryURL = exportStart()
    // The format is chosen with the destination and becomes the default in the output tab.
    let chooser = FormatChooser(selected: ExportFormat(rawValue: exportType) ?? .tiff)
    chooser.attach(to: panel)
    guard panel.runModal() == .OK, let folder = panel.url else { return }
    exportType = chooser.format.rawValue
    preferences.exportFormat = chooser.format
    preferences.lastExportFolder = folder.path
    export(items: items, to: folder)
  }
  /// Where the export panels open: the folder last exported to when it is a folder of its own
  /// (outside every roll, as one each roll goes into for Lightroom or Photos), else this roll's
  /// Exports, else the roll's folder.
  func exportStart() -> URL? {
    let fm = FileManager.default
    if let path = preferences.lastExportFolder, fm.fileExists(atPath: path) {
      let last = URL(fileURLWithPath: path, isDirectory: true)
      if !Self.withinRoll(last) { return last }
    }
    guard let roll = sessionURL else { return nil }
    let exports = roll.appendingPathComponent("Exports", isDirectory: true)
    return fm.fileExists(atPath: exports.path) ? exports : roll
  }
  /// Where the output tab exports, with no panel: the folder last exported to when it is one of
  /// its own, as `exportStart` takes it, else this roll's Exports (made when first written to).
  var exportFolder: URL? {
    // Asked several times in each update of the window (the 输出 tab, the menus), and each time a
    // dozen files looked for up the folder's path: kept for two seconds for the same folder and roll.
    let now = CACurrentMediaTime(), asked = (preferences.lastExportFolder, sessionURL)
    if let kept = keptExportFolder, kept.path == asked.0, kept.roll == asked.1, now - kept.at < 2 { return kept.folder }
    var folder = sessionURL?.appendingPathComponent("Exports", isDirectory: true)
    if let path = preferences.lastExportFolder, FileManager.default.fileExists(atPath: path) {
      let last = URL(fileURLWithPath: path, isDirectory: true)
      if !Self.withinRoll(last) { folder = last }
    }
    keptExportFolder = (asked.0, asked.1, now, folder)
    return folder
  }
  private var keptExportFolder: (path: String?, roll: URL?, at: CFTimeInterval, folder: URL?)?
  /// The output tab exports into this roll's own Exports.
  var exportsIntoRoll: Bool {
    guard let folder = exportFolder, let roll = sessionURL else { return false }
    return folder.standardizedFileURL == roll.appendingPathComponent("Exports", isDirectory: true).standardizedFileURL
  }
  /// Back to each roll's own Exports.
  func exportIntoRoll() { preferences.lastExportFolder = nil }
  /// A folder of its own for every roll's exports, chosen in a panel.
  func chooseExportFolder() {
    let panel = NSOpenPanel()
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.canCreateDirectories = true
    panel.prompt = "导出到此文件夹"
    panel.message = "之后每一卷都导出到这里；选在某一卷的文件夹里时，导出回到各卷自己的 Exports"
    panel.directoryURL = exportFolder.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil } ?? exportStart()
    guard panel.runModal() == .OK, let folder = panel.url else { return }
    preferences.lastExportFolder = folder.path
  }
  /// The frames the output tab's key exports: those chosen (or the one shown), those ticked, or
  /// those changed since they were exported.
  enum ExportScope: String, CaseIterable { case chosen, ticked, changed }
  @Published var exportScope = ExportScope.chosen
  func exportItems(_ scope: ExportScope) -> [FilmFrame] {
    switch scope {
    case .chosen: return selection
    case .ticked: return frames.filter(\.enabled)
    case .changed: return changedSinceExport
    }
  }
  /// Exports `items` straight into `exportFolder`, in the output tab's format: no panel, only the
  /// question about frames not yet scanned.
  func exportHere(_ items: [FilmFrame]) {
    guard !items.isEmpty, !isWorking, let folder = exportFolder else { return }
    guard previewsMayGo(items) else { return }
    export(items: items, to: folder)
  }
  /// The pixels `f` is written with: its crop of the full picture, straightened and turned. File
  /// sizes read once (`filePixels`), as the output tab asks again with every change.
  /// The export settings as they are now, under `name`.
  func exportSettings(named name: String) -> ExportPreset {
    ExportPreset(name: name, format: exportType, quality: preferences.jpegQuality, colorSpace: preferences.exportColorSpace.rawValue,
      longEdge: preferences.exportLongEdge, nameTemplate: preferences.exportNameTemplate)
  }
  /// The preset, the app's or the user's, that the export settings are now; nil, none of them.
  var currentExportPreset: ExportPreset? {
    (ExportPreset.builtins + preferences.exportPresets).first { p in
      // The JPEG quality only counts for a JPEG.
      let now = exportSettings(named: p.name)
      return p.format == now.format && p.colorSpace == now.colorSpace && p.longEdge == now.longEdge && p.nameTemplate == now.nameTemplate
        && (p.format != ExportFormat.jpeg.rawValue || abs(p.quality - now.quality) < 0.005)
    }
  }
  /// The settings of a preset taken: format, quality, colour space, size and file name.
  func applyExportPreset(_ p: ExportPreset) {
    if let f = ExportFormat(rawValue: p.format) {
      exportType = f.rawValue
      preferences.exportFormat = f
    }
    preferences.jpegQuality = p.quality
    if let space = ExportColorSpace(rawValue: p.colorSpace) { preferences.exportColorSpace = space }
    preferences.exportLongEdge = p.longEdge
    preferences.exportNameTemplate = p.nameTemplate
    status = "导出设置换成「\(p.name)」"
  }
  /// The export settings kept under `name`; one of that name already is replaced.
  func saveExportPreset(named name: String) {
    let name = name.trimmingCharacters(in: .whitespaces)
    guard !name.isEmpty, !ExportPreset.builtins.contains(where: { $0.name == name }) else { return }
    preferences.exportPresets.removeAll { $0.name == name }
    preferences.exportPresets.append(exportSettings(named: name))
    status = "导出设置存为预设「\(name)」"
  }
  func deleteExportPreset(_ p: ExportPreset) {
    preferences.exportPresets.removeAll { $0.name == p.name }
  }
  /// The frame's exported size as the export settings make it: its own, or smaller to the long edge.
  func exportedPixels(_ f: FilmFrame) -> CGSize? {
    exportPixels(f).map { s in
      let k = ImagePipeline.exportScale(s, longEdge: preferences.exportLongEdge)
      return k < 1 ? CGSize(width: (s.width * CGFloat(k)).rounded(.down), height: (s.height * CGFloat(k)).rounded(.down)) : s
    }
  }
  func exportPixels(_ f: FilmFrame) -> CGSize? {
    let crop: CGSize
    if let path = f.sourcePath {
      crop = f.rect.pixels(filePixels(path)).size
    } else if let path = f.scanPath, f.hasFullResolution {
      crop = f.rect.relative(to: f.captureRect).pixels(filePixels(path)).size
    } else if let overview = previewURL(of: f) {
      crop = f.rect.pixels(filePixels(overview.path)).size
    } else { return nil }
    guard crop.width > 0, crop.height > 0 else { return nil }
    let degrees = f.adjustments.angle ?? 0
    // ③'s crop of the turned picture, else the largest of its shape inside (`ImageGeometry.composed`).
    let box = ImageGeometry.composed(f.adjustments.composition, degrees: degrees, aspect: Double(crop.width / crop.height)) ?? .full
    let w = (crop.width * CGFloat(box.width)).rounded(.down), h = (crop.height * CGFloat(box.height)).rounded(.down)
    return ((f.adjustments.rotation % 4) + 4) % 2 == 1 ? CGSize(width: h, height: w) : CGSize(width: w, height: h)
  }
  /// Whether a folder is a roll's or lies in one: it, or a folder above it, holds a project.
  static func withinRoll(_ folder: URL) -> Bool {
    var at = folder.standardizedFileURL
    while at.path != "/" && !at.path.isEmpty {
      if FileManager.default.fileExists(atPath: at.appendingPathComponent(projectFile).path) { return true }
      at = at.deletingLastPathComponent()
    }
    return false
  }
  /// Exports can overlap (an auto-export while the next scan runs), so `exporting` counts them.
  /// Each adds its frames to the progress, and gets a flag 停止 sets.
  private func beginExport(_ ids: [UUID] = [], sheet: Bool = false) -> StopFlag {
    exportsRunning += 1
    exporting = true
    let stop = StopFlag()
    exportStops.append(stop)
    exportProgress.total += ids.count
    exportProgress.waiting.formUnion(ids)
    if sheet { exportProgress.sheet = true }
    return stop
  }
  /// `left` are the frames it was asked for and did not write (stopped, or an error).
  private func endExport(_ stop: StopFlag, left: [UUID] = []) {
    exportsRunning = max(0, exportsRunning - 1)
    exporting = exportsRunning > 0
    exportStops.removeAll { $0 === stop }
    exportProgress.total -= left.count
    exportProgress.waiting.subtract(left)
    if let w = exportProgress.writing, left.contains(w) {
      exportProgress.writing = nil
      exportProgress.writingName = nil
    }
    if exportsRunning == 0 { exportProgress = ExportProgress() }
  }
  /// Stops every export running after the frame it is writing; the files written stay.
  func stopExports() {
    guard exporting else { return }
    exportStops.forEach { $0.stop() }
    status = "正在停止导出：写完这张就停…"
  }
  /// A frame being written, then written with `stamp`.
  private func writing(_ f: FilmFrame) {
    exportProgress.waiting.remove(f.id)
    exportProgress.writing = f.id
    exportProgress.writingName = f.name
  }
  private func wrote(_ id: UUID, stamp: ExportStamp?) {
    if let stamp { exportStamps[id] = stamp }
    exportProgress.done += 1
    if exportProgress.writing == id {
      exportProgress.writing = nil
      exportProgress.writingName = nil
    }
  }
  /// How the strip marks `f`: waiting or being written while an export runs, else exported as it
  /// is now, or changed since.
  func exportMark(_ f: FilmFrame) -> ExportMark {
    if exportProgress.writing == f.id { return .writing }
    if exportProgress.waiting.contains(f.id) { return .waiting }
    guard let stamp = exportStamps[f.id] else { return .notExported }
    return stamp.settings == f.adjustments && stamp.film == conversionProfile.id ? .exported : .changed
  }
  /// The frames exported and changed since, in the roll's order.
  var changedSinceExport: [FilmFrame] { frames.filter { exportMark($0) == .changed } }
  /// Where and when `f` was last exported, for its mark's tooltip.
  func exportNote(_ f: FilmFrame) -> String? {
    guard let stamp = exportStamps[f.id] else { return nil }
    let when = WhenSaid.ago(stamp.at)
    return URL(fileURLWithPath: stamp.file).lastPathComponent + " · " + when
  }
  /// The file `f` was last exported to, selected in Finder, while it is there.
  func revealExport(_ f: FilmFrame) {
    guard let file = exportStamps[f.id]?.file, FileManager.default.fileExists(atPath: file) else {
      status = "第 \(f.name) 张导出的文件不在原处了"
      return
    }
    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: file)])
  }
  func export(items: [FilmFrame], to directory: URL, completion: (() -> Void)? = nil) {
    let stop = beginExport(items.map(\.id))
    status = "正在导出 \(items.count) 张到 \(directory.lastPathComponent)…"

    // What each frame is stamped with: its own settings, before a copy's sharpening is filled in.
    let own = Dictionary(items.map { ($0.id, $0.adjustments) }, uniquingKeysWith: { a, _ in a })
    // Each frame's sharpening as it is shown, a copy's default worked out here, on the main thread.
    let items = items.map(sharpened)
    // Frames whose 自动 still waits for its gray pixels, looked for as each is written.
    let grayKeys = exportGrayKeys(items)
    // Named after the roll's preset; converted, and recorded, with what the roll converts with.
    let p = profile, film = conversionProfile
    // Named after the roll's own film (a film converted as the generic preset keeps its name).
    let filmKey = exportFilmKey, filmTitle = FilmCalibration.film(filmName)
    let format = ExportFormat(rawValue: exportType) ?? .tiff
    let quality = preferences.jpegQuality
    let sharpening = preferences.sharpening, longEdge = preferences.exportLongEdge
    let space = preferences.exportColorSpace, template = preferences.exportNameTemplate
    let artist = preferences.exportArtist, copyright = preferences.exportCopyright
    let roll = sessionURL?.lastPathComponent ?? "", overviewPath = overviewURL?.path ?? ""
    let previewDPI = Int(overviewDPI)
    // A copy's dpi as the roll's format gives it, read here, on the main thread.
    let fileDPI = Dictionary(items.map { ($0.id, pixelDPI($0).map { Int($0.rounded()) }) }, uniquingKeysWith: { a, _ in a })
    let rollFormat = self.format.shortMM == nil ? nil : self.format.rawValue
    let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    let filmID = film.id
    exportQueue.async {
      var written = [URL](), writtenIDs = Set<UUID>()
      // Frames that could not be written (an original moved, a disk not mounted), with why: passed
      // over, the rest still written. Until 0.22.4 the first stopped the whole export.
      var failed = [(name: String, why: String)]()
      do {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Each frame's pictures let go before the next: a 60-megapixel frame holds half a gigabyte.
        for item in items {
          if stop.stopped { break }
          DispatchQueue.main.async { self.writing(item) }
          // Exported before the finder reached it (a roll exported as it came in): its gray pixels
          // looked for here, so the file is balanced as the window will show it, not by the old 自动.
          let grays = grayKeys[item.id].map { _ in self.withGrays(item, profile: film) }
          let f = grays?.frame ?? item
          let url: URL
          do {
          url = try autoreleasepool { () throws -> URL in
          // Measured as the window measured it, on the copy it shows: the export is the picture
          // shown, and its 60 megapixels are not read through again for statistics.
          let analysis = (try? self.source(for: f)).map { ImagePipeline.shared.analyze($0, settings: f.adjustments, profile: film) }
          let image = try self.source(for: f, full: true)
          let sharpener = Sharpening.sharpener(sharpening, frame: f, maxDimension: nil)
          let safeName = Self.exportFrameName(f.name)
          let source = Self.exportSource(f, overview: overviewPath)
          let scanned = Self.created(source)
          let dpi = f.hasFullResolution ? ((fileDPI[f.id] ?? nil) ?? f.scanDPI ?? previewDPI) : previewDPI
          let stem = ExportNaming.name(template, film: filmKey, name: filmTitle, frame: safeName, roll: roll, date: scanned)
          // Never over an earlier export: a second one gets a number.
          var url = directory.appendingPathComponent(stem).appendingPathExtension(format.fileExtension)
          var n = 1
          while FileManager.default.fileExists(atPath: url.path) {
            n += 1
            url = directory.appendingPathComponent("\(stem)-\(n)").appendingPathExtension(format.fileExtension)
          }
          let metadata = ExportMetadata(
            title: "\(filmTitle) · \(f.name)",
            description: "\(filmTitle) · 第 \(f.name) 张 · \(dpi) dpi" + (f.hasFullResolution ? "" : " · 预览")
              + (f.sourcePath == nil ? " · EPSON Perfection V800/V850" : ""),
            keywords: [filmTitle, f.format] + (rollFormat.map { [$0] } ?? []) + ["胶片扫描"],
            scanner: f.sourcePath == nil ? ("EPSON", "Perfection V800/V850") : nil, scanned: scanned,
            software: "Film Through" + (version.map { " " + $0 } ?? ""), artist: artist, copyright: copyright)
          try ImagePipeline.shared.export(
            image, settings: f.adjustments, profile: film, url: url, format: format, dpi: dpi,
            quality: quality, sharpener: sharpener, colorSpace: space, metadata: metadata, analysis: analysis, longEdge: longEdge)
          let sidecar = ExportRecord(
            profile: film, frame: f, source: source, isPreview: !f.hasFullResolution, colorSpace: space.title)
          let encoder = JSONEncoder()
          encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
          try encoder.encode(sidecar).write(
            to: url.appendingPathExtension("json"), options: .atomic)
          return url
          }
          } catch {
            failed.append((f.name, error.localizedDescription))
            continue
          }
          written.append(url)
          writtenIDs.insert(f.id)
          var settings = own[f.id] ?? f.adjustments
          if grays != nil { settings.autoNeutral = f.adjustments.autoNeutral }
          let stamp = ExportStamp(at: Date(), file: url.path, settings: settings, film: filmID)
          DispatchQueue.main.async {
            if let grays, let key = grayKeys[f.id] { self.keepExportedGrays(grays.frame, found: grays.found, key: key) }
            self.wrote(f.id, stamp: stamp)
          }
        }
        let files = written
        let left = items.map(\.id).filter { !writtenIDs.contains($0) }
        DispatchQueue.main.async {
          self.endExport(stop, left: left)
          self.status = left.isEmpty
            ? "已导出 \(items.count) 张到 \(directory.lastPathComponent)"
            : failed.isEmpty
              ? "已停止导出：写出了 \(files.count) / \(items.count) 张到 \(directory.lastPathComponent)"
              : "导出了 \(files.count) / \(items.count) 张到 \(directory.lastPathComponent)，第 \(failed.map(\.name).joined(separator: "、")) 张没有导出"
          if let first = failed.first {
            self.errorText = "第 \(failed.map(\.name).joined(separator: "、")) 张没有导出（其余的照常导出了）：\(first.why)"
          }
          self.exported = files.isEmpty ? nil : (self.status, files)
          self.exportsDone += 1
          self.saveProject()
          completion?()
        }
      } catch {
        let files = written
        let left = items.map(\.id).filter { !writtenIDs.contains($0) }
        DispatchQueue.main.async {
          self.endExport(stop, left: left)
          self.errorText = error.localizedDescription
          if !files.isEmpty { self.saveProject() }
          completion?()
        }
      }
    }
  }
  /// Exports the ticked frames as one contact sheet. Frames without a scan of at least 1200 dpi
  /// are first scanned at 1200 dpi, and those scans become their originals.
  /// The ticked frames a contact sheet would scan first: none from the preview, else those not
  /// yet scanned at 1200 dpi or more.
  func contactSheetScans(_ items: [FilmFrame]) -> [FilmFrame] {
    guard preferences.sheet.scansFirst else { return [] }
    return items.filter { $0.sourcePath == nil && !($0.hasFullResolution && ($0.scanDPI ?? 0) >= ContactSheet.scanDPI) }
  }
  /// The day as 2026-11-11, where the user is: ISO 8601's own style is UTC, a day ahead in the
  /// evening west of Greenwich.
  static func today(_ date: Date = Date(), in zone: TimeZone = .current) -> String {
    date.formatted(Date.ISO8601FormatStyle(timeZone: zone).year().month().day())
  }
  /// The open roll's film as the film shelf draws it: what the contact sheet's heading shows.
  var sheetFilm: (look: NewProjectSheet.Look, gauge: FilmStock.Gauge) {
    let now = NewProjectSheet.current(self)
    return (NewProjectSheet.look(now, m: self), NewProjectSheet.gauge(now, format: format))
  }
  func exportContactSheet() {
    guard !isWorking else { return }
    let items = frames.filter(\.enabled)
    guard !items.isEmpty else {
      errorText = "请先勾选要放进接触表的画面。"
      return
    }
    let needScan = contactSheetScans(items)
    var usePreviews = !preferences.sheet.scansFirst
    if !needScan.isEmpty {
      let ready = scanner.ready && !(scanner.backendID == "epson2-linear-v1" && overviewBackendID != scanner.backendID)
      let alert = NSAlert()
      if ready {
        let plan = scanPlan(needScan, dpi: ContactSheet.scanDPI, forSheet: true)
        alert.messageText = "先以 1200 dpi 扫描 \(needScan.count) 张，再生成接触表？"
        alert.informativeText = "接触表共 \(items.count) 张。尚未扫描或低于 1200 dpi 的画面会先扫描，结果保存为这些画面的原始文件；已有 1200 dpi 及以上扫描的画面直接使用。\n\n" + plan.summary
        if !plan.fits { alert.alertStyle = .critical }
        alert.addButton(withTitle: "扫描并生成")
      } else {
        alert.messageText = "扫描仪未就绪"
        alert.informativeText = "有 \(needScan.count) 张需要以 1200 dpi 扫描。可以先用现有的低清预览生成接触表，细节会比较模糊。"
        alert.addButton(withTitle: "用低清预览生成")
      }
      alert.addButton(withTitle: "取消")
      guard alert.runModal() == .alertFirstButtonReturn else { return }
      usePreviews = !ready
    }
    let panel = NSSavePanel()
    panel.canCreateDirectories = true
    panel.message = usePreviews ? "按预览的分辨率（\(Int(overviewDPI)) dpi）直接导出，不扫描" : "1200 dpi 接触表"
    panel.directoryURL = exportStart() ?? libraryURL
    let date = Self.today()
    let safeFilm = String(filmName.map { $0.isLetter || $0.isNumber ? $0 : "_" }.prefix(40))
    panel.nameFieldStringValue = "接触表_\(safeFilm)_\(date)"
    // The sheet's own format, JPEG first: written at most 10 MB, a sheet to send.
    let chooser = FormatChooser(selected: preferences.sheetFormat)
    chooser.attach(to: panel)
    guard panel.runModal() == .OK, let url = panel.url else { return }
    preferences.sheetFormat = chooser.format
    preferences.lastExportFolder = url.deletingLastPathComponent().path
    if needScan.isEmpty || usePreviews {
      composeContactSheet(ids: items.map(\.id), to: url, format: chooser.format, fromPreview: usePreviews)
    } else {
      pendingSheet = (items.map(\.id), url, chooser.format)
      startScanBatch(needScan.map(\.id), dpi: ContactSheet.scanDPI)
      if !scanBatch.isActive { pendingSheet = nil }  // The batch refused to start.
    }
  }
  /// The sheet at 1200 dpi from the frames' own pixels, or `fromPreview` at the preview's
  /// resolution: scanned frames read at that size, the rest from the preview, nothing scanned.
  func composeContactSheet(
    ids: [UUID], to url: URL, format: ExportFormat, fromPreview: Bool = false, completion: ((Error?) -> Void)? = nil
  ) {
    let items = ids.compactMap { id in frames.first { $0.id == id } }.map(sharpened)
    let p = conversionProfile, layout = preferences.sheet, quality = preferences.jpegQuality
    let previewDPI = overviewDPI
    let title = "\(filmName) · \(Self.today()) · \(items.count) 张"
    let filmCode = filmName.uppercased()
    let sharpening = preferences.sharpening
    let tiles = items.map { f -> ContactSheet.Tile in
      if fromPreview, Self.readsScan(f), let path = f.scanPath, let scanned = f.scanDPI {
        // The whole scan file read at the preview's resolution, then cropped to the frame.
        let info = ImagePipeline.shared.info(URL(fileURLWithPath: path))
        let size = max(64, Int(Double(max(info.width, info.height)) * previewDPI / Double(scanned)))
        return ContactSheet.Tile(
          name: f.name, settings: f.adjustments, dpi: previewDPI, source: { try self.source(for: f, maxDimension: size) },
          sharpener: Sharpening.sharpener(sharpening, frame: f, maxDimension: size))
      }
      return ContactSheet.Tile(
        name: f.name, settings: f.adjustments,
        dpi: f.hasFullResolution ? Double(f.scanDPI ?? Int(previewDPI)) : previewDPI,
        source: { try self.source(for: f, full: true) },
        sharpener: Sharpening.sharpener(sharpening, frame: f, maxDimension: nil),
        size: { self.fullSourceSize(for: f) },
        analysis: { (try? self.source(for: f)).map { ImagePipeline.shared.analyze($0, settings: f.adjustments, profile: p) } })
    }
    let sheetDPI = fromPreview ? Int(previewDPI) : ContactSheet.scanDPI
    // The roll's film for the heading, as the film shelf draws it.
    let film = layout.showsFilm ? sheetFilm : nil
    let ids = items.map(\.id)
    let stop = beginExport(ids, sheet: true)
    status = "正在生成接触表 · \(items.count) 张…"
    exportQueue.async {
      // Frames whose drawing began; all before the last of them are drawn.
      var reached = 0
      do {
        let size = try ContactSheet.export(
          tiles, profile: p, layout: layout, title: title, filmCode: filmCode, to: url,
          format: format, quality: quality, dpi: sheetDPI,
          film: film.map { look in { size in FilmRender.renderNow(look.look, gauge: look.gauge, pixels: size)?.cgImage(forProposedRect: nil, context: nil, hints: nil) } }
        ) { i in
          // The frame before this one drawn, this one being drawn.
          if stop.stopped { throw ExportStopped() }
          reached = i + 1
          let f = items[i]
          DispatchQueue.main.async {
            if i > 0 { self.wrote(ids[i - 1], stamp: nil) }
            self.writing(f)
          }
        }
        DispatchQueue.main.async {
          if let last = ids.last { self.wrote(last, stamp: nil) }
          self.endExport(stop)
          let bytes = ContactSheet.fileBytes(url).map { " · " + ExportEstimate.text($0) } ?? ""
          self.status = "接触表已导出：\(url.lastPathComponent) · \(Int(size.width)) × \(Int(size.height))\(bytes)（不超过 10 MB）"
          self.exported = (self.status, [url])
          self.exportsDone += 1
          completion?(nil)
        }
      } catch {
        let left = Array(ids.dropFirst(max(0, reached - 1)))
        DispatchQueue.main.async {
          self.endExport(stop, left: left)
          if error is ExportStopped {
            self.status = "已停止生成接触表，没有写出文件"
          } else {
            self.errorText = error.localizedDescription
          }
          completion?(error)
        }
      }
    }
  }
  struct ExportRecord: Codable {
    var profile: FilmProfile
    var frame: FilmFrame
    var source: String
    var isPreview: Bool
    var colorSpace: String? = nil
  }
  /// A project opened only to read from, as the command-line export does: estimates made on the
  /// way stay in memory, and the project file is left as it was.
  var readOnly = false
  func saveProject() {
    pendingSave?.cancel()
    pendingSave = nil
    guard !readOnly, let root = sessionURL, let first = preview(0) ?? shownPreview else { return }
    let overviewURL = first.url
    var saved = frames
    var stripped = false
    for i in saved.indices {
      saved[i].scanFile = saved[i].scanPath.flatMap { ProjectFiles.relative($0, to: root) }
      saved[i].sourceFile = saved[i].sourcePath.flatMap { ProjectFiles.relative($0, to: root) }
      // A blank frame's flat field is kept once, with the roll's flats, not in every frame: only
      // where it reads back exactly as it is (else the frame keeps its own grid).
      if let id = saved[i].flatID, let flat = saved[i].flatField, resolvedFlat(id, crosstalk: saved[i].crosstalk) == flat {
        saved[i].flatField = nil
        stripped = true
      }
    }
    // The first preview is the project's overview, as a roll of one has it; the rest follow it.
    var project = DeskProject(
      overviewPath: overviewURL.path, overviewDPI: first.dpi, physicalWidthMM: first.mm.width,
      physicalHeightMM: first.mm.height, filmName: filmName, profile: profile, scanDPI: dpi,
      frames: saved, scanBackendID: first.backend, overviewInputGamma: first.inputGamma)
    project.overviewFile = ProjectFiles.relative(overviewURL.path, to: root)
    project.previews = savedPreviews(in: root)
    let name = rollName.trimmingCharacters(in: .whitespacesAndNewlines)
    project.rollName = name.isEmpty ? nil : name
    project.notes = rollNotes.isEmpty ? nil : rollNotes
    project.quietChecks = quietChecks.isEmpty ? nil : quietChecks.sorted()
    project.estimateSlopes = rollSlopeEstimate
    project.useCalibration = useCalibration ? nil : false
    (project.chartSlopes, project.chartColour) = (chartSlopes ? true : nil, chartColour ? true : nil)
    project.flats = rollFlats.isEmpty ? nil : rollFlats
    project.format = format == .auto ? nil : format.rawValue
    project.edges = filmEdges == .auto ? nil : filmEdges.rawValue
    let kept = Set(frames.map(\.id))
    let stamps = exportStamps.filter { kept.contains($0.key) }
    project.exports = stamps.isEmpty ? nil : Dictionary(uniqueKeysWithValues: stamps.map { ($0.key.uuidString, $0.value) })
    let snapshots = gradeSnapshots.filter { kept.contains($0.key) && !$0.value.isEmpty }
    project.snapshots = snapshots.isEmpty ? nil : Dictionary(uniqueKeysWithValues: snapshots.map { ($0.key.uuidString, $0.value) })
    // Older versions would open a roll whose frames lack their grids as if not flattened: they
    // refuse it instead.
    if stripped { project.version = 2 }
    project.source = rollSource?.rawValue
    do {
      let e = JSONEncoder()
      e.outputFormatting = [.prettyPrinted, .sortedKeys]
      try e.encode(project).write(
        to: root.appendingPathComponent(projectFileName), options: .atomic)
    } catch { status = "工程保存失败：\(error.localizedDescription)" }
  }
  func openProject() {
    guard !isWorking else { return }
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.data]
    panel.directoryURL = libraryURL
    guard panel.runModal() == .OK, let url = panel.url else { return }
    loadProject(url)
    // Opened from ① or the library, it goes on to taking the mask off.
    if sessionURL == url.deletingLastPathComponent(), page == .capture || page == .library { page = .convert }
  }
  /// The folders the library shows: the library itself.
  var libraryRoots: [URL] { [libraryURL] }
  /// The open roll's project file.
  var projectURL: URL? { sessionURL?.appendingPathComponent(projectFileName) }
  /// Opens a roll from the library and goes on to take the mask off it; the open roll is saved
  /// first. The roll already open just goes on.
  /// Opens a roll from the library and goes on to ② with it. `inBackground`: its file and preview
  /// read off the main thread (a copy roll's preview is its first frame, a few hundred megabytes,
  /// up to two seconds), the window working meanwhile and the roll's sleeve saying it is opening.
  func openRoll(_ entry: RollEntry, inBackground: Bool = false) {
    guard !isWorking else { return }
    let same = projectURL?.standardizedFileURL == entry.project.standardizedFileURL
    if !same && inBackground {
      guard openingRoll == nil else { return }
      saveProject()
      openingRoll = entry.project
      let url = entry.project, flare = overviewFlare
      DispatchQueue.global(qos: .userInitiated).async {
        let read = Result { try Self.readProject(url, flare: flare) }
        if case .success(let r) = read { self.readCopyExposures(r.project.frames) }
        DispatchQueue.main.async {
          guard self.openingRoll == url else { return }
          self.openingRoll = nil
          switch read {
          case .success(let r): self.takeProject(r, url)
          case .failure(let error): self.errorText = error.localizedDescription
          }
          guard self.projectURL?.standardizedFileURL == url.standardizedFileURL else { return }
          if self.page != .convert { self.page = .convert }
        }
      }
      return
    }
    if !same {
      saveProject()
      loadProject(entry.project)
    }
    guard projectURL?.standardizedFileURL == entry.project.standardizedFileURL else { return }
    if page != .convert { page = .convert }
  }
  /// What the preview's stray light is taken out with, as the scanner was calibrated: read on the
  /// main thread for a read off it.
  var overviewFlare: RGB? {
    preferences.removeFlare ? preferences.scannerCalibration?.offset : nil
  }
  /// A project's file and its preview as read, before anything of it is taken in.
  struct ReadProject {
    var project: DeskProject
    var overviewPath: String
    var overview: CGImage
    /// The previews after the first, and their copies as read.
    var previews: [(Preview, CGImage?)] = []
  }
  /// Reads a project's file and its preview; touches nothing of the model, so it may run off the
  /// main thread.
  static func readProject(_ url: URL, flare: RGB?) throws -> ReadProject {
    let p = try JSONDecoder().decode(DeskProject.self, from: Data(contentsOf: url))
    guard (1...2).contains(p.version) else { throw DeskError.message("不支持的工程版本。") }
    try p.profile.validate()
    // Files are found where the project folder is now, wherever it was saved.
    let folder = url.deletingLastPathComponent()
    let overviewPath = ProjectFiles.resolve(p.overviewPath, relative: p.overviewFile, in: folder)
    var cg = try ImagePipeline.shared.load(URL(fileURLWithPath: overviewPath), maxDimension: 2200)
    if p.scanBackendID == "epson2-linear-v1", let flare { cg = ImagePipeline.shared.removingFlare(flare, from: cg) }
    // The previews after the first, found where the folder is now; a missing one is left out of
    // the copies, its frames read from their scans.
    let more = (p.previews ?? []).map { r -> (Preview, CGImage?) in
      let path = ProjectFiles.resolve(r.path, relative: r.file, in: folder)
      var copy = try? ImagePipeline.shared.load(URL(fileURLWithPath: path), maxDimension: 2200)
      if r.backendID == "epson2-linear-v1", let flare, let c = copy { copy = ImagePipeline.shared.removingFlare(flare, from: c) }
      return (Preview(url: URL(fileURLWithPath: path), dpi: r.dpi, mm: CGSize(width: r.widthMM, height: r.heightMM), backend: r.backendID,
        inputGamma: r.inputGamma), copy)
    }
    return ReadProject(project: p, overviewPath: overviewPath, overview: cg, previews: more)
  }
  func loadProject(_ url: URL) {
    do {
      takeProject(try Self.readProject(url, flare: overviewFlare), url)
    } catch { errorText = error.localizedDescription }
  }
  /// Takes in a project as read.
  private func takeProject(_ read: ReadProject, _ url: URL) {
    let p = read.project, overviewPath = read.overviewPath, cg = read.overview
    let folder = url.deletingLastPathComponent()
    if sessionURL != folder { forgetLastShot() }
    sessionURL = folder
    projectFileName = url.lastPathComponent
    alsoSelected = []
    // The last roll's single frame is not this one's.
    sourceSummary = ""
    overviewURL = URL(fileURLWithPath: overviewPath)
    overview = cg
    // Known already where it opened from the library; read here, side by side, otherwise.
    readCopyExposures(p.frames)
    frames = p.frames.map { saved in
      var f = saved
      f.scanPath = f.scanPath.map { ProjectFiles.resolve($0, relative: f.scanFile, in: folder) }
      f.sourcePath = f.sourcePath.map { ProjectFiles.resolve($0, relative: f.sourceFile, in: folder) }
      // A light-leak repair is kept in the roll's Repairs folder: found there when the roll moved.
      if let fix = f.adjustments.leakFix, !FileManager.default.fileExists(atPath: fix.file) {
        let here = folder.appendingPathComponent("Repairs").appendingPathComponent(URL(fileURLWithPath: fix.file).lastPathComponent)
        if FileManager.default.fileExists(atPath: here.path) { f.adjustments.leakFix?.file = here.path }
      }
      (f.scanFile, f.sourceFile) = (nil, nil)
      if f.sensorRead == nil, let path = f.sourcePath, f.adjustments.inputGamma == 1 { f.sensorRead = Self.readFromSensor(path) }
      // Copy shots read from the sensor have their colour noise smoothed, as new ones come in.
      if f.sensorRead == true && f.adjustments.colourNoise == nil { f.adjustments.colourNoise = 1 }
      // From before 0.23.15: the ends as now where the frame was left as it came, as they were
      // where its exposure or ends were set by hand.
      if f.adjustments.ends == nil { f.adjustments.ends = Self.endsForSaved(f.adjustments) }
      return f
    }
    // Pictures a file each are numbered 01, 02, … in their order (up to 0.12.0 a deleted one left
    // a gap); a scan's frames keep their holder's numbers, a repeat renumbered (up to 0.11.2 a
    // picture taken after others were deleted could take a name still in use).
    let renamed = Self.numberedInOrder(frames) ? Self.renumber(&frames) : Self.renumberRepeats(&frames)
    clearEdits()
    profile = p.profile
    // The film, past a calibrated preset's name rolls before 0.19.2 kept as theirs.
    filmName = FilmCalibration.film(p.filmName)
    // A roll saved before the format was kept with it opens as 自动.
    format = p.format.flatMap(FilmFormat.init(rawValue:)) ?? .auto
    filmEdges = p.edges.flatMap(PictureEdges.init(rawValue:)) ?? .auto
    startsAsSlides = nil
    rollName = p.rollName ?? ""
    rollNotes = p.notes ?? ""
    quietChecks = Set(p.quietChecks ?? [])
    // Saved before it was a switch of its own: single pictures measured together then.
    rollSlopeEstimate = p.estimateSlopes ?? (p.poolPictures == true ? true : nil)
    useCalibration = p.useCalibration ?? true
    (chartSlopes, chartColour) = (p.chartSlopes == true, p.chartColour == true)
    // A frame's blank-frame flat field, kept once with the roll, read back as the frame reads; a
    // frame that kept its own grid keeps it. One whose flat is not in the roll is left unflattened.
    rollFlats = p.flats ?? []
    // An export whose file is gone (deleted, or moved away in Finder) no longer marks its frame.
    exportStamps = Dictionary((p.exports ?? [:]).compactMap { key, stamp in
      FileManager.default.fileExists(atPath: stamp.file) ? UUID(uuidString: key).map { ($0, stamp) } : nil
    }, uniquingKeysWith: { a, _ in a })
    gradeSnapshots = Dictionary((p.snapshots ?? [:]).compactMap { key, list in UUID(uuidString: key).map { ($0, list) } },
      uniquingKeysWith: { a, _ in a })
    // A blank frame shown as it was read, not de-masked: the light and how it falls off (rolls
    // before 0.19.6 converted it as a negative).
    let blanks = blankFrameIDs
    for i in frames.indices where blanks.contains(frames[i].id) { frames[i].adjustments.inputIsNegative = false }
    pictureSizes = [:]
    var lostFlats = 0
    for i in frames.indices where frames[i].flatID != nil && frames[i].flatID != Self.noFlat && frames[i].flatField == nil {
      if let flat = resolvedFlat(frames[i].flatID, crosstalk: frames[i].crosstalk) {
        frames[i].flatField = flat
      } else {
        frames[i].flatID = nil
        lostFlats += 1
      }
    }
    rollSource = p.source.flatMap(RollSource.init(rawValue:))
    dpi = p.scanDPI
    overviewDPI = p.overviewDPI
    overviewBackendID = p.scanBackendID
    overviewInputGamma = p.overviewInputGamma
    physicalMM = CGSize(width: p.physicalWidthMM, height: p.physicalHeightMM)
    // Its previews, the first shown; the holder on the scanner is not known, so taken as the last.
    forgetPreviews()
    if !read.previews.isEmpty, let first = shownPreview {
      previews = [first] + read.previews.map { $0.0 }
      for (i, more) in read.previews.enumerated() { if let copy = more.1 { previewCopies[i + 1] = copy } }
    } else if let first = shownPreview {
      previews = [first]
    }
    contactPage = 0
    selectedID = frames.first?.id
    // A roll opens on its first frame alone; one with none yet, on the light table.
    singleView = Self.opensRollsSingle && !frames.isEmpty
    showKeptPositives(folder)
    leakJobs = [:]
    findLeakJobs()
    updateRollBase()
    updateRollSlopes()
    refresh()
    updateThumbnails()
    status = overviewPath == p.overviewPath ? "已打开工程" : "已打开工程 · 工程文件夹已移动，按新位置读取文件"
    if lostFlats > 0 { status += " · \(lostFlats) 张的平场在工程里找不到，没有补平" }
    if !renamed.isEmpty {
      status += (Self.numberedInOrder(frames) ? " · 编号按顺序从 01 重排：" : " · 重名的编号改了：")
        + renamed.prefix(6).map { "\($0.from)→\($0.to)" }.joined(separator: "、") + (renamed.count > 6 ? " 等 \(renamed.count) 张" : "")
      if !readOnly { saveProject() }
    }
    if !readOnly {
      registerMissingLevels()
      measureEdgeBases()
    }
    measurePictureAreas()
  }
  func openEpson() {
    scanner.close()
    let url = URL(fileURLWithPath: "/Applications/Epson Software/Epson Scan 2.app")
    NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) {
      _, error in
      if let error { DispatchQueue.main.async { self.errorText = error.localizedDescription } }
    }
  }
}

/// The single frame's zoom as the canvas's bar reads it, to a tenth, on a figure of its own that
/// AppKit draws: a pinch changes it on nearly every step, and every change SwiftUI made measured
/// the whole window again for its smallest size, 25 ms a step.
final class ZoomReadout {
  private(set) var tenths = 10
  fileprivate weak var figure: ZoomFigure?
  func show(_ zoom: Double) {
    let t = Int((zoom * 10).rounded())
    guard t != tenths else { return }
    tenths = t
    figure?.text = text
  }
  var text: String { String(format: "%.1f×", Double(tenths) / 10) }
}

/// The zoom's figure: as wide as the widest it shows, so a new one lays nothing out again.
final class ZoomFigure: NSView {
  static let font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
  var text = "" {
    didSet {
      guard text != oldValue else { return }
      needsDisplay = true
      setAccessibilityValue(text)
    }
  }
  override var isFlipped: Bool { true }
  /// As wide as the widest it shows, measured once: SwiftUI asks at every update of the window.
  private static let widest: NSSize = {
    let s = ("32.0×" as NSString).size(withAttributes: [.font: font])
    return NSSize(width: ceil(s.width), height: ceil(s.height))
  }()
  override var intrinsicContentSize: NSSize { Self.widest }
  override func draw(_ dirtyRect: NSRect) {
    (text as NSString).draw(at: .zero, withAttributes: [.font: Self.font, .foregroundColor: NSColor.secondaryLabelColor])
  }
  override func isAccessibilityElement() -> Bool { true }
  override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
  override func accessibilityLabel() -> String? { "缩放倍率" }
}

struct ZoomReadoutLabel: NSViewRepresentable {
  let readout: ZoomReadout
  func makeNSView(context: Context) -> ZoomFigure {
    let figure = ZoomFigure()
    figure.toolTip = "相对适合窗口的缩放倍率"
    for axis in [NSLayoutConstraint.Orientation.horizontal, .vertical] {
      figure.setContentHuggingPriority(.required, for: axis)
      figure.setContentCompressionResistancePriority(.required, for: axis)
    }
    return figure
  }
  func updateNSView(_ figure: ZoomFigure, context: Context) {
    readout.figure = figure
    figure.text = readout.text
  }
  /// Its own size, whatever room it is offered: an AppKit view hugs loosely, so SwiftUI stretched
  /// it over the free room under the picture, and the glass bar round it with it.
  func sizeThatFits(_ proposal: ProposedViewSize, nsView: ZoomFigure, context: Context) -> CGSize? {
    nsView.intrinsicContentSize
  }
}
