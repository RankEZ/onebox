# RankEZ Onebox Installation Guide

Welcome to the **RankEZ Unified System** (Onebox) installer documentation. This suite allows you to quickly deploy our comprehensive **PAM (Privileged Access Management)**, **Secret Management / AIM**, and **CLM (Certificate Lifecycle Management)** solution on a single Linux-based server.

The installed system consists of the following core components:
*   **Vault:** The central data repository and secret management engine. Stores all device/account credentials, audit logs, and session recordings (communicates via TCP port 2900).
*   **PAC:** **Privileged Access Console** — the primary web portal, user interface, and management console for administrators and end users.
*   **PSM:** **Privileged Session Manager** — the gateway handling graphic (RDP), character (SSH), and web/file sessions, including session recording and auditing.
*   **CPM:** **Central Password Manager** — automates credential verification, rotation/reconciliation, account discovery, and usage synchronization.
*   **Credential Provider (CP):** *Optional Component (AIM).* High-speed credential retrieval engine and SDK/API agent for third-party application integration.

---

## Prerequisites

Before running the installer, ensure your system meets the following requirements:

1.  **Operating System:** Supported distributions include Ubuntu, RHEL, Oracle Linux and KylinOS.
2.  **Permissions:** Scripts must be run with **root** privileges (`sudo`).
3.  **Hardware Minimum:** 4 vCPU, 8 - 16 GB RAM, 60 - 120 GB Disk space (minimum for Onebox environment).
4.  **Network Connectivity (Online Install Only):** Access to the internet is required to download packages from `https://download.rankez.co/`.
5.  **Zendesk / Repository Credentials:** For online installation, valid credentials are required to access private software repositories.

---

## 1. Online Installer (`install_onebox_online.sh`)

This script handles the full lifecycle of installation, including downloading dependencies and components from the RankEZ repository.

### Configuration
For the online installer to function, provide authentication credentials:

1. Create a `.env` file in the same directory as the script.
2. Add your Zendesk email and password:
    ```bash
    ZENDESK_EMAIL=your_email@example.com
    ZENDESK_PASSWORD=your_zendesk_password
    ```
3. Secure the credentials file:
    ```bash
    chmod 600 .env
    ```

### Execution
Run the script with `sudo`. You may optionally provide an IP address and version as arguments.

```bash
# Basic interactive installation
sudo bash install_onebox_online.sh

# Install on specific IP
sudo bash install_onebox_online.sh <YOUR_SERVER_IP>

# Force specific PAM Version (e.g., 5.8.0)
sudo bash install_onebox_online.sh <YOUR_SERVER_IP> 5.8.0
```

### Interactive Steps
1. **IP Address:** The script detects the primary IP of the machine. Override if necessary.
2. **Credential Provider (CP):** Prompt to install the optional Credential Provider component (`y`/`n`).
3. **Version Selection:** Accepts default latest PAM version or a specific version string (e.g., `5.8.0`).
4. **Confirmation:** Displays summary of firewall rules and packages.
5. **Admin Password:** Prompts to set the password for the `admin` user (default is `123456`). **Change this password immediately after installation.**

### Firewall Rules (Online)
The script automatically configures the host firewall (`ufw` or `firewalld`) to allow:
* **Core PAM Ports:**
  - `2900/tcp` (Vault Core Communication)
  - `443/tcp` (PAC Web Console)
  - `8443/tcp` (PAC API / PTA Agent)
  - `1222/tcp` (PSM SSH Gateway)
  - `3389/tcp` (PSM RDP Gateway)
  - `22/tcp` (Host SSH Management)
* **CP Ports (if selected):** `12893/tcp` (SDK), `12843/tcp` (RESTful API), `8200/tcp` (HashiCorp Vault API), `12863/tcp` (K8S SCP).

---

## 2. Offline Installer (`install_onebox_offline.sh`)

This script installs RankEZ Onebox using locally packaged files. It is ideal for air-gapped environments or systems with limited network access.

### Preparation
You need an **Offline Bundle** (`onebox-offline-{os}-v{version}.tar.gz`). Get it in one of two ways:

