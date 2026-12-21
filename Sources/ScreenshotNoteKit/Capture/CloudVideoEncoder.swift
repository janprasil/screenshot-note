import AVFoundation
import IOKit.ps
import os
import VideoToolbox

/// H.264 High by quality with a hard cap, no audio: the cloud standard of ADR 0009.
func cloudVideoSettings(width: Int, height: Int) -> [String: Any] {
  videoSettings(
    codec: .h264, width: width, height: height,
    compression: [
      AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
      AVVideoExpectedSourceFrameRateKey: CloudVideoEncoder.fps,
      kVTCompressionPropertyKey_DataRateLimits as String: [CloudVideoEncoder.bytesPerSecond, 1],
    ])
}
/// HEVC by quality without a bitrate cap: the original on this Mac.
func localVideoSettings(width: Int, height: Int, fps: Int32, writer: AVAssetWriter) -> [String: Any] {
  supportedVideoSettings(
    videoSettings(
      codec: .hevc, width: width, height: height,
      compression: [
        AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main_AutoLevel as String, AVVideoExpectedSourceFrameRateKey: fps,
      ]), writer: writer, bitrate: width * height * Int(fps) / 10)
}
private func videoSettings(codec: AVVideoCodecType, width: Int, height: Int, compression: [String: Any]) -> [String:
  Any]
{
  let common: [String: Any] = [
    AVVideoQualityKey: 0.6, AVVideoMaxKeyFrameIntervalDurationKey: 3, AVVideoAllowFrameReorderingKey: false,
  ]
  return [
    AVVideoCodecKey: codec, AVVideoWidthKey: width, AVVideoHeightKey: height,
    AVVideoCompressionPropertiesKey: common.merging(compression) { $1 },
    AVVideoColorPropertiesKey: [
      AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
      AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
      AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
    ],
  ]
}
/// The settings as this Mac's encoder takes them: one without constant quality (Intel) gets an average bitrate instead,
/// otherwise AVAssetWriterInput raises an exception.
func supportedVideoSettings(_ settings: [String: Any], writer: AVAssetWriter, bitrate: Int) -> [String: Any] {
  guard !writer.canApply(outputSettings: settings, forMediaType: .video),
    var compression = settings[AVVideoCompressionPropertiesKey] as? [String: Any]
  else { return settings }
  var result = settings
  compression[AVVideoQualityKey] = nil
  compression[AVVideoAverageBitRateKey] = bitrate
  result[AVVideoCompressionPropertiesKey] = compression
  return result
}

/// Cloud version of a video: frames scaled on the GPU to at most 1920 px, 30 fps, H.264 with the index at the start.
/// Fed by the recorder from the captured frames, or by `encodeCloudVideo` from a finished file. Not thread-safe.
final class CloudVideoEncoder {
  static let fps: Int32 = 30, bytesPerSecond = 500_000
  let output: URL
  private let writer: AVAssetWriter
  private let input: AVAssetWriterInput
  private let adaptor: AVAssetWriterInputPixelBufferAdaptor
  private let scaler: VTPixelTransferSession
  private var start: CMTime?
  /// 1/30 s slot of the last written frame.
  private var slot = -1
  /// The newest frame left out; written later unless another one replaces it right away, so a change is never lost.
  private var skipped: (pixels: CVPixelBuffer, time: CMTime)?

  /// width, height: size of the source frames.
  init(output: URL, width: Int, height: Int, realTime: Bool) throws {
    self.output = output
    let size = recordingSize(width: Double(width), height: Double(height))
    try? fm.removeItem(at: output)
    writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
    input = AVAssetWriterInput(
      mediaType: .video,
      outputSettings: supportedVideoSettings(
        cloudVideoSettings(width: size.width, height: size.height), writer: writer, bitrate: Self.bytesPerSecond * 4))
    input.expectsMediaDataInRealTime = realTime
    adaptor = AVAssetWriterInputPixelBufferAdaptor(
      assetWriterInput: input,
      sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        kCVPixelBufferWidthKey as String: size.width, kCVPixelBufferHeightKey as String: size.height,
        kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
      ])
    var session: VTPixelTransferSession?
    guard VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &session) == noErr, let session,
      writer.canAdd(input)
    else { throw CocoaError(.fileWriteUnknown) }
    VTSessionSetProperty(session, key: kVTPixelTransferPropertyKey_ScalingMode, value: kVTScalingMode_Normal)
    VTSessionSetProperty(
      session, key: kVTPixelTransferPropertyKey_RealTime, value: realTime ? kCFBooleanTrue : kCFBooleanFalse)
    scaler = session
    writer.add(input)
    writer.shouldOptimizeForNetworkUse = true
    guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
  }

  func isReady() throws -> Bool {
    guard writer.status == .writing else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    return input.isReadyForMoreMediaData
  }
  /// Slot of a time, with a quarter of a frame of tolerance against capture jitter.
  private func slot(at time: CMTime) -> Int {
    Int(((time - (start ?? time)).seconds * Double(Self.fps) + 0.25).rounded(.down))
  }
  func append(_ pixels: CVPixelBuffer, at time: CMTime) throws {
    if start == nil {
      writer.startSession(atSourceTime: time)
      start = time
    }
    try writeSkipped(before: slot(at: time))
    guard slot(at: time) > slot, try isReady() else {
      skipped = (pixels, time)
      return
    }
    try write(pixels, at: time)
    slot = slot(at: time)
    skipped = nil
  }
  /// Writes the skipped frame when it stayed on screen for at least one whole slot before `next`.
  private func writeSkipped(before next: Int) throws {
    guard let frame = skipped, let start else { return }
    let own = max(slot + 1, slot(at: frame.time))
    guard own < next, try isReady() else { return }
    try write(
      frame.pixels, at: CMTimeMaximum(frame.time, start + CMTime(value: CMTimeValue(slot + 1), timescale: Self.fps)))
    slot = own
    skipped = nil
  }
  private func write(_ pixels: CVPixelBuffer, at time: CMTime) throws {
    var scaled: CVPixelBuffer?
    guard let pool = adaptor.pixelBufferPool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &scaled) == noErr,
      let scaled, VTPixelTransferSessionTransferImage(scaler, from: pixels, to: scaled) == noErr,
      adaptor.append(scaled, withPresentationTime: time)
    else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
  }
  func finish(at end: CMTime) async throws {
    // The last change on screen must not be lost because the encoder is still busy.
    while try skipped != nil && !isReady() { try await Task.sleep(nanoseconds: 2_000_000) }
    // The end of the video closes the last slot.
    try writeSkipped(before: slot(at: end) + 1)
    input.markAsFinished()
    writer.endSession(atSourceTime: end)
    await writer.finishWriting()
    guard writer.status == .completed else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
  }
  func cancel() {
    if writer.status == .writing { writer.cancelWriting() }
    try? fm.removeItem(at: output)
  }
}

