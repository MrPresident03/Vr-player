// What is around the picture in the headset: a 360° photograph of a place, lit
// by the film, and a clock.
//
// The places are listed in places.swift. "Space" is in the app
// (environment.jpg, made by tools/nebula.swift); the photographs are fetched
// from Poly Haven the first time they are chosen and kept in
// ~/Library/Application Support/VR Player/Places.
import AppKit
import Metal
import MetalKit

final class Room: NSObject, URLSessionDownloadDelegate {
    // The place in the picture. A newly chosen one takes over once it is loaded
    private(set) var place = Place.named("space")
    private(set) var texture: MTLTexture?
    private(set) var wanted = Place.named(UserDefaults.standard.string(forKey: "place"))
    // The place whose photograph is on its way, and how much of it is here
    private(set) var fetching: (place: Place, progress: Double)?

    // How bright the surroundings are, times what suits the place
    var brightness = UserDefaults.standard.object(forKey: "roomLight") as? Float ?? 1 {
        didSet {
            brightness = max(0, min(2, brightness))
            UserDefaults.standard.set(brightness, forKey: "roomLight")
        }
    }
    var clock = ClockPlace(rawValue: UserDefaults.standard.string(forKey: "clock") ?? "") ?? .screen {
        didSet { UserDefaults.standard.set(clock.rawValue, forKey: "clock") }
    }

    var onMessage: ((String, Double) -> Void)?
    // The list of places looks different now
    var onChange: (() -> Void)?
    // A place chosen by hand is up
    var onArrival: ((Place) -> Void)?

    // Instead of Poly Haven (automated checks)
    static var standIn: URL?

    private let device: MTLDevice
    private let clockBitmap: ClockBitmap
    private var chosenByHand = false
    private var task: URLSessionDownloadTask?
    private lazy var session = URLSession(configuration: .default, delegate: self, delegateQueue: .main)

    init(device: MTLDevice) {
        self.device = device
        clockBitmap = ClockBitmap(device: device)
        super.init()
        if !isHere(wanted) { wanted = Place.named("space") }
        load(wanted)
    }

    // MARK: For the shader

    var forward: Float { place.forward }

    // On its own the place is seen as it is; around a film it is dimmed
    func light(around film: Bool) -> Float {
        guard texture != nil else { return 0 }
        guard film else { return place.id == "space" ? 1 : min(1, place.light * 1.6) * min(1.3, max(0.4, brightness)) }
        return place.light * brightness
    }

    // How strongly the film lights it
    var shine: Float { texture == nil || place.light == 0 ? 0 : 0.55 * min(1, brightness) }

    // Behind a 180° video it was always black: only for the photographs
    var lightBehindVideo: Float {
        Place.builtIn.contains(place.id) ? 0 : place.light * brightness
    }

    var clockTexture: MTLTexture? { clock == .off ? nil : clockBitmap.texture }

    // Once a frame
    func update() {
        if clock != .off { clockBitmap.update() }
    }

    // MARK: Choosing

