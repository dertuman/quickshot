// Recording benchmark for QuickShot. Two modes:
//
//   qsbench pattern --display ID --log FILE [--audio-uid UID]
//     Covers one display with a scrolling full-screen picture that changes every frame, a 24-bit frame
//     counter barcode and a flash block once a second. Plays white noise with a short 3 kHz burst on
//     every flash, to an output device (BlackHole by default, so nothing is heard). Runs until SIGINT or
//     SIGTERM, then writes which counters it drew and how many display frames it missed (Mac stutter).
//
//   qsbench analyze FILE.mp4|.mov [--pattern FILE] [--json FILE]
//     Reads the barcode from every recorded frame: dropped and duplicated frames, timing jitter.
//     Audio: bandwidth against the flat white noise source, comb ripple, clipping, dropouts, level drift,
//     and A/V offset and drift between each flash and its burst.
//
// Build: swiftc -O -o build/qsbench tests/bench/qsbench.swift

import Cocoa
import AVFoundation
import Accelerate
import CoreAudio
import QuartzCore

let args = CommandLine.arguments
func arg(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}
func die(_ s: String) -> Never { FileHandle.standardError.write((s + "\n").data(using: .utf8)!); exit(2) }

var hz = 60.0  // pattern frames per second: the display's refresh rate
let bits = 24
let blocksAcross = 48.0  // barcode block = frame width / 48

// MARK: - Pattern

final class Noise {
    var state: UInt64 = 0x9E3779B97F4A7C15
    @inline(__always) func next() -> Float {
        state ^= state << 13; state ^= state >> 7; state ^= state << 17
        return Float(Int64(bitPattern: state) >> 11) / Float(1 << 52)  // -1...1
    }
}

func deviceID(uid: String) -> AudioDeviceID? {
    var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                             mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size)
    var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
    AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids)
    for id in ids {
        var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID,
                                           mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var s = UInt32(MemoryLayout<CFString>.size)
        var name: Unmanaged<CFString>?
        if AudioObjectGetPropertyData(id, &a, 0, nil, &s, &name) == noErr, let n = name?.takeRetainedValue() as String?, n == uid { return id }
    }
    return nil
}

final class Pattern: NSObject {
    let window: NSWindow
    let scroller = CALayer()
    var blocks: [CALayer] = []
    let flash = CALayer()
    var t0: CFTimeInterval = 0
    var last = -1
    var drawn: [Int] = []
    var missed = 0
    var intervals: [Double] = []
    var lastTime: CFTimeInterval = 0
    let engine = AVAudioEngine()
    let logURL: URL
    var link: CADisplayLink?

