import AppKit

// Page elements over time for a video (ADR 0007): the `<poster>.elements.json` sidecar, read only here.
// Rects are video pixels with the origin top left; the editor gets them flipped to its image coordinates.

struct InvalidVideoElements: Error, CustomStringConvertible {
  let description: String
}

struct VideoElementSidecar {
  /// Empty in a folder without page elements: only the positions are known.
  struct Element: Decodable, Equatable {
    var selector: String?
    var tag: String?
    var role: String?
    var name: String?
    var text: String?
  }
  private struct File: Decodable {
    struct Video: Decodable {
      var width: Int
      var height: Int
      var durationMs: Int
    }
    struct Frame: Decodable {
      var t: Int
      var segment: Int
      var set: [String: [Int]]
      var gone: [String]?
    }
    var format: String
    var version: Int
    var video: Video
    var intervalMs: Int
    var elements: [String: Element]
    var frames: [File.Frame]
  }

  let width: Int
  let height: Int
  let durationMs: Int
  let intervalMs: Int
  let elements: [String: Element]
  private let times: [Int]
  private let segments: [Int]
  /// Per key the frames where its state changes: a rect, or nil when it leaves (gone, new segment).
  private let history: [String: [(frame: Int, rect: CGRect?)]]
  /// Keys in number order, sorted once for the element map.
  private let keys: [String]

  /// Sidecar next to the video; missing or invalid = nil (the video editor then works as without it).
  static func load(poster: URL) -> VideoElementSidecar? {
    guard let data = try? boundedData(videoElementsSidecar(poster), max: .max) else { return nil }
    return try? VideoElementSidecar(data: data)
  }

  init(data: Data) throws {
    func require(_ condition: Bool, _ message: String) throws {
      if !condition { throw InvalidVideoElements(description: message) }
    }
    let file = try JSONDecoder().decode(File.self, from: data)
    try require(file.format == "screenshot-note-elements" && file.version == 1, "format")
    let video = file.video
    try require(
      VideoElementLimits.videoSize.contains(video.width) && VideoElementLimits.videoSize.contains(video.height),
      "video size")
    try require(VideoElementLimits.durationMs.contains(video.durationMs), "duration")
    try require(VideoElementLimits.intervalMs.contains(file.intervalMs), "interval")
    try require(file.elements.count <= VideoElementLimits.elements, "count")
    for (key, element) in file.elements {
      try require(VideoElementLimits.isKey(key), "key \(key)")
      try require(
        element == Element() || (element.selector != nil && element.tag != nil), "incomplete element \(key)")
      try require(
        (element.selector?.utf16.count ?? 0) <= VideoElementLimits.selector
          && (element.tag?.utf16.count ?? 0) <= VideoElementLimits.tag
          && [element.role, element.name, element.text].allSatisfy {
            ($0?.utf16.count ?? 0) <= VideoElementLimits.text
          }, "element \(key)")
    }
    var history: [String: [(frame: Int, rect: CGRect?)]] = [:]
    var present = Set<String>()
    for (n, frame) in file.frames.enumerated() {
      try require((0...video.durationMs).contains(frame.t), "time \(frame.t)")
      try require(frame.segment >= 0, "segment")
      if n > 0 {
        try require(frame.t > file.frames[n - 1].t, "time not increasing")
        try require(frame.segment >= file.frames[n - 1].segment, "segment decreasing")
      }
      // A new segment starts from an empty state.
      if n == 0 || frame.segment != file.frames[n - 1].segment {
        for key in present { history[key, default: []].append((n, nil)) }
        present = []
      }
      for key in frame.gone ?? [] {
        try require(file.elements[key] != nil, "unknown key \(key)")
        if present.remove(key) != nil { history[key, default: []].append((n, nil)) }
      }
      for (key, value) in frame.set {
        try require(file.elements[key] != nil, "unknown key \(key)")
        try require(
          value.count == 4 && value[0] >= 0 && value[1] >= 0 && value[2] > 0 && value[3] > 0
            && value[0] + value[2] <= video.width && value[1] + value[3] <= video.height, "rect \(key)")
        history[key, default: []].append((n, CGRect(x: value[0], y: value[1], width: value[2], height: value[3])))
        present.insert(key)
      }
    }
    width = video.width
    height = video.height
    durationMs = video.durationMs
    intervalMs = file.intervalMs
    elements = file.elements
    times = file.frames.map(\.t)
    segments = file.frames.map(\.segment)
    self.history = history
    keys = history.keys.sorted { $0.count != $1.count ? $0.count < $1.count : $0 < $1 }
  }