    static var folder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VR Player/Places", isDirectory: true)
    }

    private func file(_ place: Place) -> URL { Self.folder.appendingPathComponent(place.id + ".jpg") }

    // Nothing left to download for it
    func isHere(_ place: Place) -> Bool {
        place.download == nil || FileManager.default.fileExists(atPath: file(place).path)
    }

    func choose(_ place: Place) {
        chosenByHand = true
        wanted = place
        if isHere(place) {
            load(place)
        } else {
            fetch(place)
        }
        onChange?()
    }

    private func load(_ place: Place) {
        if place.id == "dark" {
            arrive(at: place, with: nil)
            return
        }
        let url = place.id == "space" ? Bundle.main.url(forResource: "environment", withExtension: "jpg") : file(place)
        guard let url else { return }
        let device = device
        // Decoding 8192×4096 takes a while. SRGB false: the shader works in
        // gamma space, same as with video
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let texture = try? MTKTextureLoader(device: device).newTexture(URL: url, options: [
                .SRGB: false, .generateMipmaps: true, .allocateMipmaps: true,
                .textureStorageMode: MTLStorageMode.private.rawValue,
                .textureUsage: MTLTextureUsage.shaderRead.rawValue])
            DispatchQueue.main.async {
                guard let self, self.wanted == place else { return }
                if let texture {
                    self.arrive(at: place, with: texture)
                } else {
                    print("[room] \(place.name): the picture can't be read")
                    if place.download != nil { try? FileManager.default.removeItem(at: url) }
                    self.wanted = self.place
                    self.onMessage?("\(place.name) didn’t load — choose it again", 4)
                    self.onChange?()
                }
            }
        }
    }

    private func arrive(at place: Place, with texture: MTLTexture?) {
        self.place = place
        self.texture = texture
        UserDefaults.standard.set(place.id, forKey: "place")
        print("[room] \(place.name)" + (texture.map { ", \($0.width)×\($0.height)" } ?? ""))
        if chosenByHand {
            chosenByHand = false
            onArrival?(place)
        }
        onChange?()
    }

    // MARK: Fetching

    private func fetch(_ place: Place) {
        guard fetching?.place != place else { return }
        task?.cancel()
        guard var url = place.download else { return }
        if let own = Self.standIn { url = own.appendingPathComponent(place.id + ".jpg") }
        var request = URLRequest(url: url)
        request.setValue("VRPlayer/1.0", forHTTPHeaderField: "User-Agent")
        print("[room] fetching \(place.name) from \(url.host ?? "")")
        fetching = (place, 0)
        let task = session.downloadTask(with: request)
        self.task = task
        task.resume()
        onMessage?("Fetching \(place.name)…", 3)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytes: Int64,
                    totalBytesWritten written: Int64, totalBytesExpectedToWrite expected: Int64) {
        guard downloadTask === task, let now = fetching, expected > 0 else { return }
        let progress = Double(written) / Double(expected)
        if progress - now.progress > 0.02 {
            fetching?.progress = progress
            onChange?()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard downloadTask === task, let place = fetching?.place else { return }
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        let bytes = (try? FileManager.default.attributesOfItem(atPath: location.path)[.size] as? Int) ?? 0
        let start = (try? FileHandle(forReadingFrom: location).read(upToCount: 4)) ?? Data()
        fetching = nil
        task = nil
        guard status == 200, Place.isPhoto(start, bytes: bytes) else {
            failed(place, "answer \(status), \(bytes) bytes")
            return
        }
        do {
            // The temporary file goes away when this returns
            try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: file(place))
            try FileManager.default.moveItem(at: location, to: file(place))
        } catch {
            failed(place, error.localizedDescription)
            return
        }
        print("[room] \(place.name) is here, \(bytes / 1_000_000) MB")
        if wanted == place { load(place) }
        onChange?()
    }

    func urlSession(_ session: URLSession, task finished: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, finished === task, let place = fetching?.place else { return }
        fetching = nil
        task = nil
        failed(place, error.localizedDescription)
    }

    private func failed(_ place: Place, _ why: String) {
        print("[room] can't fetch \(place.name): \(why)")
        if wanted == place { wanted = self.place }
        onMessage?("Couldn’t fetch \(place.name)", 4)
        onChange?()
    }
}

// MARK: - Clock

final class ClockBitmap {
    static let width = 288
    static let height = 112

    private let device: MTLDevice
    private(set) var texture: MTLTexture?
    private var minute = 0

    init(device: MTLDevice) { self.device = device }

    func update() {
        let now = Int(Date().timeIntervalSince1970 / 60)
        guard now != minute else { return }
        minute = now
        render(Date())
    }

    private func render(_ date: Date) {
        let w = Self.width, h = Self.height
        guard let context = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return }
        context.setFillColor(CGColor(gray: 0, alpha: 0.38))
        context.addPath(CGPath(roundedRect: CGRect(x: 2, y: 2, width: w - 4, height: h - 4),
                               cornerWidth: 26, cornerHeight: 26, transform: nil))
        context.fillPath()

        // As the Mac is set: 12 or 24 hours, its language
        let time = DateFormatter()
        time.dateStyle = .none
        time.timeStyle = .short
        let day = DateFormatter()
        day.setLocalizedDateFormatFromTemplate("EEEdMMM")
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        func draw(_ text: String, size: CGFloat, weight: NSFont.Weight, white: CGFloat, middle: CGFloat) {
            let line = NSAttributedString(string: text, attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight),
                .foregroundColor: NSColor(white: white, alpha: 1)])
            let box = line.size()
            line.draw(at: CGPoint(x: (CGFloat(w) - box.width) / 2, y: middle - box.height / 2))
        }
        draw(time.string(from: date), size: 50, weight: .medium, white: 1, middle: 67)
        draw(day.string(from: date), size: 21, weight: .medium, white: 0.78, middle: 27)
        NSGraphicsContext.restoreGraphicsState()

        guard let data = context.data else { return }
        let description = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
        description.usage = [.shaderRead]
        guard let new = device.makeTexture(descriptor: description) else { return }
        new.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: data, bytesPerRow: w * 4)
        texture = new
    }
}
