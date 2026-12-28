#!/bin/bash
# install_onebox_offline.sh
# RankEZ Multi-OS Unified Offline Installer
# Last updated: 2026-12-18

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ===========================================================================
# Helper functions.
#
# Consume the offline-bundle metadata contract produced by
# rankez-ansible-upgrade (bundle.json schema 1 + packages/SHA256SUMS).
# Everything lives in one sourceable block so it can be tested without
# root/docker:
#
#     ONEBOX_LIB_MODE=1 source ./install_onebox_offline.sh
#
# No jq dependency: bundle.json is read with python3 when present and with
# a grep/sed fallback otherwise (bash + coreutils only).
# ===========================================================================

# bundle_meta <bundle.json> <field>
# Print one field of bundle.json. <field> is one of:
#   schema release_version target_os os_family include_cp arch components
# Prints nothing (and returns non-zero) when the field cannot be read.
bundle_meta() {
    local f="$1" field="$2"
    if command -v python3 >/dev/null 2>&1; then
        python3 -c '
import json, sys
try:
    with open(sys.argv[1]) as fh:
        m = json.load(fh)
except Exception:
    sys.exit(3)
if not isinstance(m, dict):
    sys.exit(3)
field = sys.argv[2]
out = ""
if field == "schema":
    v = m.get("schema")
    out = "" if v is None else str(v)
elif field == "release_version":
    out = str(m.get("release_version") or "")
elif field == "target_os":
    out = str(m.get("target_os") or "")
elif field == "os_family":
    out = str(m.get("os_family") or "")
elif field == "include_cp":
    out = "true" if m.get("include_cp") else "false"
elif field == "arch":
    sd = m.get("system_deps") or {}
    out = str(sd.get("arch") or "")
elif field == "components":
    comps = m.get("components") or {}
    out = " ".join(k + "=" + str((v or {}).get("version", "?"))
                   for k, v in sorted(comps.items()))
print(out)
' "$f" "$field" 2>/dev/null
    else
        local line
        case "$field" in
            include_cp)
                line="$(grep -m1 "\"include_cp\"[[:space:]]*:" "$f" 2>/dev/null || true)"
                case "$line" in
                    *true*) echo "true" ;;
                    *false*) echo "false" ;;
                    *) echo "" ;;
                esac
                ;;
            components)
                # Structured map: not extractable without python3.
                echo ""
                ;;
            *)
                grep -m1 "\"$field\"[[:space:]]*:" "$f" 2>/dev/null \
                    | sed -E 's/^[[:space:]]*"[^"]*":[[:space:]]*"?([^",}]*)"?.*$/\1/'
                ;;
        esac
    fi
}

# verify_bundle_checksums <payload_dir>
# Verify packages/SHA256SUMS against the tarballs on disk. Uses sha256sum -c,
# falling back to shasum -a 256 -c (macOS). Returns 0 when everything
# verifies (or when no hash tool exists at all), 1 on mismatch/missing file.
verify_bundle_checksums() {
    local sums="$1/packages/SHA256SUMS"
    if [ ! -f "$sums" ]; then
        echo " [verify] ERROR: packages/SHA256SUMS not found in bundle."
        return 1
    fi
    if command -v sha256sum >/dev/null 2>&1; then
        if (cd "$1/packages" && sha256sum -c SHA256SUMS); then
            echo " [verify] packages/SHA256SUMS: all entries OK (sha256sum)"
            return 0
        fi
    elif command -v shasum >/dev/null 2>&1; then
        if (cd "$1/packages" && shasum -a 256 -c SHA256SUMS); then
            echo " [verify] packages/SHA256SUMS: all entries OK (shasum -a 256)"
            return 0
        fi
    else
        echo " [verify] WARNING: neither sha256sum nor shasum available;"
        echo " [verify]          cannot verify bundle checksums on this host."
        return 0
    fi
    return 1
}

# norm_arch <arch>; map amd64->x86_64, arm64->aarch64, pass through otherwise.
norm_arch() {
    case "$1" in
        amd64) echo "x86_64" ;;
        arm64) echo "aarch64" ;;
        *) echo "$1" ;;
    esac
}

# fs_of <path>; print the nearest existing ancestor of <path> (for df).
fs_of() {
    local p="$1"
    while [ ! -d "$p" ] && [ "$p" != "/" ]; do
        p="$(dirname "$p")"
    done
    echo "$p"
}

# df_free_kb <path>; print free KB (1K blocks) of the filesystem holding
# <path>. Empty output when free space cannot be determined.
df_free_kb() {
    local p
    p="$(fs_of "$1")"
    df -Pk "$p" 2>/dev/null | awk 'NR==2 {print $4}'
}

