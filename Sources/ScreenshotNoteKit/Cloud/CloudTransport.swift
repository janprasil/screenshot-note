import AppKit
import CryptoKit
import ImageIO
import Security

struct CloudFailure: LocalizedError {
  let message: String
  let status: Int
  let retryAfter: TimeInterval
  /// Kód chyby z obálky API (katalog webu, `CloudErrorCode.swift`); neznámý kód je `.unknown`.
  var code: CloudErrorCode? = nil
  /// Chyba, kterou zjistil Mac sám (bez odpovědi API).
  var local: LocalReason? = nil
  enum LocalReason { case invalidResponse, folderStopped }
  /// Odpověď serveru nešla přečíst (tělo, tvar, limit); opakování nepomůže.
  var invalidResponse: Bool { local == .invalidResponse }
  /// Je některý z kódů API.
  func has(_ codes: CloudErrorCode...) -> Bool { code.map(codes.contains) ?? false }
  // Strojový důvod chyby, např. "retention" u smazání po konci předplatného.
  var reason: String? = nil
  // Odpověď nesla `reason` jiného typu než řetězec (null, číslo); `reason` je pak nil.
  var malformedReason = false
  // Objekt `error` z odpovědi (např. aktuální stav u konfliktu).
  var details: Data? = nil
  // Chyba tarifu týmové složky; řeší ji tým, ne osobní tarif.
  var team = false
  init(
    _ message: String, status: Int = 0, retryAfter: TimeInterval = 0, code: CloudErrorCode? = nil,
    reason: String? = nil, malformedReason: Bool = false, details: Data? = nil
  ) {
    self.message = message
    self.status = status
    self.retryAfter = retryAfter
    self.code = code
    self.reason = reason
    self.malformedReason = malformedReason
    self.details = details
  }
  var errorDescription: String? { message }
  /// Kopie chyby s jiným textem pro uživatele; status, kód, Retry-After, důvod, detaily i příznak týmu zůstávají.
  func withMessage(_ message: String, retryAfter delay: TimeInterval? = nil) -> Self {
    var copy = Self(
      message, status: status, retryAfter: delay ?? retryAfter, code: code, reason: reason,
      malformedReason: malformedReason, details: details)
    copy.team = team
    copy.local = local
    return copy
  }
  // Kvóta účtu (tarif nebo plné úložiště); 413 resource_limit je jen příliš velký požadavek.
  var isQuota: Bool { status == 402 || code == .billingStorageLimit }
  static var keychain: Self { Self(L("Přístup do Keychain se nezdařil. Připojení nebylo změněno.")) }
  static var invalid: Self {
    var failure = Self(L("Server vrátil neplatnou odpověď. Lokální data zůstávají zachovaná."))
    failure.local = .invalidResponse
    return failure
  }
  /// Viditelný obsah, ale role na akci nestačí; neopakovat.
  var isRoleForbidden: Bool { code == .roleForbidden }
  /// Zařízení bez přístupu (odebrané na webu, nebo bez práva); jistotu dá párovací endpoint.
  var isDeviceForbidden: Bool { code == .deviceForbidden }
  /// Důvod 404 z obálky API (`not_found`) u kteréhokoli endpointu; 404 bez obálky (proxy, výchozí stránka Next) nebo s jiným kódem je nil.
  var notFoundReason: NotFoundReason? {
    guard status == 404, code == .notFound else { return nil }
    switch reason {
    case nil: return malformedReason ? .unknown(nil) : .deleted
    case "retention": return .retention
    case "blocked": return .blocked
    case let other?: return .unknown(other)
    }
  }
  /// 404, kterou ověřeně poslalo API (obálka `not_found` se známým důvodem nebo bez něj): objekt na serveru není.
  /// Holá 404 (proxy, výchozí stránka Next při nasazení) a neznámý důvod jsou přechodné, zkusí se znovu.
  var isConfirmedNotFound: Bool {
    switch notFoundReason {
    case .deleted?, .retention?, .blocked?: return true
    case .unknown?, nil: return false
    }
  }
}

