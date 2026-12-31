"""Give Nebula shows Nebula's titles, descriptions, dates and artwork.

Usage: ytdl-sub-nebula-metadata <shows.json> <state.json>

For every episode file that is there (sNN.eMM, whichever site it came from)
this rewrites the .nfo and -thumb.jpg beside it, and adds a season.nfo and
poster per season and the show's description and artwork. The videos are never
touched. Needs no login: Nebula's metadata is public.

Only what changed is written: Silo rereads a file whose size or date changed.
The state file remembers which image each picture was made from.
"""

import json
import os
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
import xml.etree.ElementTree as ET
from pathlib import Path

API = "https://content.api.nebula.app/content/"
AUTH = "https://users.api.nebula.app/api/v1/authorization/"
AGENT = {"User-Agent": "Mozilla/5.0"}


def fetch(url, headers=None, data=None):
    for attempt in range(6):
        # Nebula answers 429 to about two dozen requests in quick succession.
        time.sleep(2 if "api.nebula" in url else 0.3)
        req = urllib.request.Request(url, data=data, headers=AGENT | (headers or {}))
        try:
            with urllib.request.urlopen(req, timeout=60) as resp:
                return resp.read()
        except urllib.error.HTTPError as e:
            if attempt == 5 or (e.code != 429 and e.code < 500):
                raise
        except OSError:
            if attempt == 5:
                raise
        time.sleep(15)


def replace(path, data):
    """Write through a temporary file, so Silo never reads half of one."""
    fd, tmp = tempfile.mkstemp(dir=path.parent, prefix=".metadata-")
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(data)
        os.chmod(tmp, 0o644)
        os.replace(tmp, path)
    except BaseException:
        os.unlink(tmp)
        raise


def write_xml(path, root):
    ET.indent(root)
    data = ET.tostring(root, encoding="utf-8", xml_declaration=True)
    if path.exists() and path.read_bytes() == data:
        return False
    replace(path, data)
    return True


def element(tag, fields):
    root = ET.Element(tag)
    for name, value in fields:
        if value not in (None, ""):
            ET.SubElement(root, name).text = str(value)
    return root


def plot(item):
    """The summary; the full description is links to shops and other channels.
    Before season 10 it only repeats the title. Kept even so: Silo ignores an
    empty plot and would go on showing the one it replaces."""
    return (item.get("short_description") or "").strip() or item["title"]


def source(item, name):
    return ((item.get("images") or {}).get(name) or {}).get("src")


class Art:
    def __init__(self, state_file):
        self.file = state_file
        self.state = json.loads(state_file.read_text()) if state_file.exists() else {}

    def put(self, path, sources, *convert):
        """Make path from the image URLs in sources, unless it was already made
        from them the same way and hasn't been overwritten since (ytdl-sub does
        that). convert is ImageMagick's arguments; {0}, {1} are the images."""
        if not all(sources):
            return False
        recipe = [*sources, *convert]
        have = self.state.get(str(path))
        if path.exists() and have == [recipe, path.stat().st_size, path.stat().st_mtime_ns]:
            return False
        with tempfile.TemporaryDirectory() as tmp:
            files = []
            for i, src in enumerate(sources):
                files.append(f"{tmp}/{i}")
                Path(files[-1]).write_bytes(fetch(f"{src}?format=png" if convert else f"{src}?format=jpeg"))
            if convert:
                out = f"{tmp}/out.jpg"
                subprocess.run(["magick", *(a.format(*files) for a in convert), "-quality", "90", out], check=True)
            else:
                out = files[0]
            replace(path, Path(out).read_bytes())
        self.state[str(path)] = [recipe, path.stat().st_size, path.stat().st_mtime_ns]
        self.file.write_text(json.dumps(self.state, indent=1))
        return True


def main():
    shows = json.loads(Path(sys.argv[1]).read_text())
    art = Art(Path(sys.argv[2]))
    token = json.loads(fetch(AUTH, data=b""))["token"]

    def get(path):
        return json.loads(fetch(f"{API}{path}/", {"Authorization": f"Bearer {token}"}))

    changed = 0
    for show in shows:
        top = Path(show["dir"])
        if not (top / "tvshow.nfo").exists():
            print(f"{show['name']}: nothing downloaded yet")
            continue

        channel = get(show["slug"])
        # ytdl-sub writes this file (and writes it again with each new
        # episode); add what it doesn't know.
        root = ET.parse(top / "tvshow.nfo").getroot()
        for tag, value in (("plot", (channel.get("description") or "").strip()), ("studio", "Nebula")):
            for old in root.findall(tag):
                root.remove(old)
            if value:
                ET.SubElement(root, tag).text = value
        for old in root.findall("uniqueid"):
            root.remove(old)
        ET.SubElement(root, "uniqueid", type="tmdb", default="true").text = show["tmdb"]
        changed += write_xml(top / "tvshow.nfo", root)
        # The banner has the show's logo in the middle, small enough for a
        # portrait crop to hold all of it.
        changed += art.put(
            top / "poster.jpg", [source(channel, "banner")],
            "{0}", "-gravity", "center", "-crop", "960x1440+0+0", "+repage",
        )
        changed += art.put(top / "fanart.jpg", [source(channel, "banner")])
        changed += art.put(top / "landscape.jpg", [source(channel, "featured")])

        for number, page in sorted(show["seasons"].items(), key=lambda s: int(s[0])):
            folder = top / f"Season {int(number):02}"
            if not folder.is_dir():
                continue
            season = get(f"{show['slug']}/season/{page}")
            # An episode that isn't out yet is listed without a video.
            episodes = [e["video"] for e in season["episodes"] if e.get("video")]
            changed += write_xml(folder / "season.nfo", element("season", [
                ("title", show["names"][number]),
                ("seasonnumber", number),
                ("plot", (season.get("description") or season.get("short_description") or "").strip()),
                # Not the season's release_date, which is its trailer's.
                ("premiered", episodes[0]["published_at"][:10] if episodes else ""),
            ]))
            # Nebula's portrait background leaves its lower part empty for the
            # season's logo. Silo prefers this file to ytdl-sub's
            # seasonNN-poster.jpg.
            changed += art.put(
                folder / "poster.jpg",
                [source(season, "background_narrow"), source(season, "title_image")],
                "{0}", "-gravity", "center", "-crop", "1440x2160+0+0", "+repage",
                "(", "{1}", "-resize", "1200x480", ")",
                "-gravity", "center", "-geometry", "+0+620", "-composite",
            )

            for i, video in enumerate(episodes, 1):
                for file in folder.glob(f"s{int(number):02}.e{i:02} - *.mp4"):
                    aired = video["published_at"][:10]
                    changed += write_xml(file.with_suffix(".nfo"), element("episodedetails", [
                        ("title", video["title"]),
                        ("season", number),
                        ("episode", i),
                        ("plot", plot(video)),
                        ("aired", aired),
                        ("year", aired[:4]),
                        ("genre", show["genre"]),
                        ("mpaa", show["rating"]),
                    ]))
                    changed += art.put(file.with_name(f"{file.stem}-thumb.jpg"), [source(video, "thumbnail")])
    print(f"{changed} files written")


main()