# disk_preflight <payload_dir> <install_path> [tmp_dir] [docker_root]
# Disk-space preflight using the real tarball sizes (plan rule):
#   staging area   (default /root/packages)     : tarball bytes x 1.2
#   docker root    (default /var/lib/docker)    : tarball bytes x 3
#   install path   ($INSTALL_PATH, default /opt): tarball bytes x 1
# WARN-only when tarball sizes are unknown; FAIL (return 1) when sizes are
# known and space is insufficient. Never writes anything.
disk_preflight() {
    local payload="$1" install_path="$2"
    local tmp_dir="${3:-/root/packages}"
    local docker_root="${4:-/var/lib/docker}"
    local total=0 f sz n_files=0
    for f in "$payload"/packages/pam-*.tar.gz; do
        [ -f "$f" ] || continue
        sz="$(wc -c < "$f" | tr -d ' ')"
        total=$((total + sz))
        n_files=$((n_files + 1))
    done
    if [ "$total" -eq 0 ]; then
        echo " [disk] WARNING: cannot determine tarball sizes;"
        echo " [disk]          skipping disk-space preflight."
        return 0
    fi
    local need_tmp=$((total * 12 / 10))
    local need_docker=$((total * 3))
    local need_install=$total
    echo " [disk] Tarball sizes: $n_files tarballs, $total bytes (~$((total / 1024 / 1024)) MB)"
    local rc=0
    local entries=(
        "staging|$tmp_dir|$need_tmp|x1.2"
        "docker root|$docker_root|$need_docker|x3"
        "install path|$install_path|$need_install|x1"
    )
    local entry label path need mult avail checked need_kb
    for entry in "${entries[@]}"; do
        label="${entry%%|*}"; entry="${entry#*|}"
        path="${entry%%|*}"; entry="${entry#*|}"
        need="${entry%%|*}"; entry="${entry#*|}"
        mult="$entry"
        checked="$(fs_of "$path")"
        avail="$(df_free_kb "$path")"
        if [ -z "$avail" ]; then
            echo " [disk] WARNING: cannot read free space for $label ($path); skipping."
            continue
        fi
        need_kb=$((need / 1024))
        if [ "$avail" -lt "$need_kb" ]; then
            echo " [disk] ERROR: insufficient space for $label ($path):"
            echo "        need $need_kb MB (exact: $need bytes), free: $avail KB (~$((avail / 1024)) MB)"
            rc=1
        else
            echo " [disk] $label (checked $checked): need $need_kb MB ($mult of tarballs), free ~$((avail / 1024)) MB - OK"
        fi
    done
    return $rc
}

# bundle_os_check <payload_dir> [host_id] [host_version_id] [host_arch]
# Compare the bundle's target_os / os_family / arch (bundle.json) against the
# host. Host values are detected from /etc/os-release + uname -m when the
# optional arguments are omitted (they exist so tests can pass synthetic
# values). Prints [os] lines. Returns:
#   0 = compatible (or mismatch overridden by FORCE=1)
#   1 = incompatible (and FORCE is not 1)
#   2 = host OS could not be determined (skipped with a warning)
bundle_os_check() {
    local dir="$1"
    local bj="$dir/bundle.json"
    if [ ! -f "$bj" ]; then
        echo " [os] WARNING: no bundle.json in $dir; skipping OS compatibility check."
        return 2
    fi
    local host_id="${2:-}" host_ver="${3:-}" host_arch="${4:-}"
    local t_os t_fam b_arch
    t_os="$(bundle_meta "$bj" target_os || true)"
    t_fam="$(bundle_meta "$bj" os_family || true)"
    b_arch="$(bundle_meta "$bj" arch || true)"

    if [ -z "$host_id" ] && [ -f /etc/os-release ]; then
        host_id="$(. /etc/os-release 2>/dev/null; echo "${ID:-}")"
    fi
    if [ -z "$host_ver" ] && [ -f /etc/os-release ]; then
        host_ver="$(. /etc/os-release 2>/dev/null; echo "${VERSION_ID:-}")"
    fi
    if [ -z "$host_arch" ]; then
        host_arch="$(uname -m 2>/dev/null || true)"
    fi

    if [ -z "$host_id" ]; then
        echo " [os] WARNING: cannot determine host OS (/etc/os-release missing or incomplete);"
        echo " [os]          skipping OS compatibility check."
        return 2
    fi
    if [ -z "$t_os" ] && [ -z "$t_fam" ] && [ -z "$b_arch" ]; then
        echo " [os] note: bundle.json records no target_os/os_family/arch; nothing to compare."
        return 0
    fi

    # Normalize family names: the bundle uses 'ubuntu', this installer's
    # detection uses 'debian' for the same family.
    local host_fam bundle_fam
    case "$host_id" in
        ubuntu|debian) host_fam="debian" ;;
        rhel|ol|centos|rocky|almalinux) host_fam="rhel" ;;
        *) host_fam="other" ;;
    esac
    bundle_fam="$t_fam"
    if [ "$bundle_fam" = "ubuntu" ]; then
        bundle_fam="debian"
    fi

    echo " [os] bundle target: ${t_os:-?} (family ${t_fam:-?}, arch ${b_arch:-?})"
    echo " [os] host detected: $host_id ${host_ver:-?} ${host_arch:-?}"

    local mismatch=""
    if [ -n "$bundle_fam" ] && [ "$bundle_fam" != "$host_fam" ]; then
        mismatch="OS family: bundle=$bundle_fam, host=$host_fam ($host_id)"
    fi
    local t_ver h_ver_major
    t_ver="$(printf '%s' "$t_os" | grep -o '[0-9]\+$' || true)"
    if [ -z "$mismatch" ] && [ -n "$t_ver" ]; then
        if [ -z "$host_ver" ]; then
            echo " [os] note: host VERSION_ID unknown; cannot compare OS versions."
        else
            h_ver_major="$(printf '%s' "$host_ver" | cut -d. -f1)"
            if [ "$t_ver" != "$h_ver_major" ]; then
                mismatch="OS version: bundle targets $t_os, host is $host_id $host_ver"
            fi
        fi
    fi
    if [ -n "$b_arch" ] && [ -n "$host_arch" ]; then
        if [ "$(norm_arch "$b_arch")" != "$(norm_arch "$host_arch")" ]; then
            mismatch="${mismatch:+$mismatch; }architecture: bundle=$b_arch, host=$host_arch"
        fi
    else
        echo " [os] note: architecture unknown on one side (bundle='${b_arch}' host='${host_arch}'); skipping arch comparison."
    fi

    if [ -z "$mismatch" ]; then
        echo " [os] OK: bundle is compatible with this host."
        return 0
    fi
    if [ "${FORCE:-0}" = "1" ]; then
        echo " [os] WARNING: MISMATCH ($mismatch) but FORCE=1 - proceeding anyway."
        return 0
    fi
    echo " [os] ERROR: this bundle is NOT compatible with this host: $mismatch"
    return 1
}

