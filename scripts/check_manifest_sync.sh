#!/bin/bash
# check_manifest_sync.sh - report drift between the two committed copies of
# the release manifest (onebox + rankez-ansible-upgrade). Read-only: it
# never edits or moves anything.
#
# Canonical manifest: this repo (onebox), published via public GitHub raw:
#   https://raw.githubusercontent.com/RankEZ/onebox/main/manifest/releases.json
# The rankez-ansible-upgrade copy is refreshed by its
# tools/fetch_release_manifest.py (Feishu scrape + overrides.json).
# See manifest/README.md for the full rules.
#
# Usage:
#   ./scripts/check_manifest_sync.sh [path-to-A-releases.json]
#
# Exit codes:
#   0 = in sync (or the sibling copy is absent -> skipped)
#   1 = drift detected
#   2 = usage error
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
B_MANIFEST="$HERE/manifest/releases.json"
A_MANIFEST="${1:-$HERE/../rankez-ansible-upgrade/manifest/releases.json}"

if [ ! -f "$B_MANIFEST" ]; then
    echo "ERROR: canonical copy not found: $B_MANIFEST" >&2
    exit 2
fi

if [ ! -f "$A_MANIFEST" ]; then
    echo "NOTE: rankez-ansible-upgrade copy not found at:"
    echo "      $A_MANIFEST"
    echo "      Nothing to compare - skipped."
    echo "      (Pass a path as \$1 to point at a different checkout.)"
    exit 0
fi

if diff -q "$B_MANIFEST" "$A_MANIFEST" >/dev/null 2>&1; then
    echo "MANIFEST SYNC: OK - both copies are identical."
    echo "  canonical (onebox)          : $B_MANIFEST"
    echo "  rankez-ansible-upgrade copy : $A_MANIFEST"
    exit 0
fi

echo "MANIFEST SYNC: DRIFT DETECTED"
echo "  canonical (onebox)          : $B_MANIFEST"
echo "  rankez-ansible-upgrade copy : $A_MANIFEST"
echo ""

if command -v python3 >/dev/null 2>&1; then
    python3 - "$B_MANIFEST" "$A_MANIFEST" <<'PY'
import json, sys

def load(path):
    with open(path) as fh:
        return json.load(fh)

b, a = load(sys.argv[1]), load(sys.argv[2])

def rels(m):
    return set((m.get("releases") or {}).keys())

def fmt_latest(m):
    lbm = m.get("latest_by_major") or {}
    return ", ".join("%s -> %s" % (k, lbm[k]) for k in sorted(lbm))

rb, ra = rels(b), rels(a)
print("  generated_at : onebox=%s  ansible=%s"
      % (b.get("generated_at"), a.get("generated_at")))
print("  latest_by_major : onebox=[%s]  ansible=[%s]"
      % (fmt_latest(b), fmt_latest(a)))
print("  releases     : onebox=%d  ansible=%d" % (len(rb), len(ra)))
if rb - ra:
    print("  only in onebox (canonical) : %s" % ", ".join(sorted(rb - ra)))
if ra - rb:
    print("  only in ansible            : %s" % ", ".join(sorted(ra - rb)))
if not (rb - ra) and not (ra - rb):
    print("  release sets are equal; difference is in content/generated_at only.")
PY
else
    echo "  (python3 not available; showing raw diff, first 30 lines)"
    diff -u "$B_MANIFEST" "$A_MANIFEST" | head -30
fi

echo ""
echo "Fix: refresh the ansible copy with its tools/fetch_release_manifest.py,"
echo "     or copy the canonical manifest across (see manifest/README.md)."
exit 1