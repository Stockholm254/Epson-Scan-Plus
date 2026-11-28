import Combine
import SwiftUI
import Foundation
import QuartzCore

/// What the window observes in place of the model: the model's changes passed on as they come,
/// except while a slider is dragged (`AppModel.adjustingContinuously`), when the window is updated
/// at most every 0.1 s, and once more after the last step.
///
/// Each update of the window works out and lays out all of it again, some 40 ms on a copy roll.
/// A slider sends 60 steps a second, so the window fell behind the hand and the knob stuck. The
/// picture follows every step all the same: it reaches the canvas without the window's update.
/// The views that observe the model themselves (the strip's marks, the camera's panel and the
/// like) still update with every change.
final class WindowGate: ObservableObject {
  let objectWillChange = ObservableObjectPublisher()
  /// Twice a second, as the histograms beside the picture are shown while it moves (`catchUp`):
  /// each update is some 45–60 ms on a copy roll, and at ten a second the main thread was busy all
  /// the while, the slider's knob catching on it (at four, a hitch a quarter of a second). The
  /// slider's figure follows every step all the same (`LiveFigure`), as the picture does.
  static let interval: CFTimeInterval = 0.5
  private var watching: AnyCancellable?
  private var sentAt: CFTimeInterval = 0
  private var waiting = false
  /// Updates passed on, and held back to go with a later one, for the tests.
  private(set) var sent = 0, held = 0

