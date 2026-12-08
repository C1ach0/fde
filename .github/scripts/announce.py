#!/usr/bin/env python3
"""Post a Discord announcement for the new data pushed under output/.

Usage: announce.py <before-sha> <after-sha> [--dry-run]
The webhook URL comes from the DISCORD_WEBHOOK_URL environment variable.
Nothing is posted when the push only touches timestamps (version.json, changes.json, latest.json).
"""
import json
import os
import subprocess
import sys
import urllib.request

REPO = os.environ.get("GITHUB_REPOSITORY", "C1ach0/fde")
SERVER = os.environ.get("GITHUB_SERVER_URL", "https://github.com")
MAX_NAMES = 12
COLOR_LIVE = 0x2ECC71
COLOR_DEV = 0xF1C40F
COLOR_REMOVED = 0x95A5A6
# Files rewritten on every extraction: alone, they are not news.
NOISE = {"version.json", "changes.json"}


def git(*args, check=True):
    result = subprocess.run(["git", *args], capture_output=True, check=check)
    return result.stdout.decode("utf-8") if result.returncode == 0 else None


def load_json(rev, path):
    text = git("show", f"{rev}:{path}", check=False)
    if text is None:
        return None
    try:
        return json.loads(text)
    except json.JSONDecodeError:
        return None


def changed_files(before, after):
    out = git("diff", "--name-status", "--no-renames", before, after, "--", "output/")
    files = []
    for line in out.splitlines():
        status, _, path = line.partition("\t")
        files.append((status[0], path))
    return files


def catalog_diff(before, after, folder):
    old = load_json(before, f"output/{folder}/catalog.json") or []
    new = load_json(after, f"output/{folder}/catalog.json") or []
    old_by = {e.get("CodeName"): e for e in old if isinstance(e, dict)}
    new_by = {e.get("CodeName"): e for e in new if isinstance(e, dict)}
    added = [new_by[k] for k in new_by if k not in old_by]
    removed = [old_by[k] for k in old_by if k not in new_by]
    modified = [new_by[k] for k in new_by if k in old_by and new_by[k] != old_by[k]]
    return added, removed, modified, len(new_by)


def names(entries):
    labels = [e.get("DisplayName") or e.get("CodeName") or "?" for e in entries]
    shown = ", ".join(labels[:MAX_NAMES])
    if len(labels) > MAX_NAMES:
        shown += f", … (+{len(labels) - MAX_NAMES} more)"
    return shown[:1024]


def plural(n, word, many=None):
    return f"{n} {word if n == 1 else (many or word + 's')}"