    init(screen: NSScreen, log: URL, audioUID: String) {
        logURL = log
        window = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false, screen: screen)
        super.init()
        window.setFrame(screen.frame, display: false)
        window.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue - 1)
        window.ignoresMouseEvents = true
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        window.isOpaque = true
        window.backgroundColor = .black
        window.animationBehavior = .none
        let view = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
        view.wantsLayer = true
        let root = view.layer!
        root.backgroundColor = NSColor.black.cgColor
        let w = screen.frame.width, h = screen.frame.height, scale = screen.backingScaleFactor

        // A busy picture twice as wide as the screen, scrolled every frame, so every pixel changes
        // the way playing video does.
        let pw = Int(w * 2 * scale), ph = Int(h * scale)
        let ctx = CGContext(data: nil, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue)!
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<1400 {
            ctx.setFillColor(CGColor(srgbRed: .random(in: 0...1, using: &rng), green: .random(in: 0...1, using: &rng),
                                     blue: .random(in: 0...1, using: &rng), alpha: .random(in: 0.4...1, using: &rng)))
            let r = CGRect(x: .random(in: 0...Double(pw), using: &rng), y: .random(in: 0...Double(ph), using: &rng),
                           width: .random(in: 20...600, using: &rng), height: .random(in: 20...400, using: &rng))
            if Bool.random(using: &rng) { ctx.fillEllipse(in: r) } else { ctx.fill(r) }
        }
        scroller.contents = ctx.makeImage()
        scroller.contentsScale = scale
        scroller.frame = CGRect(x: 0, y: 0, width: w * 2, height: h)
        scroller.actions = ["position": NSNull(), "bounds": NSNull()]
        root.addSublayer(scroller)

        // Barcode: white guard, black guard, 24 bits most significant first, gap, flash.
        let b = w / blocksAcross
        for i in 0..<(bits + 2) {
            let l = CALayer()
            l.frame = CGRect(x: Double(i) * b, y: h - b, width: b, height: b)
            l.backgroundColor = (i == 0 ? NSColor.white : NSColor.black).cgColor
            l.actions = ["backgroundColor": NSNull()]
            root.addSublayer(l)
            blocks.append(l)
        }
        flash.frame = CGRect(x: Double(bits + 3) * b, y: h - b, width: b, height: b)
        flash.backgroundColor = NSColor.black.cgColor
        flash.actions = ["backgroundColor": NSNull()]
        root.addSublayer(flash)
        window.contentView = view
        startAudio(uid: audioUID)
    }

    func startAudio(uid: String) {
        if var id = deviceID(uid: uid), let unit = engine.outputNode.audioUnit {
            AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                 &id, UInt32(MemoryLayout<AudioDeviceID>.size))
        } else { die("Output device \(uid) not found; refusing to play test noise on speakers") }
        let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
        let noise = Noise()
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let ticksToSeconds = Double(timebase.numer) / Double(timebase.denom) / 1e9
        let source = AVAudioSourceNode(format: format) { [unowned self] _, ts, count, abl -> OSStatus in
            let list = UnsafeMutableAudioBufferListPointer(abl)
            let start = Double(ts.pointee.mHostTime) * ticksToSeconds - self.t0
            for i in 0..<Int(count) {
                let t = start + Double(i) / 48000
                var v = noise.next() * 0.1                                   // about -25 dBFS RMS, flat to 24 kHz
                let f = t - floor(t)
                if self.t0 > 0, t > 0, f < 0.010 { v += Float(sin(2 * .pi * 3000 * t)) * 0.45 }
                for b in list { b.mData!.assumingMemoryBound(to: Float.self)[i] = v }
            }
            return noErr
        }
        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: format)
        do { try engine.start() } catch { die("audio: \(error)") }
    }

    func start() {
        window.orderFrontRegardless()
        t0 = CACurrentMediaTime() + 0.5
        let link = window.contentView!.displayLink(target: self, selector: #selector(tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: Float(hz), maximum: Float(hz), preferred: Float(hz))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @objc func tick(_ link: CADisplayLink) {
        let n = Int(((link.targetTimestamp - t0) * hz).rounded())
        if lastTime > 0 { intervals.append(link.targetTimestamp - lastTime) }
        lastTime = link.targetTimestamp
        guard n >= 0, n != last else { return }
        if last >= 0, n > last + 1 { missed += n - last - 1 }
        last = n
        drawn.append(n)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let w = window.frame.width
        scroller.position = CGPoint(x: w - CGFloat((n * 7) % Int(w)), y: scroller.position.y)
        for i in 0..<bits {
            let on = (n >> (bits - 1 - i)) & 1 == 1
            blocks[i + 2].backgroundColor = (on ? NSColor.white : NSColor.black).cgColor
        }
        flash.backgroundColor = (n % Int(hz) == 0 ? NSColor.white : NSColor.black).cgColor
        CATransaction.commit()
    }

    func finish() {
        link?.invalidate()
        engine.stop()
        let sorted = intervals.sorted()
        let p = { (q: Double) in sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * q))] * 1000 }
        let log: [String: Any] = ["drawn": drawn, "hz": hz, "missed": missed, "frames": drawn.count,
                                  "interval_ms_p50": p(0.5), "interval_ms_p99": p(0.99), "interval_ms_max": (sorted.last ?? 0) * 1000]
        try? JSONSerialization.data(withJSONObject: log).write(to: logURL)
        window.orderOut(nil)
    }
}

func runPattern() {
    guard let d = arg("--display").flatMap(UInt32.init), let log = arg("--log") else { die("pattern --display ID --log FILE") }
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    guard let screen = NSScreen.screens.first(where: {
        ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == d }) else { die("no display \(d)") }
    hz = arg("--hz").flatMap(Double.init) ?? Double(screen.maximumFramesPerSecond)
    let p = Pattern(screen: screen, log: URL(fileURLWithPath: log), audioUID: arg("--audio-uid") ?? "BlackHole2ch_UID")
    p.start()
    var sources: [DispatchSourceSignal] = []
    for sig in [SIGINT, SIGTERM] {
        signal(sig, SIG_IGN)
        let s = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        s.setEventHandler { p.finish(); exit(0) }
        s.resume()
        sources.append(s)
    }
    app.run()
}