# resolve_bundle_payload [search_dir]
# Print the directory holding the offline payload (bundle.json / packages/).
# Preference: search_dir itself (payload "next to the script"), then any
# extracted onebox-offline-*/ subdirectory. Non-zero when nothing found.
resolve_bundle_payload() {
    local base="${1:-$SCRIPT_DIR}"
    local d
    if [ -f "$base/bundle.json" ] || ls "$base"/packages/pam-*.tar.gz >/dev/null 2>&1; then
        echo "$base"
        return 0
    fi
    for d in "$base"/onebox-offline-*/; do
        d="${d%/}"
        if [ -f "$d/bundle.json" ] || ls "$d"/packages/pam-*.tar.gz >/dev/null 2>&1; then
            echo "$d"
            return 0
        fi
    done
    return 1
}

# run_verify_only; the --verify-only flow. Runs every pre-install check
# (checksums, OS/arch compatibility, disk space) and prints the bundle
# metadata. No root required, nothing is installed or modified.
run_verify_only() {
    echo "=================================================================="
    echo " RankEZ Onebox - offline bundle verification (--verify-only)"
    echo " Checks only; nothing is installed or modified."
    echo "=================================================================="
    echo ""
    echo "[+] Script dir    : $SCRIPT_DIR"

    local dir
    if ! dir="$(resolve_bundle_payload "$SCRIPT_DIR")"; then
        local tarball
        tarball="$(ls "$SCRIPT_DIR"/onebox-offline-*.tar.gz "$SCRIPT_DIR"/packages/onebox-offline-*.tar.gz 2>/dev/null | head -n 1 || true)"
        if [ -n "$tarball" ]; then
            echo "Error: bundle tarball found ($tarball) but not extracted." >&2
            echo "  --verify-only checks an extracted bundle directory. Extract it" >&2
            echo "  next to this script first (tar -xzf), or run the installer" >&2
            echo "  (sudo bash install_onebox_offline.sh) which extracts automatically." >&2
        else
            echo "Error: no offline bundle found next to the script." >&2
            echo "  Expected bundle.json + packages/pam-*.tar.gz in" >&2
            echo "  $SCRIPT_DIR (or an extracted onebox-offline-* dir)." >&2
        fi
        return 1
    fi
    echo "[+] Bundle dir    : $dir"

    if [ ! -f "$dir/bundle.json" ]; then
        echo "Error: no bundle.json in $dir." >&2
        echo "  --verify-only requires a bundle generated by" >&2
        echo "  rankez-ansible-upgrade/scripts/prep_offline_bundle.sh" >&2
        echo "  (which writes bundle.json + packages/SHA256SUMS)." >&2
        return 1
    fi

    echo ""
    echo "[+] Checking package checksums (packages/SHA256SUMS)..."
    if ! verify_bundle_checksums "$dir"; then
        echo "" >&2
        echo "Error: checksum verification FAILED - the bundle is corrupt or" >&2
        echo "  was tampered with. Do NOT install it. Re-copy the bundle," >&2
        echo "  or diagnose with:" >&2
        echo "    prep_offline_bundle.sh --verify <bundle-dir>" >&2
        return 1
    fi

    echo ""
    echo "[+] Checking OS / architecture compatibility..."
    local rc=0
    bundle_os_check "$dir" || rc=$?
    if [ "$rc" = "1" ]; then
        echo "" >&2
        echo "Error: this bundle is NOT compatible with this host (see [os] lines above)." >&2
        echo "  Override (not recommended): sudo env FORCE=1 bash $0" >&2
        return 1
    fi

    echo ""
    echo "[+] Checking disk space (staging x1.2, docker root x3, install path x1)..."
    if ! disk_preflight "$dir" "${INSTALL_PATH:-/opt}"; then
        echo "" >&2
        echo "Error: insufficient disk space (see [disk] lines above)." >&2
        return 1
    fi

    echo ""
    echo "[+] Bundle metadata:"
    local field val
    for field in schema release_version target_os os_family include_cp arch components; do
        val="$(bundle_meta "$dir/bundle.json" "$field" || true)"
        echo "      $field: ${val:-<unavailable>}"
    done

    echo ""
    echo "VERIFY: OK"
    echo "  All pre-install checks passed. Install with:"
    echo "    sudo bash install_onebox_offline.sh"
    return 0
}

# Library mode: when sourced with ONEBOX_LIB_MODE=1, only the functions above
# are defined (for testing); nothing is executed.
if [ "${ONEBOX_LIB_MODE:-0}" = "1" ]; then
    return 0 2>/dev/null || exit 0