def folder_embed(before, after, folder, files):
    commit_url = f"{SERVER}/{REPO}/commit/{after}"
    tree_url = f"{SERVER}/{REPO}/tree/{after}/output/{folder}"
    statuses = {p.split("/", 2)[2] if p.count("/") >= 2 else "": s for s, p in files}
    is_dev = folder.startswith("dev-")

    version = load_json(after, f"output/{folder}/version.json")
    if version is None:
        # The whole folder is gone: devbranch promoted to live, or an old update pruned.
        if not is_dev:
            return None
        return {
            "title": f"Devbranch dataset {folder} retired",
            "description": "The update is now live: use the matching `update-XX` folder.",
            "color": COLOR_REMOVED,
            "url": commit_url,
        }

    meaningful = [p for p in statuses if p not in NOISE]
    if not meaningful:
        return None

    game_version = version.get("GameVersion", "?")
    update = version.get("GameUpdate", "?")
    build = version.get("SteamBuildId", "?")
    is_new_folder = statuses.get("version.json") == "A"

    if is_dev:
        title = f"Devbranch preview: Update {update} ({game_version})"
    elif is_new_folder:
        title = f"Update {update} is live: new dataset ({game_version})"
    else:
        title = f"Update {update} dataset refreshed ({game_version})"

    fields = [
        {"name": "Game version", "value": game_version, "inline": True},
        {"name": "Steam build", "value": str(build), "inline": True},
        {"name": "Branch", "value": version.get("SteamBranch", "public"), "inline": True},
    ]

    added, removed, modified, total = catalog_diff(before, after, folder)
    if is_new_folder:
        fields.append({"name": "Catalog", "value": plural(total, "entry", "entries"), "inline": True})
    elif added or removed or modified:
        fields.append({
            "name": "Catalog",
            "value": f"+{len(added)} added · ~{len(modified)} modified · -{len(removed)} removed",
            "inline": False,
        })
        if added:
            fields.append({"name": "Added", "value": names(added), "inline": False})
        if removed:
            fields.append({"name": "Removed", "value": names(removed), "inline": False})
        if modified:
            fields.append({"name": "Modified", "value": names(modified), "inline": False})

    for data_file, label in (("recipes.json", "Recipes"), ("maps.json", "Maps")):
        if data_file in statuses and not is_new_folder:
            fields.append({"name": label, "value": "Updated", "inline": True})

    icons = [p for p in statuses if p.startswith("assets/") and p.endswith(".png")]
    if icons and not is_new_folder:
        counts = {s: sum(1 for p in icons if statuses[p] == s) for s in "AMD"}
        parts = [f"{n} {w}" for n, w in ((counts["A"], "new"), (counts["M"], "updated"), (counts["D"], "removed")) if n]
        fields.append({"name": "Game icons", "value": ", ".join(parts), "inline": False})

    mod_status = {}
    for path, status in statuses.items():
        if path.startswith("mods/") and path.count("/") >= 2:
            mod = path.split("/")[1]
            if path.endswith(f"{mod}/version.json"):
                mod_status[mod] = status
            else:
                mod_status.setdefault(mod, "M")
    for mod, status in sorted(mod_status.items()):
        verb = {"A": "Added", "D": "Removed", "M": "Updated"}[status]
        pngs = sum(1 for p in statuses if p.startswith(f"mods/{mod}/") and p.endswith(".png") and statuses[p] != "D")
        detail = f"{verb}" + (f" ({plural(pngs, 'icon')})" if status == "A" and pngs else "")
        label = mod.removeprefix("War-WindowsNoEditor_")
        fields.append({"name": f"Mod: {label}", "value": detail, "inline": False})

    return {
        "title": title,
        "url": tree_url,
        "color": COLOR_DEV if is_dev else COLOR_LIVE,
        "fields": fields[:25],
    }


def main():
    args = [a for a in sys.argv[1:] if a != "--dry-run"]
    dry_run = "--dry-run" in sys.argv
    before, after = args[0], args[1]
    if set(before) == {"0"} or git("cat-file", "-e", f"{before}^{{commit}}", check=False) is None:
        before = git("rev-parse", f"{after}~1").strip()
    after = git("rev-parse", after).strip()

    by_folder = {}
    for status, path in changed_files(before, after):
        parts = path.split("/")
        if len(parts) >= 3:
            by_folder.setdefault(parts[1], []).append((status, path))

    embeds = []
    for folder in sorted(by_folder, key=lambda f: (f.startswith("dev-"), f)):
        embed = folder_embed(before, after, folder, by_folder[folder])
        if embed:
            embeds.append(embed)

    if not embeds:
        print("Nothing worth announcing.")
        return

    subject = git("log", "-1", "--format=%s", after).strip()
    for embed in embeds:
        embed["footer"] = {"text": f"{subject} · {after[:7]}"[:2048]}
        embed["timestamp"] = git("log", "-1", "--format=%cI", after).strip()

    payload = {
        "username": "FDE · Foxhole Data Extractor",
        "content": "New Foxhole data is available.",
        "embeds": embeds[:10],
        "allowed_mentions": {"parse": []},
    }

    if dry_run:
        print(json.dumps(payload, indent=2, ensure_ascii=False))
        return

    url = os.environ["DISCORD_WEBHOOK_URL"]
    request = urllib.request.Request(
        url,
        data=json.dumps(payload).encode("utf-8"),
        headers={"Content-Type": "application/json", "User-Agent": "fde-announce"},
        method="POST",
    )
    with urllib.request.urlopen(request) as response:
        print(f"Discord answered {response.status}.")


if __name__ == "__main__":
    main()
