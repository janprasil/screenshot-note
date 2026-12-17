import Foundation
import ScreenshotNoteLink

/// The iPhone link exists only in builds with the `ScreenshotNoteLinkEnabled` flag (on by default, `SCREENSHOT_NOTE_LINK=0` turns it off).
enum LinkFeature {
  static func isEnabled(info: [String: Any]?) -> Bool {
    info?["ScreenshotNoteLinkEnabled"] as? Bool == true
  }
  static let enabled = isEnabled(info: Bundle.main.infoDictionary)
}

extension Notification.Name {
  /// The list of paired iPhones changed.
  static let linkDevicesChanged = Notification.Name("ScreenshotNoteLinkDevicesChanged")
}

/// Why pairing ended without the devices being paired.
/// `saveFailed`: the Keychain did not save the key, the iPhone is not paired.
enum LinkPairingEnd: Equatable { case expired, declined, interrupted, unavailable, saveFailed }

enum LinkPairingState: Equatable {
  case idle
  /// QR code with the invite.
  case invite(PairingInvite)
  /// The iPhone waits for the code to be confirmed.
  case confirm(LinkPairingRequest)
  /// Confirmed, waiting for completion.
  case confirming(LinkPairingRequest)
  case paired(name: String)
  case ended(LinkPairingEnd)
}

/// Pairing for the window: `LinkHost` handling turned into state. Runs on the main thread.
final class LinkPairingSession {
  let host: LinkHost
  private(set) var state: LinkPairingState = .idle { didSet { if state != oldValue { onChange?() } } }
  private(set) var localNetworkDenied = false { didSet { if localNetworkDenied != oldValue { onChange?() } } }
  var onChange: (() -> Void)?
  private var active = false
  /// Each opening of the window has its own generation; callbacks of older ones are dropped.
  private var generation = 0
  /// The invite the shown request belongs to.
  private var invite: PairingInvite?

  init(host: LinkHost) { self.host = host }

  /// Attaches the handlers and shows a new invite.
  func start() {
    if !active {
      active = true
      generation += 1
      let g = generation
      func current(_ work: @escaping (LinkPairingSession) -> Void) {
        DispatchQueue.main.async { [weak self] in if let self, self.generation == g { work(self) } }
      }
      host.observePairing(
        request: { r in current { $0.received(r) } },
        // A failed confirmation removes the device again; the count in settings must refresh even after the window closes.
        ended: { e in
          Self.devicesChanged()
          current { $0.pairingEnded(e) }
        },
        // The device list changes even after the window closes; the notification ignores the generation.
        paired: { d in
          Self.devicesChanged()
          current { $0.paired(d) }
        },
        localNetwork: { denied in current { $0.localNetwork(denied: denied) } },
        failed: { current { $0.listenerFailed() } })
      localNetworkDenied = host.localNetworkDenied
    }
    newInvite()
  }

  func newInvite() {
    guard active else { return }
    let fresh = host.openPairing()
    invite = fresh
    state = .invite(fresh)
  }

  /// Approves the request shown now.
  func confirm() {
    guard active, case .confirm(let r) = state else { return }
    if host.confirmPairing(r) { state = .confirming(r) } else { end(endReason()) }
  }

  func decline() {
    guard active, case .confirm(let r) = state else { return }
    // The shown request may have ended meanwhile; declining cannot hit another iPhone.
    end(host.declinePairing(r) ? .declined : endReason())
  }

  /// The window closed: the invite ends, the handlers detach. A pairing already confirmed finishes.
  func close() {
    guard active else { return }
    active = false
    generation += 1
    // On the main queue: the observer reads the host, and the host queue must not wait for the main thread.
    host.observePairing(
      request: nil, ended: { _ in Self.devicesChanged() }, paired: { _ in Self.devicesChanged() }, localNetwork: nil)
    host.closePairing()
    invite = nil
    state = .idle
  }

  /// Checks the invite's validity; called by the window timer.
  func tick(now: Date = Date()) {
    guard active, case .invite(let i) = state, i.isExpired(at: now) else { return }
    end(.expired)
  }

  func received(_ r: LinkPairingRequest) {
    guard active else { return }
    // The window does not show the request; the iPhone must not wait for a confirmation that never comes.
    // A request for a replaced QR code does not overwrite the window.
    guard case .invite(let shown) = state, r.inviteID == shown.inviteID else {
      host.declinePairing(r)
      return
    }
    state = .confirm(r)
  }

  /// The end of another request (e.g. from an earlier window) does not end the shown pairing.
  func pairingEnded(_ ended: LinkPairingEnded) {
    guard active else { return }
    switch state {
    case .confirm(let r), .confirming(let r):
      if r.phoneID == ended.phoneID && r.inviteID == ended.inviteID { end(endReason()) }
    default: break
    }
  }

  func paired(_ device: LinkDevice) {
    guard active else { return }
    switch state {
    case .confirming(let r) where r.phoneID == device.id: state = .paired(name: device.name)
    default: break
    }
  }

  /// A QR code without a running listener is useless; the window offers a new attempt.
  func listenerFailed() {
    // A failure of an older attempt does not count if a new listener was created meanwhile.
    guard active, case .invite = state, host.listenerFailed else { return }
    end(.unavailable)
  }

  /// On the main queue: the observer reads the host, and the host queue must not wait for the main thread.
  static func devicesChanged() {
    DispatchQueue.main.async { NotificationCenter.default.post(name: .linkDevicesChanged, object: nil) }
  }

  func localNetwork(denied: Bool) {
    guard active else { return }
    localNetworkDenied = denied
  }

  /// Fixed state for the design export; does nothing with the host.
  func preview(_ state: LinkPairingState, localNetworkDenied: Bool) {
    self.state = state
    self.localNetworkDenied = localNetworkDenied
  }

  /// Failed end: the old invite stops being valid, the next attempt needs a new code.
  private func end(_ reason: LinkPairingEnd) {
    host.closePairing()
    state = .ended(reason)
  }

  private func endReason() -> LinkPairingEnd {
    if host.pairingSaveFailed { return .saveFailed }
    return invite.map { $0.isExpired() } == true ? .expired : .interrupted
  }
}