  init(_ model: AppModel) {
    watching = model.objectWillChange.sink { [weak self, weak model] _ in
      self?.changed(dragging: model?.adjustingContinuously == true)
    }
  }
  /// Held while a curve's point is dragged (`hold`): the editor draws the curve itself
  /// (`CurveState.edits`) and nothing else the window shows changes with it (the histograms behind
  /// the curve are of the picture before it), so the window waits until it is let go. Each of its
  /// twice-a-second updates, some 60–90 ms, stopped the point under the pointer.
  private var holdUntil: CFTimeInterval = 0
  private var heldWhileHolding = false
  private var releaseQueued = false
  /// Holds the window's updates for a moment, renewed by each step of a drag; `release` ends it.
  /// A drag whose end never came lets go of it by itself.
  func hold() {
    holdUntil = CACurrentMediaTime() + Self.holdStep
    queueRelease()
  }
  static let holdStep: CFTimeInterval = 0.4
  /// Holds the window's updates while the canvas plays a motion of its own (a frame sliding in, the
  /// picture turning), then lets them through as one: an update of the window, some 60–70 ms with
  /// ③'s sections open, in the middle of a third of a second's motion cost it every other frame.
  /// What the canvas plays needs nothing from the window; the panels follow once it has played.
  func hold(for seconds: CFTimeInterval) {
    let until = CACurrentMediaTime() + seconds
    guard until > holdUntil else { return }
    holdUntil = until
    holdToken += 1
    let token = holdToken
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds + 0.005) { [weak self] in
      guard let self, self.holdToken == token, !self.holding else { return }
      self.flushHeld()
    }
  }
  private var holdToken = 0
  /// The drag let go: the window updated once with all it held.
  func release() {
    holdUntil = 0
    flushHeld()
  }
  var holding: Bool { CACurrentMediaTime() < holdUntil }
  private func queueRelease() {
    guard !releaseQueued else { return }
    releaseQueued = true
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.holdStep + 0.02) { [weak self] in
      guard let self else { return }
      self.releaseQueued = false
      if self.holding { self.queueRelease() } else { self.flushHeld() }
    }
  }
  private func flushHeld() {
    guard heldWhileHolding else { return }
    heldWhileHolding = false
    send(CACurrentMediaTime())
  }
  /// Held until the screen has been sent what this turn changed (`afterCommit`): a frame's picture
  /// made ahead goes on the canvas first and shows at once, the window's update for the new frame
  /// (some 60–80 ms with ③'s sections open) after it, where the picture waited behind it.
  private var deferring = false
  private var heldWhileDeferring = false
  /// This turn's updates held until Core Animation has committed it, and then until `releaseDeferred`
  /// or `upTo` seconds more, so that what the render measures beside the picture (its histograms,
  /// range, the strip's copy) comes in the same update as the new frame's settings: one update of
  /// the window for the frame, not two (some 40 ms of the main thread each).
  func deferThisTurn(upTo extra: CFTimeInterval = 0) {
    guard !deferring else { return }
    deferring = true
    deferToken += 1
    let token = deferToken
    // Before the run loop waits, after Core Animation's own commit there (ordered 2 000 000).
    let after = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, false, 2_100_000) { [weak self] _, _ in
      guard let self, self.deferToken == token else { return }
      self.committedWhileDeferring = true
      if extra <= 0 || self.releasedEarly { return self.endDeferring() }
      DispatchQueue.main.asyncAfter(deadline: .now() + extra) { [weak self] in
        guard let self, self.deferToken == token else { return }
        self.endDeferring()
      }
    }
    CFRunLoopAddObserver(CFRunLoopGetMain(), after, .commonModes)
  }
  /// What was held for (`deferThisTurn`) is here: the window updated once what this turn changed
  /// (the picture, put on the canvas just before) has gone to the screen.
  func releaseDeferred() {
    guard deferring else { return }
    guard committedWhileDeferring else { releasedEarly = true; return }
    let token = deferToken
    let after = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, false, 2_100_000) { [weak self] _, _ in
      guard let self, self.deferToken == token else { return }
      self.endDeferring()
    }
    CFRunLoopAddObserver(CFRunLoopGetMain(), after, .commonModes)
    CFRunLoopWakeUp(CFRunLoopGetMain())
  }
  private var deferToken = 0
  private var committedWhileDeferring = false, releasedEarly = false
  private func endDeferring() {
    guard deferring else { return }
    deferring = false
    committedWhileDeferring = false
    releasedEarly = false
    deferToken += 1
    guard heldWhileDeferring else { return }
    heldWhileDeferring = false
    // A motion begun meanwhile (`hold(for:)`) keeps it until the motion has played.
    if holding {
      heldWhileHolding = true
      return
    }
    send(CACurrentMediaTime())
    // Updated in the run loop's next turn, not after it has waited for something else.
    CFRunLoopWakeUp(CFRunLoopGetMain())
  }
  private func changed(dragging: Bool) {
    let now = CACurrentMediaTime()
    if deferring {
      held += 1
      heldWhileDeferring = true
      return
    }
    if now < holdUntil {
      held += 1
      heldWhileHolding = true
      return
    }
    if !dragging && !waiting { return send(now) }
    if !waiting && now - sentAt >= Self.interval { return send(now) }
    held += 1
    guard !waiting else { return }
    // One update for all the steps until then, showing the model as the last of them left it.
    waiting = true
    DispatchQueue.main.asyncAfter(deadline: .now() + max(0.005, Self.interval - (now - sentAt))) { [weak self] in
      guard let self else { return }
      self.waiting = false
      self.send(CACurrentMediaTime())
    }
  }
  private func send(_ now: CFTimeInterval) {
    sentAt = now
    sent += 1
    objectWillChange.send()
  }
}

/// The model for a view that observes it through its gate, as the window does: `@Gated var m`.
/// For views on screen while a slider is dragged; a sheet or a page of its own can observe the
/// model itself.
@propertyWrapper struct Gated: DynamicProperty {
  let wrappedValue: AppModel
  @ObservedObject private var gate: WindowGate
  init(wrappedValue: AppModel) {
    self.wrappedValue = wrappedValue
    _gate = ObservedObject(wrappedValue: wrappedValue.windowGate)
  }
  /// `$m.key`, a binding to the model's `key`, as with `@ObservedObject`.
  var projectedValue: Bindings { Bindings(model: wrappedValue) }
  @dynamicMemberLookup struct Bindings {
    let model: AppModel
    subscript<T>(dynamicMember key: ReferenceWritableKeyPath<AppModel, T>) -> Binding<T> {
      Binding(get: { model[keyPath: key] }, set: { model[keyPath: key] = $0 })
    }
  }
}
