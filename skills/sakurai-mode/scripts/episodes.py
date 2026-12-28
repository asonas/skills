"""登録済みの個人用 Vault から「ゲーム作るには」の該当回と場面を読む。"""
import argparse
import json
import os
from pathlib import Path
import re
import sys
import unicodedata

EPISODE = re.compile(r"[A-Z]\d{2}")
TIMED = re.compile(r"^\[([0-9:.]+)\]\(https://youtu\.be/([\w-]{11})\?t=(\d+)\)\s*(.+)$")


def notes_dir():
    """obsidian-vault と同じ登録条件を Windows の絶対パスでも確認する。"""
    if "OBSIDIAN_CONFIG" in os.environ:
        registry = Path(os.environ["OBSIDIAN_CONFIG"]).expanduser()
    elif sys.platform == "win32":
        registry = Path(os.environ["APPDATA"]) / "obsidian/obsidian.json"
    elif sys.platform == "darwin":
        registry = Path.home() / "Library/Application Support/obsidian/obsidian.json"
    else:
        registry = Path(os.environ.get("XDG_CONFIG_HOME", Path.home() / ".config")) / "obsidian/obsidian.json"
    data = json.loads(registry.read_text(encoding="utf-8-sig"))
    if not isinstance(data, dict) or not isinstance(data.get("vaults"), dict):
        raise ValueError("Obsidian の登録形式を確認してください")
    paths = [Path(v["path"]) for v in data["vaults"].values()
             if isinstance(v, dict) and isinstance(v.get("path"), str)
             and Path(v["path"]).name == "asonas"]
    if len(paths) != 1 or not paths[0].is_absolute() or not (paths[0] / ".obsidian").is_dir():
        raise ValueError("有効な asonas の登録を一意に確認できません")
    vault = paths[0].resolve(strict=True)
    if "OBSIDIAN_VAULT" in os.environ:
        specified = os.environ["OBSIDIAN_VAULT"]
        if not specified or Path(specified).resolve(strict=True) != vault:
            raise ValueError("OBSIDIAN_VAULT と登録先が異なります")
    folder = vault / "notes/sakurai"
    if not folder.is_dir() or folder.resolve(strict=True) != folder:
        raise ValueError("登録先の notes/sakurai を確認できません")
    return folder


def plain(text):
    text = re.sub(r"\[\[([^\]\n]+)\]\]", lambda m: m[1].split("|")[-1], text)
    return re.sub(r"\s+\^[\w-]+$", "", text).strip()


def norm(value):
    return unicodedata.normalize("NFKC", value).casefold()


def read_episode(path):
    content = path.read_text(encoding="utf-8-sig")
    header, sep, body = content.partition("\n---\n")
    if not sep or not header.startswith("---\n"):
        raise ValueError("frontmatter がありません")
    meta = {}
    for line in header.splitlines()[1:]:
        key, _, value = line.partition(": ")
        if key in {"episode", "episode_ids", "series", "youtube_id", "source", "keywords"}:
            meta[key] = json.loads(value)
    key = meta["episode"]
    vid = meta["youtube_id"]
    ids = meta.get("episode_ids", [key])
    if (key != path.name[:3] or meta["series"] != "桜井政博のゲーム作るには"
            or not re.fullmatch(r"[A-Za-z0-9_-]{11}", vid)
            or meta["source"] != "https://www.youtube.com/watch?v=" + vid
            or not isinstance(ids, list) or key not in ids
            or not all(EPISODE.fullmatch(i) for i in ids)):
        raise ValueError("回番号または出典が一致しません")
    overview = body.partition("## 要約\n")[2].strip().split("\n")[0]
    scenes = []
    section = ""
    for line in body.splitlines():
        if line.startswith("## "):
            section = line
        match = TIMED.match(line)
        if match and match[2] == vid:
            scenes.append((section == "## 見どころ", match[1], int(match[3]), plain(match[4])))
    if not overview or not scenes or not isinstance(meta["keywords"], list):
        raise ValueError("要約、時刻、または用語がありません")
    return ids, vid, " ".join(meta["keywords"]), plain(overview), scenes


def search(folder, query):
    terms = list(dict.fromkeys(norm(query).split()))
    if not terms:
        raise ValueError("回番号か検索語を指定してください")
    results = []
    paths = sorted(folder.glob("[A-Z][0-9][0-9] *.md"))
    key = next((t.upper() for t in terms if EPISODE.fullmatch(t.upper())), None)
    if key:
        # 通常は対象の1本だけを開く。別番号で収録された回は episode_ids も照合する。
        paths = [p for p in paths if p.name[:3] == key] or paths
    for path in paths:
        try:
            if path.resolve(strict=True).parent != folder or not path.is_file():
                raise ValueError("対象フォルダ外です")
            ids, vid, keywords, summary, scenes = read_episode(path)
        except (ValueError, KeyError, TypeError, OSError) as exc:
            print(f"読み飛ばし　{path.name}　{exc}", file=sys.stderr)
            continue
        title, tags, intro = map(norm, (path.stem, keywords, summary))
        scene_text = [norm(s[3]) for s in scenes]
        score = 0
        for t in terms:
            if EPISODE.fullmatch(t.upper()):
                weight = 100 if t.upper() in ids else 0
            else:
                weight = (12 if t in title else 0) + (5 if t in tags else 0) + (3 if t in intro else 0)
                weight += max((2 if s[0] else 1 for s, val in zip(scenes, scene_text) if t in val), default=0)
            if not weight:
                break
            score += weight
        else:
            ranked = sorted(zip(scenes, scene_text), key=lambda x: (-sum(t in x[1] for t in terms), not x[0][0]))
            results.append((score, path, vid, summary, [pair[0] for pair in ranked[:2]]))
    return sorted(results, key=lambda row: -row[0])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("query", nargs="+", help="例　D04、ヒットストップ、判定 追撃（空白区切りですべてを含む回）")
    args = parser.parse_args()
    try:
        hits = search(notes_dir(), " ".join(args.query))
    except (OSError, ValueError, KeyError, RuntimeError) as error:
        print(f"資料を利用できません　{error}", file=sys.stderr)
        return 2
    if not hits:
        print("該当する回がありません。語を短くするか、回番号で指定してください。")
        return 1
    for _, path, vid, summary, scenes in hits[:4]:
        print(f"\n{path.stem}　https://youtu.be/{vid}\n{path}\n{summary[:210]}")
        for highlight, stamp, sec, words in scenes:
            kind = "見どころ" if highlight else "本文"
            print(f"  {kind} {stamp}　https://youtu.be/{vid}?t={sec}　{words[:135]}")
    return 0


if __name__ == "__main__":
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(encoding="utf-8")
        sys.stderr.reconfigure(encoding="utf-8")
    sys.exit(main())
