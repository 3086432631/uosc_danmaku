#!/usr/bin/env python3
"""Minimal Bangumi API bridge for uosc_danmaku.

Configuration, including the access token, is read from stdin so secrets never
appear in process arguments or the repository.
"""

from __future__ import annotations

import datetime
import difflib
import json
import pathlib
import re
import shutil
import subprocess
import sys
import urllib.request


API_ROOT = "https://api.bgm.tv/v0"
USER_AGENT = "uosc_danmaku/2.2.0 (https://github.com/3086432631/uosc_danmaku)"


def enabled(value) -> bool:
    return value is True or str(value or "").lower() in {"yes", "true", "1", "on"}


class Bangumi:
    def __init__(self, config: dict):
        self.token = str(config.get("access_token") or "")
        self.proxy = str(config.get("proxy") or "")
        self.private = enabled(config.get("private"))
        self.curl = str(config.get("curl_path") or "") or shutil.which("curl.exe") or shutil.which("curl")
        if not self.token:
            raise RuntimeError("未配置 Bangumi access token")
        if not self.curl:
            raise RuntimeError("找不到 curl")

    def request(self, method: str, path: str, payload=None, authenticated=False, allowed=(200, 202, 204)):
        command = [
            self.curl, "-sS", "-L", "--connect-timeout", "10", "--max-time", "30",
            "-X", method, "-H", "Accept: application/json",
            "-H", "Content-Type: application/json", "-H", f"User-Agent: {USER_AGENT}",
        ]
        if self.proxy:
            command.extend(["--proxy", self.proxy])
        curl_config = ""
        if authenticated:
            command.extend(["--config", "-"])
            curl_config = f'header = "Authorization: Bearer {self.token}"\n'
        if payload is not None:
            command.extend(["--data-binary", json.dumps(payload, ensure_ascii=False)])
        command.extend(["-w", "\n%{http_code}", f"{API_ROOT}/{path.lstrip('/')}"])
        flags = subprocess.CREATE_NO_WINDOW if sys.platform == "win32" else 0
        completed = subprocess.run(
            command, input=curl_config.encode("utf-8"), capture_output=True,
            timeout=40, creationflags=flags,
        )
        output = completed.stdout.decode("utf-8", errors="replace")
        if "\n" not in output:
            detail = completed.stderr.decode("utf-8", errors="replace").strip()
            raise RuntimeError(detail or "Bangumi 请求没有响应")
        body, status_text = output.rsplit("\n", 1)
        status = int(status_text.strip() or 0)
        if status not in allowed:
            if status == 401:
                raise RuntimeError("Bangumi token 无效或已过期")
            if status == 429:
                raise RuntimeError("Bangumi 请求过于频繁")
            raise RuntimeError(f"Bangumi HTTP {status}: {body[:200]}")
        return json.loads(body) if body.strip() else {}


def normalize(text: str) -> str:
    return re.sub(r"[^0-9a-z\u3040-\u30ff\u3400-\u9fff]+", "", str(text or "").lower())


def animap_metadata(anime_id: int) -> dict:
    request = urllib.request.Request(
        f"https://animap.id/api/map/anidb/{anime_id}",
        headers={"Accept": "application/json", "User-Agent": USER_AGENT},
    )
    with urllib.request.urlopen(request, timeout=15) as response:
        result = json.load(response)
    if isinstance(result, dict):
        result = [result]
    return result[0] if result else {}


def choose_subject(items: list[dict], titles: list[str], year=None) -> dict:
    targets = [normalize(title) for title in titles if normalize(title)]
    ranked = []
    for item in items:
        names = [normalize(item.get("name_cn")), normalize(item.get("name"))]
        names = [name for name in names if name]
        exact = any(target == name for target in targets for name in names)
        ratio = max((difflib.SequenceMatcher(None, target, name).ratio()
                     for target in targets for name in names), default=0)
        year_match = bool(year and str(item.get("date") or "")[:4] == str(year))
        ranked.append((int(exact), int(year_match), ratio, item))
    ranked.sort(key=lambda row: (row[0], row[1], row[2]), reverse=True)
    if not ranked or (not ranked[0][0] and ranked[0][2] < 0.72):
        raise RuntimeError("找不到足够可靠的 Bangumi 作品匹配")
    return ranked[0][3]


def load_cache(path: str) -> dict:
    file = pathlib.Path(path)
    if not file.exists():
        return {}
    try:
        return json.loads(file.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}


