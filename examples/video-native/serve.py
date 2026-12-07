# The media for CI's check (.github/workflows/native-video.yml): the files
# under media/ over http on 127.0.0.1, with the MIME types players expect
# (HLS playlists and MPEG-TS segments; Python's own guess differs on
# Windows) and byte ranges, as a CDN serves them. Each request is logged.
#   python serve.py <port> <dir>
import functools
import http.server
import os
import sys


class Handler(http.server.SimpleHTTPRequestHandler):
    extensions_map = {
        **http.server.SimpleHTTPRequestHandler.extensions_map,
        ".m3u8": "application/vnd.apple.mpegurl",
        ".ts": "video/mp2t",
        ".mp4": "video/mp4",
    }

    def send_head(self):
        rng = self.headers.get("Range")
        path = self.translate_path(self.path)
        if not rng or not rng.startswith("bytes=") or not os.path.isfile(path):
            return super().send_head()
        size = os.path.getsize(path)
        start, _, end = rng[6:].partition("-")
        try:
            first = int(start) if start else max(0, size - int(end))
            last = int(end) if start and end else size - 1
        except ValueError:
            return super().send_head()
        last = min(last, size - 1)
        if first > last:
            self.send_error(416)
            return None
        f = open(path, "rb")
        f.seek(first)
        self.send_response(206)
        self.send_header("Content-Type", self.guess_type(path))
        self.send_header("Content-Range", f"bytes {first}-{last}/{size}")
        self.send_header("Content-Length", str(last - first + 1))
        self.send_header("Accept-Ranges", "bytes")
        self.end_headers()
        self.remaining = last - first + 1
        return f

    def copyfile(self, source, outputfile):
        left = getattr(self, "remaining", None)
        if left is None:
            return super().copyfile(source, outputfile)
        while left > 0:
            chunk = source.read(min(65536, left))
            if not chunk:
                break
            outputfile.write(chunk)
            left -= len(chunk)

    def end_headers(self):
        if not hasattr(self, "remaining"):
            self.send_header("Accept-Ranges", "bytes")
        super().end_headers()


port, root = int(sys.argv[1]), sys.argv[2]
server = http.server.ThreadingHTTPServer(("127.0.0.1", port), functools.partial(Handler, directory=root))
print(f"serving {root} on http://127.0.0.1:{port}", flush=True)
server.serve_forever()
