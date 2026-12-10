#!/bin/sh
# Publishes releases/ (appcast.xml, DMGs, release notes) to the Cloudflare Pages project behind
# app.leeguoo.com/thermo/ (relayed by the App Center, repo leeguooooo/app).
# Static files only — no Workers, KV or databases.
#
#   scripts/publish.sh
#   CLOUDFLARE_API_TOKEN / CLOUDFLARE_ACCOUNT_ID override the defaults below.
set -eu
cd "$(dirname "$0")/.."

PROJECT="${PAGES_PROJECT:-thermo-updates}"
export CLOUDFLARE_ACCOUNT_ID="${CLOUDFLARE_ACCOUNT_ID:-3d050f54dac3fb90c344e3889ec45792}"
TOKEN_FILE="${CLOUDFLARE_TOKEN_FILE:-$HOME/.private_keys/cf-thermo-pages.token}"
if [ -z "${CLOUDFLARE_API_TOKEN:-}" ]; then
    CLOUDFLARE_API_TOKEN="$(cat "$TOKEN_FILE")"
    export CLOUDFLARE_API_TOKEN
fi

VERSION="$(sed -n 's/.*static let string = "\(.*\)"/\1/p' Sources/ThermoKit/Version.swift)"
R=releases
[ -f "$R/appcast.xml" ] || { echo "no $R/appcast.xml — run: make release" >&2; exit 1; }
[ -f "$R/Thermo-$VERSION.dmg" ] || { echo "no $R/Thermo-$VERSION.dmg" >&2; exit 1; }

cp install.sh "$R/install.sh"

# Public addresses live on app.leeguoo.com/thermo/ (the App Center relays to this project).
# Here: newest-DMG redirect, cache rules, and the bare host sends people to the product page.
printf '/download /Thermo-%s.dmg 302\n/ https://app.leeguoo.com/thermo 301\n' "$VERSION" > "$R/_redirects"

# Pages refuses files over 25 MiB. Those installers are served from the GitHub Release of their
# version (create it before publishing) and Pages only redirects to them; Sparkle follows redirects.
# The stage holds clones of every installer (GBs of logical size); always remove it, on success or error.
STAGE_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/thermo-publish.XXXXXX")"
trap 'rm -rf "$STAGE_ROOT"' EXIT
trap 'exit 130' INT TERM
STAGE="$STAGE_ROOT/releases"
cp -cR "$R" "$STAGE"
for f in $(find "$STAGE" -type f -size +25600k); do
    name="$(basename "$f")"
    ver="$(printf '%s' "$name" | sed -nE 's/^Thermo-([0-9.]*[0-9])\.(dmg|zip)$/\1/p')"
    # A delta (Thermo<new build>-<old build>.delta) belongs to the release whose appcast item lists it.
    if [ -z "$ver" ] && printf '%s' "$name" | grep -qE '^Thermo[0-9]+-[0-9]+\.delta$'; then
        ver="$(python3 -I - "$R/appcast.xml" "$name" <<'PY'
import sys, xml.etree.ElementTree as ET
S = '{http://www.andymatuschak.org/xml-namespaces/sparkle}'
for item in ET.parse(sys.argv[1]).iter('item'):
    if any(e.get('url', '').endswith('/' + sys.argv[2]) for e in item.iter('enclosure')):
        print(item.findtext(S + 'shortVersionString') or ''); break
PY
)"
        # A delta whose release has dropped out of the appcast still lives on that release's GitHub page.
        if [ -z "$ver" ]; then
            ver="$(curl -sf "https://api.github.com/repos/leeguooooo/thermo/releases?per_page=100" | python3 -I -c '
import json, sys
name = sys.argv[1]
for r in json.load(sys.stdin):
    if any(a["name"] == name for a in r.get("assets", [])):
        print(r["tag_name"].lstrip("v")); break
' "$name")"
        fi
    fi
    [ -n "$ver" ] || { echo "$name is over 25 MiB and is not a Thermo installer or listed delta; Pages cannot serve it" >&2; exit 1; }
    url="https://github.com/leeguooooo/thermo/releases/download/v$ver/$name"
    curl -sfIL -o /dev/null "$url" || { echo "$name is over 25 MiB: attach it to GitHub Release v$ver first ($url)" >&2; exit 1; }
    rm "$f"
    printf '/%s %s 302\n' "$name" "$url" >> "$STAGE/_redirects"
done
rm -f "$R/index.html"
cat > "$R/_headers" <<'H'
/appcast.xml
  Cache-Control: no-cache
  Content-Type: application/xml; charset=utf-8
/*.dmg
  Cache-Control: public, max-age=31536000, immutable
H
cp "$R/_headers" "$STAGE/_headers"

WA_PASSTHROUGH=1 wrangler pages deploy "$STAGE" --project-name "$PROJECT" --branch main --commit-dirty=true
echo "published: https://app.leeguoo.com/thermo/appcast.xml (origin https://$PROJECT.pages.dev)"
