// The AI test: a few seconds of a video as they are, then the same seconds made
// twice as large by a neural network, in one file next to the video. It plays
// round and round, so that the difference can be judged in the headset.
// Everything happens on this Mac
import AVFoundation
import Accelerate
import CoreML
import VideoToolbox

final class AITest {
    enum Failure: Error {
        case unreadable, noSpace, notWritable, stopped, failed(String)

        var message: String {
            switch self {
            case .unreadable: return "The AI test can't read this video"
            case .noSpace: return "Not enough disk space for the AI test"
            case .notWritable: return "Can't write the AI test next to the video (read-only folder?)"
            case .stopped: return "AI test stopped"
            case .failed: return "The AI test did not work (see log)"
            }
        }
    }

    static let suffix = " AI test"
    static let usualSeconds = 4.0

    static func file(for source: URL) -> URL {
        let name = source.deletingPathExtension().lastPathComponent + suffix + ".mp4"
        return source.deletingLastPathComponent().appendingPathComponent(name)
    }

    static func isTest(_ url: URL) -> Bool { url.deletingPathExtension().lastPathComponent.hasSuffix(suffix) }

    let source: URL, output: URL
    // Both on the main thread: how much is done (0…1) and seconds left, once known
    var onProgress: ((Double, Double?) -> Void)?
    var onFinish: ((Result<URL, Failure>) -> Void)?

    private let start: Double, seconds: Double
    private let stereo: StereoLayout
    private let part: URL
    private let queue = DispatchQueue(label: "ai-test", qos: .utility)
    private let lock = NSLock()
    private var stopWanted = false
    private var activity: NSObjectProtocol?

    // The network sees squares of 512; each is drawn with a margin that belongs to
    // its neighbours, so that no seams appear
    private static let square = 512, margin = 16
    private static let inner = square - 2 * margin

    init(source: URL, from start: Double, seconds: Double = usualSeconds, stereo: StereoLayout) {
        self.source = source
        self.start = start
        self.seconds = seconds
        self.stereo = stereo
        output = Self.file(for: source)
        part = output.deletingLastPathComponent().appendingPathComponent("." + output.lastPathComponent + ".part.mp4")
    }