def save_cache(path: str, data: dict) -> None:
    file = pathlib.Path(path)
    file.parent.mkdir(parents=True, exist_ok=True)
    file.write_text(json.dumps(data, ensure_ascii=False, indent=2), encoding="utf-8")


def episode_number(item: dict):
    for key in ("ep", "sort"):
        try:
            value = float(item.get(key))
        except (TypeError, ValueError):
            continue
        if value >= 0:
            return value
    return None


def fetch_episodes(api: Bangumi, subject_id: int) -> list[dict]:
    episodes = []
    offset = 0
    while True:
        page = api.request("GET", f"episodes?subject_id={subject_id}&type=0&limit=100&offset={offset}")
        data = page.get("data") or []
        episodes.extend(data)
        if len(data) < 100:
            return episodes
        offset += len(data)


def resolve_subject(api: Bangumi, config: dict, cache: dict) -> dict:
    anime_id = int(config.get("anime_id") or 0)
    title = str(config.get("anime_title") or "").strip()
    cache_key = f"{anime_id}:{normalize(title)}"
    if cache_key in cache:
        return cache[cache_key]

    external = {}
    if anime_id > 0 and enabled(config.get("use_animap")):
        try:
            external = animap_metadata(anime_id)
        except Exception:
            external = {}
    canonical = re.sub(r"\s*\(\d{4}\)\s*$", "", str(external.get("title") or ""))
    year = external.get("year")
    search_titles = [canonical, title]
    candidates = {}
    subject_filter = {"type": [2], "nsfw": True}
    if year:
        subject_filter["air_date"] = [f">={year}-01-01", f"<{int(year) + 1}-01-01"]
    for search_title in search_titles:
        if not search_title:
            continue
        result = api.request("POST", "search/subjects?limit=10", {
            "keyword": search_title, "filter": subject_filter,
        })
        for item in result.get("data") or []:
            candidates[item["id"]] = item
    subject = choose_subject(list(candidates.values()), search_titles, year)
    mapping = {
        "subject_id": int(subject["id"]),
        "subject_name": subject.get("name_cn") or subject.get("name") or title,
    }
    cache[cache_key] = mapping
    return mapping


def sync(config: dict) -> dict:
    api = Bangumi(config)
    cache = load_cache(str(config.get("cache_path") or ""))
    mapping = resolve_subject(api, config, cache)
    save_cache(str(config.get("cache_path") or ""), cache)

    subject_id = int(mapping["subject_id"])
    requested = float(config["episode"])
    episodes = fetch_episodes(api, subject_id)
    matches = [item for item in episodes if float(item.get("ep") or -1) == requested]
    if not matches:
        matches = [item for item in episodes if float(item.get("sort") or -1) == requested]
    if not matches:
        raise RuntimeError(f"Bangumi 条目 {subject_id} 中找不到第 {requested:g} 集")

    selected = matches[0]
    episode_id = int(selected["id"])
    numbered = [(episode_number(item), item) for item in episodes]
    numbered = [(number, item) for number, item in numbered if number is not None]
    total = max((number for number, _ in numbered), default=0)
    last = max(numbered, key=lambda pair: pair[0])[1] if numbered else {}
    last_airdate = str(last.get("airdate") or "")[:10]
    completed = (
        enabled(config.get("auto_complete")) and total > 0 and requested >= total
        and (not last_airdate or last_airdate <= datetime.date.today().isoformat())
    )

    api.request(
        "POST", f"users/-/collections/{subject_id}",
        {"type": 2 if completed else 3, "private": api.private},
        authenticated=True, allowed=(200, 202, 204, 400),
    )
    api.request(
        "PUT", f"users/-/collections/-/episodes/{episode_id}",
        {"type": 2}, authenticated=True,
    )
    return {
        "ok": True,
        "subject_id": subject_id,
        "subject_name": mapping["subject_name"],
        "episode_id": episode_id,
        "episode_sort": selected.get("ep") or selected.get("sort"),
        "completed": completed,
        "total_episode": total,
    }


def main() -> None:
    config = json.load(sys.stdin.buffer)
    if config.get("action") != "sync":
        raise ValueError("unknown action")
    print(json.dumps(sync(config), ensure_ascii=True))


try:
    main()
except Exception as exc:
    print(json.dumps({"ok": False, "error": str(exc)}, ensure_ascii=True))
    sys.exit(1)
