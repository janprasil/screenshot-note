import AVFoundation
import CoreImage
import Foundation

/// iPhone screen recording converted to the Mac's upload limits; longer than 10 min is split into 10 min parts.
enum RemoteVideo {
  /// Finished part: poster with the video and key frames side by side, a caption when there are several parts.
  struct Part {
    let poster: URL
    let caption: String?
  }

  private static let images = CIContext(options: [.cacheIntermediates: false])

  /// Part ranges in seconds; the last one may be shorter.
  /// A remainder up to 0.5 s is added to the previous part; the app takes a video up to 10 min and 0.5 s whole.
  static let tail: Double = 0.5
  static func ranges(duration: Double, part: Double = RecordingLimits.maxDuration) -> [(start: Double, end: Double)] {
    guard duration > 0, part > 0 else { return [] }
    let count = max(1, Int(((duration - tail) / part).rounded(.up)))
    return (0..<count).map { index -> (start: Double, end: Double) in
      let start = Double(index) * part
      return (start, index == count - 1 ? duration : start + part)
    }
  }

  static let maxDuration: Double = 30 * 60

  /// Converts the whole video into `directory`; posters are named by `name(index)`.
  /// The part being received has no extension; AVFoundation reads it through a hard link with the iPhone's extension.
  static func store(
    _ part: URL, fileExtension: String, into directory: URL, length: Double = RecordingLimits.maxDuration,
    name: (Int) -> String
  ) throws -> [Part] {
    let source = directory.appendingPathComponent(
      UUID().uuidString + "." + (fileExtension.lowercased() == "mov" ? "mov" : "mp4"))
    do { try fm.linkItem(at: part, to: source) } catch { try fm.copyItem(at: part, to: source) }
    defer { try? fm.removeItem(at: source) }
    let asset = AVURLAsset(url: source)
    guard asset.tracks(withMediaType: .video).first != nil else { throw CocoaError(.fileReadCorruptFile) }
    // Length of the video track, not the whole file; microphone audio may run longer.
    let duration = asset.tracks(withMediaType: .video).first!.timeRange.duration.seconds
    guard duration.isFinite, duration > 0, duration <= maxDuration else { throw CocoaError(.fileReadCorruptFile) }
    let parts = ranges(duration: duration, part: length)
    var stored: [Part] = []
    do {
      for (index, range) in parts.enumerated() {
        let poster = directory.appendingPathComponent(name(index))
        let video = directory.appendingPathComponent(UUID().uuidString + ".mp4")
        let result = try transcode(asset, from: range.start, to: range.end, output: video)
        do { try storeRecording(result, poster: poster) } catch {
          try? fm.removeItem(at: video)
          throw error
        }
        stored.append(
          Part(
            poster: poster,
            caption: parts.count > 1 ? LF("link.remote.iphoneRecordingPart", index + 1, parts.count) : nil
          ))
      }
    } catch {
      for part in stored {
        try? fm.removeItem(at: part.poster)
        for side in videoSidecars(part.poster) { try? fm.removeItem(at: side) }
      }
      throw error
    }
    return stored
  }

