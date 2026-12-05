#!/usr/bin/env python3
"""Poll a GitHub Actions run and download the produced OpenWRT firmware."""
import json
import os
import subprocess
import sys
import time
import urllib.request
import zipfile

RUN_ID = os.environ.get("RUN_ID", "47476627092")
REPO = os.environ.get("REPO", "mark-zhaofei/openwrt-rpi4b-build")
OUT_DIR = os.environ.get("OUT_DIR", r"C:\Users\qinji\WorkBuddy\2026-12-05-11-41-40\firmware")
POLL_SECONDS = int(os.environ.get("POLL_SECONDS", "60"))


def get_token():
    p = subprocess.run(
        ["git", "credential", "fill"],
        input="protocol=https\nhost=github.com\n\n",
        capture_output=True,
        text=True,
    )
    for line in p.stdout.splitlines():
        if line.startswith("password="):
            return line.split("=", 1)[1]
    raise RuntimeError("No GitHub credential found in git credential manager")


TOKEN = get_token()


def api(url):
    req = urllib.request.Request(
        url,
        headers={
            "Authorization": f"token {TOKEN}",
            "Accept": "application/vnd.github+json",
            "User-Agent": "workbuddy-firmware-fetch",
        },
    )
    with urllib.request.urlopen(req, timeout=30) as r:
        return json.load(r)


def wait_for_run():
    while True:
        data = api(f"https://api.github.com/repos/{REPO}/actions/runs/{RUN_ID}")
        status = data.get("status")
        conclusion = data.get("conclusion")
        jobs = api(f"https://api.github.com/repos/{REPO}/actions/runs/{RUN_ID}/jobs")
        job = jobs["jobs"][0]
        current = [s["name"] for s in job["steps"] if s["status"] == "in_progress"]
        print(
            f"[{time.strftime('%H:%M:%S')}] run={status} conclusion={conclusion} step={current}",
            flush=True,
        )
        if status == "completed":
            return conclusion
        time.sleep(POLL_SECONDS)


def download_artifacts():
    os.makedirs(OUT_DIR, exist_ok=True)
    arts = api(f"https://api.github.com/repos/{REPO}/actions/runs/{RUN_ID}/artifacts")
    print(f"Found {len(arts['artifacts'])} artifact(s)", flush=True)
    saved = []
    for a in arts["artifacts"]:
        name = a["name"]
        size = a.get("size_in_bytes") or a.get("size") or 0
        print(f"Downloading {name} ({size} bytes)", flush=True)
        req = urllib.request.Request(
            a["archive_download_url"],
            headers={
                "Authorization": f"token {TOKEN}",
                "User-Agent": "workbuddy-firmware-fetch",
            },
        )
        zip_path = os.path.join(OUT_DIR, name + ".zip")
        with urllib.request.urlopen(req, timeout=120) as r, open(zip_path, "wb") as f:
            f.write(r.read())
        with zipfile.ZipFile(zip_path) as z:
            for member in z.namelist():
                target = os.path.join(OUT_DIR, os.path.basename(member))
                with open(target, "wb") as f:
                    f.write(z.read(member))
                saved.append(target)
                print(f"  extracted {target}", flush=True)
    return saved


def main():
    conclusion = wait_for_run()
    if conclusion != "success":
        print(f"Build did not succeed: {conclusion}", flush=True)
        sys.exit(1)
    files = download_artifacts()
    print("=== DOWNLOADED FILES ===", flush=True)
    for f in files:
        print(f"  {f} ({os.path.getsize(f)} bytes)", flush=True)


if __name__ == "__main__":
    main()
