#!/bin/bash
# upgrade_onebox_online.sh
# RankEZ Onebox In-Place Online Upgrader
# Last updated: 2026-11-01
#
# Upgrades all core RankEZ PAM components (Vault, PAC, PSM, CPM) on a OneBox
# single-server deployment. Follows the Standalone Vault upgrade procedure:
#   stop CPM -> PSM -> PAC -> Vault, then upgrade Vault -> PAC -> PSM -> CPM.
#
# Requires (matching install_onebox_online.sh):
#   - A `.env` file in the same directory with ZENDESK_EMAIL / ZENDESK_PASSWORD.
#   - Root privileges.
#
# Usage:
#   bash upgrade_onebox_online.sh                       # interactive prompts
#   bash upgrade_onebox_online.sh <IP> <VERSION> <BASE_URL>   # non-interactive

# ==============================================================================
# INSTRUCTIONS FOR CREATING A .env FILE:
# ------------------------------------------------------------------------------
# Create a file named `.env` in the same directory as this script with the
# following contents before running the upgrader:
#
#   ZENDESK_EMAIL=your_email@example.com
#   ZENDESK_PASSWORD=your_zendesk_password
#
# Ensure proper permissions are set on the file to protect credentials:
#   chmod 600 .env
# ==============================================================================

set -e

# 0. Warning Banner
echo "=================================================================="
echo " WARNING: This script UPGRADES an existing RankEZ Onebox."
echo " It will stop and upgrade Vault, PAC, PSM, and CPM on this host."
echo " Disconnect all active sessions and do NOT run through a PSM session."
echo "=================================================================="
echo ""

# 0.1 Root Privilege Check
if [ "$EUID" -ne 0 ]; then
    echo "Error: This script must be executed with root privileges." >&2
    echo "Please re-run this script using sudo or as the root user." >&2
    exit 1
fi

# 0.2 Load .env File & Check Credentials
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="$SCRIPT_DIR/.env"
CURL_AUTH_CFG=""

cleanup_auth() { [ -n "$CURL_AUTH_CFG" ] && rm -f "$CURL_AUTH_CFG"; return 0; }
trap cleanup_auth EXIT

# Write a private curl config (-K) holding the login, so the password never
# shows up in `ps` / process listings.
write_auth_cfg() {
    [ -n "$CURL_AUTH_CFG" ] || CURL_AUTH_CFG="$(mktemp)"
    chmod 600 "$CURL_AUTH_CFG"
    local u="${ZENDESK_EMAIL}:${ZENDESK_PASSWORD}"
    u="${u//\\/\\\\}"; u="${u//\"/\\\"}"
    printf 'user = "%s"\n' "$u" > "$CURL_AUTH_CFG"
}

prompt_creds() {
    read -r -p "Zendesk email: " ZENDESK_EMAIL
    read -r -s -p "Zendesk password (hidden): " ZENDESK_PASSWORD
    echo ""
    export ZENDESK_EMAIL ZENDESK_PASSWORD
}