// MARK: - Analysis

struct Fit { var a = 0.0, b = 0.0 }  // y = a + b x
func linfit(_ xs: [Double], _ ys: [Double]) -> Fit {
    let n = Double(xs.count)
    guard n >= 2 else { return Fit(a: ys.first ?? 0, b: 0) }
    let mx = xs.reduce(0, +) / n, my = ys.reduce(0, +) / n
    var sxy = 0.0, sxx = 0.0
    for i in 0..<xs.count { sxy += (xs[i] - mx) * (ys[i] - my); sxx += (xs[i] - mx) * (xs[i] - mx) }
    let b = sxx == 0 ? 0 : sxy / sxx
    return Fit(a: my - b * mx, b: b)
}
func round2(_ x: Double) -> Double { (x * 100).rounded() / 100 }

func analyzeVideo(_ asset: AVURLAsset, drawn: Set<Int>?) async throws -> ([String: Any], Fit?, [Int: Double]) {
    guard let track = try await asset.loadTracks(withMediaType: .video).first else { return (["error": "no video"], nil, [:]) }
    let fmt = try await track.load(.formatDescriptions).first
    let codec = fmt.map { CMFormatDescriptionGetMediaSubType($0) }.map { c in
        String(bytes: [24, 16, 8, 0].map { UInt8((c >> $0) & 0xff) }, encoding: .ascii) ?? "?" } ?? "?"
    let size = try await track.load(.naturalSize)
    let bitrate = try await track.load(.estimatedDataRate)
    let reader = try AVAssetReader(asset: asset)
    let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
    out.alwaysCopiesSampleData = false
    reader.add(out)
    reader.startReading()
    var pts: [Double] = [], counters: [Int?] = [], flashes: [Bool] = []
    while let s = out.copyNextSampleBuffer() {
        guard let px = CMSampleBufferGetImageBuffer(s) else { continue }
        pts.append(s.presentationTimeStamp.seconds)
        CVPixelBufferLockBaseAddress(px, .readOnly)
        let base = CVPixelBufferGetBaseAddressOfPlane(px, 0)!.assumingMemoryBound(to: UInt8.self)
        let rowBytes = CVPixelBufferGetBytesPerRowOfPlane(px, 0)
        let w = Double(CVPixelBufferGetWidthOfPlane(px, 0))
        let b = w / blocksAcross
        func lit(_ i: Int) -> Bool {
            // Average a small patch at the block center.
            let cx = Int((Double(i) + 0.5) * b), cy = Int(0.5 * b), r = max(1, Int(b / 6))
            var sum = 0, n = 0
            for y in stride(from: cy - r, through: cy + r, by: max(1, r / 2)) {
                for x in stride(from: cx - r, through: cx + r, by: max(1, r / 2)) { sum += Int(base[y * rowBytes + x]); n += 1 }
            }
            return sum / n > 126
        }
        if lit(0) && !lit(1) {
            var n = 0
            for i in 0..<bits { n = (n << 1) | (lit(i + 2) ? 1 : 0) }
            counters.append(n)
        } else { counters.append(nil) }
        flashes.append(lit(bits + 3))
        CVPixelBufferUnlockBaseAddress(px, .readOnly)
    }
    if reader.status == .failed { throw reader.error! }
    if ProcessInfo.processInfo.environment["QSBENCH_DUMP"] != nil {
        for i in 0..<pts.count { FileHandle.standardError.write("\(String(format: "%.4f", pts[i])) \(counters[i].map(String.init) ?? "-")\n".data(using: .utf8)!) }
    }

    // Output frames come every `step` pattern frames (2 for a 120 Hz pattern recorded at 60 fps).
    // Same choice as QuickShot: the even cadence closest to 60 fps.
    let low = max(1, (hz / 60).rounded(.down))
    let step = Int(abs(log(hz / low / 60)) <= abs(log(hz / (low + 1) / 60)) ? low : low + 1)
    var dropped = 0, dups = 0, backwards = 0, unreadable = 0, missedByPattern = 0, uneven = 0
    var prev: Int?
    var xs: [Double] = [], ys: [Double] = []
    var seen = Set<Int>()
    for (i, c) in counters.enumerated() {
        guard let c else { unreadable += 1; continue }
        if let p = prev {
            if c == p { dups += 1 }
            else if c < p { backwards += 1 }
            else {
                // Pattern frames that were never drawn are not the recorder's fault.
                let notDrawn = drawn.map { d in ((p + 1)..<c).filter { !d.contains($0) }.count } ?? 0
                missedByPattern += notDrawn
                let d = c - p - notDrawn
                if d != step { uneven += 1 }
                dropped += max(0, Int((Double(d) / Double(step)).rounded()) - 1)
            }
        }
        if c != prev { xs.append(Double(c)); ys.append(pts[i]) }
        prev = c
        seen.insert(c)
    }
    let fit = linfit(xs, ys)
    var resid: [Double] = []
    for i in 0..<xs.count { resid.append(abs(ys[i] - (fit.a + fit.b * xs[i])) * 1000) }
    resid.sort()
    var gaps: [Double] = []
    for i in 1..<max(1, pts.count) { gaps.append((pts[i] - pts[i - 1]) * 1000) }
    gaps.sort()
    let periodMs = Double(step) / hz * 1000
    let first = counters.compactMap { $0 }.first ?? 0, last = counters.compactMap { $0 }.last ?? 0
    let span = last - first + 1
    // Flash time per second: the fitted time of counter 60k (robust to that one frame being dropped).
    var flashTimes: [Int: Double] = [:]
    let perSecond = Int(hz)
    if xs.count > 10 { for k in (first / perSecond + 1)...max(first / perSecond + 1, last / perSecond) { flashTimes[k] = fit.a + fit.b * Double(k * perSecond) } }
    let readable = counters.count - unreadable
    let result: [String: Any] = [
        "codec": codec, "width": Int(size.width), "height": Int(size.height), "mbps": round2(Double(bitrate) / 1e6),
        "frames": counters.count, "unreadable": unreadable, "span_frames": span,
        "pattern_hz": hz, "dropped": dropped, "dropped_pct": round2(Double(dropped) / Double(max(1, span / step)) * 100), "step": step,
        "duplicates": dups, "uneven": uneven, "backwards": backwards, "pattern_missed": missedByPattern,
        "fps": round2(Double(readable) / max(0.001, (pts.last ?? 0) - (pts.first ?? 0)) ),
        "gap_ms_p99": round2(gaps.isEmpty ? 0 : gaps[min(gaps.count - 1, Int(Double(gaps.count) * 0.99))]),
        "gap_ms_max": round2(gaps.last ?? 0),
        "jitter_ms_p99": round2(resid.isEmpty ? 0 : resid[min(resid.count - 1, Int(Double(resid.count) * 0.99))]),
        // Timing only (ignores what the pattern drew): gaps longer than one output frame, and the frames they lose.
        "late_frames": gaps.filter { $0 > 1.5 * periodMs }.count,
        "missed_slots": gaps.map { max(0, Int(($0 / periodMs).rounded()) - 1) }.reduce(0, +),
    ]
    _ = seen
    return (result, xs.count > 10 ? fit : nil, flashTimes)
}

