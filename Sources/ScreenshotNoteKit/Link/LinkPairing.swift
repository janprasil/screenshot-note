import Foundation
import ScreenshotNoteLink

/// Spojení s iPhonem je jen v buildech s flagem `ScreenshotNoteLinkEnabled` (výchozí zapnutý, `SCREENSHOT_NOTE_LINK=0` ho vypne).
enum LinkFeature {
  static func isEnabled(info: [String: Any]?) -> Bool {
    info?["ScreenshotNoteLinkEnabled"] as? Bool == true
  }
  static let enabled = isEnabled(info: Bundle.main.infoDictionary)
}

extension Notification.Name {
  /// Změnil se seznam spárovaných iPhonů.
  static let linkDevicesChanged = Notification.Name("ScreenshotNoteLinkDevicesChanged")
}

/// Proč párování skončilo bez spárování.
/// `saveFailed`: Klíčenka klíč neuložila, iPhone spárovaný není.
enum LinkPairingEnd: Equatable { case expired, declined, interrupted, unavailable, saveFailed }

enum LinkPairingState: Equatable {
  case idle
  /// QR kód s pozvánkou.
  case invite(PairingInvite)
  /// iPhone čeká na potvrzení kódu.
  case confirm(LinkPairingRequest)
  /// Potvrzeno, čeká se na dokončení.
  case confirming(LinkPairingRequest)
  case paired(name: String)
  case ended(LinkPairingEnd)
}

/// Párování pro okno: obsluha `LinkHost` převedená na stav. Běží na hlavním vlákně.
final class LinkPairingSession {
  let host: LinkHost
  private(set) var state: LinkPairingState = .idle { didSet { if state != oldValue { onChange?() } } }
  private(set) var localNetworkDenied = false { didSet { if localNetworkDenied != oldValue { onChange?() } } }
  var onChange: (() -> Void)?
  private var active = false
  /// Každé otevření okna má vlastní generaci; zpětná volání starších se zahodí.
  private var generation = 0
  /// Pozvánka, ke které patří zobrazený požadavek.
  private var invite: PairingInvite?

  init(host: LinkHost) { self.host = host }

  /// Připojí obsluhu a ukáže novou pozvánku.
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
        // Neúspěšné potvrzení vrací zařízení zpět; počet v nastavení se musí obnovit i po zavření okna.
        ended: { e in
          Self.devicesChanged()
          current { $0.pairingEnded(e) }
        },
        // Seznam zařízení se mění i po zavření okna; oznámení jde mimo generaci.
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

  /// Schválí právě zobrazený požadavek.
  func confirm() {
    guard active, case .confirm(let r) = state else { return }
    if host.confirmPairing(r) { state = .confirming(r) } else { end(endReason()) }
  }

  func decline() {
    guard active, case .confirm(let r) = state else { return }
    // Zobrazený požadavek mezitím mohl skončit; jiný iPhone se odmítnutím netrefí.
    end(host.declinePairing(r) ? .declined : endReason())
  }

  /// Okno se zavřelo: pozvánka končí, obsluha se odpojí. Už potvrzené párování doběhne.
  func close() {
    guard active else { return }
    active = false
    generation += 1
    // Na hlavní frontě: pozorovatel čte hosta a fronta hosta nesmí čekat na hlavní vlákno.
    host.observePairing(
      request: nil, ended: { _ in Self.devicesChanged() }, paired: { _ in Self.devicesChanged() }, localNetwork: nil)
    host.closePairing()
    invite = nil
    state = .idle
  }

  /// Kontrola platnosti pozvánky; volá ji časovač okna.
  func tick(now: Date = Date()) {
    guard active, case .invite(let i) = state, i.isExpired(at: now) else { return }
    end(.expired)
  }

  func received(_ r: LinkPairingRequest) {
    guard active else { return }
    // Okno požadavek neukazuje; iPhone nesmí čekat na potvrzení, které nepřijde.
    // Požadavek k nahrazenému QR kódu okno nepřepíše.
    guard case .invite(let shown) = state, r.inviteID == shown.inviteID else {
      host.declinePairing(r)
      return
    }
    state = .confirm(r)
  }

  /// Konec jiného požadavku (třeba z dřívějšího okna) zobrazené párování neukončí.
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

  /// QR bez běžícího listeneru je k ničemu; okno nabídne nový pokus.
  func listenerFailed() {
    // Selhání staršího pokusu se nepočítá, pokud mezitím vznikl nový listener.
    guard active, case .invite = state, host.listenerFailed else { return }
    end(.unavailable)
  }

  /// Na hlavní frontě: pozorovatel čte hosta a fronta hosta nesmí čekat na hlavní vlákno.
  static func devicesChanged() {
    DispatchQueue.main.async { NotificationCenter.default.post(name: .linkDevicesChanged, object: nil) }
  }

  func localNetwork(denied: Bool) {
    guard active else { return }
    localNetworkDenied = denied
  }

  /// Pevný stav pro export designu; s hostem nic nedělá.
  func preview(_ state: LinkPairingState, localNetworkDenied: Bool) {
    self.state = state
    self.localNetworkDenied = localNetworkDenied
  }

  /// Neúspěšný konec: stará pozvánka přestane platit, další pokus potřebuje nový kód.
  private func end(_ reason: LinkPairingEnd) {
    host.closePairing()
    state = .ended(reason)
  }

  private func endReason() -> LinkPairingEnd {
    if host.pairingSaveFailed { return .saveFailed }
    return invite.map { $0.isExpired() } == true ? .expired : .interrupted
  }
}
