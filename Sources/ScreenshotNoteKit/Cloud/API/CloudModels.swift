import AppKit
import CryptoKit
import ImageIO
import Security

/// Library from /me: personal (id = the user) or a team; role of the signed-in user.
struct CloudLibraryRef: Codable, Equatable {
  let id: UUID
  let kind: String
  let name: String?
  let role: String?
  var isTeam: Bool { kind == LibraryKind.team.rawValue }
}

/// Library kind in the API (`kind`, `owner_kind`).
enum LibraryKind: String { case personal, team }

/// Role in a library (TEAMS.md); the owner and admins manage a folder.
enum LibraryRole: String {
  case owner, admin, member
  static func manages(_ raw: String?) -> Bool { raw.flatMap(Self.init(rawValue:)).map { $0 != .member } ?? false }
}

/// Cloud state of the personal library from /me; nil = older server or billing off.
struct CloudAccess: Decodable, Equatable {
  let state: String
  let upload_allowed: Bool
}
/// /me response; `libraries` is missing on an older server (personal library only).
struct CloudOwner: Decodable {
  let id: UUID
  let email: String?
  var libraries: [CloudLibraryRef]? = nil
  var cloud: CloudAccess? = nil
  var video: CloudVideoLimits.Published? = nil
}

/// What the web takes of a video (ADR 0009, contract 1).
struct CloudVideoLimits: Equatable {
  /// `data.video` from /me. A value of another type is nil and must not make the rest of /me unreadable.
  struct Published: Decodable {
    var limits: CloudVideoLimits?
    init(from decoder: Decoder) throws {
      let values = try? decoder.singleValueContainer().decode([String: FlexibleNumber].self)
      limits = values.flatMap(CloudVideoLimits.init)
    }
  }
  /// Other keys of the object may hold anything.
  private struct FlexibleNumber: Decodable {
    var value: Int?
    var flag: Bool?
    init(from decoder: Decoder) throws {
      let container = try decoder.singleValueContainer()
      value = try? container.decode(Int.self)
      flag = try? container.decode(Bool.self)
    }
  }
  var maxBytes: Int, partBytes: Int, maxDurationMs: Int, maxSide: Int, maxFrames: Int
  var elementsMaxBytes: Int, elementsMaxFrames: Int
  /// The web takes the video in parts, the annotation layer and a thinned sidecar; false = one PUT.
  var chunked = true
  /// The web takes `clicks` in the annotation layer (ADR 0010); an older one refuses the whole file.
  var clicks = false
  /// The web takes a mark of a video that will come later (`pending-videos`).
  var pending = false

  /// A web before ADR 0009.
  static let old = CloudVideoLimits(
    maxBytes: 16 << 20, partBytes: 16 << 20, maxDurationMs: 60_500, maxSide: 1920, maxFrames: 12,
    elementsMaxBytes: 8 << 20, elementsMaxFrames: 4_000, chunked: false)
  /// The values of step 1; a download takes at least these, also before the first /me.
  static let standard = CloudVideoLimits(
    maxBytes: 320 << 20, partBytes: 8 << 20, maxDurationMs: 600_500, maxSide: 1920, maxFrames: 30,
    elementsMaxBytes: 16 << 20, elementsMaxFrames: 8_000)
}
extension CloudVideoLimits {
  /// nil when a value is missing or makes no sense: the web then counts as an old one.
  private init?(_ values: [String: FlexibleNumber]) {
    func number(_ key: String, _ range: ClosedRange<Int>) -> Int? {
      values[key]?.value.flatMap { range.contains($0) ? $0 : nil }
    }
    // Lower bounds of size and length: at least what an old web takes; the upper ones keep a part in memory and a video
    // on the disk.
    guard let bytes = number("max_bytes", Self.old.maxBytes...(4 << 30)),
      let part = number("part_bytes", (64 << 10)...(64 << 20)),
      let duration = number("max_duration_ms", Self.old.maxDurationMs...86_400_000),
      let side = number("max_side", 640...8192), number("max_fps", Int(CloudVideoEncoder.fps)...1000) != nil,
      let frames = number("max_frames", 1...1000), let elementBytes = number("elements_max_bytes", 1024...(256 << 20)),
      let elementFrames = number("elements_max_frames", 1...1_000_000)
    else { return nil }
    self.init(
      maxBytes: bytes, partBytes: part, maxDurationMs: duration, maxSide: side, maxFrames: frames,
      elementsMaxBytes: elementBytes, elementsMaxFrames: elementFrames, clicks: values["clicks"]?.flag == true,
      pending: values["pending"]?.flag == true)
  }
}

struct CloudManifest: Codable, Equatable {
  struct Image: Codable, Equatable {
    let index: Int
    let bytes: Int
    let sha256: String
  }
  let title: String
  let comment: String
  let configuration: String
  let template: String
  var captions: [String]
  let images: [Image]
  var folder_id: UUID? = nil
  // Number of images the server already has; nil means a new session.
  var base_images: Int? = nil
  // Revision of the downloaded session; the server returns session_changed for another revision.
  var revision: String? = nil
  // Subfolder of a new session; not sent when adding images.
  var subfolder_id: UUID? = nil
  static func validRevision(_ value: String?) -> Bool {
    value?.range(of: "^[1-9][0-9]{0,15}$", options: .regularExpression) != nil
  }
}

