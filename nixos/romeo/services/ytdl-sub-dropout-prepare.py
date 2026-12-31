"""Sign in to Dropout for yt-dlp, and list the seasons to download.

Usage: ytdl-sub-dropout-prepare <login file> <cookies.txt> <subscriptions in> <subscriptions out>

The subscriptions are ytdl-sub's, as JSON (which is YAML too). Each show in
them has a dropout_slug; this replaces it with the name and page of every
season Dropout has now.

The login file has the email address on its first line and the password on its
second. A session that still works is kept, so this rarely signs in at all.

yt-dlp can sign in by itself, but not pick one of the profiles Dropout added
in 2026, and without one it gets no video (yt-dlp#17823; the fix, #17928, is
unmerged). Given a session with a profile it needs no login.
"""

import html
import http.cookiejar
import json
import os
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

SITE = "https://watch.dropout.tv"
# Any episode does: its page says whether this session may watch it.
EPISODE = f"{SITE}/game-changer/season:2/videos/yes-or-no"

jar = http.cookiejar.MozillaCookieJar()
opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(jar))
# Without an Accept header the login page answers 406.
opener.addheaders = [("User-Agent", "Mozilla/5.0"), ("Accept", "text/html,*/*")]


def fetch(url, data=None, headers=None):
    req = urllib.request.Request(url, data=data, headers=headers or {})
    for attempt in range(5):
        try:
            with opener.open(req, timeout=60) as resp:
                return resp.read().decode()
        except urllib.error.HTTPError as e:
            if attempt == 4 or (e.code != 429 and e.code < 500):
                raise
        except OSError:
            if attempt == 4:
                raise
        time.sleep(20)


def find(pattern, page, what):
    match = re.search(pattern, page)
    if not match:
        sys.exit(f"No {what} on Dropout's page; the site has changed")
    return html.unescape(match[1])


def can_watch():
    page = fetch(EPISODE)
    # Only pages of a session with a profile have the player, so look for it
    # too: the profile picker isn't marked unauthorized.
    return "embed_url:" in page and 'id="watch-unauthorized"' not in page


def sign_in(email, password):
    page = fetch(f"{SITE}/login")
    page = fetch(f"{SITE}/login", urllib.parse.urlencode({
        "email": email,
        "password": password,
        "authenticity_token": find(r'name="authenticity_token" value="([^"]+)"', page, "login token"),
        "utf8": "✓",
    }).encode())
    if "incorrect email address or password" in page:
        sys.exit("Dropout refused the email address or password")

    page = fetch(f"{SITE}/profile/pick")
    fetch(
        f"{SITE}/profile/login",
        json.dumps({"profile_index": 0}).encode(),
        {
            "Content-Type": "application/json",
            "X-CSRF-Token": find(r'<meta name="csrf-token" content="([^"]+)"', page, "profile token"),
        },
    )


def add_seasons(show):
    slug = show.pop("dropout_slug")
    page = fetch(f"{SITE}/{slug}")
    seasons = sorted({int(n) for n in re.findall(rf'/{re.escape(slug)}/season:(\d+)"', page)})
    if not seasons:
        sys.exit(f"No seasons on Dropout's page for {slug}; the site has changed")
    print(f"{slug}: seasons {', '.join(map(str, seasons))}")
    for n in seasons:
        show[f"s{n:02}_name"] = f"Season {n}"
        show[f"s{n:02}_url"] = f"{SITE}/{slug}/season:{n}"


def main():
    login, cookies, template, output = map(Path, sys.argv[1:])
    os.umask(0o077)

    if cookies.exists():
        try:
            jar.load(str(cookies), ignore_discard=True)
        except (http.cookiejar.LoadError, OSError) as e:
            print(f"Ignoring the saved session: {e}")
    if any(c.name == "_session" for c in jar) and can_watch():
        print("The saved session still works")
    else:
        jar.clear()
        lines = login.read_text().splitlines()
        if len(lines) < 2:
            sys.exit("The secret needs two lines: the email address, then the password")
        sign_in(lines[0].strip(), lines[1])
        if not can_watch():
            sys.exit("Signed in to Dropout, but it won't play an episode: no subscription, or the login or profile step has changed")
        print("Signed in")

    jar.save(str(cookies), ignore_discard=True)

    subscriptions = json.loads(template.read_text())
    for preset, groups in subscriptions.items():
        if preset != "__preset__":
            for shows in groups.values():
                for show in shows.values():
                    add_seasons(show)
    output.write_text(json.dumps(subscriptions, indent=1))


main()