fi

# ---------------------------------------------------------------------------
# Argument parsing. --verify-only runs the bundle checks and exits (no root
# required). All other positional arguments behave exactly as before
# ($1 = IP address).
# ---------------------------------------------------------------------------
VERIFY_ONLY=0
_POS_ARGS=()
for _a in "$@"; do
    case "$_a" in
        --verify-only) VERIFY_ONLY=1 ;;
        *) _POS_ARGS+=("$_a") ;;
    esac
done

if [ "$VERIFY_ONLY" = "1" ]; then
    run_verify_only
    exit 0
fi

# 0. Warning Banner & Root Check
echo "=================================================================="
echo " WARNING: This script installs RankEZ Onebox."
echo " USE IN PRODUCTION IS NOT RECOMMENDED"
echo " This script will install Vault, PAC, PSM, CPM, and optionally Credential Provider (CP) on your system."
echo " Default password for PAM admin is "123456" for component registration, change it immediately after installation."
echo "=================================================================="

if [ "$EUID" -ne 0 ]; then
    echo "Error: This script must be executed with root privileges." >&2
    echo "Please re-run this script using sudo or as the root user." >&2
    exit 1
fi

# Custom install path (default /opt). Each component installs under $INSTALL_PATH/<comp>.
export INSTALL_PATH="${INSTALL_PATH:-/opt}"

# 1. Detect Target OS
if [ -f /etc/os-release ]; then
    . /etc/os-release
    case "$ID" in
        ubuntu|debian)
            OS_FAMILY="debian"
            FIREWALL_TOOL="ufw"
            ;;
        rhel|ol|centos|rocky|almalinux)
            OS_FAMILY="rhel"
            FIREWALL_TOOL="firewall-cmd"
            ;;
        *)
            if [[ "$ID_LIKE" =~ debian ]]; then
                OS_FAMILY="debian"
                FIREWALL_TOOL="ufw"
            elif [[ "$ID_LIKE" =~ rhel|fedora|centos ]]; then
                OS_FAMILY="rhel"
                FIREWALL_TOOL="firewall-cmd"
            else
                echo "Error: Unsupported OS ($ID)."
                exit 1
            fi
            ;;
    esac
else
    echo "Error: Cannot detect OS release version (/etc/os-release missing)."
    exit 1
fi

# 2. Detect Version and Local Packages
OFFLINE_BUNDLE=$(ls "${SCRIPT_DIR}"/onebox-offline-*.tar.gz "${SCRIPT_DIR}"/packages/onebox-offline-*.tar.gz 2>/dev/null | head -n 1 || true)

if [ -n "$OFFLINE_BUNDLE" ]; then
    echo "[+] Found offline bundle archive: $OFFLINE_BUNDLE"
    echo " -> Extracting bundle into ${SCRIPT_DIR}..."
    tar -xzf "$OFFLINE_BUNDLE" -C "${SCRIPT_DIR}"
fi

# Locate the payload: bundle.json / packages/ may sit next to the script, or
# inside the extracted onebox-offline-<os>-v<version>/ directory.
BUNDLE_PAYLOAD="$(resolve_bundle_payload "$SCRIPT_DIR" || true)"
if [ -z "$BUNDLE_PAYLOAD" ]; then
    BUNDLE_PAYLOAD="$SCRIPT_DIR"
fi

BUNDLE_JSON=""
if [ -f "${BUNDLE_PAYLOAD}/bundle.json" ]; then
    BUNDLE_JSON="${BUNDLE_PAYLOAD}/bundle.json"
    echo "[+] Found bundle.json: $BUNDLE_JSON"

    # (a) Verify packages/SHA256SUMS before anything else.
    if ! verify_bundle_checksums "$BUNDLE_PAYLOAD"; then
        echo "" >&2
        echo "Error: offline bundle failed checksum verification." >&2
        echo "  Files in ${BUNDLE_PAYLOAD}/packages/ do not match" >&2
        echo "  packages/SHA256SUMS - the bundle is corrupt or was tampered" >&2
        echo "  with. Do NOT install it. Re-copy the bundle, or diagnose" >&2
        echo "  with: prep_offline_bundle.sh --verify <bundle-dir>" >&2
        exit 1
    fi

    # (b) OS / architecture compatibility (FORCE=1 overrides).
    OS_CHECK_RC=0
    bundle_os_check "$BUNDLE_PAYLOAD" || OS_CHECK_RC=$?
    if [ "$OS_CHECK_RC" = "1" ]; then
        echo "" >&2
        echo "Error: this bundle is NOT compatible with this host (see [os] lines above)." >&2
        echo "  Override (not recommended): sudo env FORCE=1 bash $0" >&2
        exit 1
    fi
fi

PAM_VAULT_FILE=$(ls "${BUNDLE_PAYLOAD}"/packages/pam-vault-*.tar.gz 2>/dev/null | head -n 1 || true)
if [ -z "$PAM_VAULT_FILE" ]; then
    echo "Error: No pam-vault tarball found in ${BUNDLE_PAYLOAD}/packages/" >&2
    echo "" >&2
    echo "No offline bundle found. To build one, use the bundle generator from:" >&2
    echo "  https://github.com/RankEZ/rankez-ansible-upgrade" >&2
    echo "  (scripts/prep_offline_bundle.sh --os rhel9|rhel10|ubuntu22|ubuntu24 --version X.Y.Z [--with-cp] [--arch x86_64|aarch64])" >&2
    echo "" >&2
    exit 1