    func begin() {
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "AI test")
        queue.async { [self] in
            let result: Result<URL, Failure>
            do {
                result = .success(try run())
            } catch let failure as Failure {
                result = .failure(failure)
            } catch {
                result = .failure(.failed(error.localizedDescription))
            }
            if case .failure = result { try? FileManager.default.removeItem(at: part) }
            DispatchQueue.main.async { [self] in
                if let activity { ProcessInfo.processInfo.endActivity(activity) }
                activity = nil
                onFinish?(result)
            }
        }
    }

    // wait: the app is about to quit; the unfinished file must not stay behind
    func stop(wait: Bool = false) {
        lock.withLock { stopWanted = true }
        if wait {
            onFinish = nil
            // Not for ever: loading the network can't be interrupted
            let done = DispatchSemaphore(value: 0)
            queue.async { done.signal() }
            _ = done.wait(timeout: .now() + 3)
            try? FileManager.default.removeItem(at: part)
        }
    }

    private func checkStop() throws {
        if lock.withLock({ stopWanted }) { throw Failure.stopped }
    }

    // MARK: The work

    private func run() throws -> URL {
        let asset = AVURLAsset(url: source)
        guard let track = Self.wait({ try await asset.loadTracks(withMediaType: .video) })?.first,
              let size = Self.wait({ try await track.load(.naturalSize) }),
              let rate = Self.wait({ Double(try await track.load(.nominalFrameRate)) }),
              let length = Self.wait({ try await asset.load(.duration).seconds }),
              size.width >= 64, size.height >= 64 else { throw Failure.unreadable }
        let width = Int(size.width) & ~1, height = Int(size.height) & ~1
        let fps = rate > 1 ? rate : 30
        let from = max(0, min(start, length - seconds))

        // Twice the size, unless that is more than the Mac can encode: such a
        // video (8K) is only cleaned up
        let twice = Self.canEncode(width * 2, height * 2)
        let outWidth = twice ? width * 2 : width, outHeight = twice ? height * 2 : height
        let bitrate = min(240e6, Double(outWidth * outHeight) * fps * 0.11)
        let folder = output.deletingLastPathComponent()
        guard FileManager.default.isWritableFile(atPath: folder.path) else { throw Failure.notWritable }
        if let free = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage, Double(free) < 2e9 + bitrate / 8 * seconds * 2 { throw Failure.noSpace }
        print(String(format: "[ai] %@: %d×%d, %.1f fps, %.1f s from %.1f s, to %d×%d",
                     source.lastPathComponent, width, height, fps, seconds, from, outWidth, outHeight))

        let network = try Network(checkStop)

        try? FileManager.default.removeItem(at: part)
        let writer = try AVAssetWriter(url: part, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: outWidth,
            AVVideoHeightKey: outHeight,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: Int(bitrate),
                AVVideoExpectedSourceFrameRateKey: Int(fps.rounded())
            ]
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: outWidth,
            kCVPixelBufferHeightKey as String: outHeight,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
        ])
        writer.add(input)
        guard writer.startWriting() else { throw Failure.failed(writer.error?.localizedDescription ?? "writer") }
        writer.startSession(atSourceTime: .zero)
        defer { if writer.status == .writing { writer.cancelWriting() } }

        let eyes = Self.eyes(width: width, height: height, stereo: stereo)
        let total = max(1, Int((seconds * fps).rounded()))
        var written = 0

        func pass(_ draw: (CVPixelBuffer, CVPixelBuffer) throws -> Void, each: (Int) -> Void) throws {
            let reader = try AVAssetReader(asset: asset)
            let frames = AVAssetReaderTrackOutput(track: track, outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
            ])
            frames.alwaysCopiesSampleData = false
            guard reader.canAdd(frames) else { throw Failure.unreadable }
            reader.add(frames)
            reader.timeRange = CMTimeRange(start: CMTime(seconds: from, preferredTimescale: 90_000),
                                           duration: CMTime(seconds: seconds, preferredTimescale: 90_000))
            guard reader.startReading() else { throw Failure.unreadable }
            defer { reader.cancelReading() }
            var count = 0
            // Both halves have to be equally long, whatever the reader gives
            while count < total, let sample = frames.copyNextSampleBuffer() {
                try checkStop()
                guard let picture = CMSampleBufferGetImageBuffer(sample) else { continue }
                guard CVPixelBufferGetWidth(picture) >= width, CVPixelBufferGetHeight(picture) >= height else { throw Failure.unreadable }
                var buffer: CVPixelBuffer?
                guard let pool = adaptor.pixelBufferPool,
                      CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let buffer else {
                    throw Failure.failed("no picture buffer")
                }
                try autoreleasepool { try draw(picture, buffer) }
                while !input.isReadyForMoreMediaData {
                    try checkStop()
                    guard writer.status == .writing else { break }
                    usleep(2000)
                }
                let time = CMTime(value: CMTimeValue((Double(written) / fps * 90_000).rounded()), timescale: 90_000)
                guard adaptor.append(buffer, withPresentationTime: time) else {
                    throw Failure.failed(writer.error?.localizedDescription ?? "encoder")
                }
                written += 1
                count += 1
                each(count)
            }
            guard count > 0 else { throw Failure.unreadable }
        }

        // As it is
        try pass({ from, to in try Self.plain(from, width: width, height: height, into: to) }, each: { _ in })
        let half = written
        // With the network
        let began = Date()
        try pass({ from, to in try network.draw(from, eyes: eyes, twice: twice, into: to) }, each: { done in
            let perFrame = Date().timeIntervalSince(began) / Double(done)
            if done == 1 || done % 30 == 0 { print(String(format: "[ai] frame %d of %d, %.2f s each", done, half, perFrame)) }
            let left = done >= 3 ? perFrame * Double(half - done) : nil
            DispatchQueue.main.async { [weak self] in self?.onProgress?(Double(done) / Double(half), left) }
        })
        guard written == 2 * half else { throw Failure.failed("\(half) and \(written - half) frames") }

        input.markAsFinished()
        let finished = DispatchSemaphore(value: 0)
        writer.finishWriting { finished.signal() }
        finished.wait()
        guard writer.status == .completed else { throw Failure.failed(writer.error?.localizedDescription ?? "writer") }
        _ = try? FileManager.default.removeItem(at: output)
        try FileManager.default.moveItem(at: part, to: output)
        print(String(format: "[ai] done: %@, %.2f s per frame", output.lastPathComponent,
                     Date().timeIntervalSince(began) / Double(half)))
        return output
    }

    private final class Box<T>: @unchecked Sendable { var value: T? }

    private static func wait<T>(_ work: @escaping () async throws -> T) -> T? {
        let done = DispatchSemaphore(value: 0)
        let box = Box<T>()
        Task.detached(priority: .userInitiated) {
            box.value = try? await work()
            done.signal()
        }
        done.wait()
        return box.value
    }

    private static func canEncode(_ width: Int, _ height: Int) -> Bool {
        guard width <= 8192, height <= 8192 else { return false }
        var session: VTCompressionSession?
        let made = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
                                              codecType: kCMVideoCodecType_HEVC, encoderSpecification: nil,
                                              imageBufferAttributes: nil, compressedDataAllocator: nil,
                                              outputCallback: nil, refcon: nil, compressionSessionOut: &session)
        guard made == noErr, let session else { return false }
        defer { VTCompressionSessionInvalidate(session) }
        return VTCompressionSessionPrepareToEncodeFrames(session) == noErr
    }

    // Each eye's picture is drawn on its own, or one would shine into the other
    private static func eyes(width: Int, height: Int, stereo: StereoLayout) -> [Area] {
        switch stereo {
        case .sbs:
            return [Area(x: 0, y: 0, width: width / 2, height: height), Area(x: width / 2, y: 0, width: width / 2, height: height)]
        case .tb:
            return [Area(x: 0, y: 0, width: width, height: height / 2), Area(x: 0, y: height / 2, width: width, height: height / 2)]
        default:
            return [Area(x: 0, y: 0, width: width, height: height)]
        }
    }

    struct Area { let x, y, width, height: Int }

    // Enlarged the ordinary way
    private static func plain(_ from: CVPixelBuffer, width: Int, height: Int, into to: CVPixelBuffer) throws {
        CVPixelBufferLockBaseAddress(from, .readOnly)
        CVPixelBufferLockBaseAddress(to, [])
        defer {
            CVPixelBufferUnlockBaseAddress(to, [])
            CVPixelBufferUnlockBaseAddress(from, .readOnly)
        }
        var a = vImage_Buffer(data: CVPixelBufferGetBaseAddress(from), height: vImagePixelCount(height),
                              width: vImagePixelCount(width), rowBytes: CVPixelBufferGetBytesPerRow(from))
        var b = vImage_Buffer(data: CVPixelBufferGetBaseAddress(to), height: vImagePixelCount(CVPixelBufferGetHeight(to)),
                              width: vImagePixelCount(CVPixelBufferGetWidth(to)), rowBytes: CVPixelBufferGetBytesPerRow(to))
        guard vImageScale_ARGB8888(&a, &b, nil, vImage_Flags(kvImageHighQualityResampling)) == kvImageNoError else {
            throw Failure.failed("scaling")
        }
    }

    // MARK: The network

    // Real-ESRGAN's small general model (tools/upscale_model.py), 512 → 1024
    private final class Network {
        private let model: MLModel
        private let compiled: URL
        private var pool: CVPixelBufferPool?

        // What has finished loading, and in which order
        private final class Ready: @unchecked Sendable {
            private let lock = NSLock()
            private var models: [(name: String, model: MLModel)] = [], failures = 0
            func add(_ name: String, _ model: MLModel) { lock.withLock { models.append((name, model)) } }
            func fail() { lock.withLock { failures += 1 } }
            var first: (name: String, model: MLModel)? { lock.withLock { models.first } }
            var failed: Int { lock.withLock { failures } }
        }

        // Making a network ready for a chip can take macOS very long: on the owner's
        // M6 the neural engine was not ready after three minutes. So the chips race,
        // and the plain processor joins in if none of them gets there
        init(_ checkStop: () throws -> Void) throws {
            guard let package = Bundle.main.url(forResource: "Upscale", withExtension: "mlpackage") else {
                throw Failure.failed("the network is missing")
            }
            let began = Date()
            let compiled = try MLModel.compileModel(at: package)
            self.compiled = compiled
            print(String(format: "[ai] network prepared in %.1f s", Date().timeIntervalSince(began)))
            CVPixelBufferPoolCreate(nil, nil, [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: AITest.square,
                kCVPixelBufferHeightKey as String: AITest.square,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
            ] as CFDictionary, &pool)

            let ready = Ready()
            func race(_ name: String, _ units: MLComputeUnits) {
                guard let picture = Self.square(from: pool) else { return ready.fail() }
                let one = Input(picture: picture)
                // A thread of its own, as it may never come back
                let thread = Thread {
                    do {
                        let how = MLModelConfiguration()
                        how.computeUnits = units
                        let model = try MLModel(contentsOf: compiled, configuration: how)
                        _ = try model.prediction(from: one)
                        print(String(format: "[ai] %@ ready after %.1f s", name, Date().timeIntervalSince(began)))
                        ready.add(name, model)
                    } catch {
                        print("[ai] \(name): \(error.localizedDescription)")
                        ready.fail()
                    }
                }
                thread.qualityOfService = .userInitiated
                thread.stackSize = 8 << 20
                thread.start()
            }
            race("graphics", .cpuAndGPU)
            race("neural engine", .cpuAndNeuralEngine)
            var started = 2
            while ready.first == nil {
                try checkStop()
                let waited = Date().timeIntervalSince(began)
                if started == 2, waited > 30 || ready.failed == 2 {
                    started = 3
                    race("processor", .cpuOnly)
                }
                if ready.failed == started || waited > 240 { throw Failure.failed("the network does not load") }
                usleep(100_000)
            }
            guard let first = ready.first, let picture = Self.square(from: pool) else { throw Failure.failed("the network does not load") }
            model = first.model
            let many = MLArrayBatchProvider(array: Array(repeating: Input(picture: picture), count: 4))
            let start = Date()
            _ = try model.predictions(from: many, options: MLPredictionOptions())
            print(String(format: "[ai] with the %@, %.0f ms per square", first.name, Date().timeIntervalSince(start) * 250))
        }

        private final class Input: MLFeatureProvider {
            let picture: CVPixelBuffer
            init(picture: CVPixelBuffer) { self.picture = picture }
            var featureNames: Set<String> { ["picture"] }
            func featureValue(for name: String) -> MLFeatureValue? { MLFeatureValue(pixelBuffer: picture) }
        }

        deinit { try? FileManager.default.removeItem(at: compiled) }

        private static func square(from pool: CVPixelBufferPool?) -> CVPixelBuffer? {
            var buffer: CVPixelBuffer?
            guard let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess else { return nil }
            return buffer
        }

        func draw(_ from: CVPixelBuffer, eyes: [Area], twice: Bool, into to: CVPixelBuffer) throws {
            CVPixelBufferLockBaseAddress(from, .readOnly)
            CVPixelBufferLockBaseAddress(to, [])
            defer {
                CVPixelBufferUnlockBaseAddress(to, [])
                CVPixelBufferUnlockBaseAddress(from, .readOnly)
            }
            guard let source = CVPixelBufferGetBaseAddress(from), let target = CVPixelBufferGetBaseAddress(to) else {
                throw Failure.failed("no picture")
            }
            let sourceRow = CVPixelBufferGetBytesPerRow(from), targetRow = CVPixelBufferGetBytesPerRow(to)
            let inner = AITest.inner, margin = AITest.margin, side = AITest.square

            var places: [Area] = [], inputs: [Input] = []
            for eye in eyes {
                for y in stride(from: 0, to: eye.height, by: inner) {
                    for x in stride(from: 0, to: eye.width, by: inner) {
                        guard let square = Self.square(from: pool) else { throw Failure.failed("no picture buffer") }
                        CVPixelBufferLockBaseAddress(square, [])
                        defer { CVPixelBufferUnlockBaseAddress(square, []) }
                        guard let into = CVPixelBufferGetBaseAddress(square) else { throw Failure.failed("no picture buffer") }
                        let row = CVPixelBufferGetBytesPerRow(square)
                        // Beyond the edge of an eye's picture its last pixels go on
                        let left = min(margin, x), first = x - left
                        let count = min(eye.width - first, side - (margin - left))
                        for r in 0..<side {
                            let line = max(0, min(eye.height - 1, y - margin + r)) + eye.y
                            let a = (source + line * sourceRow + eye.x * 4).assumingMemoryBound(to: UInt32.self)
                            let b = (into + r * row).assumingMemoryBound(to: UInt32.self)
                            let gap = margin - left
                            for i in 0..<gap { b[i] = a[0] }
                            memcpy(b + gap, a + first, count * 4)
                            for i in (gap + count)..<max(side, gap + count) { b[i] = a[eye.width - 1] }
                        }
                        places.append(Area(x: eye.x + x, y: eye.y + y, width: min(inner, eye.width - x), height: min(inner, eye.height - y)))
                        inputs.append(Input(picture: square))
                    }
                }
            }

            // A few at a time: all squares of an 8K picture at once would need gigabytes
            for first in stride(from: 0, to: inputs.count, by: 16) {
                let some = Array(inputs[first..<min(first + 16, inputs.count)])
                let results = try model.predictions(from: MLArrayBatchProvider(array: some), options: MLPredictionOptions())
                for i in 0..<results.count {
                    guard let drawn = results.features(at: i).featureValue(for: "sharper")?.imageBufferValue else {
                        throw Failure.failed("no result")
                    }
                    CVPixelBufferLockBaseAddress(drawn, .readOnly)
                    defer { CVPixelBufferUnlockBaseAddress(drawn, .readOnly) }
                    guard CVPixelBufferGetPixelFormatType(drawn) == kCVPixelFormatType_32BGRA,
                          let base = CVPixelBufferGetBaseAddress(drawn) else { throw Failure.failed("another kind of picture") }
                    let row = CVPixelBufferGetBytesPerRow(drawn), place = places[first + i]
                    if twice {
                        for r in 0..<(place.height * 2) {
                            memcpy(target + (place.y * 2 + r) * targetRow + place.x * 8,
                                   base + (margin * 2 + r) * row + margin * 8, place.width * 8)
                        }
                    } else {
                        // Back to the size it had: the mean of four
                        for r in 0..<place.height {
                            let a = (base + (margin + r) * 2 * row + margin * 8).assumingMemoryBound(to: UInt8.self)
                            let b = a + row
                            let out = (target + (place.y + r) * targetRow + place.x * 4).assumingMemoryBound(to: UInt8.self)
                            for i in 0..<place.width {
                                for c in 0..<4 {
                                    let sum = Int(a[8 * i + c]) + Int(a[8 * i + 4 + c]) + Int(b[8 * i + c]) + Int(b[8 * i + 4 + c])
                                    out[4 * i + c] = UInt8((sum + 2) >> 2)
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}