# Parse .env literally (no shell evaluation) so passwords containing
# $ # ! ` quotes or spaces survive. Warns (never prints the password) about
# BOM, CRLF, spaces around '=', odd key names, and duplicate keys.
load_env_file() {
    local f="$1" _line _k _v _seen=" " _first=1 _cr=0 _up
    while IFS= read -r _line || [ -n "$_line" ]; do
        if [ "$_first" = 1 ]; then
            _first=0
            case "$_line" in
                $'\xef\xbb\xbf'*)
                    echo "[!] .env starts with a UTF-8 BOM (Windows editor); ignoring it." >&2
                    _line="${_line#$'\xef\xbb\xbf'}" ;;
            esac
        fi
        if [[ "$_line" == *$'\r' ]]; then _cr=1; _line="${_line%$'\r'}"; fi
        case "$_line" in ''|'#'*) continue ;; esac
        _line="${_line#export }"
        if [[ "$_line" != *=* ]]; then
            echo "[!] .env: ignoring line without '=' (no value)." >&2; continue
        fi
        _k="${_line%%=*}"; _v="${_line#*=}"
        if [[ "$_k" =~ [[:space:]]$ || "$_v" =~ ^[[:space:]] ]]; then
            echo "[!] .env: spaces around '=' for key '${_k%% *}'; trimmed (write KEY=value)." >&2
            _k="${_k%"${_k##*[![:space:]]}"}"; _v="${_v#"${_v%%[![:space:]]*}"}"
        fi
        [[ "$_k" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || { echo "[!] .env: ignoring invalid key name." >&2; continue; }
        if [[ "$_v" =~ ^\"(.*)\"$ ]] || [[ "$_v" =~ ^\'(.*)\'$ ]]; then _v="${BASH_REMATCH[1]}"; fi
        _up="$(echo "$_k" | tr '[:lower:]' '[:upper:]')"
        case "$_up" in
            ZENDESK_EMAIL|ZENDESK_PASSWORD)
                if [ "$_k" != "$_up" ]; then
                    echo "[!] .env: key '$_k' should be upper-case; using $_up." >&2; _k="$_up"
                fi ;;
            *ZEN*|*PASS*|*MAIL*)
                echo "[!] .env: unknown key '$_k' (expected ZENDESK_EMAIL / ZENDESK_PASSWORD) - possible typo." >&2 ;;
        esac
        case "$_seen" in *" $_k "*) echo "[!] .env: duplicate key '$_k'; last value wins." >&2 ;; esac
        _seen="$_seen$_k "
        export "$_k=$_v"
    done < "$f"
    if [ "$_cr" = 1 ]; then
        echo "[!] .env has Windows (CRLF) line endings; handled, but consider: dos2unix .env" >&2
    fi
}

if [ -f "$ENV_FILE" ]; then
    echo "[+] Loading credentials from $ENV_FILE..."
    load_env_file "$ENV_FILE"
    if [ "$(stat -c '%a' "$ENV_FILE" 2>/dev/null)" != "600" ]; then
        echo "[!] $ENV_FILE permissions are not 600 (run: chmod 600 .env)." >&2
    fi
fi

if [ -z "$ZENDESK_EMAIL" ] || [ -z "$ZENDESK_PASSWORD" ]; then
    echo "[!] Zendesk credentials not found in .env or environment." >&2
    if [ -t 0 ]; then
        prompt_creds
    fi
    if [ -z "$ZENDESK_EMAIL" ] || [ -z "$ZENDESK_PASSWORD" ]; then
        echo "Error: Missing Zendesk credentials." >&2
        echo "Define ZENDESK_EMAIL and ZENDESK_PASSWORD in $ENV_FILE (see .env.example) or export them." >&2
        exit 1
    fi
fi

# Sanity-check credential formatting (values are never printed except the email).
if [[ "$ZENDESK_EMAIL" != *@*.* ]]; then
    echo "[!] ZENDESK_EMAIL does not look like an email address: '$ZENDESK_EMAIL'" >&2
fi
if [[ "$ZENDESK_EMAIL$ZENDESK_PASSWORD" =~ ^[[:space:]]|[[:space:]]$ ]] || [[ "$ZENDESK_EMAIL" =~ [[:space:]] ]]; then
    echo "[!] Credentials contain leading/trailing whitespace (or CR); check your .env." >&2
fi
echo "[+] Using login: ${ZENDESK_EMAIL} (password: ${#ZENDESK_PASSWORD} characters)"
write_auth_cfg

# 1. Detect OS Type
if [ -f /etc/os-release ]; then
    . /etc/os-release
    case "$ID" in
        ubuntu|debian)
            OS_FAMILY="debian"
            ;;
        rhel|ol|centos|rocky|almalinux)
            OS_FAMILY="rhel"
            ;;
        *)
            if [[ "$ID_LIKE" =~ debian ]]; then
                OS_FAMILY="debian"
            elif [[ "$ID_LIKE" =~ rhel|fedora|centos ]]; then
                OS_FAMILY="rhel"
            else
                echo "Error: Unsupported OS ($ID)." >&2
                exit 1
            fi
            ;;
    esac
else
    echo "Error: Cannot detect OS release version (/etc/os-release missing)." >&2
    exit 1
fi

echo "[+] Detected OS Family: $OS_FAMILY (ID: $ID)"

############ Define Parameters & Dynamic Version Detection ###########################
ADDRESS_ARG=$1
export DOWNLOAD_BASE_URL=${3:-"https://download.rankez.co/product/pam"}