fi

# (d) Version: prefer bundle.json release_version; fall back to parsing the
#     pam-vault tarball filename when bundle.json is absent.
VERSION=""
VERSION_SOURCE="tarball filename"
BUNDLE_INCLUDE_CP=""
BUNDLE_COMPONENTS=""
BUNDLE_TARGET_OS=""
BUNDLE_OS_FAMILY=""
BUNDLE_ARCH=""
if [ -n "$BUNDLE_JSON" ]; then
    VERSION="$(bundle_meta "$BUNDLE_JSON" release_version || true)"
    if [ -n "$VERSION" ]; then
        VERSION_SOURCE="bundle.json"
    fi
    BUNDLE_INCLUDE_CP="$(bundle_meta "$BUNDLE_JSON" include_cp || true)"
    BUNDLE_COMPONENTS="$(bundle_meta "$BUNDLE_JSON" components || true)"
    BUNDLE_TARGET_OS="$(bundle_meta "$BUNDLE_JSON" target_os || true)"
    BUNDLE_OS_FAMILY="$(bundle_meta "$BUNDLE_JSON" os_family || true)"
    BUNDLE_ARCH="$(bundle_meta "$BUNDLE_JSON" arch || true)"
fi
if [ -z "$VERSION" ]; then
    VERSION=$(basename "$PAM_VAULT_FILE" | sed -E 's/pam-vault-(.*)\.tar\.gz/\1/')
fi

INSTALL_CP=false
if [ -n "$BUNDLE_JSON" ] && [ -n "$BUNDLE_INCLUDE_CP" ]; then
    INSTALL_CP="$BUNDLE_INCLUDE_CP"
    if [ "$INSTALL_CP" = "true" ] && ! ls "${BUNDLE_PAYLOAD}"/packages/pam-cp-*.tar.gz >/dev/null 2>&1; then
        echo "Warning: bundle.json says include_cp=true but no pam-cp tarball found;" >&2
        echo "         disabling CP installation." >&2
        INSTALL_CP=false
    fi
else
    if ls "${BUNDLE_PAYLOAD}"/packages/pam-cp-*.tar.gz &>/dev/null; then
        INSTALL_CP=true
    fi
fi

# 2b. Disk-space preflight (real tarball sizes; see disk_preflight()).
if ! disk_preflight "$BUNDLE_PAYLOAD" "$INSTALL_PATH"; then
    echo "" >&2
    echo "Error: insufficient disk space for this bundle (see [disk] lines above)." >&2
    exit 1
fi

# 3. IP Address Detection / Input
ADDRESS_ARG="${_POS_ARGS[0]:-}"
if [ -n "$ADDRESS_ARG" ]; then
    export address="$ADDRESS_ARG"
else
    # Resolve IP using primary outbound route first to avoid picking bridge/docker subnets
    DEFAULT_IP=$(ip route get 1.1.1.1 2>/dev/null | grep -oP 'src \K\S+' || true)
    [ -z "$DEFAULT_IP" ] && DEFAULT_IP=$(ip -4 addr show eth0 2>/dev/null | grep -oP '(?<=inet\s)\d+(\.\d+){3}' | head -n 1 || true)
    [ -z "$DEFAULT_IP" ] && DEFAULT_IP=$(hostname -I 2>/dev/null | awk '{print $1}' || true)
    [ -z "$DEFAULT_IP" ] && DEFAULT_IP="192.168.0.100"

    if [ -t 0 ]; then
        read -p "Enter the IP address of this VM [$DEFAULT_IP]: " USER_IP
        export address=${USER_IP:-$DEFAULT_IP}
    else
        export address="$DEFAULT_IP"
    fi
fi

# 4. Installation Summary
echo ""
echo "=================================================================="
echo "              OFFLINE INSTALLATION SUMMARY                        "
echo "=================================================================="
echo " Target OS Family   : $OS_FAMILY ($ID)"
echo " Target IP Address : $address"
echo " PAM Version        : $VERSION (from $VERSION_SOURCE)"
if [ -n "$BUNDLE_JSON" ]; then
    echo " Bundle Metadata    : $BUNDLE_JSON"
    echo " Bundle Target      : ${BUNDLE_TARGET_OS:-?} (family ${BUNDLE_OS_FAMILY:-?}, arch ${BUNDLE_ARCH:-?})"
    echo " Bundle Components  : ${BUNDLE_COMPONENTS:-<unavailable without python3>}"
    echo " Include CP Package : $INSTALL_CP (from bundle.json include_cp)"
else
    echo " Include CP Package : $INSTALL_CP"
fi
echo " Package Location   : $BUNDLE_PAYLOAD"
echo ""
echo "------------------------------------------------------------------"
echo " Expected Firewall Rules ($FIREWALL_TOOL):"
echo "------------------------------------------------------------------"
echo " Core Ports:"
echo "   - 443/tcp       (PAC Web UI / HTML5 Gateway)"
echo "   - 1222/tcp      (PSM Native SSH)"
echo "   - 3389/tcp      (PSM Native RDP)"
[ "$OS_FAMILY" = "debian" ] && echo "   - 22/tcp        (SSH - auto-allowed for safety)"