func readAudio(_ asset: AVURLAsset, track: AVAssetTrack) async throws -> (samples: [Float], rate: Double, start: Double, channels: Int, codec: String, kbps: Double) {
    let fmt = try await track.load(.formatDescriptions).first
    let asbd = fmt?.audioStreamBasicDescription
    let c = asbd?.mFormatID ?? 0
    let codec = String(bytes: [24, 16, 8, 0].map { UInt8((c >> $0) & 0xff) }, encoding: .ascii) ?? "?"
    let channels = Int(asbd?.mChannelsPerFrame ?? 2)
    let rate = asbd?.mSampleRate ?? 48000
    let kbps = Double(try await track.load(.estimatedDataRate)) / 1000
    let reader = try AVAssetReader(asset: asset)
    let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
        AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
        AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false])
    reader.add(out)
    reader.startReading()
    var mono: [Float] = []
    var start: Double?
    while let s = out.copyNextSampleBuffer() {
        if start == nil { start = s.presentationTimeStamp.seconds }
        let ch = Int(s.formatDescription?.audioStreamBasicDescription?.mChannelsPerFrame ?? UInt32(channels))
        try s.withAudioBufferList { list, _ in
            for b in list {
                let p = b.mData!.assumingMemoryBound(to: Float.self)
                let frames = Int(b.mDataByteSize) / 4 / ch
                for i in 0..<frames {
                    var v: Float = 0
                    for k in 0..<ch { v += p[i * ch + k] }
                    mono.append(v / Float(ch))
                }
            }
        }
    }
    return (mono, rate, start ?? 0, channels, codec, kbps)
}