/// Computes the cloud version from a finished video; started over after an error or a quit. `paused` is asked before
/// the start and about once a second of video, so the user's Mac is left alone when it needs its power elsewhere.
/// `layer` = annotations drawn into it.
func encodeCloudVideo(
  _ source: URL, layer: VideoLayer? = nil, to output: URL, paused: () -> Bool = { backgroundEncodingPaused() },
  pauseCheck: UInt64 = 5_000_000_000
) async throws {
  func waitWhilePaused() async throws { while paused() { try await Task.sleep(nanoseconds: pauseCheck) } }
  try await waitWhilePaused()
  let asset = AVURLAsset(url: source)
  guard let track = asset.tracks(withMediaType: .video).first else { throw CocoaError(.fileReadCorruptFile) }
  let reader = try AVAssetReader(asset: asset)
  let frames = AVAssetReaderTrackOutput(
    track: track,
    outputSettings: [
      kCVPixelBufferPixelFormatTypeKey as String: layer == nil
        ? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange : kCVPixelFormatType_32BGRA
    ])
  // A frame that is drawn into must not share the decoder's buffer.
  frames.alwaysCopiesSampleData = layer != nil
  guard reader.canAdd(frames) else { throw CocoaError(.fileReadCorruptFile) }
  reader.add(frames)
  let encoder = try CloudVideoEncoder(
    output: output, width: Int(track.naturalSize.width), height: Int(track.naturalSize.height), realTime: false)
  do {
    guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadCorruptFile) }
    var count = 0
    var start: CMTime?
    while let sample = autoreleasepool(invoking: { frames.copyNextSampleBuffer() }) {
      guard let pixels = sample.imageBuffer else { continue }
      while try !encoder.isReady() { try await Task.sleep(nanoseconds: 2_000_000) }
      let time = sample.presentationTimeStamp
      start = start ?? time
      try autoreleasepool {
        try layer?.draw(into: pixels, at: (time - (start ?? time)).seconds * 1000)
        try encoder.append(pixels, at: time)
      }
      count += 1
      if count % 30 == 0 { try await waitWhilePaused() }
    }
    guard reader.status == .completed, count > 0 else { throw reader.error ?? CocoaError(.fileReadCorruptFile) }
    while try !encoder.isReady() { try await Task.sleep(nanoseconds: 2_000_000) }
    try await encoder.finish(at: track.timeRange.end)
  } catch {
    reader.cancelReading()
    encoder.cancel()
    throw error
  }
}

/// A recording is being set up, made or finished; written by `RecordingController`, read from the background encoder.
let recordingInProgress = OSAllocatedUnfairLock(initialState: false)
/// Background encoding waits while a recording runs, in Low Power Mode, on a hot Mac and on battery under 20 %
/// (`battery` nil = on power).
func backgroundEncodingPaused(
  recording: Bool = recordingInProgress.withLock { $0 },
  lowPower: Bool = ProcessInfo.processInfo.isLowPowerModeEnabled,
  thermal: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState, battery: Int? = batteryLevel()
) -> Bool {
  recording || lowPower || thermal.rawValue >= ProcessInfo.ThermalState.serious.rawValue || (battery ?? 100) < 20
}
/// Battery charge in percent while the Mac runs on it; nil on power or without a battery.
func batteryLevel() -> Int? {
  guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
    IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? == kIOPSBatteryPowerValue,
    let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef]
  else { return nil }
  return sources.lazy.compactMap {
    (IOPSGetPowerSourceDescription(info, $0)?.takeUnretainedValue() as? [String: Any])?[kIOPSCurrentCapacityKey] as? Int
  }.first
}

/// The web takes only H.264 up to 1920 px; anything else needs a cloud version. An unreadable file is left to the server.
func needsCloudVersion(_ video: URL) -> Bool {
  guard let track = AVURLAsset(url: video).tracks(withMediaType: .video).first else { return false }
  let codecs = (track.formatDescriptions as! [CMFormatDescription]).map(CMFormatDescriptionGetMediaSubType)
  return codecs != [kCMVideoCodecType_H264]
    || Int(max(abs(track.naturalSize.width), abs(track.naturalSize.height))) > RecordingLimits.maxSide
}
