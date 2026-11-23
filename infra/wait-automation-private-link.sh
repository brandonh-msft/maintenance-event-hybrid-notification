#!/usr/bin/env bash
set -euo pipefail

automation_host='__AUTOMATION_SERVICE_HOST__'

private_dns_ready() {
    local addresses address
    addresses="$(getent ahostsv4 "$automation_host" | awk '{print $1}' | sort -u)" || return 1
    [[ -n "$addresses" ]] || return 1
    while IFS= read -r address; do
        [[ "$address" == 10.30.1.* ]] || return 1
    done <<< "$addresses"
}

private_https_ready() {
    local status
    status="$(curl --ipv4 --noproxy '*' --silent --show-error --output /dev/null \
        --write-out '%{http_code}' --connect-timeout 5 --max-time 10 \
        "https://${automation_host}/")" || return 1
    [[ "$status" =~ ^2[0-9][0-9]$ || "$status" == 404 || "$status" == 405 ]]
}

for attempt in {1..60}; do
    if private_dns_ready && private_https_ready; then
        echo "Automation private DNS and HTTPS are ready."
        exit 0
    fi
    if (( attempt < 60 )); then
        sleep 5
    fi
done

echo "Automation private DNS or HTTPS did not become ready for ${automation_host}." >&2
exit 1
