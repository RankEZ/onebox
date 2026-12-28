#!/bin/bash
# install_onebox_online.sh
# RankEZ Multi-OS Unified Online Installer
# Last updated: 2026-09-10

# ==============================================================================
# INSTRUCTIONS FOR CREATING A .env FILE:
# ------------------------------------------------------------------------------
# Create a file named `.env` in the same directory as this script with the
# following contents before running the installer:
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
echo " WARNING: This script installs RankEZ Onebox."
echo " USE IN PRODUCTION IS NOT RECOMMENDED"
echo " This script will install Vault, PAC, PSM, CPM, and optionally Credential Provider (CP) on your system."
echo " Default password for PAM admin is '123456' for component registration, change it immediately after installation."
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
                echo "Error: Unsupported OS ($ID)." >&2
                exit 1
            fi
            ;;
    esac
else
    echo "Error: Cannot detect OS release version (/etc/os-release missing)." >&2
    exit 1
fi

echo "[+] Detected OS Family: $OS_FAMILY (ID: $ID, Firewall Manager: $FIREWALL_TOOL)"

############ Define Parameters & Dynamic Version Detection ###########################
ADDRESS_ARG=$1
export DOWNLOAD_BASE_URL=${3:-"https://download.rankez.co/product/pam"}

# Custom install path (default /opt). Each component installs under $INSTALL_PATH/<comp>.
export INSTALL_PATH="${INSTALL_PATH:-/opt}"

# 2. IP Address Detection / Prompt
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

    if [ -t 0 ]; then
        read -p "Enter the IP address of this VM [$DEFAULT_IP]: " USER_IP
        export address=${USER_IP:-$DEFAULT_IP}
    else
        export address="$DEFAULT_IP"
    fi
fi

# 3. Prompt for Credential Provider (CP)
INSTALL_CP=false
if [ -t 0 ]; then
    read -p "Do you want to install Credential Provider (CP)? [y/N]: " CP_CONFIRM
    case "$CP_CONFIRM" in
        [yY][eE][sS]|[yY])
            INSTALL_CP=true
             ;;
         *)
            INSTALL_CP=false
             ;;
    esac
fi

# 4. Fetch release manifest & resolve the correct version.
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
        read -p "Enter PAM Version to install [$DEFAULT_VERSION]: " USER_VERSION
        export VERSION=${USER_VERSION:-$DEFAULT_VERSION}
    else
        export VERSION="$DEFAULT_VERSION"
    fi
fi

# 5. Check system required packages
echo ""
echo "Checking required system packages..."
REQUIRED_TOOLS=("curl" "tar" "openssl" "telnet" "docker" "$FIREWALL_TOOL")
MISSING_PKGS=()

for tool in "${REQUIRED_TOOLS[@]}"; do
    if ! command -v "$tool" &> /dev/null; then
        MISSING_PKGS+=("$tool")
    fi
done

