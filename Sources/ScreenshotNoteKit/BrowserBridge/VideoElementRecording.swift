import AppKit
import BridgeWire

// Element track of a screen recording (ADR 0007): record.start/stop around the recording, the browser window over time,
// and the mapping of the extension's track to the sidecar `<poster>.elements.json` in video pixels.

/// Sidecar limits that the web validates (ADR 0007, point 3, and ADR 0009). Size and number of frames apply only to the
/// upload (`cloudElements`, limits in `CloudVideoLimits`): the sidecar on this Mac has any size.
enum VideoElementLimits {
  static let elements = 5_000
  static let selector = 1_000, tag = 40, text = 200
  /// Video width and height in pixels, duration in ms, sampling interval in ms.
  static let videoSize = 1...8192, durationMs = RecordingLimits.durationMs, intervalMs = 16...16_000
  /// Element key (`e1`…), also in the `sn:track` marker.
  static let key = "e[1-9][0-9]{0,5}"
  static func isKey(_ value: String) -> Bool { value.range(of: "^\(key)$", options: .regularExpression) != nil }
  /// Track from the extension; ten minutes of a busy page.
  static let trackBytes = 32 << 20
}

/// Mac side of a recording: recorded area in global points, video, offset of the first frame and the browser window.
struct VideoElementRecordingInfo {
  var region: CGRect
  /// Scale of the display holding the browser window; zoom = devicePixelRatio / browserScale.
  var browserScale: CGFloat
  var width: Int, height: Int, durationMs: Int
  /// First video frame minus the time record.start was sent, in ms (the countdown is in it).
  var startOffsetMs: Int
  /// Browser window in global points from video time `t` in ms (negative = before the first frame), sorted by `t`.
  var windows: [(t: Int, rect: CGRect)]
}

/// Whole number from the extension, bounded like the other values (`number` in ElementMapping.swift).
private func integer(_ value: Any?) -> Int? {
  guard let value = (value as? NSNumber)?.doubleValue, value.isFinite, abs(value) <= 1e9, value == value.rounded()
  else { return nil }
  return Int(value)
}
/// Cut to `limit` UTF-16 units (the web counts JavaScript string length) without splitting a character.
func clip(_ text: String, _ limit: Int) -> String {
  var result = String(text.prefix(limit))
  while result.utf16.count > limit { result.removeLast() }
  return result
}
private func keyNumber(_ key: String) -> Int { Int(key.dropFirst()) ?? 0 }

