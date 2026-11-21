import AppKit
import CoreGraphics

/// What lies under the pointer on the single frame, written at the canvas's lower left, in one place
/// whatever the pointer does (画面 › 光标处数值, I). Over
/// ①'s raw picture and ②'s negative it is the film as read, light for light: each channel a share
/// of the top of the range, before any white balance shown on the screen, so a channel at the top
/// is one past which nothing was measured. Over a positive it is the picture as shown, 0–255 in sRGB.
struct PointerReading: Equatable {
  enum Kind: Equatable { case linear, screen }
  var kind: Kind
  var values: RGB

  /// Each channel as written, all the same width so the figures keep still.
  var parts: [String] {
    values.values.map { v in
      switch kind {
      case .screen: return String(format: "%3d", Int((min(1, max(0, v)) * 255).rounded()))
      case .linear: return String(format: "%5.1f%%", min(100, max(0, v * 100)))
      }
    }
  }
  /// A channel of the film read at the top of the range (`ExposureReading.top`).
  var atTop: Bool { kind == .linear && values.values.contains { $0 >= ExposureReading.top } }
  /// In a line, for its accessibility and the tests.
  var line: String {
    zip(["R", "G", "B"], parts).map { "\($0) \($1)" }.joined(separator: "  ") + (atTop ? "  到顶" : "")
  }
}

/// Reads the film under the pointer from the frame's linear pixels (`AppModel.samplingInput`, what
/// the pickers read), made into floats once for each picture, off the main thread.
final class PointerReader {
  /// As wide as a pick reads them, near enough: a picture of the film, not the screen's.
  static let maxDimension = 1600
  private var made: (input: CGImage, samples: Samples)?
  private var making: CGImage?

  /// The film's reading at `point` of `input` (0–1 from its top left), averaged as a pick averages
  /// it; nil while its floats are being made, and `ready` is called when they are.
  func linear(_ input: CGImage, at point: CGPoint, ready: @escaping () -> Void) -> RGB? {
    if let made, made.input === input { return Self.average(made.samples, at: point) }
    guard making !== input else { return nil }
    making = input
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let samples = ImagePipeline.shared.samples(input, maxDimension: Self.maxDimension)
      DispatchQueue.main.async {
        guard let self, self.making === input else { return }
        self.made = (input, samples)
        self.making = nil
        ready()
      }
    }
    return nil
  }
  /// Its floats let go: off the single view they are not read.
  func clear() { (made, making) = (nil, nil) }

  /// The mean of a few pixels about `point`, as `AppModel.sample` takes a pick's.
  static func average(_ s: Samples, at point: CGPoint) -> RGB {
    let x = Int(point.x * Double(s.width)), y = Int(point.y * Double(s.height))
    let radius = max(1, min(3, Int(Double(min(s.width, s.height)) * 0.006)))
    var sum = [0.0, 0.0, 0.0], n = 0.0
    for dy in -radius...radius {
      for dx in -radius...radius {
        let p = s.pixel(x + dx, y + dy)
        sum[0] += p.r
        sum[1] += p.g
        sum[2] += p.b
        n += 1
      }
    }
    return RGB(sum.map { $0 / n })
  }
}

/// The pointer's reading, drawn at the canvas's lower left over everything on it; it takes no clicks.
final class PointerLabel: NSView {
  var reading: PointerReading? {
    didSet {
      guard reading != oldValue else { return }
      text = reading.map(Self.text)
      setAccessibilityValue(reading?.line)
      needsDisplay = true
    }
  }
  private(set) var text: NSAttributedString?
  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  override func isAccessibilityElement() -> Bool { reading != nil }
  override func accessibilityLabel() -> String? { "光标处数值" }