extension CloudManifest {
  // Server limit for the manifest body and a session edit (48 MiB).
  static let requestLimit = 50_331_648
  var fitsRequest: Bool { ((try? JSONEncoder().encode(self).count) ?? .max) <= Self.requestLimit }
  // Caption: description and each annotation up to 100,000 bytes each, whole caption up to 1 MB (same as the server).
  private static let annotationStart = try! NSRegularExpression(pattern: #"^- \*\*\[[0-9]{1,6}\] "#)
  static func captionWithinLimits(_ caption: String) -> Bool {
    let part100k = 100_000
    guard !caption.contains("\0"), caption.utf8.count <= 1_000_000 else { return false }
    if caption.utf8.count <= part100k { return true }
    var part = 0
    var rest = 0
    var inside = false
    for line in caption.components(separatedBy: "\n") {
      let size = line.utf8.count
      // Match by code units like the server (a grapheme with a combining character must not break the match).
      if annotationStart.firstMatch(in: line, range: NSRange(location: 0, length: (line as NSString).length)) != nil {
        inside = true
        part = size
      } else if inside && line.utf8.starts(with: "  ".utf8) {
        part += 1 + size
      } else {
        inside = false
        part = 0
        rest += (rest > 0 ? 1 : 0) + size
      }
      if part > part100k || rest > part100k { return false }
    }
    return true
  }
  var valid: Bool {
    func text(_ s: String, _ points: Int, _ bytes: Int) -> Bool {
      !s.contains("\0") && s.unicodeScalars.count <= points && s.utf8.count <= bytes
    }
    return (1...30).contains(images.count) && captions.count == images.count && text(title, 500, 2000)
      && text(comment, 100000, 100000)
      && text(configuration, 200, 800) && text(template, 100000, 100000)
      && captions.allSatisfy(Self.captionWithinLimits)
      && (base_images == nil || (0..<images.count).contains(base_images!))
      && (revision == nil || (base_images != nil && Self.validRevision(revision)))
      && (subfolder_id == nil || (folder_id != nil && base_images == nil))
      && images.enumerated().allSatisfy { index, image in
        image.index == index + 1 && (1...52_428_800).contains(image.bytes)
          && image.sha256.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil
      } && images.reduce(0, { $0 + $1.bytes }) <= 100_000_000
  }
}

// density=false gives bytes without pHYs like older app versions; old cloud sessions are compared with them.
func cloudImage(_ file: URL, density: Bool = true) throws -> Data {
  guard let source = CGImageSourceCreateWithURL(file as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
    CGImageSourceGetCount(source) == 1,
    let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
    let width = props[kCGImagePropertyPixelWidth] as? Int, let height = props[kCGImagePropertyPixelHeight] as? Int,
    width > 0, height > 0
  else {
    throw CloudFailure(L("cloud.api.screenshotCantReadImage"))
  }
  guard width <= 16384, height <= 16384, width * height <= 64_000_000 else {
    throw CloudFailure(
      LF(
        "cloud.api.screenshotPxCloudAccepts", width,
        height))
  }
  guard let image = CGImageSourceCreateImageAtIndex(source, 0, nil), let space = CGColorSpace(name: CGColorSpace.sRGB),
    let context = CGContext(
      data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
  else { throw CloudFailure.invalid }
  context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
  let output = NSMutableData()
  guard let converted = context.makeImage(),
    let encoder = CGImageDestinationCreateWithData(output, "public.png" as CFString, 1, nil)
  else { throw CloudFailure.invalid }
  // DPI (144 = Retina 2×) carries the image scale; the web uses it to show the real size.
  var options: [CFString: Any] = [kCGImagePropertyPNGDictionary: [kCGImagePropertyPNGInterlaceType: 0]]
  if density, let dpi = cloudDensity(props) {
    options[kCGImagePropertyDPIWidth] = dpi
    options[kCGImagePropertyDPIHeight] = dpi
  }
  CGImageDestinationAddImage(encoder, converted, options as CFDictionary)
  guard CGImageDestinationFinalize(encoder) else { throw CloudFailure.invalid }
  // The server accepts a narrow RGB profile; retain only the encoded critical PNG chunks.
  let data = output as Data
  var clean = Data(data.prefix(8))
  var offset = 8
  while offset + 12 <= data.count {
    let length = data[offset..<offset + 4].reduce(0) { ($0 << 8) | Int($1) }
    guard length <= data.count - offset - 12 else { throw CloudFailure.invalid }
    let type = String(bytes: data[offset + 4..<offset + 8], encoding: .ascii)
    if ["IHDR", "IDAT", "IEND"].contains(type) || density && type == "pHYs" {
      clean.append(data[offset..<offset + length + 12])
    } else if data[offset + 4] & 32 == 0 {
      throw CloudFailure.invalid
    }
    if type == "IHDR" {
      guard length == 13, data[offset + 16] == 8, [2, 6].contains(data[offset + 17]), data[offset + 20] == 0 else {
        throw CloudFailure.invalid
      }
    }
    offset += length + 12
  }
  guard offset == data.count else { throw CloudFailure.invalid }
  guard clean.count <= 52_428_800 else {
    throw CloudFailure(L("cloud.api.afterConversionScreenshotLarger"))
  }
  return clean
}

/// Whole scale 1×–4× from the same DPI on both axes; other values are not sent to the cloud.
func cloudDensity(_ props: [CFString: Any]) -> Double? {
  guard let x = (props[kCGImagePropertyDPIWidth] as? NSNumber)?.doubleValue,
    let y = (props[kCGImagePropertyDPIHeight] as? NSNumber)?.doubleValue,
    abs(x - y) < 0.5, (1...4).contains((x / 72).rounded()), abs(x / 72 - (x / 72).rounded()) < 0.05
  else { return nil }
  return (x / 72).rounded() * 72
}

/// Cloud API responses wrap their payload in `{"data": ...}`.
struct APIEnvelope<T: Decodable>: Decodable {
  let data: T
  static func decode(_ json: Data) throws -> T { try JSONDecoder().decode(Self.self, from: json).data }
}
