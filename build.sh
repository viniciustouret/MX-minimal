#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IMAGE_NAME="mx-minimal-builder:trixie"

if command -v podman >/dev/null 2>&1; then
    ENGINE="podman"
elif command -v docker >/dev/null 2>&1; then
    ENGINE="docker"
else
    echo "Error: neither podman nor docker was found." >&2
    exit 1
fi

echo "[mx-minimal] Using container engine: ${ENGINE}"
echo "[mx-minimal] Building builder image (${IMAGE_NAME})..."
"${ENGINE}" build -t "${IMAGE_NAME}" "${ROOT_DIR}"

echo "[mx-minimal] Running ISO build inside privileged container..."
MOUNT_OPT=""
if [[ "${ENGINE}" == "podman" ]]; then
    # :Z handles SELinux relabeling on Fedora
    MOUNT_OPT=":Z"
fi

"${ENGINE}" run --rm --privileged \
    -v "${ROOT_DIR}:/work${MOUNT_OPT}" \
    "${IMAGE_NAME}" \
    /work/scripts/build-iso.sh
