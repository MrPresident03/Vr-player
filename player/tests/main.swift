// Checks for the Foundation-only files: `make test` (no XCTest, no server)
import AVFoundation
import Foundation

var passed = 0, failed = 0
func check(_ ok: Bool, _ what: String, line: Int = #line) {
    if ok {
        passed += 1
    } else {
        failed += 1
        print("FAIL line \(line): \(what)")
    }
}

// MARK: - Addresses

func list(_ raw: String) -> String? { SiteAddress.listURL(from: raw)?.absoluteString }
check(list("example.com") == "https://example.com/deovr", "bare name")
check(list(" https://example.com/ ") == "https://example.com/deovr", "root")
check(list("https://example.com/my/list.json") == "https://example.com/my/list.json", "a full address is kept")
check(list("deovr://https://example.com/a.json") == "https://example.com/a.json", "deovr link")
check(list("192.168.1.5:9999") == "http://192.168.1.5:9999/deovr", "home server by number")
check(list("nas:9999") == "http://nas:9999/deovr" && list("box.local") == "http://box.local/deovr", "home server by name")
check(list("") == nil && list("file:///etc/passwd") == nil && list("ftp://x.com") == nil && list("https://") == nil, "garbage")
check(SiteAddress.name(of: URL(string: "https://www.example.com/deovr")!) == "example.com", "short name")
check(SiteAddress.name(of: URL(string: "http://nas:9999/deovr")!) == "nas:9999", "port kept")

let siteSuite = "vrplayer.tests.sites"
UserDefaults.standard.removePersistentDomain(forName: siteSuite)
let sites = SiteStore(defaults: UserDefaults(suiteName: siteSuite)!)
let one = URL(string: "https://one.com/deovr")!, two = URL(string: "https://two.com/deovr")!
check(sites.add(one) && sites.add(two) && !sites.add(one) && sites.all == [one, two], "sites added once, in order")
sites.remove(one)
check(sites.all == [two], "removed")
UserDefaults.standard.removePersistentDomain(forName: siteSuite)

// MARK: - The list

let base = URL(string: "https://example.com/deovr")!
let libraryJSON = Data("""
{"authorized":"0","scenes":[
 {"name":"Recent","list":[
  {"title":"Reef dive","videoLength":804,"video_url":"https://example.com/v/1","thumbnailUrl":"/t/1.jpg"},
  {"title":"Café tour","videoLength":"61","video_url":"deovr://https://example.com/v/2"},
  {"title":"Ready","videoLength":10,"is3d":"true","screenType":"dome","stereoMode":"sbs","encodings":[
    {"name":"H264","videoSources":[{"resolution":"1080p","url":"/f/a.mp4"}]}]},
  {"title":"nothing to play"},
  {"title":"local file","video_url":"file:///etc/passwd"}]},
 {"name":"Empty","list":[]},
 {"name":"Top","list":[{"title":"Reef dive","videoLength":804,"video_url":"https://example.com/v/1"}]}]}
""".utf8)
let library = try! SiteParse.library(libraryJSON, from: base)
check(library.map(\.name) == ["Recent", "Top"], "empty categories are left out")
check(library[0].videos.map(\.title) == ["Reef dive", "Café tour", "Ready"], "entries without a usable address are left out")
check(library[0].videos[0].thumbnail?.absoluteString == "https://example.com/t/1.jpg", "relative picture address")
check(library[0].videos[1].details == .link(URL(string: "https://example.com/v/2")!)
      && library[0].videos[1].length == 61, "deovr:// link, length as text")