if [ "$INSTALL_CP" = "true" ]; then
    echo ""
    echo " CP Specific Ports:"
    echo "   - 12893/tcp     (CP SDK)"
    echo "   - 12843/tcp     (CP Restful API)"
    echo "   - 8200/tcp      (CP HashiCorp Vault API)"
    echo "   - 12863/tcp     (CP K8S SCP)"
fi
echo "=================================================================="
echo ""

if [ -t 0 ]; then
    read -p "Are you sure you want to proceed with the installation? [y/N]: " FINAL_CONFIRM
    case "$FINAL_CONFIRM" in
        [yY][eE][sS]|[yY]) echo "Proceeding with installation..." ;;
        *) echo "Installation cancelled by user." && exit 0 ;;
    esac
fi

# 5. Check Security Enforcement (OS-Aware)
echo "--------------------------------------------------"
echo "[+] Checking System Security Configuration..."

if [ "$OS_FAMILY" = "rhel" ]; then
    if command -v getenforce &>/dev/null; then
        SELINUX_STATUS=$(getenforce)
        echo " -> Current SELinux Status: $SELINUX_STATUS"
        if [ "$SELINUX_STATUS" = "Enforcing" ]; then
            echo " -> Switching SELinux to Permissive mode..."
            setenforce 0 2>/dev/null || true
            if [ -f /etc/selinux/config ]; then
                sed -i 's/^SELINUX=enforcing$/SELINUX=permissive/' /etc/selinux/config 2>/dev/null || true
            fi
        fi
    fi
elif [ "$OS_FAMILY" = "debian" ]; then
    if command -v aa-status &>/dev/null; then
        echo " -> AppArmor detected."
        aa-status --enabled 2>/dev/null && echo " -> AppArmor is currently active." || echo " -> AppArmor is inactive."
    else
        echo " -> No AppArmor management tools required."
    fi
fi

# 6. Install Local System Packages & Enable Docker
echo "--------------------------------------------------"
echo "[+] Checking and installing local system dependencies..."

REQUIRED_TOOLS=("curl" "tar" "openssl" "telnet" "docker" "$FIREWALL_TOOL")
MISSING_PKGS=()

for tool in "${REQUIRED_TOOLS[@]}"; do
    if ! command -v "$tool" &> /dev/null; then
        MISSING_PKGS+=("$tool")
    fi
done