# Custom install path (default /opt). Must match the path the original install used.
# Each component lives under $INSTALL_PATH/<comp>. Set INSTALL_PATH=/data to override.
export INSTALL_PATH="${INSTALL_PATH:-/opt}"

# 2. IP Address Detection / Prompt (kept for consistency; address is informational here)
if [ -n "$ADDRESS_ARG" ]; then
    export address="$ADDRESS_ARG"
else
    DEFAULT_IP=$(ip -4 addr show eth0 2>/dev/null | grep -oP '(?<=inet\s)\d+(\.\d+){3}' | head -n 1)
    if [ -z "$DEFAULT_IP" ]; then
        DEFAULT_IP=$(hostname -I 2>/dev/null | awk '{print $1}')
    fi
    if [ -z "$DEFAULT_IP" ]; then
        DEFAULT_IP="192.168.0.100"
    fi
    export address="$DEFAULT_IP"
fi

# 3. Fetch release manifest & resolve the correct version.
#    The manifest (releases.json) is authoritative for per-component versions
#    and supported upgrade paths. Falls back to a date-based probe if missing.
# The manifest is public on GitHub (no login needed). The authenticated download
# server copy is only used as a fallback and for the credential check.
export MANIFEST_URL="${MANIFEST_URL:-"https://raw.githubusercontent.com/RankEZ/onebox/main/manifest/releases.json"}"
AUTH_PROBE_URL="${DOWNLOAD_BASE_URL}/releases.json"
MANIFEST_FILE="/tmp/rankez-releases.json"

# 4.0 Credential preflight: fail fast with a clear message instead of a bare curl 401 later.
echo "[+] Verifying repository credentials against ${DOWNLOAD_BASE_URL} ..."
PRE_TRIES=0
while :; do
    PRE_CODE=$(curl -K "$CURL_AUTH_CFG" -s -o /dev/null -w "%{http_code}" --connect-timeout 10 -L "$AUTH_PROBE_URL" || true)
    case "$PRE_CODE" in
        200) echo "[+] Credentials accepted."; break ;;
        401)
            if [ -t 0 ] && [ "$PRE_TRIES" -lt 2 ]; then
                PRE_TRIES=$((PRE_TRIES + 1))
                echo "[!] HTTP 401 - login rejected for ${ZENDESK_EMAIL}. Please re-enter (attempt $((PRE_TRIES + 1))/3)." >&2
                prompt_creds; write_auth_cfg; continue
            fi
            echo "Error: HTTP 401 - repository rejected the Zendesk login (${ZENDESK_EMAIL})." >&2
            echo "  - Check the password (no CRLF/quotes/trailing spaces in .env) and that the account is active." >&2
            echo "  - Verify manually: curl -I -u 'email:password' ${AUTH_PROBE_URL}" >&2
            exit 1 ;;
        403) echo "Error: HTTP 403 - credentials valid but not entitled to this repository." >&2
             echo "  Contact RankEZ Support to enable access for ${ZENDESK_EMAIL}." >&2
             exit 1 ;;
        404) echo "[!] Manifest not found (404); will fall back to version probe. Credentials not yet verified."; break ;;
        000|"") echo "Error: cannot reach ${DOWNLOAD_BASE_URL} (network/DNS/TLS problem)." >&2
             exit 1 ;;
        *)   echo "[!] Unexpected HTTP ${PRE_CODE} from ${AUTH_PROBE_URL}; continuing." >&2; break ;;
    esac
done
HAVE_PY=0
command -v python3 >/dev/null 2>&1 && HAVE_PY=1

manifest_py() {
    python3 - "$MANIFEST_FILE" "$@" <<'PYEOF' 2>/dev/null
import json, sys
def vkey(s):
    try:
        return tuple(int(x) for x in str(s).split('.'))
    except Exception:
        return (0,)
try:
    m = json.load(open(sys.argv[1]))
except Exception:
    raise SystemExit
rel = m.get("releases", {})
task = sys.argv[2]
a = sys.argv[3:]
if task == "latest_all":
    vals = [v for v in m.get("latest_by_major", {}).values() if v]
    print(max(vals, key=vkey) if vals else "")
elif task == "component":
    r = a[0] if len(a) > 0 else ""
    c = a[1] if len(a) > 1 else ""
    print(rel.get(r, {}).get("components", {}).get(c, ""))
elif task == "upgrade_from":
    r = a[0] if a else ""
    print(" ".join(rel.get(r, {}).get("upgrade_from", [])))
PYEOF
}