/// Track (`record.result.track`) → sidecar object; nil for an invalid track or without any visible element.
/// Elements over the limit are left out.
func videoElementSidecar(track: [String: Any], recording: VideoElementRecordingInfo) -> [String: Any]? {
  guard track["format"] as? String == "screenshot-note-track", integer(track["version"]) == 1,
    let interval = integer(track["intervalMs"]), VideoElementLimits.intervalMs.contains(interval),
    let catalog = track["elements"] as? [String: Any],
    let rawFrames = track["frames"] as? [[String: Any]], VideoElementLimits.videoSize.contains(recording.width),
    VideoElementLimits.videoSize.contains(recording.height),
    VideoElementLimits.durationMs.contains(recording.durationMs), recording.region.width > 0,
    recording.region.height > 0, recording.browserScale > 0
  else { return nil }
  // Descriptions cut to the sidecar limits; an element without a selector or tag is left out with its rects.
  var elements: [String: [String: String]] = [:]
  for (key, value) in catalog {
    guard VideoElementLimits.isKey(key),
      let element = value as? [String: Any], let selector = element["selector"] as? String, !selector.isEmpty,
      let tag = element["tag"] as? String, !tag.isEmpty
    else { continue }
    var item = ["selector": clip(selector, VideoElementLimits.selector), "tag": clip(tag, VideoElementLimits.tag)]
    for field in ["role", "name", "text"] {
      if let text = element[field] as? String { item[field] = clip(text, VideoElementLimits.text) }
    }
    elements[key] = item
  }

  // State after each track frame in video time; rects stay in document CSS pixels.
  struct State {
    var t = Int.min, segment = -1, scroll = CGPoint.zero
    var geometry: [String: Any]?
    var rects: [String: CGRect] = [:]
  }
  var states: [State] = []
  var state = State()
  for frame in rawFrames {
    guard let t = integer(frame["t"]), let segment = integer(frame["segment"]), segment >= 0, segment >= state.segment,
      states.isEmpty || t - recording.startOffsetMs >= state.t
    else { return nil }
    // A new document starts without elements; scroll and geometry come with its first frame.
    if segment != state.segment { state.rects = [:] }
    state.segment = segment
    state.t = t - recording.startOffsetMs
    if frame["hidden"] as? Bool == true {
      state.rects = [:]
    } else {
      if let scroll = frame["scroll"] as? [Any], scroll.count == 2, let x = number(scroll[0]), let y = number(scroll[1])
      {
        state.scroll = CGPoint(x: x, y: y)
      }
      if let geometry = frame["geometry"] as? [String: Any] { state.geometry = geometry }
      for key in frame["gone"] as? [String] ?? [] { state.rects[key] = nil }
      for (key, value) in frame["rects"] as? [String: Any] ?? [:] where elements[key] != nil {
        let values = (value as? [Any])?.compactMap(number) ?? []
        state.rects[key] =
          values.count == 4 && values[2] >= 0 && values[3] >= 0
          ? CGRect(x: values[0], y: values[1], width: values[2], height: values[3]) : nil
      }
    }
    states.append(state)
  }

  // Sidecar frames at each track frame and window change inside the video; earlier track frames collapse into t = 0.
  let duration = recording.durationMs
  let times = Set(states.map(\.t).filter { $0 <= duration }.map { max(0, $0) })
    .union(recording.windows.map(\.t).filter { $0 > 0 && $0 <= duration }).sorted()
  var capture = CaptureGeometry(
    rect: recording.region, backingScale: recording.browserScale,
    imageScale: CGFloat(recording.width) / recording.region.width, browserScale: recording.browserScale)
  func corner(_ value: CGFloat, _ limit: Int) -> Int { min(max(Int((value + 0.5).rounded(.down)), 0), limit) }
  var frames: [[String: Any]] = []
  var segments: [[String: Int]] = []
  var previous: [String: [Int]] = [:]
  var previousSegment: Int?
  var used = Set<String>()
  var next = 0
  for t in times {
    while next < states.count && states[next].t <= t { next += 1 }
    guard next > 0 else { continue }
    let current = states[next - 1]
    capture.window = (recording.windows.last { $0.t <= t } ?? recording.windows.first)?.rect
    var mapped: [String: [Int]] = [:]
    if let geometry = current.geometry, let projection = ElementProjection(geometry: geometry, capture: capture) {
      for (key, document) in current.rects {
        guard
          let pixels = projection.pixels(
            document.offsetBy(dx: -current.scroll.x, dy: -current.scroll.y), minimum: 0)
        else { continue }
        // Corners rounded half up, so neighbouring rects keep a shared edge.
        let x0 = corner(pixels.minX, recording.width), x1 = corner(pixels.maxX, recording.width)
        let y0 = corner(pixels.minY, recording.height), y1 = corner(pixels.maxY, recording.height)
        if x1 > x0 && y1 > y0 { mapped[key] = [x0, y0, x1 - x0, y1 - y0] }
      }
    }
    // Elements beyond the limit are left out as if they were not on the page.
    var admitted = used
    for key in mapped.keys.sorted(by: { keyNumber($0) < keyNumber($1) }) where !admitted.contains(key) {
      if admitted.count < VideoElementLimits.elements { admitted.insert(key) } else { mapped[key] = nil }
    }
    let newSegment = current.segment != previousSegment
    if newSegment { previous = [:] }
    let set = mapped.filter { previous[$0.key] != $0.value }
    let gone = previous.keys.filter { mapped[$0] == nil }.sorted { keyNumber($0) < keyNumber($1) }
    if !set.isEmpty || !gone.isEmpty || newSegment {
      var frame: [String: Any] = ["t": t, "segment": current.segment, "set": set]
      if !gone.isEmpty { frame["gone"] = gone }
      frames.append(frame)
      used = admitted
      if newSegment { segments.append(["index": current.segment, "t": t]) }
    }
    previous = mapped
    previousSegment = current.segment
  }
  guard !used.isEmpty else { return nil }
  return [
    "format": "screenshot-note-elements", "version": 1,
    "video": ["width": recording.width, "height": recording.height, "durationMs": duration], "intervalMs": interval,
    "segments": segments, "elements": elements.filter { used.contains($0.key) }, "frames": frames,
  ]
}
/// Track → sidecar JSON, or nil. The limit is checked on the received message, which also holds its envelope.
func videoElementSidecarData(track: BridgeReply, recording: VideoElementRecordingInfo) -> Data? {
  guard track.bytes <= VideoElementLimits.trackBytes + 64 << 10,
    let sidecar = videoElementSidecar(track: track.body, recording: recording)
  else { return nil }
  return try? JSONSerialization.data(withJSONObject: sidecar, options: [.sortedKeys, .withoutEscapingSlashes])
}
/// The sidecar in pixels of the cloud version (ADR 0009, contract 4), or nil when it does not fit the web's limits.
/// Edges are scaled and rounded half up, at least 1 px inside the video; a frame where nothing changes any more is left
/// out by `withoutUnchanged`. Over the limits it is thinned, when the web takes the longer interval.
/// Slow for a long recording, called off the main thread.
func cloudElements(
  _ data: Data, from source: (width: Int, height: Int), to target: (width: Int, height: Int),
  limits: CloudVideoLimits = .old
) -> Data? {
  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
  if source == target, data.count <= limits.elementsMaxBytes,
    ((object?["frames"] as? [Any])?.count ?? .max) <= limits.elementsMaxFrames
  {
    return data
  }
  guard source.width > 0, source.height > 0, var sidecar = object, var video = sidecar["video"] as? [String: Any],
    let elements = sidecar["elements"] as? [String: Any], var interval = sidecar["intervalMs"] as? Int,
    VideoElementLimits.intervalMs.contains(interval),
    let frames = (sidecar["frames"] as? [[String: Any]])?.map(ElementFrame.init), !frames.contains(where: { $0 == nil })
  else { return nil }
  var result = withoutUnchanged(
    frames.map { frame in
      var frame = frame!
      frame.set = frame.set.mapValues { r in
        let x = scaledEdges(r[0], r[2], source.width, target.width)
        let y = scaledEdges(r[1], r[3], source.height, target.height)
        return [x[0], y[0], x[1], y[1]]
      }
      return frame
    })
  video["width"] = target.width
  video["height"] = target.height
  sidecar["video"] = video
  while true {
    if result.count <= limits.elementsMaxFrames {
      let used = Set(result.flatMap(\.set.keys))
      sidecar["elements"] = elements.filter { used.contains($0.key) }
      sidecar["frames"] = result.map(\.json)
      sidecar["intervalMs"] = interval
      guard
        let output = try? JSONSerialization.data(
          withJSONObject: sidecar, options: [.sortedKeys, .withoutEscapingSlashes])
      else { return nil }
      if output.count <= limits.elementsMaxBytes { return output }
    }
    interval *= 2
    guard limits.chunked, interval <= VideoElementLimits.intervalMs.upperBound else { return nil }
    result = withoutUnchanged(thinned(result, interval: interval))
  }
}
/// Positions of the elements `keys` alone, without anything about the page: every other element and all descriptions are
/// left out. nil when none of them is ever visible.
func elementPositions(_ data: Data, of keys: Set<String>) -> Data? {
  guard !keys.isEmpty, let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
    let frames = (object["frames"] as? [[String: Any]])?.map(ElementFrame.init), !frames.contains(where: { $0 == nil })
  else { return nil }
  let result = withoutUnchanged(
    frames.map { frame in
      var frame = frame!
      frame.set = frame.set.filter { keys.contains($0.key) }
      frame.gone.formIntersection(keys)
      return frame
    })
  let used = Set(result.flatMap(\.set.keys))
  if used.isEmpty { return nil }
  var sidecar = object.filter { ["format", "version", "video", "intervalMs", "segments"].contains($0.key) }
  sidecar["elements"] = Dictionary(uniqueKeysWithValues: used.map { ($0, [String: String]()) })
  sidecar["frames"] = result.map(\.json)
  return try? JSONSerialization.data(withJSONObject: sidecar, options: [.sortedKeys, .withoutEscapingSlashes])
}
/// Start and length after scaling the edges, rounded half up: at least 1 px and inside the video.
func scaledEdges(_ start: Int, _ length: Int, _ from: Int, _ to: Int) -> [Int] {
  func scaled(_ value: Int) -> Int { (value * to * 2 + from) / (from * 2) }
  let a = min(scaled(start), to - 1)
  return [a, min(max(scaled(start + length), a + 1), to) - a]
}
/// One frame of the sidecar: changes since the previous one.
private struct ElementFrame {
  let t: Int, segment: Int
  var set: [String: [Int]]
  var gone: Set<String>
  init?(_ json: [String: Any]) {
    guard let t = json["t"] as? Int, let segment = json["segment"] as? Int, let set = json["set"] as? [String: [Int]],
      set.values.allSatisfy({ $0.count == 4 && $0.allSatisfy((0...VideoElementLimits.videoSize.upperBound).contains) })
    else { return nil }
    self.t = t
    self.segment = segment
    self.set = set
    gone = Set(json["gone"] as? [String] ?? []).subtracting(set.keys)
  }
  var json: [String: Any] {
    var json: [String: Any] = ["t": t, "segment": segment, "set": set]
    if !gone.isEmpty {
      json["gone"] = gone.sorted { $0.count != $1.count ? $0.count < $1.count : $0 < $1 }
    }
    return json
  }
}
/// Changes that change nothing are left out. So is a frame without any, except the first one of a segment and the one
/// right before a change: the element moves only from there on (ADR 0007, point 5).
private func withoutUnchanged(_ frames: [ElementFrame]) -> [ElementFrame] {
  var state: [String: [Int]] = [:]
  var segment: Int?
  var unchanged: ElementFrame?
  return frames.flatMap { frame -> [ElementFrame] in
    var frame = frame
    let first = frame.segment != segment
    if first { state = [:] }
    segment = frame.segment
    frame.set = frame.set.filter { state[$0.key] != $0.value }
    frame.gone = frame.gone.filter { state[$0] != nil }
    for key in frame.gone { state[key] = nil }
    state.merge(frame.set) { $1 }
    let before = first ? nil : unchanged
    unchanged = first || !frame.set.isEmpty || !frame.gone.isEmpty ? nil : frame
    return unchanged == nil ? [before, frame].compactMap { $0 } : []
  }
}
/// Leaves out a frame when the one before it stayed and the next one of the segment follows within `interval`; its changes
/// go to the next one. The first and the last frame of a segment stay.
private func thinned(_ frames: [ElementFrame], interval: Int) -> [ElementFrame] {
  var result: [ElementFrame] = []
  var left: ElementFrame?
  for (n, frame) in frames.enumerated() {
    var frame = frame
    if let left {
      frame.gone.formUnion(left.gone.subtracting(frame.set.keys))
      frame.set.merge(left.set.filter { !frame.gone.contains($0.key) }) { own, _ in own }
    }
    let inside =
      n > 0 && n + 1 < frames.count && frames[n - 1].segment == frame.segment
      && frames[n + 1].segment == frame.segment
    if left == nil, inside, frames[n + 1].t - frame.t <= interval {
      left = frame
    } else {
      left = nil
      result.append(frame)
    }
  }
  return result
}

