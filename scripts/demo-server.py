#!/usr/bin/env python3
"""界面截图用的假 Jellyfin 服务器：虚构片目、程序生成的封面，只监听回环地址。"""

from __future__ import annotations

import colorsys
import json
import math
import struct
import sys
import zlib
from functools import lru_cache
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse

USER = "demo-user"
TICKS = 10_000_000
SAMPLE: Path | None = None


def png(width: int, height: int, seed: int) -> bytes:
    """渐变天空、一轮圆月和两道山脊，让不同条目一眼能分开。按列整段写入，几毫秒一张。"""
    hue = (seed * 0.137) % 1.0
    top = colorsys.hls_to_rgb(hue, 0.20, 0.55)
    bottom = colorsys.hls_to_rgb((hue + 0.12) % 1.0, 0.58, 0.60)
    ridges = ((0.68, 0.09, seed, colorsys.hls_to_rgb((hue + 0.55) % 1.0, 0.14, 0.35)),
              (0.80, 0.07, seed * 2.3, colorsys.hls_to_rgb((hue + 0.55) % 1.0, 0.08, 0.30)))
    stride = width * 3 + 1
    pixels = bytearray()
    for y in range(height):
        t = y / max(1, height - 1)
        pixels += b"\x00" + bytes(int(255 * (a + (b - a) * t)) for a, b in zip(top, bottom)) * width
    cx, cy, radius = width * (0.25 + (seed % 5) * 0.12), height * 0.30, min(width, height) * 0.11
    for y in range(max(0, int(cy - radius)), min(height, int(cy + radius) + 1)):
        half = math.sqrt(max(0.0, radius * radius - (y - cy) ** 2))
        left, right = max(0, int(cx - half)), min(width, int(cx + half))
        pixels[y * stride + 1 + left * 3:y * stride + 1 + right * 3] = b"\xfa\xf2\xdc" * max(0, right - left)
    for base, swing, phase, color in ridges:
        for x in range(width):
            line = int(height * (base + swing * math.sin(x / width * 7 + phase) * math.cos(x / width * 3 + phase)))
            line = min(height, max(0, line))
            for channel, value in enumerate(color):
                pixels[line * stride + 1 + x * 3 + channel::stride] = bytes([int(255 * value)]) * (height - line)

    def chunk(kind: bytes, data: bytes) -> bytes:
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))

    header = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) + chunk(b"IDAT", zlib.compress(bytes(pixels), 1)) + chunk(b"IEND", b"")


@lru_cache(maxsize=256)
def artwork(kind: str, seed: int) -> bytes:
    sizes = {"Primary": (400, 600), "Backdrop": (960, 540), "Thumb": (640, 360), "Chapter": (320, 180), "Logo": (4, 1)}
    return png(*sizes.get(kind, (400, 600)), seed)


def source(item_id: str, minutes: int, width: int, height: int, name: str) -> dict:
    return {
        "Id": item_id, "Name": name, "Container": "mp4", "Size": minutes * 90_000_000, "Bitrate": 12_000_000,
        "Path": f"/media/{name}.mp4", "RunTimeTicks": minutes * 60 * TICKS,
        "SupportsDirectPlay": True, "SupportsDirectStream": True, "SupportsTranscoding": True,
        "DefaultAudioStreamIndex": 1,
        "MediaStreams": [
            {"Type": "Video", "Index": 0, "Codec": "h264", "Width": width, "Height": height, "AverageFrameRate": 60,
             "VideoRangeType": "SDR", "IsDefault": True},
            {"Type": "Audio", "Index": 1, "Codec": "aac", "Language": "chi", "DisplayTitle": "国语 · AAC 立体声",
             "IsDefault": True},
            {"Type": "Audio", "Index": 2, "Codec": "eac3", "Language": "eng", "DisplayTitle": "英语 · 杜比数字+ 5.1"},
            {"Type": "Subtitle", "Index": 3, "Codec": "subrip", "Language": "chi", "DisplayTitle": "简体中文",
             "IsTextSubtitleStream": True},
        ],
    }


PEOPLE = [("p1", "林晚秋", "沈禾"), ("p2", "周临川", "顾远"), ("p3", "苏蔓", "方知夏"), ("p4", "陈默", "老船长"),
          ("p5", "许知远", "导演")]


