import Foundation

/// Upload of one video in parts (ADR 0009, contract 2). The web keeps the state, so a new attempt after an error, a quit
/// or sleep goes on with the parts it does not have yet.
struct VideoPartsUpload {
  let endpoint: CloudEndpoint, token: String
  /// `/api/v1/sessions/{id}/attachments/{index}/video/uploads`
  let path: String
  let file: URL
  let bytes: Int, sha256: String, startedAtMs: Int64?
  /// After each accepted part; an error ends the upload.
  let progress: @MainActor () throws -> Void
  let wait: @Sendable (TimeInterval) async throws -> Void

  private struct State: Decodable {
    var id: String?
    var state: String
    var part_bytes: Int?
    var parts: Int?
    var received: [Int]?
  }
  /// The server checks the whole file for up to 270 s.
  private static let completeTimeout: TimeInterval = 300

  /// Returns once the web has the video. A 404 or 409 job_conflict from here means: look the item up again and start over.
  func run() async throws {
    var body: [String: Any] = ["bytes": bytes, "sha256": sha256]
    if let startedAtMs { body["started_at_ms"] = startedAtMs }
    let created = try await call("", method: "POST", body: JSONSerialization.data(withJSONObject: body)).0
    if created.state == "confirmed" { return }
    guard let id = created.id, UUID(uuidString: id) != nil else { throw CloudFailure.invalid }
    do {
      if created.state != "verifying" { try await sendParts(created, id) }
      try await complete(id)
    } catch let failure as CloudFailure where failure.has(.jobConflict) {
      // The upload holds another content of a part: it would be offered again for the same video.
      _ = try await call("/" + id, method: "DELETE", ignoringBody: true)
      throw failure
    }
  }
  private func complete(_ id: String) async throws {
    var refills = 0
    // The server finishes a check within 5 minutes and only then lets another one start.
    for _ in 0..<120 {
      do {
        let (upload, response) = try await call("/\(id)/complete", method: "POST", timeout: Self.completeTimeout)
        if upload.state == "confirmed" { return }
        guard upload.state == "verifying" else { throw CloudFailure.invalid }
        let delay = Double(response.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 5
        try await wait(min(60, max(1, delay)))
      } catch let failure as CloudFailure where failure.has(.uploadIncomplete) && refills < 3 {
        refills += 1
        let upload = try await call("/" + id).0
        if upload.state == "confirmed" { return }
        if upload.state != "verifying" { try await sendParts(upload, id) }
      }
    }
    throw URLError(.timedOut)
  }
  /// At most 3 parts at a time; each is read from the disk when its turn comes.
  private func sendParts(_ upload: State, _ id: String) async throws {
    guard let size = upload.part_bytes, (1...(64 << 20)).contains(size), let count = upload.parts,
      count == (bytes + size - 1) / size
    else { throw CloudFailure.invalid }
    let received = Set(upload.received ?? [])
    var missing = (1...count).filter { !received.contains($0) }.makeIterator()
    try await withThrowingTaskGroup(of: Void.self) { group in
      for _ in 0..<3 {
        if let part = missing.next() { group.addTask { try await send(part, size: size, id) } }
      }
      while try await group.next() != nil {
        try await progress()
        if let part = missing.next() { group.addTask { try await send(part, size: size, id) } }
      }
    }
  }
  private func send(_ part: Int, size: Int, _ id: String) async throws {
    let offset = (part - 1) * size
    let handle = try FileHandle(forReadingFrom: file)
    defer { try? handle.close() }
    try handle.seek(toOffset: UInt64(offset))
    // Without the pool, parts already sent may stay in memory until the thread of the task drains its own.
    guard let data = try autoreleasepool(invoking: { try handle.read(upToCount: size) }),
      data.count == min(size, bytes - offset)
    else {
      throw CocoaError(.fileReadCorruptFile)
    }
    let headers = [
      "Content-Type": "application/octet-stream", "x-bytes": String(data.count), "x-sha256": sessionFingerprint(data),
    ]
    var (timeouts, conflicts, waits) = (0, 0, 0)
    while true {
      do {
        _ = try await call(
          "/\(id)/parts/\(part)", method: "PUT", body: data, headers: headers, ignoringBody: true, timeout: 120)
        return
      } catch let failure as CloudFailure where failure.status == 408 && timeouts < 2 {
        timeouts += 1
      } catch let failure as CloudFailure where failure.has(.jobConflict) && conflicts < 1 {
        conflicts += 1
      } catch let failure as CloudFailure
        where failure.status == 429 && !failure.has(.dailyLimit) && failure.retryAfter <= 90 && waits < 10
      {
        waits += 1
        try await wait(max(1, failure.retryAfter))
      }
    }
  }
  private func call(
    _ suffix: String, method: String = "GET", body: Data? = nil, headers: [String: String] = [:],
    ignoringBody: Bool = false, timeout: TimeInterval? = nil
  ) async throws -> (State, HTTPURLResponse) {
    let (data, response) = try await CloudTransport.shared.response(
      endpoint, path + suffix, method: method, token: token, body: body, headers: headers, timeout: timeout)
    return (ignoringBody ? State(state: "") : try APIEnvelope<State>.decode(data), response)
  }
}
