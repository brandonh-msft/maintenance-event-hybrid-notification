#!/usr/bin/env bash
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

# The VM agent can launch this extension before cloud-init finishes apt setup.
timeout 600 cloud-init status --wait
apt-get update -qq -o Acquire::Retries=3
apt-get install -y --no-install-recommends ca-certificates curl wget
wget -q https://packages.microsoft.com/config/ubuntu/22.04/packages-microsoft-prod.deb -O /tmp/eg-queue-packages-microsoft-prod.deb
dpkg -i /tmp/eg-queue-packages-microsoft-prod.deb
apt-get update -qq -o Acquire::Retries=3
apt-get install -y 'powershell=7.6.*'
pwsh -NoLogo -NoProfile -Command 'if ($PSVersionTable.PSVersion.Major -ne 7 -or $PSVersionTable.PSVersion.Minor -ne 6) { throw "PowerShell 7.6 is required." }'

if ! grep -q '^powershell_7_6_path=' /etc/environment; then
    printf '%s\n' 'powershell_7_6_path="/usr/bin/pwsh"' >> /etc/environment
fi
mkdir -p /etc/systemd/system.conf.d
printf '%s\n' '[Manager]' 'DefaultEnvironment=powershell_7_6_path=/usr/bin/pwsh' > /etc/systemd/system.conf.d/eg-queue-powershell.conf
systemctl daemon-reload
systemctl set-environment powershell_7_6_path=/usr/bin/pwsh