def person_ref(entry: tuple[str, str, str]) -> dict:
    identifier, name, role = entry
    return {"Id": identifier, "Name": name, "Role": role, "Type": "Director" if role == "导演" else "Actor",
            "PrimaryImageTag": "t"}


def item(identifier: str, name: str, kind: str, seed: int, **extra) -> dict:
    record = {
        "Id": identifier, "Name": name, "Type": kind, "ImageTags": {"Primary": "t", "Thumb": "t"},
        "BackdropImageTags": ["t"], "_seed": seed,
        "UserData": {"IsFavorite": False, "Played": False, "PlaybackPositionTicks": 0},
    }
    if kind not in ("CollectionFolder", "Series", "Season", "Person"):
        record["MediaType"] = "Video"
    record.update(extra)
    return record


def movie(identifier: str, name: str, seed: int, year: int, minutes: int, library: str, *,
          width: int = 3840, height: int = 2160, favorite: bool = False, position: int = 0, played: bool = False,
          tags: list[str] | None = None) -> dict:
    return item(
        identifier, name, "Movie", seed, ParentId=library, ProductionYear=year, RunTimeTicks=minutes * 60 * TICKS,
        Overview="一封寄错地址的信，把两个素不相识的人带回了二十年前的那个雨季。山路、旧车站和没说出口的话，"
                 "在漫长的归途里一点点拼成了完整的故事。",
        CommunityRating=7.4 + (seed % 5) * 0.3, OfficialRating="PG-13", Width=width, Height=height, Tags=tags or [],
        Genres=["剧情", "冒险"], GenreItems=[{"Id": "g1", "Name": "剧情"}, {"Id": "g2", "Name": "冒险"}],
        Studios=[{"Id": "s1", "Name": "远山影业"}], Taglines=["有些路，要走两次才看得清。"],
        People=[person_ref(p) for p in PEOPLE],
        Chapters=[{"Name": title, "StartPositionTicks": i * 600 * TICKS, "ImageTag": "t"}
                  for i, title in enumerate(["序章", "来信", "山路", "旧车站", "归途"])],
        MediaSources=[source(identifier, minutes, width, height, name)],
        UserData={"IsFavorite": favorite, "Played": played, "PlaybackPositionTicks": position * 60 * TICKS},
    )


def build() -> dict[str, dict]:
    libraries = [
        item("lib-movies", "电影", "CollectionFolder", 1, CollectionType="movies"),
        item("lib-shows", "剧集", "CollectionFolder", 4, CollectionType="tvshows"),
        item("lib-vr", "VR 全景", "CollectionFolder", 7, CollectionType="homevideos"),
    ]
    movies = [
        movie("m1", "山谷来信", 2, 2025, 118, "lib-movies", favorite=True, position=47),
        movie("m2", "深海信号", 3, 2024, 132, "lib-movies"),
        movie("m3", "长夜将明", 5, 2023, 104, "lib-movies", played=True),
        movie("m4", "第九个站台", 6, 2026, 96, "lib-movies", favorite=True),
        movie("m5", "风从北方来", 8, 2022, 141, "lib-movies", position=12),
        movie("m6", "纸上的海", 9, 2025, 88, "lib-movies"),
        movie("m7", "一座没有名字的岛，以及它漫长到几乎看不到尽头的夏天", 10, 2021, 167, "lib-movies"),
        movie("v1", "环形轨道 VR180 SBS", 11, 2025, 22, "lib-vr", width=7680, height=3840, tags=["VR180"]),
        movie("v2", "雪原营地 360°", 12, 2024, 15, "lib-vr", width=5760, height=2880, tags=["VR360"]),
    ]
    series = item("show1", "候鸟", "Series", 13, ParentId="lib-shows", ProductionYear=2025, ChildCount=2,
                  Overview="一群离开故乡的人，在每一个迁徙的季节重新相遇。", CommunityRating=8.6,
                  Genres=["剧情"], People=[person_ref(p) for p in PEOPLE[:4]],
                  UserData={"IsFavorite": True, "Played": False, "UnplayedItemCount": 5})
    seasons = [item(f"season{n}", f"第 {n} 季", "Season", 13 + n, SeriesId="show1", SeriesName="候鸟",
                    IndexNumber=n, ParentId="show1") for n in (1, 2)]
    episodes = []
    for index, title in enumerate(["启程", "渡口", "南风", "旧信", "归巢", "长堤"], start=1):
        episodes.append(item(
            f"e{index}", title, "Episode", 20 + index, SeriesId="show1", SeriesName="候鸟", SeasonId="season1",
            IndexNumber=index, ParentIndexNumber=1, ParentId="season1", RunTimeTicks=46 * 60 * TICKS,
            Overview="渡口停航的那个清晨，所有人都被迫留了下来。", Width=1920, Height=1080,
            MediaSources=[source(f"e{index}", 46, 1920, 1080, title)],
            UserData={"IsFavorite": False, "Played": index < 3, "PlaybackPositionTicks": 18 * 60 * TICKS if index == 3 else 0},
        ))
    people = [item(i, name, "Person", 30 + n, Overview="演员。", PremiereDate="1990-04-12T00:00:00Z",
                   ProductionLocations=["杭州"]) for n, (i, name, _) in enumerate(PEOPLE)]
    return {entry["Id"]: entry for entry in [*libraries, *movies, series, *seasons, *episodes, *people]}


