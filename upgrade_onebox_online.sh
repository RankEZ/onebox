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
if [ -f "$SCRIPT_DIR/.env" ]; then
    echo "[+] Loading credentials from $SCRIPT_DIR/.env..."
    set -a
    source "$SCRIPT_DIR/.env"
    set +a
fi

if [ -z "$ZENDESK_EMAIL" ] || [ -z "$ZENDESK_PASSWORD" ]; then
    echo "Error: Missing Zendesk credentials." >&2
    echo "Please define ZENDESK_EMAIL and ZENDESK_PASSWORD in a .env file or set them as environment variables." >&2
    exit 1
fi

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
            if [[ "$ID_LIKE" =~ "debian" ]]; then
                OS_FAMILY="debian"
            elif [[ "$ID_LIKE" =~ "rhel|fedora|centos" ]]; then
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
export MANIFEST_URL="${MANIFEST_URL:-"${DOWNLOAD_BASE_URL}/releases.json"}"
MANIFEST_FILE="/tmp/rankez-releases.json"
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
if [ "$HAVE_PY" = "1" ] && curl -u "${ZENDESK_EMAIL}:${ZENDESK_PASSWORD}" -fsSL "$MANIFEST_URL" -o "$MANIFEST_FILE"; then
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
            HTTP_CODE=$(curl -u "${ZENDESK_EMAIL}:${ZENDESK_PASSWORD}" -sI -o /dev/null -w "%{http_code}" --connect-timeout 2 "${DOWNLOAD_BASE_URL}/${TEST_V}/pam-vault-${TEST_V}.tar.gz" || true)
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
    curl -u "${ZENDESK_EMAIL}:${ZENDESK_PASSWORD}" -fLO "$DEPS_URL"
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
echo "Downloading packages..."
curl -u "${ZENDESK_EMAIL}:${ZENDESK_PASSWORD}" -fLO "${DOWNLOAD_BASE_URL}/${VERSION}/pam-vault-${VAULT_VERSION}.tar.gz"
curl -u "${ZENDESK_EMAIL}:${ZENDESK_PASSWORD}" -fLO "${DOWNLOAD_BASE_URL}/${VERSION}/pam-pac-${PAC_VERSION}.tar.gz"
curl -u "${ZENDESK_EMAIL}:${ZENDESK_PASSWORD}" -fLO "${DOWNLOAD_BASE_URL}/${VERSION}/pam-psm-${PSM_VERSION}.tar.gz"
curl -u "${ZENDESK_EMAIL}:${ZENDESK_PASSWORD}" -fLO "${DOWNLOAD_BASE_URL}/${VERSION}/pam-cpm-${CPM_VERSION}.tar.gz"

echo "Extracting packages..."
for file in ./pam-vault-${VAULT_VERSION}.tar.gz ./pam-pac-${PAC_VERSION}.tar.gz ./pam-psm-${PSM_VERSION}.tar.gz ./pam-cpm-${CPM_VERSION}.tar.gz; do
    tar -xvf "$file"
done
rm -f ./pam-*.tar.gz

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