#!/bin/bash
# install_onebox_offline.sh
# RankEZ Multi-OS Unified Offline Installer
# Last updated: 2026-09-10

set -e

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

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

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

PAM_VAULT_FILE=$(ls "${SCRIPT_DIR}"/packages/pam-vault-*.tar.gz 2>/dev/null | head -n 1 || true)
if [ -z "$PAM_VAULT_FILE" ]; then
    echo "Error: No pam-vault tarball found in ${SCRIPT_DIR}/packages/" >&2
    echo "" >&2
    echo "No offline bundle found. To build one, use the bundle generator from:" >&2
    echo "  https://github.com/RankEZ/rankez-ansible-upgrade" >&2
    echo "  (scripts/prep_offline_bundle.sh --os rhel|ubuntu --version X.Y.Z [--with-cp])" >&2
    echo "" >&2
    exit 1
fi

VERSION=$(basename "$PAM_VAULT_FILE" | sed -E 's/pam-vault-(.*)\.tar\.gz/\1/')

INSTALL_CP=false
if ls "${SCRIPT_DIR}"/packages/pam-cp-*.tar.gz &>/dev/null; then
    INSTALL_CP=true
fi

# 3. IP Address Detection / Input
ADDRESS_ARG=$1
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
echo " PAM Version        : $VERSION"
echo " Include CP Package : $INSTALL_CP"
echo " Package Location   : ${SCRIPT_DIR}"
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
        if ls "${SCRIPT_DIR}"/system_deps/*.deb 1> /dev/null 2>&1; then
            dpkg -i --force-depends "${SCRIPT_DIR}"/system_deps/*.deb || true
            apt-get install -f -y 2>/dev/null || true
        else
            echo " -> Warning: No .deb packages found in ${SCRIPT_DIR}/system_deps/"
        fi
    elif [ "$OS_FAMILY" = "rhel" ]; then
        if ls "${SCRIPT_DIR}"/system_deps/*.rpm 1> /dev/null 2>&1; then
            dnf localinstall -y "${SCRIPT_DIR}"/system_deps/*.rpm 2>/dev/null || rpm -Uvh --replacepkgs "${SCRIPT_DIR}"/system_deps/*.rpm
        else
            echo " -> Warning: No .rpm packages found in ${SCRIPT_DIR}/system_deps/"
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
for file in "${SCRIPT_DIR}"/packages/pam-*.tar.gz; do
    [ -f "$file" ] && tar -xvf "$file" -C "$PACKAGE_HOME"
done

# Apply custom install path (INSTALL_PATH) to each component's install.conf before install.
for conf in "$PACKAGE_HOME"/pam-*/install.conf; do
    [ -f "$conf" ] && sed -i "s|^INSTALL_PATH=.*$|INSTALL_PATH=${INSTALL_PATH}|g" "$conf"
done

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