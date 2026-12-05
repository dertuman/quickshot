import AVFoundation
import ScreenCaptureKit
import VideoToolbox

/// Standard keeps files small for pasting anywhere; High is for music and anything with motion:
/// HEVC at several times the bitrate. Both record 60 fps with full-band audio.
enum RecordingQuality: String {
    case standard, high
    private static let key = "recordQuality"
    static var saved: RecordingQuality {
        get { RecordingQuality(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .standard }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: key) }
    }
}

/// Writes stream samples to an MP4 as they arrive: hardware-encoded video plus one track per audio source.
/// With both mic and computer audio, the sources are kept lossless (PCM) while recording and mixed into one
/// AAC track at the end, so the sound is encoded once. Only audio is processed there (video is copied), so
/// saving takes about a second per few minutes recorded.
/// Video and audio may be appended from different queues.
final class RecordingWriter {
    struct Stats {
        var complete = 0, idle = 0, written = 0, droppedBusy = 0, paced = 0, held = 0
        var audio: [SCStreamOutputType: (buffers: Int, dropped: Int)] = [:]
        var dictionary: [String: Any] {
            ["frames": complete, "idle": idle, "written": written, "dropped_busy": droppedBusy, "paced": paced, "held": held,
             "audio": Dictionary(uniqueKeysWithValues: audio.map { ($0.key == .microphone ? "mic" : "system",
                                                                    ["buffers": $0.value.buffers, "dropped": $0.value.dropped]) })]
        }
    }

    let codec: AVVideoCodecType
    let bitrate: Int
    private let url: URL
    private let raw: URL
    private let keepTracks: Bool
    private let writer: AVAssetWriter
    private let video: AVAssetWriterInput
    private var audio: [SCStreamOutputType: AVAssetWriterInput] = [:]
    private let lock = NSLock()
    private var started = false
    private var finishing = false
    private(set) var stats = Stats()
    // Pacing: one frame per slot on a fixed grid (see `pace`).
    private var period = CMTime.invalid, half = CMTime.zero
    private var slot = CMTime.invalid
    private var held: CMSampleBuffer?
    private var heldGeneration = 0
    private let timer = DispatchQueue(label: "quickshot.recording.pace", qos: .userInteractive)

    static func plan(size: CGSize, quality: RecordingQuality) -> (AVVideoCodecType, Int) {
        let pixels = Double(size.width * size.height)
        // The hardware H.264 encoder stops at 4096 pixels wide or high; above that only HEVC stays in hardware.
        if quality == .high { return (.hevc, Int(min(pixels * 6, 150_000_000))) }
        if max(size.width, size.height) > 4096 { return (.hevc, Int(pixels * 1.5)) }
        return (.h264, Int(pixels * 2))
    }

