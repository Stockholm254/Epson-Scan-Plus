import AppKit
import Foundation

/// The camera without a camera: the settings as the camera shows them, the sharpness readout, the
/// controller fed the process's events, pictures arriving in a camera roll (pixel-shift groups
/// too), the copy light's crosstalk taken out of them, the channel gels, and the bundled process
/// starting the SDK.
enum CameraTests {
  static func run(folder: URL) throws {
    func check(_ value: Bool, _ label: String) throws {
      guard value else { throw DeskError.message("FAIL: " + label) }; print("PASS: " + label)
    }
    func settle(_ seconds: Double = 0.3) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }
    let pipe = ImagePipeline.shared
    let space = pipe.outputSpace
    func picture(_ w: Int, _ h: Int, blur: Bool = false) -> CGImage {
      let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
      // A checkerboard, or the same seen through a soft lens.
      for y in stride(from: 0, to: h, by: 4) {
        for x in stride(from: 0, to: w, by: 4) {
          let on = (x / 4 + y / 4) % 2 == 0
          let v: CGFloat = blur ? (on ? 0.56 : 0.44) : (on ? 0.9 : 0.1)
          ctx.setFillColor(red: v, green: v, blue: v, alpha: 1)
          ctx.fill(CGRect(x: x, y: y, width: 4, height: 4))
        }
      }
      return ctx.makeImage()!
    }
    func jpeg(_ image: CGImage, _ url: URL) throws {
      guard let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil) else { throw DeskError.message("jpeg") }
      CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary)
      guard CGImageDestinationFinalize(dest) else { throw DeskError.message("jpeg") }
    }

    // The settings as the camera shows them.
    try check(CameraProperty.describe("FNumber", 800) == "f/8.0" && CameraProperty.describe("ShutterSpeed", 0x0001_00FA) == "1/250"
      && CameraProperty.describe("ShutterSpeed", 0x012C_000A) == "30\"" && CameraProperty.describe("IsoSensitivity", 100) == "ISO 100"
      && CameraProperty.describe("IsoSensitivity", 0xFFFFFF) == "ISO AUTO" && CameraProperty.describe("FocusMode", 1) == "MF"
      && CameraProperty.describe("FileType", 2) == "RAW",
      "the camera's settings read as the camera shows them: f/8.0, 1/250, 30\", ISO 100, MF, RAW")
    try check(CameraProperty.describe("ExposureBiasCompensation", 65236) == "-0.3 EV" && CameraProperty.describe("ExposureBiasCompensation", 700) == "+0.7 EV"
      && CameraProperty.describe("ExposureBiasCompensation", 0) == "±0.0 EV" && CameraProperty.describe("WhiteBalance", 0x100) == "色温"
      && CameraProperty.describe("WhiteBalance", 0x11) == "日光" && CameraProperty.describe("Colortemp", 5500) == "5500K",
      "exposure compensation reads in EV, negatives too; white balance and colour temperature as the camera names them")
    let range = CameraProperty(name: "Colortemp", value: 5500, values: [2500, 9900, 100], settable: true, type: 0x4002)
    try check(range.isRange && range.nearest(5640) == 5600 && range.nearest(12000) == 9900 && range.nearest(1000) == 2500,
      "a colour temperature is kept within the camera's range, on its 100 K steps")

    // The sharpness the live view and the focus check read out.
    let sharp = Sharpness.measure(picture(128, 128), in: CGRect(x: 0, y: 0, width: 1, height: 1))
    let soft = Sharpness.measure(picture(128, 128, blur: true), in: CGRect(x: 0, y: 0, width: 1, height: 1))
    try check(sharp.g > soft.g * 20, "a sharp picture measures sharper than a soft one")

    // The controller, fed the process's events.
    let camFolder = folder.appendingPathComponent("camera", isDirectory: true)
    try? FileManager.default.removeItem(at: camFolder)
    let camera = CameraController(helper: URL(fileURLWithPath: "/nonexistent"), folder: camFolder)
    var sent = [String]()
    camera.transport = { sent.append($0) }
    camera.connect()
    try check(camera.phase == .connecting && sent.last?.contains("\"connect\"") == true && sent.last?.contains(camera.incoming.path) == true,
      "connecting asks the process to connect, the pictures to come to the incoming folder")
    camera.receive(#"{"event":"connected","model":"ILCE-7RM4","cameras":1}"#)
    try check(camera.connected && camera.model == "ILCE-7RM4" && sent.contains { $0.contains("\"props\"") }
      && sent.contains { $0.contains("\"live\"") && $0.contains("true") },
      "once connected it reads the settings and opens live view")
    camera.receive(#"{"event":"props","props":[{"name":"FNumber","code":256,"type":2,"value":800,"settable":true,"readable":true,"values":[400,560,800,1100]},{"name":"FocusMode","code":265,"type":2,"value":1,"settable":true,"readable":true,"values":[1,2]}]}"#)
    try check(camera.properties["FNumber"]?.text == "f/8.0" && camera.properties["FNumber"]?.values.count == 4 && !camera.autofocusMode,
      "the settings arrive with the values the camera offers")
    // Where the pictures go: one choice, remembered, sent as the camera connects and set at once while connected.
    let cardSuite = "EpsonScanPlus.tests.\(UUID().uuidString)"
    let cardDefaults = UserDefaults(suiteName: cardSuite)!
    defer { cardDefaults.removePersistentDomain(forName: cardSuite) }
    let carding = AppModel(libraryURL: folder.appendingPathComponent("card-library"), preferences: Preferences(defaults: cardDefaults))
    let cardCamera = CameraController(helper: URL(fileURLWithPath: "/nonexistent"), folder: folder.appendingPathComponent("camera-card", isDirectory: true))
    var cardSent = [String]()
    cardCamera.transport = { cardSent.append($0) }
    carding.camera = cardCamera
    let cardOffAtFirst = !carding.keepsOnCard
    carding.keepOnCard(true)
    carding.connectCamera()
    let cardAsked = cardSent.last?.contains("\"card\":true") == true && Preferences(defaults: cardDefaults).keepOnCard
    cardCamera.receive(#"{"event":"connected","model":"ILCE-7RM4","cameras":1}"#)
    cardCamera.receive(#"{"event":"props","props":[{"name":"StillImageStoreDestination","code":300,"type":2,"value":3,"settable":true,"readable":true,"values":[1,2,3]}]}"#)
    let cardReadBack = carding.keepsOnCard
    cardSent.removeAll()
    carding.keepOnCard(false)
    try check(cardOffAtFirst && cardAsked && cardReadBack && !Preferences(defaults: cardDefaults).keepOnCard
      && cardSent.last.map { $0.contains("\"StillImageStoreDestination\"") && $0.contains("\"value\":1") } == true,
      "where the pictures go is one choice: off at first, remembered, sent as the camera connects, read back from it, and set on it at once while connected")
    camera.receive(#"{"event":"props","props":[{"name":"WhiteBalance","code":263,"type":2,"value":0,"settable":true,"readable":true,"values":[0,17,256]},{"name":"Colortemp","code":282,"type":16386,"value":5500,"settable":true,"readable":true,"values":[2500,9900,100]}]}"#)
    sent.removeAll()
    camera.nudgeColourTemperature(by: 100)
    try check(sent.count == 2 && sent[0].contains("\"WhiteBalance\"") && sent[0].contains("256") && sent[1].contains("\"Colortemp\"") && sent[1].contains("5600"),
      "a click warmer switches white balance to colour temperature and sets 5600 K")
    camera.set("FNumber", 1100)
    try check(sent.last?.contains("\"set\"") == true && sent.last?.contains("1100") == true, "a setting is sent by name")
    let live = camFolder.appendingPathComponent("live-1.jpg")
    try jpeg(picture(320, 240), live)
    camera.receive(#"{"event":"live","on":true}"#)
    camera.receive("{\"event\":\"frame\",\"path\":\"\(live.path)\",\"n\":1}")
    try check(camera.live?.width == 320 && camera.frames == 1 && (camera.sharpness?.g ?? 0) > 0,
      "a live frame shows and is measured in the focus box")
    camera.setFocusPoint(CGPoint(x: 0.25, y: 0.75))
    try check(sent.last?.contains("\"afpoint\"") == true && sent.last?.contains("\"x\":160") == true && sent.last?.contains("\"y\":359") == true,
      "a click on the live view moves the camera's focus point on its 640 × 480 grid")
    var arrived: URL?
    camera.onCapture = { arrived = $0 }
    camera.receive("{\"event\":\"downloaded\",\"path\":\"\(camFolder.path)/EPS00001.ARW\",\"type\":1}")
    try check(arrived?.lastPathComponent == "EPS00001.ARW", "a picture the camera sends is handed on")
    camera.receive(#"{"event":"shot","ok":true,"code":"0x0"}"#)
    camera.receive(#"{"event":"shot","ok":false,"code":"0x8402"}"#)
    try check(camera.shots == 1 && camera.message.contains("快门没有释放"),
      "each shot the camera takes flashes the shutter key once; a shutter that did not go says so")
    // As the A7R IV reports itself with the Sigma 70 on: DMF, and the magnifier's steps.
    camera.receive(#"{"event":"props","props":[{"name":"FocusMode","code":265,"type":8194,"value":6,"settable":true,"readable":true,"values":[2,4,3,6]},{"name":"Focus_Magnifier_Setting","code":285,"type":8196,"value":20971760,"settable":true,"readable":true,"values":[4294967295,47244640255,257698037759,515396075519]}]}"#)
    sent.removeAll()
    camera.shoot()
    try check(sent.last?.contains("\"mf\":true") == true && sent.last?.contains("\"af\"") == false && !camera.focusLocked
      && camera.message.contains("先按 AF 锁住焦点"),
      "the shutter does not ask to focus: in DMF it asks for manual focus first, and says that where the camera offers none the picture will focus unless AF has locked it")
    camera.receive(#"{"event":"props","props":[{"name":"FocusMode","code":265,"type":8194,"value":6,"settable":true,"readable":true,"values":[2,4,3,6,1]}]}"#)
    sent.removeAll()
    camera.autofocus()
    let asked = sent.last?.contains("\"cmd\":\"af\"") == true && sent.last?.contains("\"hold\":true") == true
    camera.receive(#"{"event":"af","result":"focused","held":false,"locked":true,"noManual":true}"#)
    try check(asked && camera.focusLocked && !camera.manualFocus && camera.message.contains("锁住了焦点"),
      "AF asks the process to focus once and hold it; where it locks the focus with the half-press, the app says so, and claims no manual focus the camera has not reported")
    camera.receive(#"{"event":"unlocked","why":"shot"}"#)
    try check(!camera.focusLocked && camera.message.contains("下一张前再按 AF"), "the lock let go with a picture, the app says to press AF before the next")
    camera.receive(#"{"event":"props","props":[{"name":"FocusMode","code":265,"type":8194,"value":6,"settable":true,"readable":true,"values":[2,4,3,6]}]}"#)
    camera.step(7)
    let capped = sent.last?.contains("\"step\":6") == true && sent.last?.contains("\"mf\"") == false && !camera.manualFocus
    camera.receive(#"{"event":"set","name":"NearFar","ok":false,"code":"unlocked"}"#)
    let needsAF = camera.message.contains("先按 AF 锁住焦点")
    camera.receive(#"{"event":"set","name":"NearFar","ok":false,"code":"lensMF"}"#)
    try check(capped && needsAF && camera.message.contains("驱动不了镜头"),
      "a focus step goes to the process as it is, as far as 6, which decides from the camera itself; one it cannot take says why: AF first, or the lens's switch at MF")
    try check(camera.magnifications == [59, 119], "the camera's own magnifications are read from what it offers: \(camera.magnifications)")
    camera.setFocusPoint(CGPoint(x: 0.5, y: 0.5))
    sent.removeAll()
    camera.magnify(119)
    let magnified = sent.last?.contains("\"Focus_Magnifier_Setting\"") == true && sent.last?.contains("\((Int64(119) << 32) | (Int64(320) << 16) | 240)") == true
    camera.setFocusPoint(CGPoint(x: 0.25, y: 0.5))
    let followed = sent.last?.contains("\((Int64(119) << 32) | (Int64(160) << 16) | 240)") == true
    camera.magnify(0)
    let whole = sent.last?.contains("\((Int64(10) << 32) | (Int64(160) << 16) | 240)") == true
    try check(magnified && followed && whole, "the camera magnifies at the focus point, follows it, and goes back to ×1.0, the whole frame")
    camera.magnify(119)
    camera.receive(#"{"event":"props","props":[{"name":"FocusMode","code":265,"type":8194,"value":6,"settable":true,"readable":true,"values":[2,4,3,6]},{"name":"Focus_Magnifier_Setting","code":285,"type":8196,"value":20971760,"settable":true,"readable":true,"values":[4294967295,47244640255,257698037759,515396075519]}]}"#)
    try check(camera.magnification == 0, "when the camera ends its magnifier by itself, the app shows 1× again")
    camera.magnify(59)
    sent.removeAll()
    camera.step(1)
    try check(sent.last?.contains("\"magnify\":\((Int64(59) << 32) | (Int64(160) << 16) | 240)") == true,
      "a step carries the magnifier, for the process to put back should it switch the camera to manual focus, which ends it")
    let loupe = CropLens.loupe(picture(160, 107))
    try check(loupe?.width == 224, "the library's loupe is drawn at the screen's resolution")
    // A straight line near the frame's edge stays straight in it: the rim bends only past the
    // frame. Bent as the crop bubble's, it bowed some 9 pixels in (0.19.6 and before).
    let ruled = CGContext(data: nil, width: 160, height: 107, bitsPerComponent: 8, bytesPerRow: 0,
      space: ImagePipeline.shared.outputSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ruled.setFillColor(CGColor(gray: 1, alpha: 1))
    ruled.fill(CGRect(x: 0, y: 0, width: 160, height: 107))
    ruled.setFillColor(CGColor(gray: 0, alpha: 1))
    ruled.fill(CGRect(x: 149, y: 0, width: 2, height: 107))
    func lineColumn(_ image: CGImage?, row: Int) -> Int {
      guard let image else { return -1 }
      var px = [UInt8](repeating: 0, count: image.width * image.height * 4)
      let read = CGContext(data: &px, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
        space: ImagePipeline.shared.outputSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
      read.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
      // Rows counted from the top; the darkest point right of the middle.
      let y = image.height - 1 - row
      return (image.width / 2..<image.width).min { px[(y * image.width + $0) * 4 + 1] < px[(y * image.width + $1) * 4 + 1] } ?? -1
    }
    let ruledLoupe = CropLens.loupe(ruled.makeImage()!)
    let middle = lineColumn(ruledLoupe, row: 112), high = lineColumn(ruledLoupe, row: 70)
    try check(middle > 180 && abs(middle - high) <= 1,
      "in the library's loupe a straight line by the frame's edge stays straight (at x \(middle) across its middle, \(high) higher up)")
    camera.running = { ["com.apple.finder"] }
    camera.receive(#"{"event":"error","stage":"enum","code":"0x8000","message":"没有找到相机"}"#)
    try check(camera.phase == .failed && camera.message == "没有找到相机（0x8000）", "a failure is shown as the process says it")
    camera.running = { ["com.apple.finder", "com.captureone.captureone16", "com.adobe.mas.lightroomCC", "com.captureone.captureone16"] }
    camera.receive(#"{"event":"error","stage":"connect","code":"0x8210","message":"相机拒绝了连接：别的程序已经和它连着"}"#)
    try check(camera.phase == .failed && camera.message.hasPrefix("相机拒绝了连接：别的程序已经和它连着（0x8210）。Capture One、Lightroom 开着")
      && camera.message.contains("⌘Q") && camera.log.last == "占着相机的程序：Capture One、Lightroom",
      "a camera refused names the programs open that hold it, each once, and says to quit them")
    try check(CameraController.rivals(among: ["com.adobe.LightroomClassicCC7", "com.apple.Photos", "com.apple.Image_Capture", "com.sony.Remote", "com.sony.Viewer", "com.apple.Preview"])
      == ["Lightroom Classic", "照片", "图像捕捉", "Imaging Edge Remote"],
      "the programs that take the camera are told from the ones that only look at pictures")

    // A pixel-shift shot: the shutter waits for the whole group, and a press that brings less lets
    // the shutter go again after a while and says so.
    camera.receive("{\"event\":\"downloaded\",\"path\":\"\(camFolder.path)/EPS00089.ARW\",\"type\":1}")
    camera.picturesPerShot = 4
    var came = [String](), ended = [Int]()
    camera.onCapture = { came.append($0.lastPathComponent) }
    camera.onShotEnded = { ended.append($0) }
    camera.shoot()
    for n in 90...92 { camera.receive("{\"event\":\"downloaded\",\"path\":\"\(camFolder.path)/EPS000\(n).ARW\",\"type\":1}") }
    let waiting = camera.awaitingPicture
    camera.receive("{\"event\":\"downloaded\",\"path\":\"\(camFolder.path)/EPS00093.ARW\",\"type\":1}")
    try check(waiting && !camera.awaitingPicture && came.count == 4 && ended.isEmpty,
      "with pixel shift the shutter waits for all four pictures of a press, and is free once they are in")
    let wait = CameraController.groupWait
    CameraController.groupWait = 0.2
    camera.shoot()
    camera.receive("{\"event\":\"downloaded\",\"path\":\"\(camFolder.path)/EPS00094.ARW\",\"type\":1}")
    let held = camera.awaitingPicture
    settle(0.5)
    try check(held && !camera.awaitingPicture && ended == [1] && camera.message.contains("1 / 4"),
      "a press that brings one picture of four frees the shutter after a while and says the camera may not be shifting: \(camera.message)")
    // A press the camera answers with an error and takes all the same (seen with the focus locked):
    // its pictures, short of the count, are still let go once they stop.
    camera.shoot()
    camera.receive(#"{"event":"shot","ok":false,"code":"0x8402"}"#)
    for n in 95...96 { camera.receive("{\"event\":\"downloaded\",\"path\":\"\(camFolder.path)/EPS000\(n).ARW\",\"type\":1}") }
    settle(0.5)
    try check(!camera.awaitingPicture && ended == [1, 2],
      "pictures that come after the camera said the shutter failed are still let go as a group once they stop")
    CameraController.groupWait = wait
    camera.picturesPerShot = 1

    // Pixel shift, which the SDK does not reach, over the camera's own PTP: read as the camera
    // connects, the choice following it; chosen while connected, the SDK lets go, the camera is set
    // and read back, and the SDK connects again; a setting that does not take is said, the choice
    // back at what the camera reads; chosen while not connected, set as the camera connects.
    // The PTP work runs in a process of its own (the system keeps the camera's USB while the
    // process that opened it lives): what it is asked and what it answers, with a stand-in.
    let stand = folder.appendingPathComponent("sony-ptp-stand-in.sh")
    try "#!/bin/sh\necho \"$@\" > \"$0.args\"\necho 'noise'\necho '{\"shots\":16}'\n".write(to: stand, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stand.path)
    final class ChildSaid { var shots: Int?, failure: String? }
    let childSaid = ChildSaid()
    Task { do { childSaid.shots = try await SonyPTP.inChild(["set", "16"], executable: stand) } catch { childSaid.failure = "\(error)" } }
    for _ in 0..<40 where childSaid.shots == nil && childSaid.failure == nil { settle(0.1) }
    let childArgs = (try? String(contentsOf: URL(fileURLWithPath: stand.path + ".args"), encoding: .utf8)) ?? ""
    let refused = (try? SonyPTP.answer(Data(#"{"error":"相机拒绝了"}"#.utf8))) == nil
    let unanswered = (try? SonyPTP.answer(Data())) == nil
    try check(childSaid.shots == 16 && childArgs == "--sony-ptp set 16\n" && refused && unanswered,
      "the pixel shift is set by the app started again with --sony-ptp, and its last line read; an error or no answer is a failure")

    final class FakeShift { var onCamera = 4, written = [Int](), refuse = false }
    let fake = FakeShift()
    let shiftSuite = "EpsonScanPlus.tests.\(UUID().uuidString)"
    let shiftDefaults = UserDefaults(suiteName: shiftSuite)!
    defer { shiftDefaults.removePersistentDomain(forName: shiftSuite) }
    let shifting = AppModel(libraryURL: folder.appendingPathComponent("shift-library"), preferences: Preferences(defaults: shiftDefaults))
    let shiftCamera = CameraController(helper: URL(fileURLWithPath: "/nonexistent"), folder: folder.appendingPathComponent("camera-shift", isDirectory: true))
    var shiftSent = [String]()
    shiftCamera.transport = { shiftSent.append($0) }
    let byDefault = shiftCamera.shiftOverPTP == nil
    shiftCamera.shiftOverPTP = true
    shiftCamera.readShift = { fake.onCamera }
    shiftCamera.writeShift = { n in
      fake.written.append(n)
      if !fake.refuse { fake.onCamera = n }
      return fake.onCamera
    }
    shifting.camera = shiftCamera
    shiftCamera.onShiftRead = { [weak shifting] n in shifting?.pixelShiftCount = n }
    func connectSent() -> Bool { shiftSent.last?.contains("\"connect\"") == true }
    let connected = #"{"event":"connected","model":"ILCE-7RM4","cameras":1}"#, gone = #"{"event":"disconnected","code":"0x0"}"#
    shifting.connectCamera()
    let readFirst = shiftSent.isEmpty && shiftCamera.phase == .connecting
    for _ in 0..<60 where !connectSent() { settle(0.05) }
    try check(byDefault && readFirst && connectSent() && shifting.pixelShiftCount == 4 && shiftCamera.picturesPerShot == 4 && fake.written.isEmpty,
      "as the camera connects its pixel shift is read over PTP first, and the choice follows it")
    shiftCamera.receive(connected)
    shiftSent.removeAll()
    shifting.choosePixelShift(16)
    let letGo = shiftSent.last?.contains("\"disconnect\"") == true && shiftCamera.shiftSwitching == 16
    // The helper's word on the disconnect, then the SDK's own: the switch goes on through both.
    shiftCamera.receive(gone)
    shiftCamera.receive(gone)
    let heldOn = shiftCamera.phase == .connecting
    for _ in 0..<60 where !connectSent() { settle(0.05) }
    shiftCamera.receive(connected)
    try check(letGo && heldOn && fake.written == [16] && shifting.pixelShiftCount == 16 && shiftCamera.picturesPerShot == 16
      && shiftCamera.connected && shiftCamera.shiftSwitching == nil && shiftCamera.message.contains("相机已设为像素位移 16 张"),
      "chosen while connected, the SDK lets go, the camera is set over PTP and the SDK connects again: \(shiftCamera.message)")
    fake.refuse = true
    shiftSent.removeAll()
    shifting.choosePixelShift(4)
    shiftCamera.receive(gone)
    for _ in 0..<60 where !connectSent() { settle(0.05) }
    shiftCamera.receive(connected)
    try check(fake.written == [16, 4] && shifting.pixelShiftCount == 16 && shiftCamera.message.contains("读回来是像素位移 16 张"),
      "a setting that does not take is said, and the choice goes back to what the camera reads: \(shiftCamera.message)")
    fake.refuse = false
    shiftCamera.receive(gone)
    shifting.choosePixelShift(1)
    let notYet = fake.written.count == 2 && shiftCamera.phase == .idle
    shiftSent.removeAll()
    shifting.connectCamera()
    for _ in 0..<60 where !connectSent() { settle(0.05) }
    try check(notYet && fake.written == [16, 4, 1] && fake.onCamera == 1 && shifting.pixelShiftCount == 1,
      "chosen while not connected, the camera is set to it as it connects")

    // Pictures arriving in a camera roll.
    let lib = folder.appendingPathComponent("camera-library", isDirectory: true)
    try? FileManager.default.removeItem(at: lib)
    try FileManager.default.createDirectory(at: lib, withIntermediateDirectories: true)
    let incoming = folder.appendingPathComponent("camera-incoming", isDirectory: true)
    try? FileManager.default.removeItem(at: incoming)
    try FileManager.default.createDirectory(at: incoming, withIntermediateDirectories: true)
    let model = AppModel(libraryURL: lib)
    func capture(_ name: String) throws {
      let url = incoming.appendingPathComponent(name)
      try jpeg(picture(240, 160), url)
      let before = model.frames.count
      model.receiveCapture(url)
      if model.pixelShiftCount == 1 || model.pendingShift.isEmpty {
        for _ in 0..<60 where model.frames.count == before { settle(0.05) }
      }
    }
    try capture("EPS00001.JPG")
    try check(model.captureToast == "第 01 张已入库", "a filed picture says so over the live view for a moment")
    let root = model.sessionURL
    try check(model.rollSource == .camera && model.estimatesSlopes && model.frames.count == 1 && model.frames[0].format == "翻拍"
      && model.frames[0].sourcePath?.hasPrefix(root?.appendingPathComponent("Captures").path ?? "-") == true
      && !FileManager.default.fileExists(atPath: incoming.appendingPathComponent("EPS00001.JPG").path),
      "the first picture starts a camera roll, measured as one roll, and moves into its Captures folder")
    try capture("EPS00002.JPG")
    let entry = RollLibrary.scan([lib]).first
    try check(model.sessionURL == root && model.frames.count == 2 && model.frames.map(\.name) == ["01", "02"]
      && entry?.source == .camera && entry?.frames.count == 2,
      "the next goes into the same roll, which the library files under 翻拍")
    model.pixelShiftCount = 4
    for n in 3...5 { try capture(String(format: "EPS%05d.JPG", n)) }
    try check(model.frames.count == 2 && model.pendingShift.count == 3 && model.status.contains("3 / 4"),
      "the files of a pixel-shift shot wait for the whole group")
    try capture("EPS00006.JPG")
    for _ in 0..<60 where model.frames.count == 2 { settle(0.05) }
    let group = root?.appendingPathComponent("Captures/PixelShift-001")
    let grouped = (try? FileManager.default.contentsOfDirectory(atPath: group?.path ?? "")) ?? []
    try check(model.frames.count == 3 && grouped.count == 4 && model.pendingShift.isEmpty
      && model.frames[2].sourcePath?.hasSuffix("EPS00003.JPG") == true,
      "a whole group goes into a folder of its own, and its first picture becomes the roll's next frame")
    // Four uncompressed ARWs of one pixel-shift shot: composed into the roll's next frame.
    for (k, data) in PixelShiftTests.shots(width: 12, height: 10).enumerated() {
      let url = incoming.appendingPathComponent(String(format: "EPS%05d.ARW", 7 + k))
      try data.write(to: url)
      model.receiveCapture(url)
    }
    for _ in 0..<120 where model.frames.count == 3 { settle(0.05) }
    let shifted = model.frames.count == 4 ? model.frames[3] : nil
    let composite = shifted?.sourcePath.map { ImagePipeline.shared.info(URL(fileURLWithPath: $0)) }
    let second = (try? FileManager.default.contentsOfDirectory(atPath: root?.appendingPathComponent("Captures/PixelShift-002").path ?? "")) ?? []
    try check(shifted?.sourcePath?.hasSuffix("Decoded/PixelShift-002.tif") == true && shifted?.sensorRead == true
      && composite?.width == 12 && composite?.height == 10 && second.count == 4 && model.status.contains("已合成：4 张对齐"),
      "four uncompressed ARWs of a pixel-shift shot are kept together and composed into one frame read from the sensor: \(model.status)")
    // A press that brought one picture of a group: that one alone becomes the next frame, and the
    // next press starts a group of its own.
    let lone = incoming.appendingPathComponent("EPS00011.ARW")
    try PixelShiftTests.shots(width: 12, height: 10)[0].write(to: lone)
    model.receiveCapture(lone)
    let waitingOne = model.pendingShift.count
    model.releaseShift()
    for _ in 0..<120 where model.frames.count == 4 { settle(0.05) }
    try check(waitingOne == 1 && model.pendingShift.isEmpty && model.frames.count == 5
      && model.frames[4].sourcePath?.hasSuffix("Decoded/EPS00011.tif") == true,
      "a group that will not be completed gives its picture as one shot, and the next press starts afresh")
    // Sixteen chosen, the camera set to 4: the press's four composed as a 4-shot group, and the
    // camera's line says where the count is set.
    model.pixelShiftCount = 16
    for (k, data) in PixelShiftTests.shots(width: 12, height: 10).enumerated() {
      let url = incoming.appendingPathComponent(String(format: "EPS%05d.ARW", 12 + k))
      try data.write(to: url)
      model.receiveCapture(url)
    }
    let fourOfSixteen = model.pendingShift.count
    model.releaseShift()
    for _ in 0..<120 where model.frames.count == 5 { settle(0.05) }
    try check(fourOfSixteen == 4 && model.pendingShift.isEmpty && model.frames.count == 6
      && model.frames[5].sourcePath?.contains("Decoded/PixelShift-") == true && model.frames[5].sensorRead == true
      && model.status.contains("相机设的是 4 张，按 4 张合成") && model.camera.message.contains("把张数改成 16"),
      "with 16 chosen and the camera set to 4, a press's four compose as 4 shots and the camera's count is named: \(model.status)")
    // Sixteen: composed at twice the resolution each way.
    for (k, data) in PixelShiftTests.shots16(width: 160, height: 120).enumerated() {
      let url = incoming.appendingPathComponent(String(format: "EPS%05d.ARW", 20 + k))
      try data.write(to: url)
      model.receiveCapture(url)
    }
    for _ in 0..<200 where model.frames.count == 6 { settle(0.05) }
    let big = model.frames.count == 7 ? model.frames[6].sourcePath.map { ImagePipeline.shared.info(URL(fileURLWithPath: $0)) } : nil
    try check(big?.width == 320 && big?.height == 240 && model.frames[6].sourcePath?.contains("Decoded/PixelShift-") == true
      && model.status.contains("16 张") && model.status.contains("4 组对齐"),
      "sixteen uncompressed ARWs of a pixel-shift shot compose into one frame twice the sensor's size each way: \(model.status)")
    model.shiftSupersample = true
    for (k, data) in PixelShiftTests.shots16(width: 160, height: 120).enumerated() {
      let url = incoming.appendingPathComponent(String(format: "EPS%05d.ARW", 40 + k))
      try data.write(to: url)
      model.receiveCapture(url)
    }
    for _ in 0..<200 where model.frames.count == 7 { settle(0.05) }
    let shrunk = model.frames.count == 8 ? model.frames[7].sourcePath.map { ImagePipeline.shared.info(URL(fileURLWithPath: $0)) } : nil
    try check(shrunk?.width == 160 && shrunk?.height == 120 && model.status.contains("超采样到 160×120"),
      "with supersampling chosen, a 16-shot group comes in at the sensor's size: \(model.status)")
    model.shiftSupersample = false
    model.pixelShiftCount = 1

    // An uncompressed ARW laid out as the A7R IV writes one, small: IFD0 pointing to the sensor's
    // SubIFD, 14-bit RGGB, black 512, white 16383. Its cells read as they are, no matrix.
    func arw(orientation: Int, compression: Int = 1) -> Data {
      var d = Data()
      func u16(_ v: Int) { d.append(UInt8(v & 0xFF)); d.append(UInt8(v >> 8 & 0xFF)) }
      func u32(_ v: Int) { u16(v & 0xFFFF); u16(v >> 16) }
      func entry(_ tag: Int, _ type: Int, _ count: Int, _ value: Int) { u16(tag); u16(type); u32(count); u32(value) }
      let w = 8, h = 6, sub = 38, black = 176, strip = 184
      d.append(contentsOf: Array("II".utf8)); u16(42); u32(8)
      u16(2); entry(0x112, 3, 1, orientation); entry(0x14A, 4, 1, sub); u32(0)
      u16(11)
      entry(0x100, 3, 1, w); entry(0x101, 3, 1, h); entry(0x102, 3, 1, 14); entry(0x103, 3, 1, compression)
      entry(0x106, 3, 1, 32803); entry(0x111, 4, 1, strip); entry(0x117, 4, 1, w * h * 2)
      entry(0x828D, 3, 2, 2 | 2 << 16); entry(0x828E, 1, 4, 0 | 1 << 8 | 1 << 16 | 2 << 24)
      entry(0x7310, 3, 4, black); entry(0xC61D, 3, 1, 16383); u32(0)
      for _ in 0..<4 { u16(512) }
      for y in 0..<h { for x in 0..<w { u16(512 + (y % 2 == 0 ? (x % 2 == 0 ? 1000 : 2000) : (x % 2 == 0 ? 2002 : 4000))) } }
      return d
    }
    let arwURL = folder.appendingPathComponent("native.ARW")
    try arw(orientation: 1).write(to: arwURL)
    let native = try SensorRaw.nativeRGB(arwURL)
    let bytes = native?.dataProvider?.data as Data?
    func at(_ x: Int, _ y: Int) -> [Int] { bytes.map { b in (0..<3).map { c in let i = 2 * (3 * (y * 8 + x) + c); return Int(b[i]) | Int(b[i + 1]) << 8 } } ?? [] }
    let scale = 65535.0 / (16383 - 512)
    // Within half a percent: the gradient correction answers the greens' 2000 / 2002 by a step.
    func near(_ got: [Int], _ want: [Double]) -> Bool { got.count == 3 && zip(got, want).allSatisfy { abs(Double($0) - $1 * scale) <= max(2, $1 * scale * 0.005) } }
    // A flat field: every photosite keeps its own reading, and the others come out as flat as it.
    try check(native?.width == 8 && native?.height == 6 && native?.bitsPerComponent == 16
      && near(at(2, 2), [1000, 2001, 4000]) && near(at(3, 2), [1000, 2000, 4000]) && near(at(2, 3), [1000, 2002, 4000])
      && near(at(3, 3), [1000, 2001, 4000]),
      "an uncompressed ARW is read at the sensor's full size, each photosite's own colour as measured less the black level, the others interpolated, no colour matrix: \(at(2, 2)) \(at(3, 2)) \(at(2, 3)) \(at(3, 3))")
    // RAWs from elsewhere (a card, another program's tethered captures), imported: a new copy roll,
    // each read from the sensor as the camera's are, numbered in name order; RAWs and other
    // pictures together are refused.
    let importLib = folder.appendingPathComponent("camera-import", isDirectory: true)
    try? FileManager.default.removeItem(at: importLib)
    let card = importLib.appendingPathComponent("card", isDirectory: true)
    try FileManager.default.createDirectory(at: card, withIntermediateDirectories: true)
    let rawNames = ["Pro-Capture One 8064.ARW", "Pro-Capture One 8063.ARW"]
    for name in rawNames { try arw(orientation: 1).write(to: card.appendingPathComponent(name)) }
    let snapshot = card.appendingPathComponent("print.jpg")
    try jpeg(picture(24, 16), snapshot)
    let importing = AppModel(libraryURL: importLib.appendingPathComponent("library", isDirectory: true))
    importing.importURLs([card.appendingPathComponent(rawNames[0]), snapshot])
    let mixedRefused = importing.errorText?.contains("分开导入") == true && importing.frames.isEmpty && importing.sessionURL == nil
    importing.errorText = nil
    importing.importURLs(rawNames.map { card.appendingPathComponent($0) })
    for _ in 0..<120 where importing.frames.count < 2 { settle(0.05) }
    let captured = importing.sessionURL.map { $0.appendingPathComponent("Captures") }
    let firstFrom = importing.frames.first?.sourcePath.map { URL(fileURLWithPath: $0) }
    try check(mixedRefused && importing.errorText == nil && importing.rollSource == .camera && importing.copyStandRoll
      && importing.frames.map(\.name) == ["01", "02"]
      && importing.frames.allSatisfy { $0.sensorRead == true && $0.format == "翻拍" && $0.adjustments.inputGamma == 1 }
      && firstFrom?.deletingLastPathComponent().lastPathComponent == "Decoded" && firstFrom?.lastPathComponent == "Pro-Capture One 8063.tif"
      && rawNames.allSatisfy { name in captured.map { FileManager.default.fileExists(atPath: $0.appendingPathComponent(name).path) } ?? false }
      && FileManager.default.fileExists(atPath: card.appendingPathComponent(rawNames[0]).path),
      "imported RAWs make a copy roll read from the sensor, in name order, the originals copied into Captures and left where they were; mixed with other pictures they are refused: \(importing.frames.map(\.name)) \(firstFrom?.lastPathComponent ?? "-") \(importing.errorText ?? "")")
    // Fine grey detail, a zone plate, stays grey: little false colour where the rings are close.
    func plate(_ n: Int) -> Data {
      var d = Data()
      func u16(_ v: Int) { d.append(UInt8(v & 0xFF)); d.append(UInt8(v >> 8 & 0xFF)) }
      func u32(_ v: Int) { u16(v & 0xFFFF); u16(v >> 16) }
      func entry(_ tag: Int, _ type: Int, _ count: Int, _ value: Int) { u16(tag); u16(type); u32(count); u32(value) }
      let sub = 38, black = 176, strip = 184
      d.append(contentsOf: Array("II".utf8)); u16(42); u32(8)
      u16(2); entry(0x112, 3, 1, 1); entry(0x14A, 4, 1, sub); u32(0)
      u16(11)
      entry(0x100, 3, 1, n); entry(0x101, 3, 1, n); entry(0x102, 3, 1, 14); entry(0x103, 3, 1, 1)
      entry(0x106, 3, 1, 32803); entry(0x111, 4, 1, strip); entry(0x117, 4, 1, n * n * 2)
      entry(0x828D, 3, 2, 2 | 2 << 16); entry(0x828E, 1, 4, 0 | 1 << 8 | 1 << 16 | 2 << 24)
      entry(0x7310, 3, 4, black); entry(0xC61D, 3, 1, 16383); u32(0)
      for _ in 0..<4 { u16(512) }
      for y in 0..<n { for x in 0..<n {
        let dx = Double(x - n / 2), dy = Double(y - n / 2)
        u16(512 + Int((0.5 + 0.4 * cos(.pi * (dx * dx + dy * dy) / Double(n) / 1.2)) * 15871))
      } }
      return d
    }
    try plate(512).write(to: arwURL)
    let rings = try SensorRaw.nativeRGB(arwURL).flatMap { $0.dataProvider?.data as Data? }
    var colourError = 0.0, sites = 0.0
    if let rings {
      for y in 8..<504 { for x in 8..<504 {
        let v = (0..<3).map { c -> Double in let i = 2 * (3 * (y * 512 + x) + c); return Double(Int(rings[i]) | Int(rings[i + 1]) << 8) / 65535 }
        colourError += (pow(v[0] - v[1], 2) + pow(v[2] - v[1], 2)) / 2
        sites += 1
      } }
    }
    let colourPSNR = sites > 0 ? 10 * log10(1 / (colourError / sites)) : 0
    try check(colourPSNR > 20,
      String(format: "fine grey detail from the sensor stays grey: colour error %.1f dB on a zone plate (Malvar–He–Cutler, used before, 17.5 dB)", colourPSNR))
    try arw(orientation: 6).write(to: arwURL)
    let turned = try SensorRaw.nativeRGB(arwURL)
    try arw(orientation: 1, compression: 32767).write(to: arwURL)
    try check(turned?.width == 6 && turned?.height == 8 && (try SensorRaw.nativeRGB(arwURL)) == nil,
      "turned as the camera was held; a compressed ARW is left to the system's RAW engine")
    // The last picture's histogram from the sensor's own values: how near full each channel came
    // (red 1000, green 2000 and 2002, blue 4000 above black, of 15871 to white), and what it clipped.
    var bright = arw(orientation: 1)
    bright.replaceSubrange(184..<186, with: [0xFF, 0x3F])  // the first red photosite at white
    try bright.write(to: arwURL)
    let span = 16383.0 - 512
    let counted = Histogram.sensor(arwURL)
    try check(counted.map { $0.linear && abs($0.top.g - 2002 / span) < 2.0 / 1024 && abs($0.top.b - 4000 / span) < 2.0 / 1024
      && $0.clipped.r == 0.25 && $0.clipped.g == 0 && $0.clipped.b == 0 && $0.counts[0].reduce(0, +) == 4 } == true,
      "a RAW's histogram is the sensor's own: green reaches \(counted.map { String(format: "%.3f", $0.top.g) } ?? "-") of full, the red site at white counts as clipped")
    let half = CGContext(data: nil, width: 40, height: 20, bitsPerComponent: 8, bytesPerRow: 0, space: ImagePipeline.shared.outputSpace,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    half.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
    half.fill(CGRect(x: 0, y: 0, width: 20, height: 20))
    half.setFillColor(red: 0.5, green: 0.5, blue: 0.5, alpha: 1)
    half.fill(CGRect(x: 20, y: 0, width: 20, height: 20))
    let shown = Histogram.picture(half.makeImage()!)
    try check(abs(shown.clipped.r - 0.5) < 0.01 && shown.clipped.g == 0 && abs(shown.top.g - 0.5) < 0.01 && !shown.linear,
      "a picture's histogram: half of it at full red counts half the red as clipped, grey sits at the middle")

    // The copy light's crosstalk: undone exactly, and a reading moved between the ways of reading.
    let mix = Crosstalk.measured, undo = mix.inverse
    // In steps the type checker of Swift 6.0 (the Command Line Tools) gets through in time.
    let product: [Double] = (0..<9).map { (i: Int) -> Double in
      (0..<3).map { (k: Int) -> Double in mix.m[3 * (i / 3) + k] * undo[3 * k + i % 3] }.reduce(0, +)
    }
    let identity = product.enumerated().allSatisfy { abs($0.element - ($0.offset % 4 == 0 ? 1.0 : 0.0)) < 1e-9 }
    let reading = RGB(r: 0.3, g: 0.5, b: 0.2)
    func close(_ a: RGB, _ b: RGB, _ e: Double = 1e-9) -> Bool { zip(a.values, b.values).allSatisfy { abs($0 - $1) < e } }
    let undone = close(mix.unmixed(mix.mixed(reading)), reading)
    let movedIn = Crosstalk.moved(reading, from: nil, to: mix) == mix.unmixed(reading)
    let movedBack = close(Crosstalk.moved(mix.unmixed(reading), from: mix, to: nil), reading)
    let stays = Crosstalk.moved(reading, from: mix, to: mix) == reading
    try check(identity && undone && movedIn && movedBack && stays,
      "the copy light's crosstalk is undone exactly, and a reading moves from one way of reading the picture to the other and back")
    // A picture read from the sensor is told from one the system's RAW engine decoded, in old projects too.
    try arw(orientation: 1).write(to: arwURL)
    let mixRoot = folder.appendingPathComponent("crosstalk", isDirectory: true)
    try? FileManager.default.removeItem(at: mixRoot)
    let decodedDir = mixRoot.appendingPathComponent("Decoded", isDirectory: true)
    try FileManager.default.createDirectory(at: decodedDir, withIntermediateDirectories: true)
    let sensorTIFF = decodedDir.appendingPathComponent("native.tif")
    let fromSensor = try AppModel.linearTIFF(fromRAW: arwURL, to: sensorTIFF)
    let engine = CGContext(data: nil, width: 8, height: 6, bitsPerComponent: 16, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.linearSRGB)!,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)!
    engine.setFillColor(red: 0.2, green: 0.3, blue: 0.4, alpha: 1)
    engine.fill(CGRect(x: 0, y: 0, width: 8, height: 6))
    let engineTIFF = decodedDir.appendingPathComponent("engine.tif")
    try pipe.saveTIFF(engine.makeImage()!, to: engineTIFF, dpi: 300)
    let elsewhere = mixRoot.appendingPathComponent("native.tif")
    try FileManager.default.copyItem(at: sensorTIFF, to: elsewhere)
    try check(fromSensor && AppModel.readFromSensor(sensorTIFF.path) && !AppModel.readFromSensor(engineTIFF.path) && !AppModel.readFromSensor(elsewhere.path),
      "a RAW read from the sensor says so, and its TIFF in a roll's Decoded folder is told from the RAW engine's, which has alpha")
    // It comes into the roll with the crosstalk taken out of its linear readings, before anything is
    // measured on it; turned off for the roll, it reads as the sensor did, a base picked moving with it.
    let mixSuite = "EpsonScanPlus.tests.\(UUID().uuidString)"
    let mixDefaults = UserDefaults(suiteName: mixSuite)!
    defer { mixDefaults.removePersistentDomain(forName: mixSuite) }
    let unmixing = AppModel(libraryURL: mixRoot.appendingPathComponent("library"), preferences: Preferences(defaults: mixDefaults))
    let edits = UndoManager()
    edits.groupsByEvent = false
    unmixing.undoManager = edits
    unmixing.addCapturedFrame(sensorTIFF, original: arwURL, linear: true, sensor: true)
    func read(_ f: FilmFrame) throws -> RGB { pipe.samples(try unmixing.source(for: f, full: true), maxDimension: 8).pixel(3, 3) }
    let asRead = pipe.samples(try pipe.loadDecoded(sensorTIFF), maxDimension: 8).pixel(3, 3)
    let unmixedRead = try read(unmixing.frames[0])
    try check(unmixing.preferences.removeCrosstalk && unmixing.frames[0].sensorRead == true && unmixing.frames[0].crosstalk == mix
      && unmixing.hasSensorPictures && unmixing.crosstalkRemoved && close(unmixedRead, mix.unmixed(asRead), 1e-3),
      "a picture read from the sensor comes into the roll with the copy light's crosstalk taken out of its linear readings: \(asRead.values) reads \(unmixedRead.values)")
    var reset = unmixing.frames[0].adjustments
    reset.saturation = 1.4
    unmixing.resetAdjustments()
    try check(unmixing.frames[0].adjustments.colourNoise == 1 && reset.colourNoise == 1 && unmixing.frames[0].adjustments.softEndsOn,
      "a copy shot comes in with its colour noise smoothed and the ends run out softly, and keeps the smoothing through a reset")
    let picked = RGB(r: 0.4, g: 0.3, b: 0.2)
    unmixing.change("取片基") { $0.base = picked }
    unmixing.removeCrosstalk(false)
    let plain = unmixing.frames[0]
    try check(plain.crosstalk == nil && !unmixing.crosstalkRemoved && !unmixing.preferences.removeCrosstalk
      && close(plain.adjustments.base ?? .zero, mix.mixed(picked), 1e-9) && close(try read(plain), asRead, 1e-3),
      "turned off for the roll, its pictures read as the sensor read them, and the base picked moves with them")
    edits.undo()
    try check(unmixing.frames[0].crosstalk == mix && close(unmixing.frames[0].adjustments.base ?? .zero, picked, 1e-9),
      "undo takes the crosstalk out again, the base as it was picked")
    unmixing.removeCrosstalk(false)
    unmixing.addCapturedFrame(sensorTIFF, original: arwURL, linear: true, sensor: true)
    try check(unmixing.frames.count == 2 && unmixing.frames[1].crosstalk == nil && unmixing.frames[1].sensorRead == true,
      "the roll's next picture is read as the roll's others are")

    // The bundled process starts the SDK, its libraries found where the app keeps them.
    let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/EpsonCameraHelper")
    if FileManager.default.isExecutableFile(atPath: helper.path) {
      let p = Process(), out = Pipe()
      p.executableURL = helper
      p.arguments = ["--probe"]
      p.standardOutput = out
      p.standardError = out
      try p.run()
      p.waitUntilExit()
      let text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
      try check(p.terminationStatus == 0 && text.contains("\"ready\""),
        "the bundled camera process starts Sony's SDK from the app's Frameworks: \(text.trimmingCharacters(in: .whitespacesAndNewlines))")
    } else {
      print("PASS: built without Sony's SDK, so the camera panel says so (no camera process to start)")
    }

    // The live view's keys (`CameraKeys`), answered in the stage's window: space focuses, Return
    // takes the picture; not while a field takes typing, nor in another window.
    do {
      let keysWindow = NSWindow(contentRect: NSRect(x: -9000, y: -9000, width: 300, height: 120), styleMask: [.borderless], backing: .buffered, defer: false)
      let otherWindow = NSWindow(contentRect: NSRect(x: -9000, y: -9000, width: 100, height: 100), styleMask: [.borderless], backing: .buffered, defer: false)
      let catcher = CameraKeyCatcher.Catcher(frame: NSRect(x: 0, y: 0, width: 300, height: 120))
      let field = NSTextField(frame: NSRect(x: 10, y: 10, width: 200, height: 24))
      keysWindow.contentView?.addSubview(catcher)
      keysWindow.contentView?.addSubview(field)
      defer { catcher.removeFromSuperview() }
      var pressed = [CameraKeys.Press]()
      var takes = true
      catcher.press = { pressed.append($0); return takes }
      /// Whether the key was taken.
      func key(_ code: UInt16, _ flags: NSEvent.ModifierFlags = [], held: Bool = false, in window: NSWindow? = nil) -> Bool {
        let text = code == 49 ? " " : "\r"
        let event = NSEvent.keyEvent(
          with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
          windowNumber: (window ?? keysWindow).windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text,
          isARepeat: held, keyCode: code)!
        return catcher.handle(event) == nil  // Own test view only; never post an OS event.
      }
      let plain = key(49) && key(36) && key(76)
      try check(plain && pressed == [.focus, .shoot, .shoot],
        "on the live view space is AF and Return (or the keypad's enter) the shutter: \(pressed)")
      pressed = []
      let held = key(49, held: true) && key(36, held: true)
      let modified = key(49, .command) || key(36, .shift) || key(36, .option) || key(49, .control)
      try check(held && !modified && pressed.isEmpty, "a key held down goes once, and with ⌘, ⇧, ⌥ or ⌃ the keys are not the camera's")
      takes = false
      let refused = key(36)
      takes = true
      try check(!refused && pressed == [.shoot], "a key the camera does not take now (not connected, a picture on its way) goes on as usual")
      pressed = []
      keysWindow.makeFirstResponder(field)
      let typing = key(49) || key(36)
      keysWindow.makeFirstResponder(nil)
      let elsewhere = key(49, in: otherWindow)
      let after = key(49)
      try check(!typing && !elsewhere && after && pressed == [.focus],
        "not while a field takes typing (a roll's name, its notes), nor in another window: \(pressed)")
    }
  }
}
