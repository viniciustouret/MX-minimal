#!/usr/bin/env bash
# Checks the official MX Linux blog/RSS feed or mirror to report the latest MX release version.
set -euo pipefail

RSS_URL="https://mxlinux.org/blog/feed/"

LATEST="$(curl -fsSL "${RSS_URL}" \
    | grep -oE 'MX-[0-9]+(\.[0-9]+)?' \
    | sort -V \
    | tail -n 1 || true)"

if [[ -z "${LATEST}" ]]; then
    echo "Could not determine latest MX Linux release from ${RSS_URL}" >&2
    exit 1
fi

echo "${LATEST}"