  /// Number of elements of `list` before the first one that fails `below` (binary search over a sorted list).
  private func count<T>(_ list: [T], while below: (T) -> Bool) -> Int {
    var low = 0
    var high = list.count
    while low < high {
      let mid = (low + high) / 2
      if below(list[mid]) { low = mid + 1 } else { high = mid }
    }
    return low
  }
  /// Last frame at or before `ms`.
  private func frame(at ms: Double) -> Int? {
    let n = count(times) { Double($0) <= ms }
    return n == 0 ? nil : n - 1
  }
  /// State of the key after frame `index`.
  private func state(_ changes: [(frame: Int, rect: CGRect?)], after index: Int) -> CGRect? {
    let n = count(changes) { $0.frame <= index }
    return n == 0 ? nil : changes[n - 1].rect
  }
  /// Rect of the key at video time `ms` (video pixels, origin top left), nil while hidden. ADR 0007, point 5.
  func rect(_ key: String, at ms: Double) -> CGRect? { frame(at: ms).flatMap { rect(key, at: ms, frame: $0) } }
  private func rect(_ key: String, at ms: Double, frame i: Int) -> CGRect? {
    history[key].flatMap { rect($0, at: ms, frame: i) }
  }
  private func rect(_ changes: [(frame: Int, rect: CGRect?)], at ms: Double, frame i: Int) -> CGRect? {
    guard let from = state(changes, after: i) else { return nil }
    let j = i + 1
    guard j < times.count, segments[j] == segments[i], let to = state(changes, after: j),
      times[j] - times[i] <= 2 * intervalMs
    else { return from }
    let a = CGFloat((ms - Double(times[i])) / Double(times[j] - times[i]))
    return CGRect(
      x: from.minX + a * (to.minX - from.minX), y: from.minY + a * (to.minY - from.minY),
      width: from.width + a * (to.width - from.width), height: from.height + a * (to.height - from.height))
  }
  /// For each time the visible elements that `keep` takes, by its index. Goes through every element only once.
  func rects(at times: [Double], where keep: (Int, String, CGRect) -> Bool) -> [[(key: String, rect: CGRect)]] {
    let frames = times.map { frame(at: $0) }
    var result = times.map { _ in [(key: String, rect: CGRect)]() }
    for key in keys {
      let changes = history[key]!
      for (index, ms) in times.enumerated() {
        if let frame = frames[index], let rect = rect(changes, at: ms, frame: frame), keep(index, key, rect) {
          result[index].append((key, rect))
        }
      }
    }
    return result
  }
  /// Time of the first frame after which the key is visible (seek target on the web).
  func firstVisible(_ key: String) -> Int? {
    history[key]?.first(where: { $0.rect != nil }).map { times[$0.frame] }
  }
  /// Half-open intervals of video time in which the element is visible; over `limit` the shortest gaps are closed.
  func visible(_ key: String, limit: Int = VideoAnnotations.spans) -> [[Int]] {
    let changes = history[key] ?? []
    var spans: [[Int]] = []
    for (n, change) in changes.enumerated() where change.rect != nil {
      let from = times[change.frame]
      let to = n + 1 < changes.count ? times[changes[n + 1].frame] : durationMs
      guard to > from else { continue }
      if spans.last?[1] == from { spans[spans.count - 1][1] = to } else { spans.append([from, to]) }
    }
    while spans.count > limit {
      let gaps = zip(spans, spans.dropFirst()).map { $1[0] - $0[1] }
      let n = gaps.firstIndex(of: gaps.min()!)!
      spans[n][1] = spans.remove(at: n + 1)[1]
    }
    return spans
  }
  /// The rect in editor coordinates (image pixels, origin bottom left) for an image of `size`.
  func editorRect(_ key: String, at ms: Double, imageSize size: NSSize) -> NSRect? {
    rect(key, at: ms).map { editorRect($0, imageSize: size) }
  }
  private func editorRect(_ r: CGRect, imageSize size: NSSize) -> NSRect {
    let sx = size.width / CGFloat(width)
    let sy = size.height / CGFloat(height)
    return NSRect(x: r.minX * sx, y: size.height - r.maxY * sy, width: r.width * sx, height: r.height * sy)
  }
  /// Elements visible at `ms` for hover and click; the index is the key number.
  func targets(at ms: Double, imageSize size: NSSize) -> [ElementTarget] {
    guard let i = frame(at: ms) else { return [] }
    return keys.compactMap { key in
      guard let rect = rect(key, at: ms, frame: i).map({ editorRect($0, imageSize: size) }),
        let element = elements[key],
        let index = Int(key.dropFirst())
      else { return nil }
      // The sidecar has no depth; the parent is the next larger element around it.
      return ElementTarget(
        index: index, selector: element.selector ?? "", tag: element.tag ?? "", name: element.name ?? "",
        text: element.text ?? "", depth: 0, rect: rect, key: key)
    }
  }
  /// An Element annotation bound to a key at its place at `ms`; nil while the element is hidden. Other marks unchanged.
  func placed(_ mark: Mark, at ms: Double, imageSize size: NSSize) -> Mark? {
    guard mark.tool == .element, let key = mark.element?.key else { return mark }
    guard let rect = editorRect(key, at: ms, imageSize: size) else { return nil }
    var result = mark
    result.points = [rect.origin, NSPoint(x: rect.maxX, y: rect.maxY)]
    return result
  }
}