    init(url: URL, size: CGSize, system: Bool, mic: Bool, quality: RecordingQuality = .standard,
         keepTracks: Bool = false) throws {
        self.url = url
        self.keepTracks = keepTracks
        let mixLater = system && mic
        raw = url.deletingPathExtension().appendingPathExtension("tracks.mov")
        writer = try AVAssetWriter(outputURL: mixLater ? raw : url, fileType: mixLater ? .mov : .mp4)
        (codec, bitrate) = Self.plan(size: size, quality: quality)
        var compression: [String: Any] = [
            AVVideoAverageBitRateKey: bitrate,
            AVVideoExpectedSourceFrameRateKey: 60,
            AVVideoMaxKeyFrameIntervalDurationKey: 2,
            // No B-frames: the encoder hands each frame back sooner and holds fewer capture buffers.
            AVVideoAllowFrameReorderingKey: false,
        ]
        compression[AVVideoProfileLevelKey] = codec == .hevc ? kVTProfileLevel_HEVC_Main_AutoLevel as String
                                                               : AVVideoProfileLevelH264HighAutoLevel
        video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: codec,
            AVVideoWidthKey: size.width,
            AVVideoHeightKey: size.height,
            AVVideoCompressionPropertiesKey: compression,
            AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                                        AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                                        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2],
            AVVideoEncoderSpecificationKey: [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String: true],
        ])
        video.expectsMediaDataInRealTime = true
        writer.add(video)
        for (on, type, channels) in [(system, SCStreamOutputType.audio, 2), (mic, .microphone, 1)] where on {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: mixLater ? Self.pcm(channels: channels) : Self.aac(channels: channels))
            input.expectsMediaDataInRealTime = true
            writer.add(input)
            audio[type] = input
            stats.audio[type] = (0, 0)
        }
    }

    /// AAC at its top rate keeps everything up to 20 kHz (at 128 kbps it cuts off around 17 kHz).
    private static func aac(channels: Int) -> [String: Any] {
        [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48000,
         AVNumberOfChannelsKey: channels, AVEncoderBitRateKey: 160_000 * channels]
    }

    private static func pcm(channels: Int) -> [String: Any] {
        [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000, AVNumberOfChannelsKey: channels,
         AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false]
    }

    func append(_ buffer: CMSampleBuffer, type: SCStreamOutputType) {
        guard buffer.isValid, writer.status != .failed else { return }
        lock.lock()
        defer { lock.unlock() }
        guard !finishing else { return }
        if type == .screen {
            // ScreenCaptureKit also sends idle and blank frames; only complete ones carry new pixels.
            guard let info = (CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
                  let raw = info[.status] as? Int, let status = SCFrameStatus(rawValue: raw) else { return }
            if status != .complete {
                if status == .idle { stats.idle += 1 }
                return
            }
            stats.complete += 1
            if !started {
                started = writer.startWriting()
                writer.startSession(atSourceTime: buffer.presentationTimeStamp)
            }
            place(buffer)
        } else if started, let input = audio[type] {
            stats.audio[type]?.buffers += 1
            if input.isReadyForMoreMediaData { input.append(buffer) } else { stats.audio[type]?.dropped += 1 }
        }
    }

    /// Turn a stream that delivers every display refresh (`refresh` seconds apart) into one frame every
    /// `period` seconds on a fixed grid, so playback is even. Each slot takes the frame that lands on it;
    /// one the stream missed takes the frame held back just before it, rather than leaving a gap.
    func pace(period: Double, refresh: Double) {
        lock.lock()
        defer { lock.unlock() }
        guard period > refresh * 1.5 else { return }
        self.period = CMTime(seconds: period, preferredTimescale: 600_000)
        half = CMTime(seconds: refresh / 2, preferredTimescale: 600_000)
    }

    private func place(_ buffer: CMSampleBuffer) {
        guard period.isValid else { return writeVideo(buffer) }
        let pts = buffer.presentationTimeStamp
        guard slot.isValid else {
            writeVideo(buffer)
            slot = pts + period
            return
        }
        while true {
            if pts < slot - half { return hold(buffer) }
            if pts < slot + half { return writeSlot(buffer) }
            // The stream skipped this slot: fill it with the held frame, or leave it if the screen was still.
            if let held { writeSlot(held) } else { slot = slot + period }
        }
    }

    private func writeSlot(_ buffer: CMSampleBuffer) {
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: slot, decodeTimeStamp: .invalid)
        var copy: CMSampleBuffer?
        if CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: buffer, sampleTimingEntryCount: 1,
                                                 sampleTimingArray: &timing, sampleBufferOut: &copy) == noErr, let copy {
            if buffer === held { stats.held += 1; held = nil }
            writeVideo(copy)
        }
        slot = slot + period
    }

    private func writeVideo(_ buffer: CMSampleBuffer) {
        if held != nil { stats.paced += 1; held = nil }
        // A busy encoder is the only reason to drop a frame; it is counted so a benchmark can see it.
        if video.isReadyForMoreMediaData, video.append(buffer) { stats.written += 1 } else { stats.droppedBusy += 1 }
    }

    /// Keep a frame that came between slots. A newer one replaces it; if none arrives for the next slot
    /// (the screen went still), it fills that slot, so the video never stops on stale pixels.
    private func hold(_ buffer: CMSampleBuffer) {
        if held != nil { stats.paced += 1 }
        held = buffer
        heldGeneration += 1
        let generation = heldGeneration
        timer.asyncAfter(deadline: .now() + period.seconds + half.seconds * 2 + 0.004) { [weak self] in
            guard let self else { return }
            lock.lock()
            defer { lock.unlock() }
            guard !finishing, generation == heldGeneration, let held else { return }
            writeSlot(held)
        }
    }

    func finish(_ done: @escaping (Error?) -> Void) {
        lock.lock()
        finishing = true
        lock.unlock()
        guard started else { return done(writer.error ?? CocoaError(.fileWriteUnknown)) }
        video.markAsFinished()
        audio.values.forEach { $0.markAsFinished() }
        writer.finishWriting { [self] in
            guard writer.status == .completed else { return done(writer.error) }
            guard audio.count > 1 else { return done(nil) }
            Task {
                do { try await mix() } catch { done(error); return }
                if !keepTracks { try? FileManager.default.removeItem(at: raw) }
                done(nil)
            }
        }
    }

    /// Copies the video and mixes every audio track into one AAC track, so any player hears both.
    /// A limiter keeps loud music plus the mic from clipping.
    private func mix() async throws {
        let asset = AVURLAsset(url: raw)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw CocoaError(.fileReadCorruptFile) }
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        let reader = try AVAssetReader(asset: asset)
        let videoOut = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        videoOut.alwaysCopiesSampleData = false
        let audioOut = AVAssetReaderAudioMixOutput(audioTracks: audioTracks, audioSettings: Self.pcm(channels: 2))
        reader.add(videoOut)
        reader.add(audioOut)

        let out = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let videoIn = AVAssetWriterInput(mediaType: .video, outputSettings: nil,
                                         sourceFormatHint: try await track.load(.formatDescriptions).first)
        let audioIn = AVAssetWriterInput(mediaType: .audio, outputSettings: Self.aac(channels: 2))
        out.add(videoIn)
        out.add(audioIn)
        guard reader.startReading(), out.startWriting() else { throw reader.error ?? out.error ?? CocoaError(.fileWriteUnknown) }
        out.startSession(atSourceTime: .zero)

        let limiter = Limiter()
        await withTaskGroup(of: Void.self) { group in
            for (input, output, name) in [(videoIn, videoOut as AVAssetReaderOutput, "video"), (audioIn, audioOut, "audio")] {
                group.addTask {
                    await withCheckedContinuation { (finished: CheckedContinuation<Void, Never>) in
                        input.requestMediaDataWhenReady(on: DispatchQueue(label: "quickshot.mix.\(name)", qos: .userInitiated)) {
                            while input.isReadyForMoreMediaData {
                                guard let sample = output.copyNextSampleBuffer(),
                                      input.append(name == "audio" ? limiter.process(sample) : sample) else {
                                    input.markAsFinished()
                                    finished.resume()
                                    return
                                }
                            }
                        }
                    }
                }
            }
        }
        guard reader.status == .completed else { out.cancelWriting(); throw reader.error ?? CocoaError(.fileReadUnknown) }
        await out.finishWriting()
        guard out.status == .completed else { throw out.error ?? CocoaError(.fileWriteUnknown) }
    }
}