comp_ver() {
    # $1 = release version, $2 = component name -> resolved component version.
    # Falls back to the release version when the manifest is unavailable or the
    # release has no entry for that component.
    local v=""
    if [ "$MANIFEST_OK" = "1" ]; then
        v=$(manifest_py component "$1" "$2")
    fi
    echo "${v:-$1}"
}

MANIFEST_OK=0
LATEST=""
echo ""
echo "Fetching release manifest (${MANIFEST_URL}) ..."
fetch_manifest() {
    # $1 = URL. Only send credentials to the download server, never to other hosts.
    local url="$1"
    if [[ "$url" == "${DOWNLOAD_BASE_URL}"* ]]; then
        curl -K "$CURL_AUTH_CFG" -fsSL --connect-timeout 10 "$url" -o "$MANIFEST_FILE"
    else
        curl -fsSL --connect-timeout 10 "$url" -o "$MANIFEST_FILE"
    fi
}
if [ "$HAVE_PY" = "1" ] && { fetch_manifest "$MANIFEST_URL" || { echo "[!] Primary manifest unavailable; trying ${AUTH_PROBE_URL} ..."; fetch_manifest "$AUTH_PROBE_URL"; }; } && [ -n "$(manifest_py latest_all)" ]; then
    MANIFEST_OK=1
    LATEST=$(manifest_py latest_all)
    echo "[+] Manifest loaded. Latest release: ${LATEST:-unknown}"
else
    echo "[!] Manifest unavailable; falling back to date-based version probe."
fi