/// Důvod 404 podle `error.reason` z API. Počítá se pro každou 404 s kódem `not_found`, ale `.deleted`
/// (smazání místní kopie) má význam jen u `GET /api/v1/sessions/{id}`; jinde 404 bez důvodu nic o relaci neříká.
enum NotFoundReason: Equatable {
  /// Smazání po konci předplatného.
  case retention
  /// Blokace obsahu.
  case blocked
  /// Bez důvodu: u detailu relace je relace smazaná natrvalo (nebo cizí).
  case deleted
  /// Důvod, který tato verze nezná (nil = důvod nebyl řetězec); nic se nemaže ani nepřesouvá.
  case unknown(String?)
}

final class CloudTransport: NSObject, URLSessionTaskDelegate {
  static let shared = CloudTransport()
  // Seznam a detail relací: relace nese až 30 popisků po 1 MB; pod imageLimit, jinak je požadavek neplatný.
  static let jsonLimit = 50_331_648
  static let imageLimit = 52_428_800
  private static func configuration(resource: TimeInterval) -> URLSessionConfiguration {
    let config = URLSessionConfiguration.ephemeral
    config.httpCookieStorage = nil
    config.httpShouldSetCookies = false
    config.urlCache = nil
    config.requestCachePolicy = .reloadIgnoringLocalCacheData
    config.timeoutIntervalForResource = resource
    return config
  }
  lazy var session: URLSession = URLSession(
    configuration: Self.configuration(resource: 75), delegate: self, delegateQueue: nil)
  // Obrázky mají vlastní session s dlouhým celkovým limitem; nečinnost hlídá timeout požadavku.
  lazy var transferSession: URLSession = URLSession(
    configuration: Self.configuration(resource: 14400), delegate: self, delegateQueue: nil)
  func urlSession(
    _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
  ) { completionHandler(nil) }
  /// Text chyby API pro uživatele. Výčet kódů je úplný (bez `default`): nový kód z katalogu webu se tu musí zařadit.
  static func message(_ code: CloudErrorCode?, status: Int) -> String {
    guard let code else { return message(status: status) }
    switch code {
    case .roleForbidden: return L("Na tuto akci nemáš v týmu oprávnění.")
    case .billingStorageLimit:
      return L(
        "V cloudu už pro tuto relaci nezbývá místo. Poznámka zůstává uložená lokálně; uvolni místo nebo zvyš tarif na webu."
      )
    case .dailyLimit:
      return L(
        "Byl překročen denní limit nahrávání do cloudu. Poznámky zůstávají na Macu a synchronizují se další den.")
    case .tagLimit: return L("Relace už má nejvíc štítků, kolik cloud dovolí. Odeber nějaký štítek a změnu zopakuj.")
    // Ostatní kódy mají obecný text podle statusu; konkrétní obrazovky (složky, podsložky, AI, sdílení) si ho přepisují.
    case .invalidParameters, .invalidSubfolderName, .invalidLabel, .templateActive, .folderRequired, .imageMismatch,
      .unauthorized, .planRequired, .billingUploadDenied, .deviceForbidden, .notFound, .timeout,
      .accountDeleting, .aiDisabled, .aiNoticeOutdated, .billingUsageUnknown, .busy, .commentLimit, .copyRunning,
      .folderConflict,
      .folderCopyLimit, .folderLimit, .folderNameTaken, .folderNotFound, .folderTrashed, .groupConflict, .imageLimit,
      .jobConflict,
      .linkExists, .locationConflict, .pairingClosed, .parentNotFound, .sessionChanged, .sessionTrashed,
      .shareLinkLimit,
      .subfolderConflict, .subfolderDepthLimit, .subfolderLimit, .subfolderNameTaken, .subfolderNotEmpty,
      .subfolderNotFound,
      .templatesConflict, .titleMismatch, .unsupported, .uploadIncomplete, .uploadOrder, .uploadExpired,
      .resourceLimit, .imageTooLarge, .invalidImage, .imageTooSmall, .rateLimited, .downloadLimit,
      .serviceUnavailable, .foldersUnavailable, .aiTitleUnavailable, .defaultTitleUnavailable, .folderCopyUnavailable,
      .unknown:
      return message(status: status)
    }
  }
  private static func message(status: Int) -> String {
    switch status {
    case 401, 403: return L("Zařízení nemá přístup. Zkontroluj připojení na webu nebo jej spáruj znovu.")
    case 402: return L("Nahrávání do cloudu vyžaduje aktivní tarif nebo trial. Poznámka zůstává uložená lokálně.")
    case 413:
      return L(
        "Požadavek je pro cloud příliš velký (překračuje limit serveru). Opakování nepomůže; poznámka zůstává uložená lokálně."
      )
    case 415: return L("Server nepřijal obrázek. Lokální relace zůstává ve frontě.")
    case 429: return L("Příliš mnoho požadavků. Další pokus počká na povolený interval.")
    case 503: return L("Cloud je teď nedostupný. Poznámky počkají na Macu a nahrají se později.")
    case 409, 410: return L("Přenos zatím nelze dokončit. Zkus jej později znovu; lokální data zůstávají zachovaná.")
    default: return LF("Cloud vrátil chybu HTTP %ld.", status)
    }
  }
  func request(
    _ endpoint: CloudEndpoint, _ path: String, method: String = "GET", token: String? = nil,
    body: Data? = nil, file: URL? = nil, limit: Int = 524288, headers: [String: String] = [:]
  ) async throws -> Data {
    guard path.hasPrefix("/api/v1/"), !path.contains("#"), !path.contains(".."), (1...Self.imageLimit).contains(limit)
    else { throw CloudFailure.invalid }
    // Velké texty (manifest, úprava, detail relace) jdou přes session s dlouhým limitem jako obrázky.
    let bulk =
      file != nil || limit >= Self.imageLimit || (body?.count ?? 0) > 1_000_000
      || (limit >= Self.jsonLimit && method == "GET"
        && path.range(of: "^/api/v1/sessions/[0-9a-fA-F-]{36}$", options: .regularExpression) != nil)
    var req = URLRequest(url: endpoint.path(path))
    req.httpMethod = method
    req.timeoutInterval = bulk ? 70 : limit > 524288 ? 30 : 15
    if let token {
      guard CloudConnection.validToken(token) else { throw CloudFailure.invalid }
      req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
    }
    if let file {
      req.httpBodyStream = InputStream(url: file)
      let bytes = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
      req.setValue(String(bytes), forHTTPHeaderField: "Content-Length")
      req.setValue("image/png", forHTTPHeaderField: "Content-Type")
    } else if let body {
      req.httpBody = body
      req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    }
    // Přílohy kontextu přepíšou typ obsahu a přidají délku a hash.
    for (name, value) in headers { req.setValue(value, forHTTPHeaderField: name) }
    let (stream, response) = try await (bulk ? transferSession : session).bytes(for: req)
    guard let http = response as? HTTPURLResponse else { throw CloudFailure.invalid }
    var data = Data()
    for try await byte in stream {
      if data.count >= limit { throw CloudFailure.invalid }
      data.append(byte)
    }
    guard (200..<300).contains(http.statusCode) else {
      let retry = min(3600, max(0, Double(http.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 0))
      let error = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any]).flatMap {
        $0["error"] as? [String: Any]
      }
      let code = (error?["code"] as? String).map(CloudErrorCode.init)
      let message = Self.message(code, status: http.statusCode)
      // Přítomný důvod jiného typu (null, číslo) není „bez důvodu“; z 404 pak nevznikne smazání.
      let reason = error?["reason"]
      throw CloudFailure(
        message, status: http.statusCode, retryAfter: max(retry, code == .uploadIncomplete ? 90 : 0), code: code,
        reason: reason as? String, malformedReason: reason != nil && !(reason is String),
        details: error.flatMap { try? JSONSerialization.data(withJSONObject: $0) })
    }
    return data
  }
}