  static let pad = CGSize(width: 7, height: 3)
  /// The channels' colours on its dark ground, as the histograms draw them.
  static let channels = [
    NSColor(srgbRed: 1, green: 0.42, blue: 0.36, alpha: 1), NSColor(srgbRed: 0.42, green: 0.95, blue: 0.46, alpha: 1),
    NSColor(srgbRed: 0.5, green: 0.66, blue: 1, alpha: 1),
  ]
  var size: CGSize {
    guard let text else { return .zero }
    let s = text.size()
    return CGSize(width: ceil(s.width) + 2 * Self.pad.width, height: ceil(s.height) + 2 * Self.pad.height)
  }
  static func text(_ r: PointerReading) -> NSAttributedString {
    let digits = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
    let letters = NSFont.monospacedSystemFont(ofSize: 11, weight: .bold)
    let out = NSMutableAttributedString()
    for (c, part) in r.parts.enumerated() {
      if c > 0 { out.append(NSAttributedString(string: "  ", attributes: [.font: digits])) }
      out.append(NSAttributedString(string: ["R", "G", "B"][c] + " ", attributes: [.font: letters, .foregroundColor: channels[c]]))
      out.append(NSAttributedString(string: part, attributes: [.font: digits, .foregroundColor: NSColor.white]))
    }
    if r.atTop {
      out.append(NSAttributedString(string: "  到顶", attributes: [
        .font: NSFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: NSColor(srgbRed: 1, green: 0.5, blue: 0.4, alpha: 1),
      ]))
    }
    return out
  }
  override func draw(_ dirtyRect: NSRect) {
    guard let text else { return }
    // Nearly opaque: a mark or a tag of the canvas under it must not show through the figures.
    let plate = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 4, yRadius: 4)
    NSColor(white: 0.08, alpha: 0.92).setFill()
    plate.fill()
    NSColor(white: 1, alpha: 0.14).setStroke()
    plate.lineWidth = 1
    plate.stroke()
    text.draw(at: CGPoint(x: Self.pad.width, y: Self.pad.height))
  }
}

extension FilmCanvasView {
  /// Where the reading is written: the lower left of the room between the bars floating over the
  /// canvas, in line with the bars' left edge, just above the bottom ones.
  static let pointerLabelInset = CGSize(width: LightTable.glassInset + 6, height: 8)
  /// The reading of the pointer: on the single frame shown, while nothing is cropped or scanned;
  /// the positive as shown, else the film as read where a pick would read it. While a button is
  /// held it keeps what it read, to be read again when it comes up.
  func updatePointerLabel() {
    func hide() {
      if !pointerLabel.isHidden { pointerLabel.isHidden = true }
      pointerLabel.reading = nil
    }
    guard let model, model.singleView else {
      pointerReader.clear()
      return hide()
    }
    guard model.preferences.pointerReadout, !model.composing, model.tool != .crop, model.scanner.previewSoFar == nil
    else { return hide() }
    if NSEvent.pressedMouseButtons != 0 { return }
    guard let p = hover, imageRect.contains(p), bounds.contains(p), let frame = model.selected, model.shownFrameID == frame.id
    else { return hide() }
    let reading: PointerReading?
    if model.showsOriginal || model.showsNegative || model.tool == .base {
      guard let input = model.samplingInput else { return hide() }
      let at = ImageGeometry.raw(normal(p), settings: frame.adjustments, aspect: model.shownAspect(frame))
      reading = pointerReader.linear(input, at: at) { [weak self] in self?.updatePointerLabel() }
        .map { PointerReading(kind: .linear, values: $0) }
    } else {
      guard let cg = shown else { return hide() }
      reading = Self.colour(in: cg, at: shownNormal(p), space: ImagePipeline.shared.outputSpace).map { PointerReading(kind: .screen, values: $0) }
    }
    guard let reading else { return hide() }
    pointerLabel.reading = reading
    // In one place whatever the pointer does: the room's lower left (the canvas is flipped).
    let size = pointerLabel.size, inset = Self.pointerLabelInset
    let origin = CGPoint(x: bounds.minX + inset.width, y: max(bounds.minY + inset.height, openRect.maxY - inset.height - size.height))
    let frameNow = CGRect(origin: origin, size: size).integral
    if pointerLabel.frame != frameNow { pointerLabel.frame = frameNow }
    if pointerLabel.isHidden { pointerLabel.isHidden = false }
  }
}