# Fallback date-based probe (for repositories without releases.json)
CURRENT_YEAR=$(date +%Y)
CURRENT_MONTH=$((10#$(date +%m)))
CALC_MAJOR=$((CURRENT_YEAR - 2021))
CALC_MINOR=$CURRENT_MONTH
DETECTED_VERSION=""
if [ "$MANIFEST_OK" = "0" ]; then
    echo "Probing remote repository for latest available release..."
    for m in $CALC_MINOR $((CALC_MINOR - 1)); do
        if [ $m -le 0 ]; then continue; fi
        for p in 3 2 1 0; do
            TEST_V="${CALC_MAJOR}.${m}.${p}"
            HTTP_CODE=$(curl -K "$CURL_AUTH_CFG" -sI -o /dev/null -w "%{http_code}" --connect-timeout 2 "${DOWNLOAD_BASE_URL}/${TEST_V}/pam-vault-${TEST_V}.tar.gz" || true)
            if [ "$HTTP_CODE" = "200" ]; then
                DETECTED_VERSION="$TEST_V"
                break 2
            fi
        done
    done
fi

DEFAULT_VERSION=${LATEST:-${DETECTED_VERSION:-"${CALC_MAJOR}.${CALC_MINOR}.0"}}

if [ -n "$2" ]; then
    export VERSION="$2"
else
    if [ -t 0 ]; then
        read -p "Enter target PAM Version to upgrade to [$DEFAULT_VERSION]: " USER_VERSION
        export VERSION=${USER_VERSION:-$DEFAULT_VERSION}
    else
        export VERSION="$DEFAULT_VERSION"
    fi
fi

# Resolve per-component versions (used for download, extract, upgrade, downgrade).
VAULT_VERSION=$(comp_ver "$VERSION" vault)
PAC_VERSION=$(comp_ver "$VERSION" pac)
PSM_VERSION=$(comp_ver "$VERSION" psm)
CPM_VERSION=$(comp_ver "$VERSION" cpm)

# ==============================================================================
# PRE-UPGRADE GATES
# ==============================================================================

# Required tools (the upgrade does not install packages; fail early if missing)
MISSING_TOOLS=()
for tool in curl tar openssl; do
    command -v "$tool" >/dev/null 2>&1 || MISSING_TOOLS+=("$tool")
done
if [ ${#MISSING_TOOLS[@]} -gt 0 ]; then
    echo "Error: required tools missing: ${MISSING_TOOLS[*]}. Install them and re-run." >&2
    exit 1
fi

# Resumable download: skip if a complete, valid tarball already exists;
# otherwise resume a partial *.part file (safe to re-run after an interruption).
download_pkg() {
    local name="$1" url="${DOWNLOAD_BASE_URL}/${VERSION}/$1"
    if [ -s "$name" ] && gzip -t "$name" 2>/dev/null; then
        echo "[skip] $name already downloaded and valid."
        return 0
    fi
    rm -f "$name"
    echo "Downloading $name ..."
    local try
    for try in 1 2 3; do
        if curl -K "$CURL_AUTH_CFG" -fL -C - --retry 3 --connect-timeout 15 --speed-limit 1024 --speed-time 60 -o "${name}.part" "$url"; then
            if gzip -t "${name}.part" 2>/dev/null; then
                mv -f "${name}.part" "$name"
                return 0
            fi
            echo "[!] $name failed integrity check; re-downloading." >&2
            rm -f "${name}.part"
        else
            echo "[!] Download of $name interrupted (attempt $try/3); resuming..." >&2
        fi
    done
    echo "Error: could not download $name." >&2
    exit 1
}

# A. Docker Engine Version Check (deps package required if < 26)
echo ""
echo "--------------------------------------------------"
echo "Checking Docker engine version..."
DOCKER_VERSION=$(docker version --format '{{.Server.Version}}' 2>/dev/null || echo "")
DOCKER_MAJOR=${DOCKER_VERSION%%.*}
if [ -n "$DOCKER_VERSION" ] && [ "$DOCKER_MAJOR" -lt 26 ]; then
    echo "[!] Docker engine version $DOCKER_VERSION is below 26."
    echo "[!] The 'deps' package must be upgraded before continuing."
    DEPS_FILE="deps-${VERSION}.tar.gz"
    DEPS_URL="${DOWNLOAD_BASE_URL}/${VERSION}/${DEPS_FILE}"
    echo "Downloading deps package: $DEPS_URL"
    download_pkg "$DEPS_FILE"
    tar -xvf "$DEPS_FILE"
    cd deps
    echo "Installing deps package..."
    sh install.sh
    echo "[!] deps installed. ---------- REBOOT REQUIRED ----------"
    echo "[!] Please reboot the host and re-run this upgrade script."
    exit 0
fi
if [ -z "$DOCKER_VERSION" ]; then
    echo "[!] Could not detect Docker engine. Is Docker installed and running?" >&2
    exit 1
fi
echo "[+] Docker engine version $DOCKER_VERSION OK."

# B. Current Version Check (upgrade path enforcement)
echo ""
echo "--------------------------------------------------"
echo "Checking current installed version..."
CURRENT_VERSION=""
if [ -f "$INSTALL_PATH/vault/version" ]; then
    CURRENT_VERSION=$(cat "$INSTALL_PATH/vault/version" | tr -d '\n')
elif [ -f "$INSTALL_PATH/vault/VERSION" ]; then
    CURRENT_VERSION=$(cat "$INSTALL_PATH/vault/VERSION" | tr -d '\n')
fi
if [ -z "$CURRENT_VERSION" ]; then
    echo "[!] Could not determine current version from $INSTALL_PATH/vault/version." >&2
    echo "[!] Unable to validate the upgrade path. Aborting." >&2
    exit 1
fi
echo "[+] Current version: $CURRENT_VERSION"
echo "[+] Target version:  $VERSION"

# Enforce supported upgrade path via the manifest's upgrade_from list.
if [ "$MANIFEST_OK" = "1" ]; then
    SUPPORTED_FROM=$(manifest_py upgrade_from "$VERSION")
    if [ -n "$SUPPORTED_FROM" ]; then
        case " $SUPPORTED_FROM " in
            *" $CURRENT_VERSION "*)
                echo "[+] Upgrade path $CURRENT_VERSION -> $VERSION is supported."
                ;;
            *)
                echo "[!] Unsupported direct upgrade: $CURRENT_VERSION -> $VERSION." >&2
                echo "[!] Supported sources for $VERSION: $SUPPORTED_FROM" >&2
                echo "[!] Upgrade incrementally through a supported source first." >&2
                exit 1
                ;;
        esac
    else
        echo "[!] Manifest has no upgrade_from data for $VERSION; skipping path check." >&2
    fi
else
    # Fallback hardcoded check (V5.7.0 targets require >= V5.6.0)
    TARGET_MAJOR_MINOR=$(echo "$VERSION" | awk -F. '{print $1"."$2}')
    CUR_MAJOR_MINOR=$(echo "$CURRENT_VERSION" | awk -F. '{print $1"."$2}')
    if [ "$TARGET_MAJOR_MINOR" = "5.7" ] && [ "$CUR_MAJOR_MINOR" \< "5.6" ]; then
        echo "[!] Unsupported upgrade path: $CURRENT_VERSION -> $VERSION." >&2
        echo "[!] Upgrade to V5.7.0 requires components >= V5.6.0." >&2
        echo "[!] Incremental path: V3.6.0 -> V3.12.0 -> V4.6.0 -> V4.12.0 -> V5.6.0 -> V5.7.0" >&2
        exit 1
    fi
fi

# C. Manual Pre-Upgrade Gates (cannot be automated)
if [ -t 0 ]; then
    echo ""
    echo "=================================================================="
    echo "             MANUAL PRE-UPGRADE CHECKS (required)                  "
    echo "=================================================================="
    echo " 1. PAC portal -> System >> Component Status: all components GREEN."
    echo " 2. Disable MFA for admin accounts, add this server IP to trust zone."
    echo " 3. Snake VM snapshot / backup taken."
    echo " 4. Manual config backup done: System >> System Backup >> Configuration Backup."
    echo " 5. All active sessions disconnected (never upgrade via PSM)."
    echo "=================================================================="
    read -p "Have you completed ALL manual checks above? [y/N]: " GATE_CONFIRM
    case "$GATE_CONFIRM" in
        [yY][eE][sS]|[yY])
            ;;
        *)
            echo "Upgrade cancelled. Complete the manual checks and re-run."
            exit 0
            ;;
    esac
