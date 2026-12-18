# Release manifest — which copy is canonical

Both this repo (`onebox`) and `rankez-ansible-upgrade` carry a copy of the
release manifest with the **same format** (`schema_version: 1`):

| Repo | Path | Role |
|------|------|------|
| `onebox` (this repo) | `manifest/releases.json` + `manifest/overrides.json` | **Canonical.** Published read-only via public GitHub raw (since commit `31b3e17`): `https://raw.githubusercontent.com/RankEZ/onebox/main/manifest/releases.json`. `install_onebox_online.sh` and `upgrade_onebox_online.sh` fetch it at runtime (no credentials; download server as fallback). |
| `rankez-ansible-upgrade` | `manifest/releases.json` + `manifest/overrides.json` | Working copy for the ansible upgrade playbooks. Refreshed by its `tools/fetch_release_manifest.py` (scrapes the Feishu release notes and applies its own `overrides.json`); committed to that repo and updated via `git pull`. |

## Rules

- **Do not merge or move the files.** Each repo keeps its own committed copy;
  they are kept in sync by convention, not mechanically.
- When a new release is published, update **this repo's** manifest first
  (`manifest/releases.json` + `manifest/overrides.json`), then refresh the
  `rankez-ansible-upgrade` copy.
- The two copies can drift (the ansible copy is only as fresh as its last
  scrape). To report drift, run the read-only consistency check:

  ```bash
  ./scripts/check_manifest_sync.sh
  # or point at a specific checkout:
  ./scripts/check_manifest_sync.sh /path/to/rankez-ansible-upgrade/manifest/releases.json
  ```

  Exit codes: `0` = in sync (or the sibling copy is absent, skipped),
  `1` = drift detected, `2` = usage error. The script never edits anything.

- `overrides.json` is per-repo by design: this repo's file records the
  hand-edited `manual: true` releases that must survive a re-scrape; the
  ansible repo's file serves the same purpose for its own scraper.