if [ ${#MISSING_PKGS[@]} -gt 0 ]; then
    echo " -> Missing tools: ${MISSING_PKGS[*]}. Installing from offline bundle..."
    if [ "$OS_FAMILY" = "debian" ]; then
        if ls "${BUNDLE_PAYLOAD}"/system_deps/*.deb 1> /dev/null 2>&1; then
            dpkg -i --force-depends "${BUNDLE_PAYLOAD}"/system_deps/*.deb || true
            apt-get install -f -y 2>/dev/null || true
        else
            echo " -> Warning: No .deb packages found in ${BUNDLE_PAYLOAD}/system_deps/"
        fi
    elif [ "$OS_FAMILY" = "rhel" ]; then
        if ls "${BUNDLE_PAYLOAD}"/system_deps/*.rpm 1> /dev/null 2>&1; then
            dnf localinstall -y "${BUNDLE_PAYLOAD}"/system_deps/*.rpm 2>/dev/null || rpm -Uvh --replacepkgs "${BUNDLE_PAYLOAD}"/system_deps/*.rpm
        else
            echo " -> Warning: No .rpm packages found in ${BUNDLE_PAYLOAD}/system_deps/"
        fi
    fi
else
    echo " -> All required tools are already installed. Skipping package installation."
fi

echo "[+] Starting and enabling Docker service..."
systemctl start docker
systemctl enable docker

# Locate docker-compose plugin dynamically across distributions
DOCKER_COMPOSE_PLUGIN=""
for plugin_path in /usr/libexec/docker/cli-plugins/docker-compose \
                    /usr/lib/docker/cli-plugins/docker-compose \
                    /usr/local/libexec/docker/cli-plugins/docker-compose \
                    /usr/local/lib/docker/cli-plugins/docker-compose; do
    if [ -f "$plugin_path" ]; then
        DOCKER_COMPOSE_PLUGIN="$plugin_path"
        break
    fi
done

if [ -n "$DOCKER_COMPOSE_PLUGIN" ]; then
    ln -sf "$DOCKER_COMPOSE_PLUGIN" /usr/bin/docker-compose
fi

# 7. Extract Application Packages
export PACKAGE_HOME="/root/packages/$VERSION"
mkdir -p "$PACKAGE_HOME"

echo "--------------------------------------------------"
echo "[+] Unpacking PAM tarballs into $PACKAGE_HOME..."
for file in "${BUNDLE_PAYLOAD}"/packages/pam-*.tar.gz; do
    [ -f "$file" ] && tar -xvf "$file" -C "$PACKAGE_HOME"
done

# Apply custom install path (INSTALL_PATH) to each component's install.conf before install.
for conf in "$PACKAGE_HOME"/pam-*/install.conf; do
    [ -f "$conf" ] && sed -i "s|^INSTALL_PATH=.*$|INSTALL_PATH=${INSTALL_PATH}|g" "$conf"
done

# Optional: custom Docker subnets per component (avoid clashes with enterprise networks).
# Set via .env or environment before running; unset = component defaults
# (vault 172.21/16, pac 172.22/16, psm 172.23/16, cpm 172.24/16).
#   VAULT_COMPONENT_NET, PAC_COMPONENT_NET, PSM_COMPONENT_NET, CPM_COMPONENT_NET  (CIDR)
#   DR_VAULT_COMPONENT_ADDR  (optional, must be inside VAULT_COMPONENT_NET)
# Subnets must be inside 10/8, 192.168/16, 172.16/12, 169.254/16 or 127/8 (Spring Boot
# trusted segments), otherwise PAM logs record the PAC container IP instead of the client IP.
_ip2int() { local IFS=.; local a b c d; read -r a b c d <<< "$1"; echo $(( (a<<24) + (b<<16) + (c<<8) + d )); }

_valid_ip() {
    [[ "$1" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    local i; for i in 1 2 3 4; do [ "${BASH_REMATCH[$i]}" -le 255 ] || return 1; done
}

_net_in() { # $1=ip $2=prefix  $3=base $4=base_prefix -> 0 if $1/$2 lies inside $3/$4
    local ip base m
    [ "$2" -ge "$4" ] || return 1
    ip=$(_ip2int "$1"); base=$(_ip2int "$3")
    m=$(( (0xFFFFFFFF << (32 - $4)) & 0xFFFFFFFF ))
    [ $(( ip & m )) -eq $(( base & m )) ]
}

validate_component_net() { # $1=VAR name, uses its value
    local var="$1" val="${!1}" ip pfx ok=1 t
    [[ "$val" =~ ^([0-9.]+)/([0-9]{1,2})$ ]] || { echo "Error: $var='$val' is not CIDR (e.g. 10.88.1.0/24)." >&2; exit 1; }
    ip="${BASH_REMATCH[1]}"; pfx="${BASH_REMATCH[2]}"
    _valid_ip "$ip" && [ "$pfx" -ge 8 ] && [ "$pfx" -le 29 ] || { echo "Error: $var='$val' invalid (prefix must be /8-/29)." >&2; exit 1; }
    for t in 10.0.0.0/8 192.168.0.0/16 172.16.0.0/12 169.254.0.0/16 127.0.0.0/8; do
        _net_in "$ip" "$pfx" "${t%/*}" "${t#*/}" && ok=0 && break
    done
    [ "$ok" = 0 ] || { echo "Error: $var=$val is outside the trusted segments (10/8, 192.168/16, 172.16/12, 169.254/16, 127/8)." >&2; exit 1; }
}

set_conf_var() { # $1=file $2=KEY $3=value ; replaces active or commented line, else appends
    local f="$1" k="$2" v="$3"
    [ -f "$f" ] || return 0
    if grep -qE "^[#[:space:]]*${k}=" "$f"; then
        sed -i -E "s|^[#[:space:]]*${k}=.*$|${k}=${v}|" "$f"
    else
        echo "${k}=${v}" >> "$f"
    fi
    echo " -> $(basename "$(dirname "$f")")/install.conf: ${k}=${v}"
}

apply_component_nets() {
    local v seen="" n a b
    for v in VAULT_COMPONENT_NET PAC_COMPONENT_NET PSM_COMPONENT_NET CPM_COMPONENT_NET; do
        [ -n "${!v}" ] && validate_component_net "$v"
    done
    # No two components may share/overlap a subnet
    for a in VAULT_COMPONENT_NET PAC_COMPONENT_NET PSM_COMPONENT_NET CPM_COMPONENT_NET; do
        for b in VAULT_COMPONENT_NET PAC_COMPONENT_NET PSM_COMPONENT_NET CPM_COMPONENT_NET; do
            [[ "$a" < "$b" ]] || continue
            [ -n "${!a}" ] && [ -n "${!b}" ] || continue
            if _net_in "${!a%/*}" "${!a#*/}" "${!b%/*}" "${!b#*/}" || _net_in "${!b%/*}" "${!b#*/}" "${!a%/*}" "${!a#*/}"; then
                echo "Error: $a=${!a} overlaps $b=${!b}." >&2; exit 1
            fi
        done
    done
    if [ -n "$DR_VAULT_COMPONENT_ADDR" ]; then
        _valid_ip "$DR_VAULT_COMPONENT_ADDR" || { echo "Error: DR_VAULT_COMPONENT_ADDR is not an IP." >&2; exit 1; }
        [ -n "$VAULT_COMPONENT_NET" ] && ! _net_in "$DR_VAULT_COMPONENT_ADDR" 32 "${VAULT_COMPONENT_NET%/*}" "${VAULT_COMPONENT_NET#*/}" \
            && { echo "Error: DR_VAULT_COMPONENT_ADDR must be inside VAULT_COMPONENT_NET." >&2; exit 1; }
    fi
    local P="$PACKAGE_HOME"
    [ -n "$VAULT_COMPONENT_NET" ] && set_conf_var "$P"/pam-vault-*/install.conf VAULT_COMPONENT_NET "$VAULT_COMPONENT_NET"
    [ -n "$DR_VAULT_COMPONENT_ADDR" ] && set_conf_var "$P"/pam-vault-*/install.conf DR_VAULT_COMPONENT_ADDR "$DR_VAULT_COMPONENT_ADDR"
    [ -n "$PAC_COMPONENT_NET" ] && set_conf_var "$P"/pam-pac-*/install.conf PAC_COMPONENT_NET "$PAC_COMPONENT_NET"
    # PSM net must be identical in PAC and PSM install.conf
    if [ -n "$PSM_COMPONENT_NET" ]; then
        set_conf_var "$P"/pam-pac-*/install.conf PSM_COMPONENT_NET "$PSM_COMPONENT_NET"
        set_conf_var "$P"/pam-psm-*/install.conf PSM_COMPONENT_NET "$PSM_COMPONENT_NET"
    fi
    [ -n "$CPM_COMPONENT_NET" ] && set_conf_var "$P"/pam-cpm-*/install.conf CPM_COMPONENT_NET "$CPM_COMPONENT_NET"
    return 0
}
apply_component_nets

# 8. Setup PAM Admin Credentials (Headless Safe)
export VAULT_IP=$address
export PAC_IP=$address
export PSM_IP=$address
export PAM_REGISTER_USERNAME=admin
export PAM_REGISTER_PASSWORD=123456

if [ -z "$PAM_REGISTER_PASSWORD" ]; then
    if [ -t 0 ]; then
        while true; do
            read -s -p "Enter password for PAM admin (PAM_REGISTER_PASSWORD): " PAM_REGISTER_PASSWORD
            echo
            read -s -p "Confirm password: " PAM_REGISTER_PASSWORD_CONFIRM
            echo
            if [ "$PAM_REGISTER_PASSWORD" = "$PAM_REGISTER_PASSWORD_CONFIRM" ] && [ -n "$PAM_REGISTER_PASSWORD" ]; then
                break
            else
                echo "Passwords do not match or empty. Please try again."
            fi
        done
    else
        echo "Error: PAM_REGISTER_PASSWORD environment variable is required in non-interactive execution mode." >&2
        exit 1
    fi
fi
export PAM_REGISTER_PASSWORD

# 9. Execute Component Installers
echo "--------------------------------------------------"
echo "[+] Installing Vault..."
cd "$PACKAGE_HOME/pam-vault-$VERSION"
bash ./install.sh
sleep 180

echo "--------------------------------------------------"
echo "[+] Installing PAC..."
cd "$PACKAGE_HOME/pam-pac-$VERSION"
[ -f "register.conf" ] && sed -i "s/^VAULT_LISTEN_IP=.*$/VAULT_LISTEN_IP=${VAULT_IP}/g" register.conf
bash ./install.sh
sleep 30

echo "--------------------------------------------------"
echo "[+] Installing PSM..."
cd "$PACKAGE_HOME/pam-psm-$VERSION"
[ -f "install.conf" ] && sed -i "s/^CONNECT_PSM_ADDRESS=.*$/CONNECT_PSM_ADDRESS=${PSM_IP}/g" install.conf
[ -f "register.conf" ] && sed -i "s/^VAULT_LISTEN_IP=.*$/VAULT_LISTEN_IP=${VAULT_IP}/g" register.conf
bash ./install.sh
sleep 30

echo "--------------------------------------------------"
echo "[+] Installing CPM..."
cd "$PACKAGE_HOME/pam-cpm-$VERSION"
[ -f "register.conf" ] && sed -i "s/^VAULT_LISTEN_IP=.*$/VAULT_LISTEN_IP=${VAULT_IP}/g" register.conf
bash ./install.sh
sleep 30

if [ "$INSTALL_CP" = "true" ] && [ -d "$PACKAGE_HOME/pam-cp-$VERSION" ]; then
    echo "--------------------------------------------------"
    echo "[+] Installing Credential Provider (CP)..."
    cd "$PACKAGE_HOME/pam-cp-$VERSION"
    [ -f "register.conf" ] && sed -i "s/^VAULT_LISTEN_IP=.*$/VAULT_LISTEN_IP=${VAULT_IP}/g" register.conf
    bash ./install.sh
    sleep 30
fi

# 10. Configure & Verify Firewall Rules
echo "--------------------------------------------------"
echo "[+] Configuring Firewall via $FIREWALL_TOOL..."

if [ "$OS_FAMILY" = "debian" ]; then
    ufw allow 22/tcp
    ufw allow 443/tcp
    ufw allow 1222/tcp
    ufw allow 3389/tcp
    ufw allow 8443/tcp

    if [ "$INSTALL_CP" = "true" ]; then
        ufw allow 12893/tcp
        ufw allow 12843/tcp
        ufw allow 8200/tcp
        ufw allow 12863/tcp
    fi

    ufw --force enable
    ufw reload
    echo "[+] Verified UFW Status:"
    ufw status verbose
elif [ "$OS_FAMILY" = "rhel" ]; then
    systemctl start firewalld
    systemctl enable firewalld

    firewall-cmd --permanent --add-port=443/tcp
    firewall-cmd --permanent --add-port=1222/tcp
    firewall-cmd --permanent --add-port=3389/tcp
    firewall-cmd --permanent --add-port=8443/tcp

    if [ "$INSTALL_CP" = "true" ]; then
        firewall-cmd --permanent --add-port=12893/tcp
        firewall-cmd --permanent --add-port=12843/tcp
        firewall-cmd --permanent --add-port=8200/tcp
        firewall-cmd --permanent --add-port=12863/tcp
    fi

    firewall-cmd --reload
    echo "[+] Verified Firewalld Active Ports:"
    firewall-cmd --list-ports
fi

echo ""
echo "=================================================="
echo " Offline Installation & Configuration Complete! "
echo "=================================================="