fi

# ==============================================================================
# EXECUTION PHASE
# ==============================================================================

# E. Set up failure handler for automatic downgrade
UPGRADE_FAILED=0
on_failure() {
    local failing_cmd=$?
    if [ -n "$UPGRADE_PHASE" ] && [ "$UPGRADE_PHASE" = "done" ]; then
        return
    fi
    echo ""
    echo "=================================================================="
    echo " ERROR: Upgrade failed during phase '$UPGRADE_PHASE' (exit $failing_cmd)."
    echo " Attempting automatic rollback via downgrade.sh ..."
    echo "=================================================================="
    run_downgrade
}
trap 'on_failure $?' ERR

run_downgrade() {
    cd "$PACKAGE_HOME"
    for comp in vault pac psm cpm; do
        echo "[rollback] Pausing $comp ..."
        [ -f "$INSTALL_PATH/$comp/bin/docker-compose.yml" ] && docker-compose -f "$INSTALL_PATH/$comp/bin/docker-compose.yml" stop || true
    done
    for comp in vault pac psm cpm; do
        case "$comp" in
            vault) CV="$VAULT_VERSION" ;;
            pac)   CV="$PAC_VERSION" ;;
            psm)   CV="$PSM_VERSION" ;;
            cpm)   CV="$CPM_VERSION" ;;
        esac
        dir="pam-$comp-$CV"
        if [ -d "$PACKAGE_HOME/$dir" ]; then
            echo "[rollback] Running downgrade.sh for $dir ..."
            ( cd "$PACKAGE_HOME/$dir" && bash downgrade.sh 2>&1 | tee -a downgrade.log ) || true
        fi
    done
    echo "[rollback] Downgrade attempt finished. Review logs before retrying."
}

# F. Download and extract packages (BEFORE stopping services, to minimise downtime)
export PACKAGE_HOME="/root/packages/$VERSION"
mkdir -p "$PACKAGE_HOME"
cd "$PACKAGE_HOME"

UPGRADE_PHASE="download"
echo ""
echo "--------------------------------------------------"
echo "Resolved component versions for release ${VERSION}:"
echo "  vault=$VAULT_VERSION  pac=$PAC_VERSION  psm=$PSM_VERSION  cpm=$CPM_VERSION"
echo ""
# Pre-download check: confirm the core package is reachable with these credentials.
_chk=$(curl -K "$CURL_AUTH_CFG" -sI -L -o /dev/null -w "%{http_code}" --connect-timeout 10 "${DOWNLOAD_BASE_URL}/${VERSION}/pam-vault-${VAULT_VERSION}.tar.gz" || true)
case "$_chk" in
    200) ;;
    401) echo "Error: HTTP 401 on package download - credentials rejected." >&2; exit 1 ;;
    403) echo "Error: HTTP 403 - account not entitled to release ${VERSION}." >&2; exit 1 ;;
    404) echo "Error: HTTP 404 - release ${VERSION} (vault ${VAULT_VERSION}) not found on ${DOWNLOAD_BASE_URL}. Check the version / manifest." >&2; exit 1 ;;
    *)   echo "[!] Package pre-check returned HTTP ${_chk:-none}; continuing." >&2 ;;
