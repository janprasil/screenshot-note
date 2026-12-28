import AppKit
import CryptoKit
import ImageIO
import Security

struct CloudFailure: LocalizedError {
  let message: String
  let status: Int
  let retryAfter: TimeInterval
  /// Error code from the API envelope (web catalog, `CloudErrorCode.swift`); an unknown code is `.unknown`.
  var code: CloudErrorCode? = nil
  /// Error the Mac found itself (without an API response).
  var local: LocalReason? = nil
  enum LocalReason { case invalidResponse, folderStopped }
  /// The server response could not be read (body, shape, limit); retrying will not help.
  var invalidResponse: Bool { local == .invalidResponse }
  func has(_ codes: CloudErrorCode...) -> Bool { code.map(codes.contains) ?? false }
  // Machine-readable reason, e.g. "retention" for a deletion after the subscription ended.
  var reason: String? = nil
  // The response had a `reason` of a type other than string (null, number); `reason` is then nil.
  var malformedReason = false
  // The `error` object from the response (e.g. the current state on a conflict).
  var details: Data? = nil
  // Plan error of a team folder; the team fixes it, not the personal plan.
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
  /// Copy of the error with another user-facing text; status, code, Retry-After, reason, details and the team flag stay.
  func withMessage(_ message: String, retryAfter delay: TimeInterval? = nil) -> Self {
    var copy = Self(
      message, status: status, retryAfter: delay ?? retryAfter, code: code, reason: reason,
      malformedReason: malformedReason, details: details)
    copy.team = team
    copy.local = local
    return copy
  }
  // Account quota (plan or full storage); 413 resource_limit is only a too-large request.
  var isQuota: Bool { status == 402 || code == .billingStorageLimit }
  static var keychain: Self { Self(L("cloud.transport.keychainAccessFailedConnection")) }
  static var invalid: Self {
    var failure = Self(L("cloud.transport.serverReturnedInvalidResponse"))
    failure.local = .invalidResponse
    return failure
  }
  /// The content is visible but the role is not enough for the action; do not retry.
  var isRoleForbidden: Bool { code == .roleForbidden }
  /// Device without access (removed on the web, or without the permission); the pairing endpoint gives certainty.
  var isDeviceForbidden: Bool { code == .deviceForbidden }
  /// Reason of a 404 from the API envelope (`not_found`) on any endpoint; a 404 without the envelope (proxy, default Next page) or with another code is nil.
  var notFoundReason: NotFoundReason? {
    guard status == 404, code == .notFound else { return nil }
    switch reason {
    case nil: return malformedReason ? .unknown(nil) : .deleted
    case "retention": return .retention
    case "blocked": return .blocked
    case let other?: return .unknown(other)
    }
  }
  /// A 404 the API verifiably sent (`not_found` envelope with a known reason or none): the object is not on the server.
  /// A bare 404 (proxy, default Next page during a deploy) and an unknown reason are transient and get retried.
  var isConfirmedNotFound: Bool {
    switch notFoundReason {
    case .deleted?, .retention?, .blocked?: return true
    case .unknown?, nil: return false
    }
  }
}

/// Reason of a 404 from `error.reason` in the API. Computed for every 404 with code `not_found`, but `.deleted`
/// (deleting the local copy) only means something for `GET /api/v1/sessions/{id}`; elsewhere a 404 without a reason says nothing about the session.
enum NotFoundReason: Equatable {
  /// Deleted after the subscription ended.
  case retention
  /// Content blocked.
  case blocked
  /// No reason: for the session detail the session is deleted permanently (or belongs to someone else).
  case deleted
  /// A reason this version does not know (nil = the reason was not a string); nothing is deleted or moved.
  case unknown(String?)
}

