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
        == "https://github.com/MrPresident03/Vr-player/releases/download/places-1/saturn.jpg", "where a place comes from")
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

print("\(passed) passed, \(failed) failed")
exit(failed == 0 ? 0 : 1)