/// Element track of one recording: `record.start` before the countdown, the browser window followed during it,
/// `record.stop` after it. Exists only when an extension announced `record` and the folder's policy includes elements.
final class VideoElementRecording: @unchecked Sendable {
  /// Folder whose policy went into record.start; a recording delivered elsewhere gets no sidecar.
  let folderID: String
  /// The recorded browser.
  let pid: pid_t?
  private let bridge: BrowserBridge
  private let id: String
  private let sentAt: Double
  private let browserScale: CGFloat
  private let queue = DispatchQueue(label: AppEnvironment.current.identifier("element-track"))
  private var windows: [(at: Double, rect: CGRect)]
  private var timer: DispatchSourceTimer?

  static func start(folder: Topic?, browser: BrowserWindow?, target: RecordingTarget, bridge: BrowserBridge = .shared)
    -> VideoElementRecording?
  {
    // A window recording has no fixed area, so v1 maps no sidecar for it; the extension is not asked and nothing is awaited.
    guard target != .window, let folder, let policy = folder.effectiveContextPolicy, policy.includeElements,
      let browser,
      let bounds = browser.bounds, let scale = browserDisplayScale(bounds), bridge.isRunning
    else { return nil }
    let sentAt = hostSeconds()
    guard let id = bridge.startRecord(target: browser.target, policy: policy.protocolJSON) else { return nil }
    return VideoElementRecording(
      folderID: folder.id, bridge: bridge, id: id, sentAt: sentAt, browserScale: scale, pid: browser.pid,
      bounds: bounds)
  }
  init(
    folderID: String, bridge: BrowserBridge, id: String, sentAt: Double, browserScale: CGFloat, pid: pid_t?,
    bounds: CGRect
  ) {
    self.folderID = folderID
    self.pid = pid
    self.bridge = bridge
    self.id = id
    self.sentAt = sentAt
    self.browserScale = browserScale
    windows = [(sentAt, bounds)]
    // The window from WindowServer by its number, so another window of the same browser in front does not count.
    func rect(_ info: [String: Any]) -> CGRect? {
      (info[kCGWindowBounds as String] as? NSDictionary).flatMap {
        CGRect(dictionaryRepresentation: $0 as CFDictionary)
      }
    }
    let list =
      (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]])
      ?? []
    guard let pid,
      let number = list.first(where: {
        ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid
          && ($0[kCGWindowLayer as String] as? NSNumber)?.intValue == 0
          && rect($0).map {
            abs($0.minX - bounds.minX) <= 1 && abs($0.minY - bounds.minY) <= 1 && abs($0.width - bounds.width) <= 1
              && abs($0.height - bounds.height) <= 1
          } == true
      })?[kCGWindowNumber as String] as? NSNumber
    else { return }
    let window = CGWindowID(number.uint32Value)
    let timer = DispatchSource.makeTimerSource(queue: queue)
    timer.schedule(deadline: .now() + 0.1, repeating: 0.1)
    timer.setEventHandler { [weak self] in
      guard let self,
        let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], window) as? [[String: Any]])?.first,
        let bounds = rect(info), bounds != self.windows.last?.rect
      else { return }
      self.windows.append((hostSeconds(), bounds))
    }
    timer.resume()
    self.timer = timer
  }

  private func stopFollowing() -> [(at: Double, rect: CGRect)] {
    queue.sync {
      timer?.cancel()
      timer = nil
      return windows
    }
  }
  /// The recording's geometry for the mapping; nil without the area (window recording) or the first frame time.
  func recordingInfo(_ result: RecordingResult, windows: [(at: Double, rect: CGRect)]) -> VideoElementRecordingInfo? {
    guard let region = result.region, let first = result.firstFrame else { return nil }
    func ms(_ seconds: Double) -> Int { Int((seconds * 1000).rounded()) }
    return VideoElementRecordingInfo(
      region: region, browserScale: browserScale, width: result.width, height: result.height,
      durationMs: result.durationMs, startOffsetMs: ms(first - sentAt),
      windows: windows.map { (ms($0.at - first), $0.rect) })
  }
  /// Stops the track and passes the sidecar JSON on the main thread, or nil. Waits 2 s for record.result to start
  /// arriving and up to 3 s more for a long one to come whole.
  /// `folder` is where the recording goes, asked after the wait: the folder may have changed meanwhile, and the sidecar
  /// is kept only for the folder whose policy started the track and still includes elements.
  func finish(_ result: RecordingResult, folder: @escaping () -> Topic?, completion: @escaping (Data?) -> Void) {
    let windows = stopFollowing()
    let info = recordingInfo(result, windows: windows)
    let bridge = bridge
    let id = id
    let started = folderID
    // Only the track of the window from record.start counts; another browser or profile may answer first.
    let bounds = windows.first.map {
      ["x": $0.rect.minX, "y": $0.rect.minY, "width": $0.rect.width, "height": $0.rect.height]
    }
    Task.detached {
      let track = await bridge.stopRecord(id, timeout: 2, accept: { bundleMatches($0, bounds: bounds) })
      let data = track.flatMap { track in info.flatMap { videoElementSidecarData(track: track, recording: $0) } }
      DispatchQueue.main.async {
        let target = folder()
        completion(
          target?.id == started && target?.effectiveContextPolicy?.includeElements == true ? data : nil)
      }
    }
  }
  /// Cancelled or failed recording: the extension drops the track.
  func cancel() {
    _ = stopFollowing()
    let bridge = bridge
    let id = id
    Task.detached { _ = await bridge.stopRecord(id, timeout: 2) }
  }
}
