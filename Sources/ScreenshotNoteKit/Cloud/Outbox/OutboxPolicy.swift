import Foundation

/// Outbox queue the API error decision is made for.
enum OutboxOperation: Equatable {
  /// Session upload (PUT /uploads); `addition` = adding to an existing session, `team` = team folder.
  case upload(addition: Bool, team: Bool)
  /// Text edit (PATCH /sessions/{id}).
  case edit
  /// Tag change (PATCH /sessions/{id}/tags).
  case tags
  /// Deleting context attachments (DELETE /sessions/{id}/attachments/{index}/{kind}).
  case removal
  /// Attachment of an uploaded session (PUT /sessions/{id}/attachments/{index}/{kind}) after the commit.
  case attachment
  /// Element positions of a video (PUT /sessions/{id}/attachments/{index}/elements, ADR 0007); optional to the video.
  case elements
  /// Annotation layer of a video (ADR 0009). The video itself does not show the annotations, so the layer is given up only
  /// when the web refuses its content.
  case layer
}

/// Why an item goes to Parked; each queue has its own message for it.
enum OutboxParkCause: Equatable {
  case sessionTrashed, folderTrashed, notFound, roleForbidden, rejected, folderRequired, teamUnavailable, conflict,
    cannotExtend
}

/// What to do with an API error. One table for all queues (audit finding M1, Dec 15); differences between queues are rows
/// in `OutboxPolicy.disposition`, not diverging `catch` branches.
enum OutboxDisposition: Equatable {
  /// The target is verifiably gone from the server; the item is done (deleting attachments).
  case done
  /// Move to Parked with a reason; retrying will not help.
  case park(OutboxParkCause)
  /// Plan or storage: back off only for the item's library, the queue goes on.
  case cooldown
  /// The session changed elsewhere meanwhile: load it, merge and send again.
  case rebase
  /// The subfolder of a new session is gone: upload to the folder root.
  case toFolderRoot
  /// The attachment of an uploaded session is skipped with a message; the session was uploaded without it.
  case skip
  /// Generic error: back off per `CloudLibrary.classify` (stop the queue, retry, park after several attempts).
  case retry
}

enum OutboxPolicy {
  /// Decision for the error of one queue item. Independent of the network and queue state, tested as a table.
  /// A bare or HTML 404 and 405 (proxy, deploy) are transient everywhere; only a verified API 404 (`not_found`) is final.
  static func disposition(for error: Error, operation: OutboxOperation) -> OutboxDisposition {
    guard let failure = error as? CloudFailure, failure.status != 0 else { return .retry }
    let status = failure.status
    // Any client rejection skips the element positions: a server before ADR 0007 answers 404 not_found for the kind,
    // a newer one 400 invalid_parameters for a sidecar it does not accept. Sign-in, timeout and rate limit retry.
    if case .elements = operation {
      return (400..<500).contains(status) && ![401, 408, 429].contains(status) ? .skip : .retry
    }
    if case .layer = operation {
      return [400, 403, 404, 413, 415].contains(status) && !failure.isQuota ? .skip : .retry
    }
    if case .attachment = operation {
      // A rejected attachment (also a 403 for a device without permission, as before) does not block the session: the attachment is skipped.
      return [400, 402, 403, 404, 413, 415].contains(status) || failure.has(.sessionTrashed) ? .skip : .retry
    }
    if failure.isQuota { return operation == .removal ? .retry : .cooldown }
    if failure.isRoleForbidden { return .park(.roleForbidden) }
    switch operation {
    case .upload(let addition, let team):
      switch status {
      case 400: return failure.has(.folderRequired) ? .park(.folderRequired) : .retry
      case 404 where failure.isConfirmedNotFound:
        return team ? .park(.teamUnavailable) : addition ? .park(.cannotExtend) : .retry
      case 409:
        if failure.has(.sessionChanged) { return addition ? .rebase : .retry }
        if failure.has(.subfolderNotFound) { return .toFolderRoot }
        if failure.has(.folderTrashed) { return .park(.folderTrashed) }
        if failure.has(.sessionTrashed) { return .park(.sessionTrashed) }
        if failure.has(.jobConflict) { return .park(.conflict) }
        return .retry
      default: return .retry
      }
    case .edit:
      switch status {
      case 400, 413: return .park(.rejected)
      case 404 where failure.isConfirmedNotFound: return .park(.notFound)
      case 409:
        if failure.has(.sessionChanged) { return .rebase }
        return failure.has(.sessionTrashed, .folderTrashed) ? .park(.sessionTrashed) : .retry
      default: return .retry
      }
    case .tags:
      switch status {
      case 400: return failure.has(.invalidLabel, .invalidParameters) ? .park(.rejected) : .retry
      case 404 where failure.isConfirmedNotFound: return .park(.notFound)
      // Tag limit: the web before the code catalog sends 409 resource_limit, the new web 409 tag_limit.
      case 409 where failure.has(.groupConflict, .tagLimit, .resourceLimit): return .park(.rejected)
      case 409 where failure.has(.sessionTrashed, .folderTrashed): return .park(.sessionTrashed)
      default: return .retry
      }
    case .removal:
      switch status {
      case 404 where failure.isConfirmedNotFound: return .done
      // Decision Dec 15: an invalid request and a device without permission park; trash and concurrency (409) wait in the queue.
      case 400, 403: return .park(.rejected)
      default: return .retry
      }
    // Attachments are decided at the start of the function.
    case .attachment, .elements, .layer: return .retry
    }
  }
}

extension CloudFailure {
  /// Error from the `.park` and `.cooldown` branches: `OutboxPolicy.disposition` returns them only for a `CloudFailure` with a status.
  /// If that changed, the queue would not crash: another error is wrapped with its text and status 0 (instead of `as!`).
  static func of(_ error: Error) -> CloudFailure { error as? CloudFailure ?? CloudFailure(error.localizedDescription) }
}