if case .ready(let stream) = library[0].videos[2].details {
    check(stream.files == [SiteFile(codec: "h264", resolution: 1080, url: URL(string: "https://example.com/f/a.mp4")!)]
          && stream.format.formatName == "site_180_SBS.mp4", "files given in the list itself")
} else {
    check(false, "inline entry")
}
func failure<T>(_ body: () throws -> T) -> SiteError? {
    do { _ = try body(); return nil } catch { return error as? SiteError }
}
check(failure { try SiteParse.library(Data("<html>".utf8), from: base) } == .notAList, "a web page is not a list")
check(failure { try SiteParse.library(Data(#"{"scenes":[],"authorized":-1}"#.utf8), from: base) } == .needsLogin, "login")
check(SiteError.refused(410).message.contains("doesn't offer"), "a site that closed its list says so")

// MARK: - A video's files

let videoJSON = Data("""
{"title":"x","screenType":"mkx200","stereoMode":"sbs","is3d":true,"encodings":[
 {"name":"h264","videoSources":[{"resolution":2160,"url":"https://c.com/a?sig=1"},{"resolution":1080,"url":"https://c.com/b.mp4"}]},
 {"name":"h265","videoSources":[{"resolution":2160,"url":"https://c.com/c.mp4"},{"resolution":"4K","url":"https://c.com/d.mp4"}]},
 {"name":"av1","videoSources":[{"resolution":3840,"url":"https://c.com/e.webm"},{"resolution":2880,"url":"https://c.com/f.mp4"}]}]}
""".utf8)
let stream = try! SiteParse.stream(videoJSON, from: base)
check(stream.files.count == 5, "containers macOS can't open are left out; no ending is fine")
check(stream.best(maxResolution: nil)?.url.path == "/f.mp4", "sharpest")
check(stream.best(maxResolution: 2160)?.url.path == "/c.mp4", "h265 wins at the same size")
check(stream.best(maxResolution: 720)?.url.path == "/b.mp4", "all over the limit: the smallest")
check(stream.format.formatName == "site_MKX200_SBS.mp4", "lens name")
check(SiteFormat(screen: "sphere", stereo: "off", is3D: nil).formatName == "site_360_MONO.mp4", "360 mono")
check(SiteFormat(screen: "dome", stereo: "sbs", is3D: false).formatName == "site_180_MONO.mp4", "is3d false wins")
check(SiteFormat(screen: "flat", stereo: "tb", is3D: true).formatName == "site_FLATSCREEN_TB.mp4", "flat 3D film")
check(SiteFormat(screen: nil, stereo: nil, is3D: nil).formatName == nil, "nothing said")
check(failure { try SiteParse.stream(Data(#"{"title":"x"}"#.utf8), from: base) } == .nothingPlayable, "no files")

let played = MediaSource.site(base, video: library[0].videos[0], stream: stream, file: stream.files[0])
check(played.persistenceKey == "site:example.com|https://example.com/v/1", "key doesn't depend on the signed address")
check(!played.isLocal && played.displayName == "Reef dive" && played.formatName == "site_MKX200_SBS.mp4", "site source")
let local = MediaSource.local(URL(fileURLWithPath: "/v/a.mp4"))
check(local.persistenceKey == "/v/a.mp4" && local.formatName == "a.mp4" && local.isLocal, "local source")

// MARK: - Browser state

var browser = SiteBrowser()
check(browser.screen == .sites && browser.pageCount(sites: 0) == 1 && browser.pageCount(sites: 19) == 2, "starts at the sites")
browser.open(site: base)
let many = (0..<20).map { SiteVideo(title: "Clip \($0)", length: 0, thumbnail: nil, details: .link(URL(string: "https://e.com/\($0)")!)) }
let categories = [SiteCategory(name: "Many", videos: many)] + library
browser.show(categories)
check(browser.results.count == 20 && browser.pageCount(sites: 0) == 3, "first category, paged")
check(browser.page(by: 1, sites: 0) && Array(browser.visible(browser.results)) == Array(many[8..<16]), "second page")
check(browser.page(by: 5, sites: 0) && browser.page == 2 && !browser.page(by: 1, sites: 0), "stops at the last page")
check(browser.visible(browser.results).count == 4, "short last page")
browser.show(categories)
check(browser.page == 2, "a refresh keeps the place")
browser.search("CAFE")
check(browser.results.map(\.title) == ["Café tour"] && browser.page == 0, "search ignores case and accents")
browser.search("dive reef")
check(browser.results.count == 1, "every word, any order; the same video in two categories is found once")
browser.search("")
check(browser.results.count == 20, "search cleared")
browser.showCategories()
check(browser.visible(browser.categories).indices == 0..<3, "categories")
browser.open(category: 2)
check(browser.screen == .videos && browser.categoryName == "Top" && browser.results.count == 1, "category opened")
browser.showSites()
browser.open(site: base)
check(browser.categoryName == "Top", "back to the same site: same place")
browser.open(site: two)
check(browser.categories.isEmpty && browser.results.isEmpty && browser.page == 0, "another site starts afresh")

// MARK: - Panel layout

func disjoint(_ rects: [CGRect]) -> Bool {
    rects.indices.allSatisfy { i in rects.indices.allSatisfy { $0 == i || !rects[$0].intersects(rects[i]) } }
}
let panel = CGRect(x: 0, y: 0, width: 1024, height: 512)
let top = [SiteLayout.sites, SiteLayout.category, SiteLayout.search]
let bottom = [SiteLayout.files, SiteLayout.quality, SiteLayout.prev, SiteLayout.pageLabel, SiteLayout.next, SiteLayout.close]
check(disjoint(top + SiteLayout.tiles + SiteLayout.titles + bottom), "grid doesn't overlap")
check(disjoint(top + SiteLayout.names + bottom), "name list doesn't overlap")
check((top + SiteLayout.tiles + SiteLayout.titles + SiteLayout.names + bottom + [SiteLayout.retry]).allSatisfy(panel.contains), "on the panel")
check(SiteLayout.tiles[0].minY > SiteLayout.tiles[4].minY, "first row is on top")

// MARK: - Frame watchdog (when to try another pixel format)

check(FrameWatchdog.waitingForData(isStream: true, isPlaying: false), "buffering stream: don't count")
check(!FrameWatchdog.waitingForData(isStream: true, isPlaying: true), "playing stream with no picture: count")
check(!FrameWatchdog.waitingForData(isStream: false, isPlaying: false), "local files as before")

// MARK: - hev1 over HTTP

check(HTTPByteSource.totalLength(contentRange: "bytes 0-1/3928539866") == 3928539866, "length")
check(HTTPByteSource.totalLength(contentRange: "bytes 0-1/*") == nil, "unknown length")
check(HTTPByteSource.accepts(status: 206, contentRange: "bytes 100-199/500", requestedOffset: 100), "good range")
check(!HTTPByteSource.accepts(status: 200, contentRange: nil, requestedOffset: 0), "200 refused")
check(!HTTPByteSource.accepts(status: 206, contentRange: "bytes 0-99/500", requestedOffset: 100), "wrong offset")

var head = Data("0123456789he".utf8), tail = Data("v1456789".utf8)
RetagLoader.patch(&head, startingAt: 0, tagOffsets: [10])
RetagLoader.patch(&tail, startingAt: 12, tagOffsets: [10])
check(String(decoding: head + tail, as: UTF8.self) == "0123456789hvc1456789", "tag split across chunks")
var other = Data("abcdef".utf8)
RetagLoader.patch(&other, startingAt: 100, tagOffsets: [10])
check(other == Data("abcdef".utf8), "chunk away from the tag is untouched")

struct MemorySource: ByteSource {
    let data: Data
    func size() throws -> UInt64 { UInt64(data.count) }
    func read(at offset: UInt64, count: Int) throws -> Data {
        guard offset < UInt64(data.count) else { return Data() }
        return data.subdata(in: Int(offset)..<min(data.count, Int(offset) + count))
    }
}
if case .notHev1 = HEVTag.inspect(source: MemorySource(data: Data())) { check(true, "empty") }
else { check(false, "empty source is not hev1") }
// A minimal moov > trak > mdia > minf > stbl > stsd with one hev1 entry and no hvcC
func box(_ type: String, _ body: Data) -> Data {
    var size = UInt32(body.count + 8).bigEndian
    return Data(bytes: &size, count: 4) + Data(type.utf8) + body
}
let entry = box("hev1", Data(repeating: 0, count: 78))
let stsd = box("stsd", Data([0, 0, 0, 0, 0, 0, 0, 1]) + entry)
let moov = box("moov", box("trak", box("mdia", box("minf", box("stbl", stsd)))))
if case .needsRemux = HEVTag.inspect(source: MemorySource(data: moov)) { check(true, "no hvcC") }
else { check(false, "hev1 without hvcC needs a remux") }

// MARK: - Buffering notice

var notice = BufferingNotice()
check(notice.sample(waiting: true, now: 0) == nil, "not at once")
check(notice.sample(waiting: true, now: 0.9) == nil, "a short wait stays silent")
check(notice.sample(waiting: true, now: 1.1) == true, "shown after a second")
check(notice.sample(waiting: true, now: 5) == nil, "only changes are reported")
check(notice.sample(waiting: false, now: 6) == false, "cleared")
check(notice.sample(waiting: false, now: 7) == nil, "and stays cleared")
check(notice.sample(waiting: true, now: 8) == nil, "the next wait starts over")

// MARK: - Stopping a hev1 stream

// Connections are taken by the kernel and never answered
func silentServerPort() -> UInt16 {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    var size = socklen_t(MemoryLayout<sockaddr_in>.size)
    withUnsafeMutablePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            _ = bind(fd, $0, size)
            _ = listen(fd, 8)
            _ = getsockname(fd, $0, &size)
        }
    }
    return UInt16(bigEndian: address.sin_port)
}
func startLoading(_ asset: AVURLAsset) -> DispatchSemaphore {
    let finished = DispatchSemaphore(value: 0)
    Task.detached {
        _ = try? await asset.load(.duration)
        finished.signal()
    }
    return finished
}
let silent = URL(string: "http://127.0.0.1:\(silentServerPort())/scene/1/stream")!

let busyLoader = RetagLoader(url: silent, length: 100_000, tagOffsets: [], contentType: "public.mpeg-4")
let busyAsset = busyLoader.makeAsset()
let busy = startLoading(busyAsset)
Thread.sleep(forTimeInterval: 0.5)
busyLoader.invalidate()
check(busy.wait(timeout: .now() + 3) == .success, "stopping ends a load still waiting for bytes")

let goneLoader = RetagLoader(url: silent, length: 100_000, tagOffsets: [], contentType: "public.mpeg-4")
let goneAsset = goneLoader.makeAsset()
goneLoader.invalidate()
check(startLoading(goneAsset).wait(timeout: .now() + 3) == .success,
      "a request arriving after stop is refused, not a crash")

// MARK: - Per-video stores

let suite = "vrplayer.tests"
UserDefaults.standard.removePersistentDomain(forName: suite)
let scratch = UserDefaults(suiteName: suite)!
scratch.set(["/old.mp4": 5.0], forKey: "resumePositions")
var store = KeyedStore<Double>(name: "resumePositions", defaults: scratch)
store["/v/a.mp4"] = 42
check(scratch.dictionary(forKey: "resumePositions") as? [String: Double] == ["/old.mp4": 5, "/v/a.mp4": 42],
      "saved under the store's name, next to earlier entries")
check(scratch.object(forKey: "/v/a.mp4") == nil, "no stray key per video")
store["/v/a.mp4"] = nil
check(store["/v/a.mp4"] == nil && store["/old.mp4"] == 5, "removal")
UserDefaults.standard.removePersistentDomain(forName: suite)

// MARK: - Web browser

func go(_ raw: String) -> String? { WebAddress.destination(for: raw)?.absoluteString }
check(go("deovr.com") == "https://deovr.com" && go(" youtube.com/feed/you ") == "https://youtube.com/feed/you", "a bare name")
check(go("https://a.com/b?c=d") == "https://a.com/b?c=d" && go("http://a.com") == "http://a.com", "a full address is kept")
check(go("a.com/go?to=https://b.com") == "https://a.com/go?to=https://b.com", "an address inside an address")
check(go("192.168.1.5:9999/x") == "http://192.168.1.5:9999/x" && go("nas:9999") == "http://nas:9999"
      && go("localhost:80") == "http://localhost:80", "home servers")
check(go("vr180 reef dive") == "https://duckduckgo.com/?q=vr180%20reef%20dive", "words are searched for")
check(go("3.14")?.hasPrefix("https://duckduckgo.com") == true && go("youtube")?.hasPrefix("https://duckduckgo.com") == true,
      "a number or a single word too")
check(go("") == nil && go("file:///etc/passwd") == nil && go("javascript://x") == nil && go("https://") == nil, "not for a browser")

func key(_ raw: String) -> String { WebAddress.key(for: URL(string: raw)!) }
check(key("https://www.youtube.com/watch?v=abc&t=30s&list=X") == key("https://m.youtube.com/watch?list=Y&v=abc")
      && key("https://www.youtube.com/watch?v=abc") != key("https://www.youtube.com/watch?v=abd"), "one key per YouTube video")
check(key("https://deovr.com/reef?utm_source=x#top") == "web:deovr.com/reef", "key without tracking")
check(key("https://a.com/p?id=1&b=2") == key("https://a.com/p?b=2&id=1") && key("https://a.com/p?id=1") != key("https://a.com/p?id=2"),
      "key keeps what names the video")

func video(_ width: Int, _ height: Int, _ more: [String: Any] = [:]) -> PageVideo {
    PageVideo(more.merging(["id": 1, "width": width, "height": height]) { a, _ in a })!
}
check(PageVideo(["id": 0]) == nil && PageVideo([:]) == nil && PageVideo(["id": Double.nan]) == nil, "no video")
let odd = video(-5, 10, ["time": Double.infinity, "length": "x", "volume": 7, "paused": false])
check(odd.width == 0 && odd.time == 0 && odd.length == 0 && odd.volume == 1 && !odd.paused, "nonsense from a page is ignored")

func format(_ title: String, _ v: PageVideo) -> String { WebFormat.formatName(title: title, video: v) }
check(format("Tour", video(3840, 2160, ["shape": "MESH"])) == "360_EAC_MONO", "YouTube 360")
check(format("Tour", video(2880, 2160, ["shape": "MESH"])) == "360_EAC_SBS"
      && format("Tour", video(3840, 2160, ["shape": "MESH", "eyes": "STEREO_LAYOUT_LEFT_RIGHT"])) == "360_EAC_SBS", "YouTube 360 in 3D")
check(format("Dive", video(3840, 1920, ["shape": "MESH", "half": true])) == "180_SBS"
      && format("Dive", video(1920, 1080, ["shape": "MESH", "half": true])) == "180_MONO", "YouTube 180")
check(format("My 360 no-scope", video(1920, 1080, ["shape": "RECTANGULAR"])) == "FLATSCREEN_MONO", "a number in a title isn't a format")
check(format("Film 3D HSBS", video(1920, 1080, ["shape": "RECTANGULAR"])) == "FLATSCREEN_SBS"
      && format("Film (Top/Bottom)", video(1920, 1080)) == "FLATSCREEN_TB", "3D films by title")
check(format("Reef dive", video(4096, 2048)) == "REEF_DIVE_" && format("Reef 360 mono", video(4096, 2048)).contains("360_MONO")
      && format("Reef", video(4096, 4096)) == "360_TB", "other sites")

// MARK: - Places, wheel, screen, keyboard

check(Place.named("nowhere").id == "space" && Place.named(nil).download == nil
      && Place.named("cinema_hall").download?.absoluteString
        == "https://dl.polyhaven.org/file/ph-assets/HDRIs/extra/Tonemapped%20JPG/cinema_hall.jpg"
      && Place.named("saturn").download?.absoluteString
        == "https://github.com/MrPresident03/Vr-player/releases/download/places-1/saturn.jpg"
      && Place.named("moonlit_golf").download?.absoluteString
        == "https://github.com/MrPresident03/Vr-player/releases/download/places-1/moonlit_golf.jpg", "where a place comes from")
check(Set(Place.all.map(\.id)).count == Place.all.count && Place.all.count <= 15
      && Place.named("moon").lightAlone == 1 && Place.named("dark").lightAlone == 0, "the places fit their page")
check(Place.isPhoto(Data([0xFF, 0xD8, 0xFF, 0xE0]), bytes: 5_000_000)
      && !Place.isPhoto(Data("<html>".utf8), bytes: 5_000_000)
      && !Place.isPhoto(Data([0xFF, 0xD8, 0xFF]), bytes: 900), "an error page is not a photo")

var rest = 0.0
check(Wheel.steps(delta: 0.1, precise: false, rest: &rest) == 1 && Wheel.steps(delta: -0.1, precise: false, rest: &rest) == -1
      && Wheel.steps(delta: 40, precise: false, rest: &rest) == 3 && Wheel.steps(delta: 0, precise: false, rest: &rest) == 0,
      "every notch of a wheel counts")
var padSteps = 0
for _ in 0..<10 { padSteps += Wheel.steps(delta: 7, precise: true, rest: &rest) }
check(padSteps == 2, "touchpad deltas add up")

check(abs(ScreenGeometry.halfWidth(sizeDeg: 55, distance: 3) - tanf(27.5 * .pi / 180)) < 1e-5
      && ScreenGeometry.halfWidth(sizeDeg: 55, distance: 6) < ScreenGeometry.halfWidth(sizeDeg: 55, distance: 3)
      && ScreenGeometry.halfWidth(sizeDeg: 140, distance: 1) <= 2.2, "a screen farther away looks smaller")
check(abs(ScreenGeometry.eyeShift(distance: 3, film3D: false) - 0.0105) < 1e-6
      && ScreenGeometry.eyeShift(distance: 10, film3D: true) == ScreenGeometry.eyeShift(distance: 3, film3D: true)
      && ScreenGeometry.eyeShift(distance: 10, film3D: false) < 0.004, "eye shift")

let back = SphereView.eye(zoom: 0.5, up: 0, left: 0), down = SphereView.eye(zoom: 2, up: -.pi / 2, left: 0)
check(abs(back.z - 1) < 1e-5 && abs(back.x) < 1e-5 && abs(down.y + 0.5) < 1e-5 && abs(down.z) < 1e-5,
      "zoom moves away from, or towards, what was looked at")
check(SphereView.eye(zoom: 1, up: 0.4, left: 1) == .zero && SphereView.zoom(0.1, whole: true) == 0.55
      && SphereView.zoom(0.1, whole: false) == 0.35 && SphereView.zoom(9, whole: true) == 3, "limits of the zoom")
check(SphereView.steps(SphereView.farthest) == 24 && SphereView.steps(SphereView.depth(steps: -3)) == -3, "steps of depth")

func types(_ c: Character, _ code: UInt16, _ shift: Bool) -> Bool {
    KeyCodes.key(for: c).map { $0.code == code && $0.shift == shift } ?? false
}
check(types("a", 0, false) && types("A", 0, true) && types("@", 19, true) && KeyCodes.key(for: "é") == nil, "keys")
check((KeyCodes.letters + KeyCodes.symbols).joined().allSatisfy { KeyCodes.key(for: $0) != nil },
      "every key on the keyboard types something")

var typed = TypedText("https://example.com")
typed.insert("d")
typed.insert("eo")
check(typed.text == "deo" && typed.place == 3, "typing replaces the selected address")
typed.move(by: -1); typed.insert("\u{F702}\n"); typed.insert("v"); typed.delete(); typed.delete(); typed.deleteForward()
check(typed.text == "d" && typed.before == "d", "typing in the middle")
typed.insert("eovr.com"); typed.selectAll(); typed.move(by: -1); typed.insert("www.")
check(typed.text == "www.deovr.com" && typed.place == 4, "the arrows leave the selection")
check(typed.index(at: -5) { Double($0.count * 10) } == 0 && typed.index(at: 34) { Double($0.count * 10) } == 3
      && typed.index(at: 36) { Double($0.count * 10) } == 4 && typed.index(at: 900) { Double($0.count * 10) } == 13,
      "a click puts the place of typing between two letters")
typed.selectAll(); typed.delete(); typed.delete(); typed.deleteForward()
check(typed.text.isEmpty && !typed.isAllSelected && typed.place == 0, "an empty address")

// MARK: - Frames on their way to the display

struct Dice: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

// A display at 120 Hz that shows one frame per refresh, `usual` refreshes after
// the time the display link named, and at `hiccups` nothing new
func display(usual: Int, seconds: Double, hiccups: [Double]) -> (late: Double, missed: Int, leftOut: Int, wrong: Int) {
    let period = 1.0 / 120
    var frames = FrameQueue(period: period), shown = -1.0, hiccups = hiccups
    var reports: [(at: Double, frame: Int)] = []
    var late = 0, missed = 0, leftOut = 0, wrong = 0, drawn = 0
    for i in 0..<Int(seconds / period) {
        let now = Double(i) * period, named = now + 0.0113
        while let r = reports.first, r.at + 0.002 < now {
            reports.removeFirst()
            frames.seen(r.frame, at: r.at, now: now)
        }
        if frames.shouldSkip(at: now) {
            leftOut += 1
            continue
        }
        var time = max(named + Double(usual) * period, shown + period)
        if let h = hiccups.first, h < now {
            hiccups.removeFirst()
            time += period
        }
        if abs(frames.expected(named: named, now: now) - time) > period / 2 { wrong += 1 }
        if shown > 0 { missed += Int(((time - shown) / period).rounded()) - 1 }
        shown = time
        late += Int(((time - named) / period).rounded())
        drawn += 1
        reports.append((time, frames.drew(named: named, now: now)))
    }
    return (Double(late) / Double(drawn), missed, leftOut, wrong)
}
let calm = display(usual: 1, seconds: 30, hiccups: [])
check(calm.late == 1 && calm.missed == 0 && calm.leftOut == 0 && calm.wrong == 0, "a calm display is left alone")
let uneasy = display(usual: 1, seconds: 60, hiccups: (0..<30).map { 1 + Double($0) * 1.9 })
check(uneasy.late < 2.05 && uneasy.missed == 30 && uneasy.leftOut == 29 && uneasy.wrong < 160,
      "after a missed refresh no more than one frame waits in reserve, and nothing more is lost \(uneasy)")
let slower = display(usual: 2, seconds: 120, hiccups: [])
check(slower.leftOut < 20 && slower.missed == slower.leftOut && slower.wrong < 100, "a display that is always later is not fought \(slower)")
var at90 = FrameQueue(period: 1.0 / 120)
at90.period = 1.0 / 90
check(abs(at90.expected(named: 10, now: 9.99) - (10 + 1.0 / 90)) < 1e-9, "at another refresh rate")

// MARK: - Where the head is

func product(_ a: SIMD4<Float>, _ b: SIMD4<Float>) -> SIMD4<Float> {
    SIMD4(a.w * b.x + a.x * b.w + a.y * b.z - a.z * b.y, a.w * b.y - a.x * b.z + a.y * b.w + a.z * b.x,
          a.w * b.z + a.x * b.y - a.y * b.x + a.z * b.w, a.w * b.w - a.x * b.x - a.y * b.y - a.z * b.z)
}
check(size3(turned(SIMD3(0, 0, -1), by: SIMD4(0, sin(.pi / 4), 0, cos(.pi / 4))) - SIMD3(-1, 0, 0)) < 1e-6, "turning left looks to the left")
func size3(_ v: SIMD3<Float>) -> Float { (v * v).sum().squareRoot() }

// Somebody looks around and leans about for three minutes, with the
// headset's axes turned by so many quarters. How far does the head move within
// half a second, and how far what should stand still?
func somebody(quarter: Int, looksAround: Bool) -> (axes: String?, head: Float, room: Float) {
    var dice = Dice(state: 5), waves: [SIMD3<Float>] = []
    for _ in 0..<15 {
        waves.append(SIMD3(.random(in: 0.05...0.45, using: &dice), .random(in: 0...6.28, using: &dice), .random(in: 0.5...1, using: &dice)))
    }
    func wave(_ i: Int, _ t: Double) -> Float {
        (0..<3).reduce(Float(0)) { $0 + waves[i * 3 + $1].z * sin(2 * .pi * waves[i * 3 + $1].x * Float(t) + waves[i * 3 + $1].y) } / 2
    }
    let turning: Float = looksAround ? 0.5 : 0.03
    func q(_ t: Double) -> SIMD4<Float> {
        let yaw = turning * wave(0, t) + 0.7, pitch = turning / 2 * wave(1, t)
        return product(SIMD4(0, sin(yaw / 2), 0, cos(yaw / 2)), SIMD4(sin(pitch / 2), 0, 0, cos(pitch / 2)))
    }
    func neck(_ t: Double) -> SIMD3<Float> { SIMD3(wave(2, t), wave(3, t) / 2, wave(4, t)) * 0.05 + SIMD3(1.3, 0.2, -2.1) }
    func eyes(_ t: Double) -> SIMD3<Float> { neck(t) + turned(SIMD3(0, 0.085, -0.09), by: q(t)) }
    var head = HeadPosition(), off: [SIMD3<Float>] = [], real: [SIMD3<Float>] = []
    for i in 0..<(120 * 180) {
        let now = Double(i) / 120
        if i % 2 == 0 {
            let then = now - 0.03
            let place = HeadAxes.turn(neck(then) + turned(SIMD3(0, 0.085, -0.195), by: q(then)), quarter: 4 - quarter)
            head.report(raw: SIMD3(-place.z, place.y, place.x), orientation: q(then), time: then, worn: true)
        }
        let seen = now + 0.024
        let at = head.eyes(orientation: q(seen), ahead: seen - (Double(i / 2 * 2) / 120 - 0.03), dt: 1.0 / 120, limit: 0.6)
        guard now > 160 else { continue }
        off.append(eyes(seen) - at)
        real.append(eyes(seen))
    }
    func wander(_ v: [SIMD3<Float>]) -> Float { (0..<(v.count - 60)).map { size3(v[$0 + 60] - v[$0]) }.max() ?? 0 }
    return (head.axes.saved, wander(real), wander(off))
}
for quarter in 0..<4 {
    let s = somebody(quarter: quarter, looksAround: true)
    check(s.axes == "\(quarter)u" && s.room < 0.12 * s.head, "leaning, axes turned by \(quarter): \(s)")
}
let still = somebody(quarter: 0, looksAround: false)
check(still.axes == nil && abs(still.room - still.head) < 1e-6, "without proof of the axes the position is not used \(still)")
var saved = HeadPosition(axes: HeadAxes(saved: "0u"))
let level = SIMD4<Float>(0, 0, 0, 1)
for i in 0..<240 { saved.report(raw: SIMD3(0, 0, i < 60 ? 0 : 0.1), orientation: level, time: Double(i) / 60, worn: true)
    _ = saved.eyes(orientation: level, ahead: 0, dt: 0.016, limit: 0.6) }
check(HeadAxes(saved: "7").quarter == nil && HeadAxes(saved: "2").saved == "2"
      && size3(saved.eyes(orientation: level, ahead: 0, dt: 0, limit: 0.6)) < 0.001, "a jump of the tracking is no movement")

// MARK: - macOS asks before a folder is read

func asksFor(_ path: String) -> String? { DiskAccess.guarded(path, home: "/Users/me") }
check(asksFor("/Users/me/Downloads/VR") == "/Users/me/Downloads" && asksFor("/Users/me/Desktop") == "/Users/me/Desktop"
      && asksFor("/Volumes/Films/a/b") == "/Volumes/Films" && asksFor("/Users/me/Library/Mobile Documents/x") != nil, "folders macOS asks about")
check(asksFor("/Users/me/Movies") == nil && asksFor("/Users/me") == nil && asksFor("/Volumes") == nil && asksFor("/") == nil
      && asksFor("/Users/me/Downloads2") == nil, "folders it does not ask about")
func inHeadset(worn: Bool = true, _ access: DiskAccess = .none, dialog: Bool = false) -> Bool {
    DiskAccess.mouseInHeadset(worn: worn, hasHeadset: true, dialog: dialog, cameras: false, access: access)
}
check(inHeadset() && !inHeadset(.mayAsk) && inHeadset(.asking) && !inHeadset(worn: false, .asking) && !inHeadset(dialog: true),
      "the mouse is on the monitor when macOS asks, and the menu in the headset still works while it waits")

// MARK: - The Mac's screens

let wideScreen = DeskLayout.Screen(id: 1, frame: CGRect(x: 0, y: 0, width: 3440, height: 1440), scale: 1)
let alone = DeskLayout(screens: [wideScreen])
check(alone.width == 3440 && alone.height == 1440 && alone.parts == [.init(id: 1, x: 0, y: 0, width: 3440, height: 1440)], "one screen")
check(alone.usualDegrees == 143, "text as large as on any other: \(alone.usualDegrees)°")
let half = alone.halfSize(degrees: 180)
check(abs(half.x - .pi / 2) < 1e-5 && abs(half.y / half.x - 1440 / 3440) < 1e-5, "half sizes along the bend")
// A laptop's sharp screen to the left and lower
let laptop = DeskLayout.Screen(id: 7, frame: CGRect(x: -1512, y: 458, width: 1512, height: 982), scale: 2)
let both = DeskLayout(screens: [wideScreen, laptop])
check(both.bounds == CGRect(x: -1512, y: 0, width: 4952, height: 1440), "around both")
let fits = 8192.0 / 4952
check(both.width == 8192 && both.height == Int((1440 * fits).rounded()), "no larger than a texture may be")
check(both.parts[0].x == both.parts[1].x + both.parts[1].width && both.parts[1].x == 0, "side by side without a gap")
check(both.parts[1].y == Int((458 * fits).rounded()) && both.parts.allSatisfy { $0.x + $0.width <= both.width && $0.y + $0.height <= both.height },
      "where macOS has them")
check(DeskLayout(screens: []).width == 0 && DeskLayout(screens: [laptop]).width == 3024, "none, and a sharp one alone")
let frames2 = [wideScreen.frame, laptop.frame]
check(DeskLayout.nearest(CGPoint(x: 5000, y: 700), on: frames2) == CGPoint(x: 3439, y: 700), "the mouse comes back at the edge")
check(DeskLayout.nearest(CGPoint(x: -800, y: 100), on: frames2) == CGPoint(x: -800, y: 458), "to the nearer one")
check(DeskLayout.nearest(.zero, on: []) == nil, "nowhere to go")

// MARK: - HDR

typealias Colour = SIMD3<Double>
func grey(_ x: Double) -> Colour { Colour(repeating: x) }
func apart(_ a: Colour, _ b: Colour) -> Double { max(abs(a.x - b.x), abs(a.y - b.y), abs(a.z - b.z)) }
let hlg = VideoColours(light: .hlg, wide: true), pq = VideoColours(light: .pq, wide: true)
let wideOnly = VideoColours(light: .ordinary, wide: true)
check(VideoColours().isOrdinary && !hlg.isOrdinary && !pq.isOrdinary && !wideOnly.isOrdinary, "which videos are converted")
// ITU-R BT.2408: a grey card is at 38 % in both, white paper at 75 % in HLG and at 58 % in PQ
for (name, kind, card, paper) in [("HLG", hlg, 0.38, 0.75), ("PQ", pq, 0.38, 0.58)] {
    let c = kind.converted(grey(card)), p = kind.converted(grey(paper))
    check(c.x > 0.38 && c.x < 0.47 && p.x > 0.85 && p.x < 0.93, "\(name): a grey card is \(c.x), white paper \(p.x)")
    check(kind.converted(grey(0)).max() < 0.001 && kind.converted(grey(1)).min() > 0.999, "\(name): black and the brightest light")
    let ramp = (0...200).map { kind.converted(grey(Double($0) / 200)) }
    check(ramp.allSatisfy { $0.max() - $0.min() < 0.002 } && zip(ramp, ramp.dropFirst()).allSatisfy { $0.x <= $1.x + 1e-9 },
          "\(name): greys stay grey, and brighter is never darker")
}
// An ordinary video's colour written as HLG (BT.2100, white paper at 75 %) and as wide colours
func inWide(_ c: Colour) -> Colour {
    let l = Colour(pow(c.x, 2.4), pow(c.y, 2.4), pow(c.z, 2.4))
    return Colour(0.627404 * l.x + 0.329283 * l.y + 0.043313 * l.z, 0.069097 * l.x + 0.919540 * l.y + 0.011362 * l.z,
                  0.016391 * l.x + 0.088013 * l.y + 0.895595 * l.z)
}
func asHLG(_ c: Colour) -> Colour {
    let l = inWide(c) * 0.203, y = 0.2627 * l.x + 0.6780 * l.y + 0.0593 * l.z
    let e = l * (y > 0 ? pow(y, 1 / 1.2 - 1) : 0)
    func w(_ x: Double) -> Double { x <= 1.0 / 12 ? (3 * x).squareRoot() : 0.17883277 * log(12 * x - 0.28466892) + 0.55991073 }
    return Colour(w(e.x), w(e.y), w(e.z))
}
func asWide(_ c: Colour) -> Colour { let l = inWide(c); return Colour(pow(l.x, 1 / 2.4), pow(l.y, 1 / 2.4), pow(l.z, 1 / 2.4)) }
let seenColours = [Colour(0.7, 0.2, 0.2), Colour(0.2, 0.6, 0.25), Colour(0.15, 0.25, 0.7), Colour(0.7, 0.55, 0.45), Colour(0.3, 0.5, 0.65), grey(0.2)]
check(seenColours.allSatisfy { apart(hlg.converted(asHLG($0)), $0) < 0.01 }, "the same colours as in an ordinary video (HLG)")
check(seenColours.allSatisfy { apart(wideOnly.converted(asWide($0)), $0) < 0.01 }, "the same colours as in an ordinary video (wide)")
check(seenColours.prefix(3).allSatisfy { apart(asHLG($0), $0) > 0.05 && apart(asWide($0), $0) > 0.05 }, "which unconverted they are not")
// What the shader does with the table
func looked(_ table: [Float16], _ c: Colour, _ size: Int) -> Colour {
    let at = c * Double(size - 1), low = SIMD3<Int>(at.rounded(.down)), part = at - Colour(low)
    var sum = grey(0)
    for i in 0..<8 {
        let up = SIMD3(i & 1, i >> 1 & 1, i >> 2 & 1)
        let q = SIMD3(min(low.x + up.x, size - 1), min(low.y + up.y, size - 1), min(low.z + up.z, size - 1))
        let share = (up.x == 1 ? part.x : 1 - part.x) * (up.y == 1 ? part.y : 1 - part.y) * (up.z == 1 ? part.z : 1 - part.z)
        let k = 4 * (q.x + size * (q.y + size * q.z))
        sum += share * Colour(Double(table[k]), Double(table[k + 1]), Double(table[k + 2]))
    }
    return sum
}
let made = hlg.table(), size = VideoColours.tableSize
check(made.count == 4 * size * size * size && seenColours.allSatisfy { apart(looked(made, asHLG($0), size), $0) < 0.01 }, "the table gives the same")

print("\(passed) passed, \(failed) failed")
exit(failed == 0 ? 0 : 1)
