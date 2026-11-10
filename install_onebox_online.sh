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
echo " Default password for PAM admin is "123456" for component registration, change it immediately after installation."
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
            FIREWALL_TOOL="ufw"
            ;;
        rhel|ol|centos|rocky|almalinux)
            OS_FAMILY="rhel"
            FIREWALL_TOOL="firewall-cmd"
            ;;
        *)
            if [[ "$ID_LIKE" =~ "debian" ]]; then
                OS_FAMILY="debian"
                FIREWALL_TOOL="ufw"
            elif [[ "$ID_LIKE" =~ "rhel|fedora|centos" ]]; then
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
        read -p "Enter PAM Version to install [$DEFAULT_VERSION]: " USER_VERSION
        export VERSION=${USER_VERSION:-$DEFAULT_VERSION}
    else
        export VERSION="$DEFAULT_VERSION"
    fi
fi

# 5. Check system required packages
echo ""
echo "Checking required system packages..."
REQUIRED_TOOLS=("curl" "tar" "telnet" "docker" "$FIREWALL_TOOL")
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
    apt-get install -y ca-certificates curl gnupg tar telnet ufw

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

    dnf install -y curl tar telnet docker-ce containerd.io docker-buildx-plugin docker-ce-cli docker-ce-rootless-extras docker-compose-plugin firewalld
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

echo "Downloading core packages..."
curl -u "${ZENDESK_EMAIL}:${ZENDESK_PASSWORD}" -fLO "${DOWNLOAD_BASE_URL}/${VERSION}/pam-vault-${VAULT_VERSION}.tar.gz"
curl -u "${ZENDESK_EMAIL}:${ZENDESK_PASSWORD}" -fLO "${DOWNLOAD_BASE_URL}/${VERSION}/pam-pac-${PAC_VERSION}.tar.gz"
curl -u "${ZENDESK_EMAIL}:${ZENDESK_PASSWORD}" -fLO "${DOWNLOAD_BASE_URL}/${VERSION}/pam-psm-${PSM_VERSION}.tar.gz"
curl -u "${ZENDESK_EMAIL}:${ZENDESK_PASSWORD}" -fLO "${DOWNLOAD_BASE_URL}/${VERSION}/pam-cpm-${CPM_VERSION}.tar.gz"

if [ "$INSTALL_CP" = "true" ]; then
    echo "Downloading Credential Provider (CP) package..."
    curl -u "${ZENDESK_EMAIL}:${ZENDESK_PASSWORD}" -fLO "${DOWNLOAD_BASE_URL}/${VERSION}/pam-cp-${CP_VERSION}.tar.gz"
fi

for file in ./*.tar.gz; do tar xvf "$file"; done
rm -rf ./pam-*.tar.gz

# Apply custom install path (INSTALL_PATH) to each component's install.conf before install.
for conf in "$PACKAGE_HOME"/pam-*/install.conf; do
    [ -f "$conf" ] && sed -i "s|^INSTALL_PATH=.*$|INSTALL_PATH=${INSTALL_PATH}|g" "$conf"
done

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