/// Bound Element annotations drawn over the video at their place at that time (ADR 0007).
struct VideoBoundMarks {
  /// nil: they stay where they were created.
  var track: VideoElementSidecar?
  var marks: [Mark]
  /// Size of the editor image the marks belong to.
  var size: NSSize
  /// Draws the marks visible at `ms` over a frame of `target` size; safe off the main thread.
  func draw(in context: CGContext, size target: CGSize, at ms: Double) {
    let viewport = NSRect(origin: .zero, size: size)
    context.saveGState()
    defer { context.restoreGState() }
    context.scaleBy(x: target.width / size.width, y: target.height / size.height)
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
    for mark in marks {
      let mark = track == nil ? mark : track?.placed(mark, at: ms, imageSize: size)
      if let mark { drawElementMark(mark, viewport: viewport) }
    }
  }
}

// MARK: Editor

extension DrawingView {
  /// The mark where the canvas shows it: a bound Element annotation at its place at the video time, nil while hidden.
  func placed(_ mark: Mark, at ms: Double? = nil) -> Mark? {
    guard let videoElements else { return mark }
    return videoElements.placed(mark, at: ms ?? videoTime, imageSize: image.size)
  }
  func isBound(_ mark: Mark) -> Bool { videoElements != nil && mark.tool == .element && mark.element?.key != nil }
  /// Bound annotations for the layer; nil without a sidecar or without them.
  func videoBoundMarks() -> VideoBoundMarks? {
    guard let videoElements else { return nil }
    let bound = marks.filter(isBound)
    return bound.isEmpty ? nil : VideoBoundMarks(track: videoElements, marks: bound, size: image.size)
  }
  /// Debug overlay (`ElementDebug.enabled`): every sidecar rect at the current time, in image coordinates.
  func drawVideoElementDebug() {
    guard videoElements != nil, ElementDebug.enabled else { return }
    for target in elementMap {
      let path = NSBezierPath(rect: target.rect.insetBy(dx: 1, dy: 1))
      path.lineWidth = 2 / scale
      NSColor(calibratedHue: CGFloat(target.index % 6) / 6, saturation: 0.9, brightness: 0.9, alpha: 0.9).setStroke()
      path.stroke()
    }
  }
}
