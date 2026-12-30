"""A stand-in video site: a list in the open format, and files with byte ranges."""
import http.server, json, os, re, sys

root, port = sys.argv[1], int(sys.argv[2])
base = f"http://127.0.0.1:{port}"
NAMES = ["Reef dive", "Mountain sunrise", "Old town walk", "Night market", "Glacier flight",
         "Forest rain", "Harbour lights", "Desert road", "Island ferry", "Snow trail"]


def entry(i, name):
    return {"title": name, "videoLength": 6 + i * 100, "video_url": f"{base}/v/{i}",
            "thumbnailUrl": f"{base}/thumb.jpg"}


class Site(http.server.BaseHTTPRequestHandler):
    def reply(self, body, kind="application/json", code=200, extra=()):
        self.send_response(code)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        for k, v in extra:
            self.send_header(k, v)
        self.end_headers()
        try:
            self.wfile.write(body)
        except ConnectionError:  # the player had enough, or was closed
            pass

    def do_GET(self):
        path = self.path.split("?")[0]
        if path == "/deovr":
            videos = [entry(i, n) for i, n in enumerate(NAMES)]
            return self.reply(json.dumps({"scenes": [{"name": "Recent", "list": videos},
                                                     {"name": "Top", "list": videos[:3]}]}).encode())
        if path.startswith("/v/"):
            return self.reply(json.dumps({
                "title": NAMES[int(path[3:])], "is3d": True, "screenType": "dome", "stereoMode": "sbs",
                "encodings": [{"name": "h265", "videoSources": [{"resolution": 2048, "url": f"{base}/clip.mp4"}]}],
            }).encode())
        file = os.path.join(root, os.path.basename(path))
        if not os.path.isfile(file):
            return self.reply(b"", "text/plain", 404)
        data = open(file, "rb").read()
        kind = {".mp4": "video/mp4", ".html": "text/html"}.get(os.path.splitext(file)[1], "image/jpeg")
        wanted = re.match(r"bytes=(\d+)-(\d*)", self.headers.get("Range", ""))
        if not wanted:
            return self.reply(data, kind, extra=[("Accept-Ranges", "bytes")])
        a = int(wanted[1])
        b = min(int(wanted[2]) if wanted[2] else len(data) - 1, len(data) - 1)
        self.reply(data[a:b + 1], kind, 206, [("Content-Range", f"bytes {a}-{b}/{len(data)}")])

    def log_message(self, *args):
        pass


http.server.ThreadingHTTPServer(("127.0.0.1", port), Site).serve_forever()