  /// One part: H.264 (20 fps, longer side 1920), rotated as on the iPhone, no audio.
  static func transcode(_ asset: AVAsset, from start: Double, to end: Double, output: URL) throws -> RecordingResult {
    func failure(_ error: Error? = nil) -> Error { error ?? CocoaError(.fileReadCorruptFile) }
    guard let track = asset.tracks(withMediaType: .video).first else { throw failure() }
    let oriented = track.naturalSize.applying(track.preferredTransform)
    let size = recordingSize(width: abs(oriented.width), height: abs(oriented.height))
    let scale = CGAffineTransform(
      scaleX: CGFloat(size.width) / max(abs(oriented.width), 1), y: CGFloat(size.height) / max(abs(oriented.height), 1))
    let composition = AVMutableVideoComposition()
    composition.renderSize = CGSize(width: size.width, height: size.height)
    composition.frameDuration = CMTime(value: 1, timescale: RecordingLimits.fps)
    // Converts iPhone HDR to standard colors, otherwise it would look washed out.
    composition.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
    composition.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
    composition.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
    let instruction = AVMutableVideoCompositionInstruction()
    instruction.timeRange = CMTimeRange(start: .zero, end: CMTimeMaximum(asset.duration, track.timeRange.end))
    let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
    layer.setTransform(track.preferredTransform.concatenating(scale), at: .zero)
    instruction.layerInstructions = [layer]
    composition.instructions = [instruction]

    let reader = try AVAssetReader(asset: asset)
    let origin = track.timeRange.start
    let range = CMTimeRange(
      start: origin + CMTime(seconds: start, preferredTimescale: 600),
      end: origin + CMTime(seconds: end, preferredTimescale: 600))
    reader.timeRange = range
    let frames = AVAssetReaderVideoCompositionOutput(
      videoTracks: [track], videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
    frames.videoComposition = composition
    guard reader.canAdd(frames) else { throw failure() }
    reader.add(frames)
    try? fm.removeItem(at: output)
    let writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
    var settings = recordingVideoSettings(width: size.width, height: size.height)
    settings[AVVideoColorPropertiesKey] = [
      AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
      AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
      AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
    ]
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
    input.expectsMediaDataInRealTime = false
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
    guard writer.canAdd(input) else { throw failure() }
    writer.add(input)
    writer.shouldOptimizeForNetworkUse = true
    guard reader.startReading() else { throw failure(reader.error) }
    guard writer.startWriting() else {
      reader.cancelReading()
      throw failure(writer.error)
    }
    var first: CMTime?
    var last = CMTime.zero
    var selector = KeyFrameSelector<CGImage>()
    do {
      while let sample = frames.copyNextSampleBuffer() {
        try autoreleasepool {
          guard let pixels = CMSampleBufferGetImageBuffer(sample) else { return }
          let time = sample.presentationTimeStamp
          if first == nil {
            writer.startSession(atSourceTime: time)
            first = time
          }
          last = time
          let ms = Int(((time - (first ?? time)).seconds * 1000).rounded())
          CVPixelBufferLockBaseAddress(pixels, .readOnly)
          if let base = CVPixelBufferGetBaseAddress(pixels) {
            let signature = sceneSignature(
              bgra: base, width: CVPixelBufferGetWidth(pixels), height: CVPixelBufferGetHeight(pixels),
              bytesPerRow: CVPixelBufferGetBytesPerRow(pixels))
            selector.offer(ms: ms, signature: signature) {
              let image = CIImage(cvPixelBuffer: pixels)
              return images.createCGImage(image, from: image.extent)
            }
          }
          CVPixelBufferUnlockBaseAddress(pixels, .readOnly)
          // Writing is not real-time: wait until the encoder accepts the next frame.
          while !input.isReadyForMoreMediaData {
            guard writer.status == .writing else { throw failure(writer.error) }
            usleep(2000)
          }
          guard adaptor.append(pixels, withPresentationTime: time) else { throw failure(writer.error) }
        }
      }
      guard reader.status == .completed, first != nil, let poster = selector.frames.first else {
        throw failure(reader.error)
      }
      let begin = first!
      // End of the part: its boundary, at least one frame after the last one.
      let stop = CMTimeMaximum(
        CMTimeMinimum(range.end, begin + CMTime(seconds: RecordingLimits.maxDuration + tail, preferredTimescale: 600)),
        last + CMTime(value: 1, timescale: RecordingLimits.fps))
      input.markAsFinished()
      writer.endSession(atSourceTime: stop)
      let done = DispatchSemaphore(value: 0)
      writer.finishWriting { done.signal() }
      done.wait()
      guard writer.status == .completed else { throw failure(writer.error) }
      let duration = min(
        Int(((stop - begin).seconds * 1000).rounded()), Int((RecordingLimits.maxDuration + tail) * 1000))
      selector.trim(to: RecordingLimits.frames(durationMs: duration))
      return RecordingResult(
        video: output, durationMs: max(1, duration), width: size.width, height: size.height, poster: poster.frame,
        frames: selector.frames.map { ($0.ms, $0.frame) })
    } catch {
      reader.cancelReading()
      if writer.status == .writing { writer.cancelWriting() }
      try? fm.removeItem(at: output)
      throw error
    }
  }
}