final class CloudTransport: NSObject, URLSessionTaskDelegate {
  static let shared = CloudTransport()
  // Session list and detail: a session carries up to 30 captions of 1 MB; below imageLimit, otherwise the request is invalid.
  static let jsonLimit = 50_331_648
  static let imageLimit = 52_428_800
  /// Attachments: a video up to the limit the web publishes.
  static let attachmentLimit = 4 << 30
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
  // Images have their own session with a long total limit; the request timeout watches for inactivity.
  lazy var transferSession: URLSession = URLSession(
    configuration: Self.configuration(resource: 14400), delegate: self, delegateQueue: nil)
  /// A router or VPN may drop an idle connection without a word; a transfer started on it only ends by its timeout.
  static let idleTransfer: TimeInterval = 20
  private let transferLock = NSLock()
  private var lastTransfer: Date?
  /// The session for a transfer starting now, a new one after a longer pause: `flush` and `reset` keep an HTTP/3
  /// connection open. Transfers still running on the old one finish.
  func transferSession(at now: Date) -> URLSession {
    transferLock.lock()
    defer { transferLock.unlock() }
    if let lastTransfer, now.timeIntervalSince(lastTransfer) > Self.idleTransfer, transferSession !== session {
      let idle = transferSession
      transferSession = URLSession(configuration: idle.configuration, delegate: self, delegateQueue: nil)
      idle.finishTasksAndInvalidate()
    }
    lastTransfer = now
    return transferSession
  }
  private func transferEnded() {
    transferLock.lock()
    lastTransfer = Date()
    transferLock.unlock()
  }
  func urlSession(
    _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
  ) { completionHandler(nil) }
  /// User-facing text for an API error. The code switch is exhaustive (no `default`): a new code from the web catalog must be placed here.
  static func message(_ code: CloudErrorCode?, status: Int) -> String {
    guard let code else { return message(status: status) }
    switch code {
    case .roleForbidden: return L("cloud.transport.teamRoleDoesntAllow")
    case .billingStorageLimit:
      return L(
        "cloud.transport.theresNotEnoughCloud"
      )
    case .dailyLimit:
      return L(
        "cloud.transport.dailyCloudUploadLimit")
    case .tagLimit: return L("cloud.transport.sessionAlreadyManyTags")
    case .invalidVideo: return L("cloud.transport.videoNotAccepted")
    // Other codes get a generic text by status; specific screens (folders, subfolders, AI, sharing) override it.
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
    case 401, 403: return L("cloud.transport.deviceNoAccessCheck")
    case 402: return L("cloud.transport.uploadingCloudRequiresActive")
    case 413:
      return L(
        "cloud.transport.requestTooLargeCloud"
      )
    case 415: return L("cloud.transport.serverDidNotAccept")
    case 429: return L("cloud.transport.tooManyRequestsNext")
    case 503: return L("cloud.transport.cloudUnavailableRightNow")
    case 409, 410: return L("cloud.transport.transferCannotFinishTry")
    default: return LF("cloud.transport.cloudReturnedHttp", status)
    }
  }
  func request(
    _ endpoint: CloudEndpoint, _ path: String, method: String = "GET", token: String? = nil,
    body: Data? = nil, file: URL? = nil, limit: Int = 524288, headers: [String: String] = [:]
  ) async throws -> Data {
    try await response(
      endpoint, path, method: method, token: token, body: body, file: file, limit: limit, headers: headers
    ).0
  }
  /// `timeout`: how long the server may take to answer when it is longer than usual. An attachment is downloaded to a
  /// file and returned mapped, so a long video does not stay in memory.
  func response(
    _ endpoint: CloudEndpoint, _ path: String, method: String = "GET", token: String? = nil,
    body: Data? = nil, file: URL? = nil, limit: Int = 524288, headers: [String: String] = [:],
    timeout: TimeInterval? = nil
  ) async throws -> (Data, HTTPURLResponse) {
    let attachment = method == "GET" && path.contains("/attachments/")
    guard path.hasPrefix("/api/v1/"), !path.contains("#"), !path.contains(".."),
      (1...(attachment ? Self.attachmentLimit + 1 : Self.imageLimit)).contains(limit)
    else { throw CloudFailure.invalid }
    // Large texts (manifest, edit, session detail) go through the long-limit session like images.
    let bulk =
      file != nil || timeout != nil || limit >= Self.imageLimit || (body?.count ?? 0) > 1_000_000
      || (limit >= Self.jsonLimit && method == "GET"
        && path.range(of: "^/api/v1/sessions/[0-9a-fA-F-]{36}$", options: .regularExpression) != nil)
    var req = URLRequest(url: endpoint.path(path))
    req.httpMethod = method
    req.timeoutInterval = timeout ?? (bulk ? 70 : limit > 524288 ? 30 : 15)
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
    // Context attachments override the content type and add the length and hash.
    for (name, value) in headers { req.setValue(value, forHTTPHeaderField: name) }
    defer { if bulk { transferEnded() } }
    let (stream, response) = try await (bulk ? transferSession(at: Date()) : session).bytes(for: req)
    guard let http = response as? HTTPURLResponse else { throw CloudFailure.invalid }
    var data = Data()
    var received = 0
    var spool: (url: URL, handle: FileHandle)?
    defer {
      if let spool {
        try? spool.handle.close()
        try? FileManager.default.removeItem(at: spool.url)
      }
    }
    for try await byte in stream {
      if received >= limit { throw CloudFailure.invalid }
      received += 1
      data.append(byte)
      if attachment, data.count >= 1 << 20 {
        if spool == nil { spool = try Self.spoolFile() }
        try spool?.handle.write(contentsOf: data)
        data.removeAll(keepingCapacity: true)
      }
    }
    if let spool {
      try spool.handle.write(contentsOf: data)
      // The mapping outlives the file, which is deleted right away.
      data = try Data(contentsOf: spool.url, options: .alwaysMapped)
    }
    guard (200..<300).contains(http.statusCode) else {
      let retry = min(3600, max(0, Double(http.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 0))
      let error = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any]).flatMap {
        $0["error"] as? [String: Any]
      }
      let code = (error?["code"] as? String).map(CloudErrorCode.init)
      let message = Self.message(code, status: http.statusCode)
      // A present reason of another type (null, number) is not "no reason"; such a 404 does not become a deletion.
      let reason = error?["reason"]
      throw CloudFailure(
        message, status: http.statusCode, retryAfter: max(retry, code == .uploadIncomplete ? 90 : 0), code: code,
        reason: reason as? String, malformedReason: reason != nil && !(reason is String),
        details: error.flatMap { try? JSONSerialization.data(withJSONObject: $0) })
    }
    return (data, http)
  }
  private static func spoolFile() throws -> (URL, FileHandle) {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("sn-download-" + UUID().uuidString)
    guard
      FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
    else { throw CocoaError(.fileWriteUnknown) }
    return (url, try FileHandle(forWritingTo: url))
  }
}