func analyzeAudio(_ x: [Float], rate: Double, start: Double, flashTimes: [Int: Double]) -> [String: Any] {
    guard x.count > Int(rate) else { return ["error": "too short"] }
    let win = Int(rate / 1000)  // 1 ms
    var rms: [Float] = []
    var i = 0
    while i + win <= x.count {
        var r: Float = 0
        x.withUnsafeBufferPointer { vDSP_rmsqv($0.baseAddress! + i, 1, &r, vDSP_Length(win)) }
        rms.append(r); i += win
    }
    let sortedRms = rms.sorted()
    let floor = sortedRms[sortedRms.count / 2], peak = sortedRms[Int(Double(sortedRms.count) * 0.999)]
    let threshold = peak > floor * 2.5 ? (floor * peak).squareRoot() : .greatestFiniteMagnitude
    // Burst onsets (1 ms resolution, refined to the sample where the level first crosses).
    var onsets: [Double] = []
    var j = 0
    while j < rms.count {
        // A burst lasts 10 ms; a 1 ms noise peak over the threshold is not one.
        if peak > floor * 2.5, j + 6 <= rms.count, rms[j..<(j + 6)].allSatisfy({ $0 > threshold }) {
            onsets.append(start + Double(j * win) / rate)
            j += Int(0.5 * 1000)
        } else { j += 1 }
    }
    var offsets: [(Double, Double)] = []
    for t in onsets {
        if let (_, v) = flashTimes.min(by: { abs($0.value - t) < abs($1.value - t) }), abs(v - t) < 0.4 {
            offsets.append((v, (t - v) * 1000))
        }
    }
    if ProcessInfo.processInfo.environment["QSBENCH_DUMP"] != nil { for o in offsets { FileHandle.standardError.write("av \(o.0) \(o.1)\n".data(using: .utf8)!) } }
    let drift = linfit(offsets.map { $0.0 }, offsets.map { $0.1 })
    let meanOffset = offsets.isEmpty ? 0 : offsets.map { $0.1 }.reduce(0, +) / Double(offsets.count)

    // Welch spectrum over burst-free stretches.
    let n = 4096, log2n = vDSP_Length(12)
    let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))!
    var window = [Float](repeating: 0, count: n)
    vDSP_hann_window(&window, vDSP_Length(n), Int32(vDSP_HANN_NORM))
    var psd = [Double](repeating: 0, count: n / 2)
    var segments = 0
    var real = [Float](repeating: 0, count: n / 2), imag = [Float](repeating: 0, count: n / 2)
    var s = 0
    var levels: [Float] = []
    while s + n <= x.count {
        let r0 = s / win, r1 = min(rms.count, (s + n) / win)
        if r1 > r0, rms[r0..<r1].allSatisfy({ $0 < threshold }) {
            var seg = [Float](repeating: 0, count: n)
            x.withUnsafeBufferPointer { vDSP_vmul($0.baseAddress! + s, 1, window, 1, &seg, 1, vDSP_Length(n)) }
            real.withUnsafeMutableBufferPointer { rp in imag.withUnsafeMutableBufferPointer { ip in
                var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                seg.withUnsafeBufferPointer { sp in
                    sp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: n / 2) { vDSP_ctoz($0, 2, &split, 1, vDSP_Length(n / 2)) }
                }
                vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                for k in 1..<(n / 2) { psd[k] += Double(rp[k] * rp[k] + ip[k] * ip[k]) }
            } }
            segments += 1
            var lv: Float = 0
            x.withUnsafeBufferPointer { vDSP_rmsqv($0.baseAddress! + s, 1, &lv, vDSP_Length(n)) }
            levels.append(lv)
        }
        s += n / 2
    }
    vDSP_destroy_fftsetup(setup)
    let binHz = rate / Double(n)
    func bandDB(_ lo: Double, _ hi: Double) -> Double {
        let a = max(1, Int(lo / binHz)), b = min(n / 2 - 1, Int(hi / binHz))
        guard b > a else { return -200 }
        let p = psd[a...b].reduce(0, +) / Double(b - a + 1)
        return 10 * log10(max(p, 1e-30))
    }
    let ref = bandDB(1000, 4000)
    var bands: [String: Double] = [:]
    for f in [8000.0, 12000, 15000, 16000, 17000, 18000, 19000, 20000] { bands["\(Int(f / 1000))k"] = round2(bandDB(f * 0.97, f * 1.03) - ref) }
    // -10 dB point: the first 1/6-octave band above 1 kHz that falls 10 dB under the 1-4 kHz level.
    var rolloff = rate / 2
    var f = 1000.0
    while f < rate / 2 * 0.98 {
        if bandDB(f / pow(2, 1 / 12), f * pow(2, 1 / 12)) < ref - 10 { rolloff = f; break }
        f *= pow(2, 1.0 / 6)
    }
    // Ripple: how far single bins stray from a smooth curve between 500 Hz and 8 kHz (comb filtering).
    var dev: [Double] = []
    let lo = Int(500 / binHz), hi = Int(8000 / binHz)
    for k in lo...hi {
        let local = psd[(k - 8)...(k + 8)].reduce(0, +) / 17
        dev.append(abs(10 * log10(max(psd[k], 1e-30) / max(local, 1e-30))))
    }
    let ripple = dev.reduce(0, +) / Double(max(1, dev.count))
    // Clipping and dropouts (white noise is never exactly zero for a millisecond).
    var clipped = 0, dropouts = 0, zeroRun = 0, dropMs = 0.0
    let skip = Int(rate * 0.2)  // codec priming at the edges
    for k in skip..<(x.count - skip) {
        if abs(x[k]) >= 0.999 { clipped += 1 }
        if x[k] == 0 { zeroRun += 1 } else {
            if zeroRun >= win { dropouts += 1; dropMs += Double(zeroRun) / rate * 1000 }
            zeroRun = 0
        }
    }
    let lvDB = levels.map { 20 * log10(Double(max($0, 1e-9))) }.sorted()
    return [
        "noise_dbfs": round2(20 * log10(Double(max(floor, 1e-9)))),
        "rolloff_10db_hz": Int(rolloff), "band_db": bands, "ripple_db": round2(ripple),
        "clipped_samples": clipped, "dropouts": dropouts, "dropout_ms": round2(dropMs),
        "level_spread_db": round2(lvDB.isEmpty ? 0 : lvDB[Int(Double(lvDB.count) * 0.95)] - lvDB[Int(Double(lvDB.count) * 0.05)]),
        "bursts": onsets.count, "av_pairs": offsets.count,
        "av_offset_ms": round2(meanOffset),
        "av_offset_spread_ms": round2((offsets.map { $0.1 }.max() ?? 0) - (offsets.map { $0.1 }.min() ?? 0)),
        "av_drift_ms_per_min": round2(drift.b * 60),
    ]
}

