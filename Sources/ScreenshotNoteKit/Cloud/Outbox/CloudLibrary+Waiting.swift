import Foundation

/// A new note saved to the cloud whose files are still only in the queue.
struct WaitingNote {
  enum State { case queued, uploading, retrying }
  let id: UUID
  let title: String
  let comment: String
  let captions: [String]
  let folder: String
  let saved: Date
  let images: [URL]
  let state: State
  var stateText: String {
    switch state {
    case .queued: return L("session.waiting.queued")
    case .uploading: return L("session.waiting.uploading")
    case .retrying: return L("session.waiting.retrying")
    }
  }
}
extension CloudLibrary {
  /// `local`: lowercased IDs of sessions already in a folder of this Mac; they are not listed twice.
  /// A note whose video is still being sent stays listed after its commit.
  func waitingNotes(local: Set<String> = []) -> [WaitingNote] {
    let videos = videoJobs().filter {
      belongs($0.1.endpoint, $0.1.ownerID) && $0.1.pendingVideos?.isEmpty == false
    }
    var seen = local
    return (jobs() + videos).compactMap { directory, job in
      let id = job.sessionID.uuidString.lowercased()
      // An addition belongs to a session that is already saved.
      guard job.manifest.base_images == nil, seen.insert(id).inserted else { return nil }
      return WaitingNote(
        id: job.sessionID, title: job.manifest.title, comment: job.manifest.comment, captions: job.manifest.captions,
        folder: job.manifest.folder_id.flatMap { folderInfo($0)?.name } ?? job.manifest.configuration,
        saved: (try? directory.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast,
        images: job.manifest.images.map { directory.appendingPathComponent("\($0.index).png") },
        state: deferred("job:" + id) ? .retrying : syncing ? .uploading : .queued)
    }
  }
}
