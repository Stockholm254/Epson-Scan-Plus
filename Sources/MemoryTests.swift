import AppKit
import CoreGraphics
import Foundation

/// What the app keeps in memory: the files read by a budget a forty-eighth of the Mac's, the film
/// strip's small copies of the positives, everything kept only to be quicker let go when the
/// system is short of memory, and malloc told to give big blocks back (`LSEnvironment`).
enum MemoryTests {
  static func run(folder: URL) throws {
    func check(_ value: Bool, _ label: String) throws {
      guard value else { throw DeskError.message("FAIL: " + label) }; print("PASS: " + label)
    }
    // The budget: a forty-eighth of the Mac's memory, from 256 to 768 MB (341 MB on 16 GB).
    let ram = Int(ProcessInfo.processInfo.physicalMemory)
    let budget = AppModel.readBudget
    try check(budget == min(max(ram / 48, 256 << 20), 768 << 20) && (256 << 20...768 << 20).contains(budget),
      "files read are kept within a forty-eighth of the Mac's memory (\(budget >> 20) MB here)")
    // Launched by the system, malloc gives big blocks back as they are let go.
    let environment = Bundle.main.object(forInfoDictionaryKey: "LSEnvironment") as? [String: String]
    try check(environment?["MallocLargeCache"] == "0", "the app is launched with malloc's large cache off")

    let pipe = ImagePipeline.shared
    // Copy shots big enough that their positives are made smaller for the strip.
    func negative(_ k: Int) -> CGImage {
      let w = 960, h = 640
      var px = [UInt16](repeating: 0, count: w * h * 3)
      for y in 0..<h {
        for x in 0..<w {
          let d = y < 40 ? 0 : 0.2 + 0.9 * Double((x / 8 + 17 * k) % 60) / 60
          for (c, b) in [0.55, 0.26, 0.15].enumerated() { px[(y * w + x) * 3 + c] = UInt16(min(1, b * pow(10, -d)) * 65535) }
        }
      }
      let data = px.withUnsafeBufferPointer { Data(buffer: $0) }
      return CGImage(width: w, height: h, bitsPerComponent: 16, bitsPerPixel: 48, bytesPerRow: w * 6, space: CGColorSpace(name: CGColorSpace.linearSRGB)!,
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue | CGBitmapInfo.byteOrder16Little.rawValue),
        provider: CGDataProvider(data: data as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    }
    let suite = "EpsonScanPlus.tests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let library = folder.appendingPathComponent("memory", isDirectory: true)
    let model = AppModel(libraryURL: library, preferences: Preferences(defaults: defaults))
    let decoded = library.appendingPathComponent("Decoded", isDirectory: true)
    try FileManager.default.createDirectory(at: decoded, withIntermediateDirectories: true)
    for k in 0..<3 {
      let url = decoded.appendingPathComponent(String(format: "COPY%04d.tif", k + 1))
      try pipe.saveTIFF(negative(k), to: url, dpi: 2400)
      model.addCapturedFrame(url, original: url, linear: true)
    }
    func settle(_ done: () -> Bool) {
      let deadline = Date().addingTimeInterval(30)
      while !done() && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
      RunLoop.current.run(until: Date().addingTimeInterval(0.4))
    }
    model.station = .grade
    model.singleView = false
    model.refresh()
    func stripFollows() -> Bool {
      model.frames.allSatisfy { f in
        guard let big = model.thumbnails[f.id], let small = model.stripThumbnails[f.id] else { return false }
        return max(small.width, small.height) == min(AppModel.stripDimension, max(big.width, big.height))
      }
    }
    settle { !model.rendering && model.frames.allSatisfy { model.thumbnails[$0.id] != nil } && stripFollows() }
    let bigSides = model.frames.compactMap { model.thumbnails[$0.id].map { max($0.width, $0.height) } }
    try check(stripFollows() && bigSides.allSatisfy { $0 > AppModel.stripDimension },
      "the film strip shows small copies of the positives, \(AppModel.stripDimension) pixels (theirs \(bigSides))")
    // A frame's positive made again: its small copy follows, the others stay as they were.
    let first = model.frames[0].id, others = model.frames.dropFirst().map { model.stripThumbnails[$0.id] }
    let before = model.stripThumbnails[first], positiveBefore = model.thumbnails[first]
    model.frames[0].adjustments.exposure += 0.4
    model.updateThumbnails()
    settle { model.thumbnails[first] !== positiveBefore && stripFollows() && model.stripThumbnails[first] !== before }
    let othersKept = zip(model.frames.dropFirst(), others).allSatisfy { model.stripThumbnails[$0.id] === $1 }
    try check(model.stripThumbnails[first] !== before && stripFollows() && othersKept,
      "a frame converted again has its small copy made again, the others' kept")

    // Short of memory: the files read let go but the newest, the frame shown still shown and
    // converted again from what is left.
    model.select(model.frames[1].id)
    model.showSingle(true)
    settle { !model.rendering && model.displayed != nil }
    let readBefore = model.readKeptBytes, relievedBefore = model.memoryRelieved
    // These reads are small: the budget kept under pressure made smaller than one of them.
    let pressed = AppModel.pressedReadBudget
    AppModel.pressedReadBudget = 1
    defer { AppModel.pressedReadBudget = pressed }
    model.relieveMemory(critical: true)
    let readAfter = model.readKeptBytes
    model.frames[1].adjustments.exposure += 0.2
    model.refresh()
    settle { !model.rendering }
    try check(readBefore > readAfter && readAfter > 0 && model.memoryRelieved == relievedBefore + 1 && model.displayed != nil,
      "short of memory, the files read are let go but the newest (\(readBefore >> 10) → \(readAfter >> 10) KB) and the frame still renders")
  }
}