# 6. Summary & Final Confirmation Prompt
echo ""
echo "=================================================================="
echo "                  INSTALLATION SUMMARY                             "
echo "=================================================================="
echo " Target OS Family   : $OS_FAMILY ($ID)"
echo " Target IP Address : $address"
echo " PAM Version        : $VERSION"
echo " Install CP         : $INSTALL_CP"
if [ ${#MISSING_PKGS[@]} -eq 0 ]; then
    echo " System Packages    : All required packages are installed."
else
    echo " Missing Packages   : ${MISSING_PKGS[*]} (Will be installed via package manager)"
fi

echo ""
echo "--------------------------------------------------"
echo " Expected Firewall Rules ($FIREWALL_TOOL):"
echo "--------------------------------------------------"
echo " Core Ports:"
echo "   - 22/tcp        (SSH - allowed for management protection)"
echo "   - 443/tcp       (PAC Web UI / HTML5 Gateway)"
echo "   - 8443/tcp      (PAC HTTPS Internal API)"
echo "   - 1222/tcp      (PSM Native SSH)"
echo "   - 3389/tcp      (PSM Native RDP)"

if [ "$INSTALL_CP" = "true" ]; then
    echo ""
    echo " CP Specific Ports:"
    echo "   - 12893/tcp     (CP SDK)"
    echo "   - 12843/tcp     (CP Restful API)"
    echo "   - 8200/tcp      (CP HashiCorp Vault API)"
    echo "   - 12863/tcp     (CP K8S SCP)"
fi
echo "--------------------------------------------------"

if [ ${#MISSING_PKGS[@]} -gt 0 ]; then
    echo " NOTE: Missing packages will trigger an automatic installation."
fi
echo "=================================================================="
echo ""

if [ -t 0 ]; then
    read -p "Are you sure you want to proceed with the installation? [y/N]: " FINAL_CONFIRM
    case "$FINAL_CONFIRM" in
         [yY][eE][sS]|[yY])
            echo "Proceeding with installation..."
             ;;
         *)
            echo "Installation cancelled by user."
            exit 0
             ;;
    esac
fi

################ EXECUTION PHASE (Only after confirmation) ################

# A. Environment Setup & OS Specific Package Installation
echo "--------------------------------------------------"
echo "Installing System Dependencies & Docker..."

if [ "$OS_FAMILY" = "debian" ]; then
    apt-get update -y
    apt-get install -y ca-certificates curl gnupg tar openssl telnet ufw

    # Setup Docker Official Repository dynamically for Debian or Ubuntu
    DOCKER_OS=$ID
    if [ "$DOCKER_OS" != "debian" ] && [ "$DOCKER_OS" != "ubuntu" ]; then
        DOCKER_OS="ubuntu" # Fallback for debian-like distros
    fi

    install -m 0755 -d /etc/apt/keyrings
    if [ ! -f /etc/apt/keyrings/docker.gpg ]; then
        curl -fsSL "https://download.docker.com/linux/${DOCKER_OS}/gpg" | gpg --dearmor -o /etc/apt/keyrings/docker.gpg --yes
        chmod a+r /etc/apt/keyrings/docker.gpg
    fi
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/${DOCKER_OS} $(. /etc/os-release && echo "$VERSION_CODENAME") stable" | tee /etc/apt/sources.list.d/docker.list > /dev/null
    
    apt-get update -y
    apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin

elif [ "$OS_FAMILY" = "rhel" ]; then
    setenforce 0 2>/dev/null || true
    if [ -f /etc/selinux/config ]; then
        sed -i 's/^SELINUX=enforcing$/SELINUX=permissive/' /etc/selinux/config
    fi

    dnf update -y
    dnf install -y dnf-plugins-core
    dnf config-manager --add-repo=https://download.docker.com/linux/centos/docker-ce.repo 2>/dev/null || true

    dnf install -y curl tar openssl telnet docker-ce containerd.io docker-buildx-plugin docker-ce-cli docker-ce-rootless-extras docker-compose-plugin firewalld
fi

# Enable and start Docker Service
systemctl start docker
systemctl enable docker

if [ -f /usr/libexec/docker/cli-plugins/docker-compose ]; then
    ln -sf /usr/libexec/docker/cli-plugins/docker-compose /usr/bin/docker-compose
fi

# B. Download Packages
export PACKAGE_HOME="/root/packages/$VERSION"
mkdir -p "$PACKAGE_HOME"
cd "$PACKAGE_HOME"

# Resolve per-component versions from the manifest (each component may ship at a
# different version than the release, e.g. cp=5.9.0 within release 5.10.0).
VAULT_VERSION=$(comp_ver "$VERSION" vault)
PAC_VERSION=$(comp_ver "$VERSION" pac)
PSM_VERSION=$(comp_ver "$VERSION" psm)
CPM_VERSION=$(comp_ver "$VERSION" cpm)
if [ "$INSTALL_CP" = "true" ]; then
    CP_VERSION=$(comp_ver "$VERSION" cp)
fi

echo "--------------------------------------------------"
echo "Resolved component versions for release ${VERSION}:"
echo "  vault=$VAULT_VERSION  pac=$PAC_VERSION  psm=$PSM_VERSION  cpm=$CPM_VERSION"
if [ "$INSTALL_CP" = "true" ]; then echo "  cp=$CP_VERSION"; fi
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

echo "Downloading core packages..."
download_pkg "pam-vault-${VAULT_VERSION}.tar.gz"
download_pkg "pam-pac-${PAC_VERSION}.tar.gz"
download_pkg "pam-psm-${PSM_VERSION}.tar.gz"
download_pkg "pam-cpm-${CPM_VERSION}.tar.gz"

if [ "$INSTALL_CP" = "true" ]; then
    echo "Downloading Credential Provider (CP) package..."
    download_pkg "pam-cp-${CP_VERSION}.tar.gz"
fi

for file in ./*.tar.gz; do tar xvf "$file"; done
# Tarballs are kept so a re-run after a failure skips the download.
# Delete them manually (rm -f ./pam-*.tar.gz) once the install succeeds.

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

# C. Credentials Setup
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
            if [ "$PAM_REGISTER_PASSWORD" = "$PAM_REGISTER_PASSWORD_CONFIRM" ]; then
                if [ -z "$PAM_REGISTER_PASSWORD" ]; then
                    echo "Password cannot be empty. Please try again."
                else
                    break
                fi
            else
                echo "Passwords do not match. Please try again."
            fi
        done
    else
        echo "Error: PAM_REGISTER_PASSWORD environment variable is required for non-interactive execution." >&2
        exit 1
    fi
fi
export PAM_REGISTER_PASSWORD

# D. Installation Process
echo "--------------------------------------------------"
echo "Installing Vault..."
cd "$PACKAGE_HOME/pam-vault-$VAULT_VERSION" || { echo "Error: Directory pam-vault-$VAULT_VERSION not found"; exit 1; }
bash ./install.sh
sleep 180

echo "--------------------------------------------------"
echo "Installing PAC..."
cd "$PACKAGE_HOME/pam-pac-$PAC_VERSION" || { echo "Error: Directory pam-pac-$PAC_VERSION not found"; exit 1; }
sed -i "s/^VAULT_LISTEN_IP=.*$/VAULT_LISTEN_IP=${VAULT_IP}/g" register.conf
bash ./install.sh
sleep 30

echo "--------------------------------------------------"
echo "Installing PSM..."
cd "$PACKAGE_HOME/pam-psm-$PSM_VERSION" || { echo "Error: Directory pam-psm-$PSM_VERSION not found"; exit 1; }
sed -i "s/^CONNECT_PSM_ADDRESS=.*$/CONNECT_PSM_ADDRESS=${PSM_IP}/g" install.conf
sed -i "s/^VAULT_LISTEN_IP=.*$/VAULT_LISTEN_IP=${VAULT_IP}/g" register.conf
bash ./install.sh
sleep 30

echo "--------------------------------------------------"
echo "Installing CPM..."
cd "$PACKAGE_HOME/pam-cpm-$CPM_VERSION" || { echo "Error: Directory pam-cpm-$CPM_VERSION not found"; exit 1; }
sed -i "s/^VAULT_LISTEN_IP=.*$/VAULT_LISTEN_IP=${VAULT_IP}/g" register.conf
bash ./install.sh
sleep 30

if [ "$INSTALL_CP" = "true" ]; then
    echo "--------------------------------------------------"
    echo "Installing Credential Provider (CP)..."
    cd "$PACKAGE_HOME/pam-cp-$CP_VERSION" || { echo "Error: Directory pam-cp-$CP_VERSION not found"; exit 1; }
    if [ -f "register.conf" ]; then
        sed -i "s/^VAULT_LISTEN_IP=.*$/VAULT_LISTEN_IP=${VAULT_IP}/g" register.conf
    fi
    bash ./install.sh
    sleep 30
fi

# E. Configure Firewall Rules
echo "--------------------------------------------------"
echo "Configuring Inbound Firewall Rules via ${FIREWALL_TOOL}..."

if [ "$OS_FAMILY" = "debian" ]; then
    # Ensure SSH (Port 22) is allowed
    ufw allow 22/tcp

    # Core Ports
    ufw allow 443/tcp
    ufw allow 8443/tcp
    ufw allow 1222/tcp
    ufw allow 3389/tcp

    # CP Ports
    if [ "$INSTALL_CP" = "true" ]; then
        ufw allow 12893/tcp
        ufw allow 12843/tcp
        ufw allow 8200/tcp
        ufw allow 12863/tcp
    fi

    ufw --force enable
    ufw reload

elif [ "$OS_FAMILY" = "rhel" ]; then
    systemctl start firewalld
    systemctl enable firewalld

    # Ensure SSH access is allowed to prevent lockouts
    firewall-cmd --permanent --add-service=ssh || firewall-cmd --permanent --add-port=22/tcp

    # Core Ports
    firewall-cmd --permanent --add-port=443/tcp
    firewall-cmd --permanent --add-port=8443/tcp
    firewall-cmd --permanent --add-port=1222/tcp
    firewall-cmd --permanent --add-port=3389/tcp

    # CP Ports
    if [ "$INSTALL_CP" = "true" ]; then
        firewall-cmd --permanent --add-port=12893/tcp
        firewall-cmd --permanent --add-port=12843/tcp
        firewall-cmd --permanent --add-port=8200/tcp
        firewall-cmd --permanent --add-port=12863/tcp
    fi

    firewall-cmd --reload
fi

echo "=================================================="
echo "Installation and Firewall configuration complete!"
echo "=================================================="