1. **From your RankEZ representative** — request the bundle matching your target OS and version.
2. **Generate it yourself** — use the bundle generator in the
   [`rankez-ansible-upgrade`](https://github.com/RankEZ/rankez-ansible-upgrade) repository:
   ```bash
   git clone https://github.com/RankEZ/rankez-ansible-upgrade
   cd rankez-ansible-upgrade
   # set ZENDESK_EMAIL / ZENDESK_PASSWORD in a .env file at the repo root
   ./scripts/prep_offline_bundle.sh --os rhel --version 5.9.0 [--with-cp]
   ```

Place the bundle alongside the script:
```text
./install_onebox_offline.sh
./onebox-offline-{os}-v{version}.tar.gz
```

### Execution
Run the script with `sudo`:
```bash
# Basic interactive installation
sudo bash install_onebox_offline.sh

# Install on specific IP
sudo bash install_onebox_offline.sh <YOUR_SERVER_IP>
```

### Interactive Steps
1. **IP Address:** Detects and displays primary IP.
2. **CP Detection:** Automatically detects if `pam-cp-*.tar.gz` exists in `packages/`.
3. **Confirmation:** Review summary and confirm to proceed.
4. **Admin Password:** Set password for `admin` user (default: `123456`). **Change immediately.**

---

## Release Manifest (canonical source)

Both this repo and [`rankez-ansible-upgrade`](https://github.com/RankEZ/rankez-ansible-upgrade)
carry a copy of the release manifest (`manifest/releases.json`, schema v1) with the
same format. The **canonical** manifest is **this repo's copy**, published
read-only via public GitHub raw:

```text
https://raw.githubusercontent.com/RankEZ/onebox/main/manifest/releases.json
```

`install_onebox_online.sh` and `upgrade_onebox_online.sh` fetch it at runtime
(no credentials needed; the download server is the fallback).

The ansible repo keeps its own committed copy, refreshed by its
`tools/fetch_release_manifest.py` (scrapes the Feishu release notes and applies
its `manifest/overrides.json`). The two copies are kept in sync by convention,
not mechanically — the files are deliberately **not** merged or moved. To
report drift between them, run the read-only consistency check:

```bash
./scripts/check_manifest_sync.sh            # expects a ../rankez-ansible-upgrade checkout
./scripts/check_manifest_sync.sh /path/to/rankez-ansible-upgrade/manifest/releases.json
```

Exit codes: `0` = in sync (or sibling copy absent, skipped), `1` = drift,
`2` = usage error. Details: [`manifest/README.md`](manifest/README.md).
When a new release is published, update this repo's manifest first, then
refresh the ansible repo's copy.

---

## Custom Install Path

By default all components install under `/opt` (`/opt/vault`, `/opt/pac`, `/opt/psm`, `/opt/cpm`).
To install (or upgrade) into a different root, set the `INSTALL_PATH` environment variable when
running any of the scripts:

```bash
sudo INSTALL_PATH=/data bash install_onebox_online.sh <YOUR_SERVER_IP> 5.9.0
# or
sudo INSTALL_PATH=/data bash install_onebox_offline.sh <YOUR_SERVER_IP>
# or, to upgrade an existing custom-path install
sudo INSTALL_PATH=/data bash upgrade_onebox_online.sh <YOUR_SERVER_IP> 5.9.0
```

Components then land under `$INSTALL_PATH/<component>` (e.g. `/data/vault`). The upgrade script
reads the same variable to locate the existing install and stop/verify services, so **`INSTALL_PATH`
must match the path the original installation used**.

Note: `install_onebox_offline.sh` extracts packages to `/root/packages/<version>` regardless of
`INSTALL_PATH` — that is a temporary staging location, not the final install path.

---

## Post-Installation Verification

After installation completes:
1. **Access the UI:** Open a web browser and navigate to `https://<YOUR_IP>`.
2. **Login:** Use username `admin` and the password configured during installation.
3. **License** Dowwnload the lic-request file and send to RankEZ to obtain a trial license.
4. **Security Warning:** Change the default password immediately under **Personal Settings**.
5. **Service Status:** Ensure all Docker containers are running properly:
   ```bash
   docker ps
   ```

---

## Support
For issues regarding installation, package downloads, or credential provisioning, contact RankEZ Support via Zendesk.
