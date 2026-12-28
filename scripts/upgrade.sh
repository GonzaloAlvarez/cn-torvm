#!/usr/bin/env bash
# cn-torvm/scripts/upgrade.sh — move the unkernel pin. Run it in the
# working copy on the operator's machine (it needs Docker for the trial
# build), then commit, push and deploy like any change.
#
#   scripts/upgrade.sh --latest      the newest upstream release
#   scripts/upgrade.sh <tag>         that release
#   scripts/upgrade.sh <tag> --no-build   rewrite the pins only
#
# It rewrites, together: the image tag and the two UNKERNEL_* build args in
# docker-compose.yml, and page/assets.sha256 (the release assets' sha256 from
# the GitHub API). Then it builds the page image once, which is where a
# release that this stack's edits no longer fit stops (page/patch.mjs names
# the edit: each one closes a bridge out of the Tor VM, so a release is not
# taken until all of them apply). On a failed build the pins are put back.
#
# After it: test/run.sh (the rehearsal), commit, push, and on kaiser
#   cd ~/cn-torvm && git pull && ./setup.sh
# which swaps only `page`. The previous image stays on kaiser: rolling back is
# reverting the commit and running setup.sh again. Open VMs keep running the
# page they loaded; a reload gets the new one, and the VM's disk is unchanged
# as long as upstream's data disk format is (their release notes say).
set -euo pipefail
cd "$(dirname "$0")/.."
command -v python3 >/dev/null || { echo "python3 is required" >&2; exit 1; }

TAG="${1:-}"; BUILD=1
[ "${2:-}" = --no-build ] && BUILD=0
case "$TAG" in
  ""|-h|--help) sed -n '/^#!/d; /^[^#]/q; s/^# \{0,1\}//p' "$0"; exit 0 ;;
  --latest) TAG="$(curl -fsSI --max-time 30 https://github.com/pithings/unkernel/releases/latest | tr -d '\r' | sed -n 's#^[Ll]ocation: .*/releases/tag/##p' | tail -1)" ;;
esac
[ -n "$TAG" ] || { echo "could not find the latest release" >&2; exit 1; }
OLD="$(sed -n 's/^ *UNKERNEL_TAG: *//p' docker-compose.yml)"
[ "$TAG" != "$OLD" ] || { echo "already pinned to $TAG"; exit 0; }

COMMIT="$(git ls-remote --tags https://github.com/pithings/unkernel.git "refs/tags/$TAG^{}" "refs/tags/$TAG" | sort -k2 -r | head -1 | cut -f1)"
[ -n "$COMMIT" ] || { echo "tag $TAG not found upstream" >&2; exit 1; }
echo "unkernel $OLD -> $TAG ($COMMIT)"

cp docker-compose.yml docker-compose.yml.bak
cp page/assets.sha256 page/assets.sha256.bak
restore() { mv docker-compose.yml.bak docker-compose.yml; mv page/assets.sha256.bak page/assets.sha256; echo "pins put back to $OLD"; }

curl -fsSL --max-time 60 "https://api.github.com/repos/pithings/unkernel/releases/tags/$TAG" | python3 -c '
import json, sys
want = {"unkernel.wasm": "unkernel.wasm", "debian.erofs": "distros/debian.erofs", "alpine.erofs": "distros/alpine.erofs",
        "distros.json": "distros/distros.json"}
got = {a["name"]: a.get("digest") or "" for a in json.load(sys.stdin)["assets"]}
for name, path in want.items():
    d = got.get(name, "")
    if not d.startswith("sha256:"):
        sys.exit(f"release has no sha256 digest for {name}")
    print(f"{d[7:]}  {path}")
' > page/assets.sha256 || { restore; exit 1; }

python3 - "$OLD" "$TAG" "$COMMIT" <<'PY' || { restore; exit 1; }
import re, sys
old, tag, commit = sys.argv[1:]
p = "docker-compose.yml"; s = open(p).read()
n1 = s.count(f"image: cn-torvm-page:{old}"); n2 = s.count(f"UNKERNEL_TAG: {old}")
if n1 != 1 or n2 != 1 or len(re.findall(r"UNKERNEL_COMMIT: [0-9a-f]{40}", s)) != 1:
    sys.exit("docker-compose.yml does not carry the pin in the three expected places")
s = s.replace(f"image: cn-torvm-page:{old}", f"image: cn-torvm-page:{tag}").replace(f"UNKERNEL_TAG: {old}", f"UNKERNEL_TAG: {tag}")
s = re.sub(r"UNKERNEL_COMMIT: [0-9a-f]{40}", f"UNKERNEL_COMMIT: {commit}", s)
open(p, "w").write(s)
PY

if [ $BUILD = 1 ]; then
  echo "trial build of the page from $TAG..."
  if ! docker build -q -t "cn-torvm-page:$TAG" --build-arg UNKERNEL_TAG="$TAG" --build-arg UNKERNEL_COMMIT="$COMMIT" \
        page/; then
    restore
    echo "the page does not build from $TAG: read the build output above (page/patch.mjs names a broken edit)" >&2
    exit 1
  fi
fi
rm -f docker-compose.yml.bak page/assets.sha256.bak
echo "pinned to $TAG. Next: test/run.sh, commit, push, then on kaiser: git pull && ./setup.sh"