CATALOG = build()


def public(entry: dict) -> dict:
    return {key: value for key, value in entry.items() if not key.startswith("_")}


def listing(entries: list[dict], start: int = 0, limit: int = 200) -> dict:
    return {"Items": [public(e) for e in entries[start:start + limit]], "TotalRecordCount": len(entries)}


def of_kind(*kinds: str) -> list[dict]:
    return [entry for entry in CATALOG.values() if entry["Type"] in kinds]


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt: str, *args: object) -> None:
        sys.stderr.write("demo %s\n" % (fmt % args))

    def send(self, body: bytes, kind: str = "application/json", status: int = 200, headers: dict | None = None) -> None:
        self.send_response(status)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        for key, value in (headers or {}).items():
            self.send_header(key, value)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def json(self, value: object) -> None:
        self.send(json.dumps(value, ensure_ascii=False).encode("utf-8"), "application/json; charset=utf-8")

    def stream(self) -> None:
        if SAMPLE is None or not SAMPLE.is_file():
            self.send(b"", status=404)
            return
        data = SAMPLE.read_bytes()
        requested = self.headers.get("Range", "")
        headers = {"Accept-Ranges": "bytes", "ETag": '"demo-sample"'}
        if not requested.startswith("bytes="):
            self.send(data, "video/mp4", headers=headers)
            return
        first, _, last = requested[6:].partition("-")
        begin = int(first) if first else max(0, len(data) - int(last))
        end = min(len(data) - 1, int(last)) if first and last else len(data) - 1
        headers["Content-Range"] = f"bytes {begin}-{end}/{len(data)}"
        self.send(data[begin:end + 1], "video/mp4", 206, headers)

    def do_HEAD(self) -> None:
        self.do_GET()

    def do_DELETE(self) -> None:
        self.json({"IsFavorite": False, "Played": False})

    def do_POST(self) -> None:
        self.rfile.read(int(self.headers.get("Content-Length") or 0))
        parts = [p for p in urlparse(self.path).path.split("/") if p]
        if parts == ["Users", "AuthenticateByName"]:
            self.json({"AccessToken": "demo-token", "User": {"Id": USER, "Name": "演示"}})
        elif len(parts) == 3 and parts[2] == "PlaybackInfo" and parts[1] in CATALOG:
            self.json({"PlaySessionId": "demo-session", "MediaSources": CATALOG[parts[1]].get("MediaSources", [])})
        elif parts and parts[0] in ("UserFavoriteItems", "UserPlayedItems"):
            self.json({"IsFavorite": True, "Played": True})
        else:
            self.send(b"", status=204)

    def do_GET(self) -> None:
        url = urlparse(self.path)
        parts = [p for p in url.path.split("/") if p]
        query = {key.lower(): values[0] for key, values in parse_qs(url.query).items()}
        start = int(query.get("startindex", 0))
        limit = int(query.get("limit", 200))
        movies = of_kind("Movie")
        match parts:
            case ["System", "Info", "Public"]:
                self.json({"Id": "demo-server", "Version": "10.11.0", "ServerName": "客厅服务器"})
            case ["Users", "Me"]:
                self.json({"Id": USER})
            case ["UserViews"]:
                self.json(listing(of_kind("CollectionFolder")))
            case ["UserItems", "Resume"]:
                resume = [e for e in CATALOG.values() if e["UserData"].get("PlaybackPositionTicks")]
                self.json(listing(resume, 0, limit))
            case ["Shows", "NextUp"]:
                self.json(listing([CATALOG["e3"], CATALOG["e4"]]))
            case ["Shows", _, "Seasons"]:
                self.json(listing(of_kind("Season")))
            case ["Shows", _, "Episodes"]:
                season = query.get("seasonid")
                self.json(listing([e for e in of_kind("Episode") if season in (None, e["SeasonId"])]))
            case ["Items", "Latest"]:
                parent = query.get("parentid")
                latest = [e for e in [*movies, CATALOG["show1"]] if parent in (None, e.get("ParentId"))]
                self.json([public(e) for e in latest[:limit]])
            case ["Items", "Filters2"] | ["Items", "Filters"]:
                self.json({"Genres": [{"Id": "g1", "Name": "剧情"}, {"Id": "g2", "Name": "冒险"}],
                           "Tags": ["VR180", "VR360"], "Years": [2026, 2025, 2024], "OfficialRatings": ["PG-13"]})
            case ["Items"]:
                self.json(listing(self.search(query), start, limit))
            case ["Items", identifier] if identifier in CATALOG:
                self.json(public(CATALOG[identifier]))
            case ["Items", _, "Similar"]:
                self.json(listing(movies[1:7]))
            case ["Items", _, "SpecialFeatures"]:
                self.json([])
            case ["Items", identifier, "Images", kind, *_]:
                seed = CATALOG.get(identifier, {}).get("_seed", sum(identifier.encode()))
                self.send(artwork(kind, seed), "image/png", headers={"Cache-Control": "max-age=600"})
            case ["Videos", _, "AdditionalParts"] | ["MediaSegments", _]:
                self.json(listing([]))
            case ["Videos", _, name] if name.startswith("stream"):
                self.stream()
            case ["Persons"]:
                self.json(listing(of_kind("Person"), start, limit))
            case ["Genres"]:
                self.json(listing([item("g1", "剧情", "Genre", 40), item("g2", "冒险", "Genre", 41)]))
            case ["Studios"]:
                self.json(listing([item("s1", "远山影业", "Studio", 42)]))
            case ["Search", "Hints"]:
                term = query.get("searchterm", "")
                self.json({"SearchHints": [
                    {"Id": e["Id"], "Name": e["Name"], "Type": e["Type"]} for e in CATALOG.values() if term and term in e["Name"]
                ]})
            case _:
                self.send(b"{}", status=404)

    def search(self, query: dict[str, str]) -> list[dict]:
        entries = list(CATALOG.values())
        parent = query.get("parentid")
        if parent:
            entries = [e for e in entries if e.get("ParentId") == parent]
        else:
            entries = [e for e in entries if e["Type"] in ("Movie", "Series", "Episode")]
        if kinds := query.get("includeitemtypes"):
            entries = [e for e in entries if e["Type"] in kinds.split(",")]
        if query.get("isfavorite") == "true":
            entries = [e for e in entries if e["UserData"].get("IsFavorite")]
        if term := query.get("searchterm"):
            entries = [e for e in entries if term in e["Name"]]
        if person := query.get("personids"):
            entries = [e for e in entries if any(p["Id"] == person for p in e.get("People", []))]
        if "IsPlayed" in query.get("filters", ""):
            entries = [e for e in entries if e["UserData"].get("Played")]
        return entries


def main() -> int:
    global SAMPLE
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 8096
    SAMPLE = Path(sys.argv[2]) if len(sys.argv) > 2 else None
    ThreadingHTTPServer(("127.0.0.1", port), Handler).serve_forever()
    return 0


if __name__ == "__main__":
    sys.exit(main())