/// Peak limiter for interleaved float audio: instant attack, 80 ms release, ceiling just under full scale.
/// Below the ceiling it does nothing, so normal levels pass untouched.
final class Limiter {
    private var gain: Float = 1
    private let ceiling: Float = 0.97
    private let release: Float = 1 - expf(-1 / (0.08 * 48000))

    func process(_ sample: CMSampleBuffer) -> CMSampleBuffer {
        guard let fd = sample.formatDescription, let asbd = fd.audioStreamBasicDescription,
              asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0, asbd.mBitsPerChannel == 32 else { return sample }
        let frames = CMSampleBufferGetNumSamples(sample)
        let channels = Int(asbd.mChannelsPerFrame)
        let format = AVAudioFormat(cmAudioFormatDescription: fd)
        guard frames > 0, channels > 0, let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else { return sample }
        pcm.frameLength = AVAudioFrameCount(frames)
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: Int32(frames), into: pcm.mutableAudioBufferList) == noErr,
              let data = UnsafeMutableAudioBufferListPointer(pcm.mutableAudioBufferList).first?.mData else { return sample }
        let p = data.assumingMemoryBound(to: Float.self)
        var touched = false
        for i in 0..<frames {
            var peak: Float = 0
            for c in 0..<channels { peak = max(peak, abs(p[i * channels + c])) }
            let need: Float = peak * gain > ceiling ? ceiling / peak : 1
            gain = need < gain ? need : gain + (1 - gain) * release
            if gain < 0.9999 {
                touched = true
                for c in 0..<channels { p[i * channels + c] *= gain }
            }
        }
        guard touched else { return sample }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(asbd.mSampleRate)),
                                        presentationTimeStamp: sample.presentationTimeStamp, decodeTimeStamp: .invalid)
        var out: CMSampleBuffer?
        guard CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil, refcon: nil,
                                   formatDescription: fd, sampleCount: frames, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                   sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &out) == noErr, let out,
              CMSampleBufferSetDataBufferFromAudioBufferList(out, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
                                                             flags: 0, bufferList: pcm.audioBufferList) == noErr else { return sample }
        return out
    }
}

/// Capture tuning, normally left alone; automation can change it to compare settings.
struct RecordingOptions {
    /// Frames ScreenCaptureKit may deliver per second; 0 picks the steadiest rate near 60 for the display.
    var captureFPS: Double = 0
    /// Capture buffers in flight (3 to 8). 8 measured no better than 6 at 6K, and costs another 60 MB there.
    var queueDepth = 6
    /// Keep the separate lossless sources next to the MP4 (both mic and computer audio only).
    var keepTracks = false
}
