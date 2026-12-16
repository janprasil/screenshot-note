import Compression
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

@testable import ScreenshotNoteKit

private struct ImageLimitTestError: LocalizedError {
  let message: String
  var errorDescription: String? { message }
}
private func check(_ condition: Bool, _ message: @autoclosure () -> String) throws {
  if !condition { throw ImageLimitTestError(message: message()) }
}

/// Images from the iPhone: only PNG, JPEG and HEIC, and nothing too large is decoded.
func remoteImageLimitTests() async throws {
  try await rejectsOtherFormats()
  try await rejectsHugeImages()
  print("PASS: iPhone images in other formats or over the pixel limit are rejected before decoding")
}

private func batchImage(_ write: (URL) throws -> Void) throws -> (source: URL, destination: URL, cleanup: () -> Void) {
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
    "sn-security-batch-" + UUID().uuidString, isDirectory: true)
  try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
  let source = dir.appendingPathComponent("1.png")
  try write(source)
  return (source, dir.appendingPathComponent("out.png"), { try? FileManager.default.removeItem(at: dir) })
}

private func rejectsOtherFormats() async throws {
  // TIFF under a .png name.
  let file = try batchImage { url in
    guard
      let context = CGContext(
        data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
      let image = context.makeImage(),
      let out = CGImageDestinationCreateWithURL(url as CFURL, UTType.tiff.identifier as CFString, 1, nil)
    else { throw ImageLimitTestError(message: "setup: tiff") }
    CGImageDestinationAddImage(out, image, nil)
    guard CGImageDestinationFinalize(out) else { throw ImageLimitTestError(message: "setup: tiff finalize") }
  }
  defer { file.cleanup() }
  let accepted = (try? RemoteBatchReceiver.writePNG(from: file.source, to: file.destination)) != nil
  try check(!accepted, "TIFF content decoded as a batch screenshot")
}

private func rejectsHugeImages() async throws {
  // Valid 17 000 × 17 000 px PNG (zeros, about 1 MB); it must not reach the decoder.
  func crc(_ bytes: [UInt8]) -> UInt32 {
    var c: UInt32 = 0xFFFF_FFFF
    for b in bytes {
      c ^= UInt32(b)
      for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
    }
    return ~c
  }
  func be(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)] }
  func chunk(_ type: String, _ data: [UInt8]) -> [UInt8] {
    let body = Array(type.utf8) + data
    return be(UInt32(data.count)) + body + be(crc(body))
  }
  let side = 17_000
  let row = 1 + side * 3
  // Raw deflate per row inside a zlib header and Adler-32 (all zeros: a=1, b=length mod 65521).
  var deflated = [UInt8]()
  let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
  defer { stream.deallocate() }
  guard compression_stream_init(stream, COMPRESSION_STREAM_ENCODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
    throw ImageLimitTestError(message: "setup: deflate")
  }
  defer { compression_stream_destroy(stream) }
  let zeros = [UInt8](repeating: 0, count: row)
  let out = UnsafeMutablePointer<UInt8>.allocate(capacity: 1 << 16)
  defer { out.deallocate() }
  for line in 0..<side {
    try zeros.withUnsafeBufferPointer { src in
      stream.pointee.src_ptr = src.baseAddress!
      stream.pointee.src_size = row
      let flags = line == side - 1 ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
      while true {
        stream.pointee.dst_ptr = out
        stream.pointee.dst_size = 1 << 16
        let status = compression_stream_process(stream, flags)
        deflated.append(contentsOf: UnsafeBufferPointer(start: out, count: (1 << 16) - stream.pointee.dst_size))
        if status == COMPRESSION_STATUS_ERROR { throw ImageLimitTestError(message: "setup: deflate error") }
        if status == COMPRESSION_STATUS_END
          || (flags == 0 && stream.pointee.src_size == 0 && stream.pointee.dst_size > 0)
        {
          break
        }
      }
    }
  }
  let total = UInt64(side) * UInt64(row)
  let adler = UInt32((total % 65521) << 16 | 1)
  var png: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
  png += chunk("IHDR", be(UInt32(side)) + be(UInt32(side)) + [8, 2, 0, 0, 0])
  png += chunk("IDAT", [0x78, 0x9C] + deflated + be(adler))
  png += chunk("IEND", [])
  let file = try batchImage { try Data(png).write(to: $0) }
  defer { file.cleanup() }
  // Setup check: ImageIO reads it as a full-size PNG.
  let probe = CGImageSourceCreateWithURL(file.source as CFURL, nil).flatMap {
    CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any]
  }
  try check(probe?[kCGImagePropertyPixelWidth] as? Int == side, "setup: probe \(String(describing:probe))")
  let started = Date()
  let accepted = (try? RemoteBatchReceiver.writePNG(from: file.source, to: file.destination)) != nil
  let took = Date().timeIntervalSince(started)
  try check(!accepted, "17 000 px image accepted after \(String(format:"%.1f",took)) s")
  try check(took < 1, "oversized image went to the decoder (\(String(format:"%.1f",took)) s)")
}