esac
echo "Downloading packages..."
download_pkg "pam-vault-${VAULT_VERSION}.tar.gz"
download_pkg "pam-pac-${PAC_VERSION}.tar.gz"
download_pkg "pam-psm-${PSM_VERSION}.tar.gz"
download_pkg "pam-cpm-${CPM_VERSION}.tar.gz"

echo "Extracting packages..."
for file in ./pam-vault-${VAULT_VERSION}.tar.gz ./pam-pac-${PAC_VERSION}.tar.gz ./pam-psm-${PSM_VERSION}.tar.gz ./pam-cpm-${CPM_VERSION}.tar.gz; do
    tar -xvf "$file"
done
# Tarballs are kept so a re-run after a failure skips the download.
# Delete them manually (rm -f ./pam-*.tar.gz) once the upgrade succeeds.

# Apply custom install path (INSTALL_PATH) to each component's install.conf before upgrade.
for conf in "$PACKAGE_HOME"/pam-*/install.conf; do
    [ -f "$conf" ] && sed -i "s|^INSTALL_PATH=.*$|INSTALL_PATH=${INSTALL_PATH}|g" "$conf"
done

# G. Stop services in reverse order (CPM -> PSM -> PAC -> Vault)
UPGRADE_PHASE="stop"
echo ""
echo "=================================================================="
echo " Stopping services (CPM -> PSM -> PAC -> Vault) ..."
echo "=================================================================="
for comp in cpm psm pac vault; do
    echo "[stop] $comp ..."
    ( cd "$INSTALL_PATH/$comp/bin" && docker-compose stop )
done

# H. Execute in-place upgrade scripts (Vault -> PAC -> PSM -> CPM)
for comp in vault pac psm cpm; do
    UPGRADE_PHASE="upgrade-$comp"
    case "$comp" in
        vault) CV="$VAULT_VERSION" ;;
        pac)   CV="$PAC_VERSION" ;;
        psm)   CV="$PSM_VERSION" ;;
        cpm)   CV="$CPM_VERSION" ;;
    esac
    dir="pam-$comp-$CV"
    if [ ! -d "$PACKAGE_HOME/$dir" ]; then
        echo "Error: Upgrade directory $dir not found. Check package names." >&2
        exit 1
    fi
    echo ""
    echo "--------------------------------------------------"
    echo "Upgrading $comp ..."
    ( cd "$PACKAGE_HOME/$dir" && bash upgrade.sh 2>&1 | tee -a upgrade.log )
done

UPGRADE_PHASE="done"

# I. Verify and post-cleanup
echo ""
echo "=================================================================="
echo "                POST-UPGRADE VERIFICATION                          "
echo "=================================================================="
echo "Running containers:"
docker ps
echo ""
echo "Version files:"
for comp in vault pac psm cpm; do
    echo "  $comp: $(cat "$INSTALL_PATH/$comp/version" 2>/dev/null || cat "$INSTALL_PATH/$comp/VERSION" 2>/dev/null || echo 'unknown')"
done

if [ -t 0 ]; then
    echo ""
    read -p "Have you verified all services are GREEN in PAC (System >> Component Status)? [y/N]: " VERIFY_CONFIRM
    case "$VERIFY_CONFIRM" in
        [yY][eE][sS]|[yY])
            echo "Cleaning up dangling Docker images..."
            docker image prune -a
            ;;
        *)
            echo "Skipping image cleanup. Re-run 'docker image prune -a' after verifying health."
            ;;
    esac
else
    echo "[!] Non-interactive run: skipping image cleanup. Run 'docker image prune -a' after verifying health."
fi

echo "=================================================="
echo "Onebox upgrade to $VERSION complete!"
echo "=================================================="