func runAnalyze() async {
    guard args.count > 2 else { die("analyze FILE [--pattern FILE] [--json OUT]") }
    let url = URL(fileURLWithPath: args[2])
    var drawn: Set<Int>?
    var patternInfo: [String: Any] = [:]
    if let p = arg("--pattern"), let data = try? Data(contentsOf: URL(fileURLWithPath: p)),
       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
        drawn = Set((obj["drawn"] as? [Int]) ?? [])
        hz = obj["hz"] as? Double ?? 60
        patternInfo = obj.filter { $0.key != "drawn" }
    }
    do {
        let asset = AVURLAsset(url: url)
        var result: [String: Any] = ["file": url.lastPathComponent,
                                     "mb": round2(Double((try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0) / 1e6),
                                     "duration_s": round2(try await asset.load(.duration).seconds)]
        if !patternInfo.isEmpty { result["pattern"] = patternInfo }
        let (video, _, flashes) = try await analyzeVideo(asset, drawn: drawn)
        result["video"] = video
        var audio: [[String: Any]] = []
        for t in try await asset.loadTracks(withMediaType: .audio) {
            let a = try await readAudio(asset, track: t)
            var r = analyzeAudio(a.samples, rate: a.rate, start: a.start, flashTimes: flashes)
            r["codec"] = a.codec; r["rate"] = Int(a.rate); r["channels"] = a.channels; r["kbps"] = Int(a.kbps)
            r["starts_s"] = round2(a.start)
            audio.append(r)
        }
        result["audio"] = audio
        let data = try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
        if let out = arg("--json") { try data.write(to: URL(fileURLWithPath: out)) }
        print(String(data: data, encoding: .utf8)!)
    } catch { die("analyze: \(error)") }
}

switch args.dropFirst().first {
case "pattern": runPattern()
case "analyze":
    let done = DispatchSemaphore(value: 0)
    Task { await runAnalyze(); done.signal() }
    done.wait()
default: die("usage: qsbench pattern|analyze ...")
}
