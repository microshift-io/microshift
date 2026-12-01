#!/bin/bash
set -euo pipefail

# Resolve the latest stable versions for a regular stable release of the
# specified base release version (e.g. '4.20'):
# - the MicroShift release tag from the upstream repository
# - the OKD release version from the corresponding major.minor stream
#
# The development versions ('ec'/'rc' tags) are excluded from the selection.
# Query upstream OKD releases independently of ARM availability. The release
# workflow builds the matching ARM payload when it is not available yet.

USHIFT_GIT_URL=${USHIFT_GIT_URL:-https://github.com/openshift/microshift.git}
OKD_AMD64_REGISTRY=${OKD_AMD64_REGISTRY:-quay.io/okd}

usage() {
    echo "Usage: $(basename "$0") <base-version>" >&2
    echo "" >&2
    echo "Resolve the latest stable MicroShift release tag and the matching stable" >&2
    echo "OKD version for the specified base release version (e.g. '4.20')." >&2
    exit 1
}

#
# Main
#
if [ $# -ne 1 ]; then
    usage
fi

BASE_VERSION="$1"
if ! [[ "${BASE_VERSION}" =~ ^[0-9]+\.[0-9]+$ ]]; then
    echo "ERROR: Invalid base version '${BASE_VERSION}', expected the X.Y format" >&2
    exit 1
fi
# Escape the dots for the regular expressions below
BASE_VERSION_REGEX="${BASE_VERSION//./\\.}"

# Select the latest stable MicroShift release tag of the base version. The
# stable tags have the 'X.Y.Z[-<timestamp>.pN]' format, unlike the development
# ('X.Y.Z-ec.N-...' and 'X.Y.Z-rc.N-...') and the legacy ('microshift-X.Y.Z',
# 'vN.N' and 'nightly') tags.
ushift_tag="$(git ls-remote --tags --refs "${USHIFT_GIT_URL}" \
    | sed 's|.*refs/tags/||' \
    | grep -E "^${BASE_VERSION_REGEX}\.[0-9]+(-[0-9]+\.p[0-9]+)?$" \
    | grep -Ev '\.ec\.|\.rc\.' \
    | sort -V | tail -n 1 || true)"
if [ -z "${ushift_tag}" ]; then
    echo "ERROR: No stable MicroShift tag found for the base version '${BASE_VERSION}' in '${USHIFT_GIT_URL}'" >&2
    exit 1
fi

# Select the latest stable OKD version of the corresponding major.minor stream,
# excluding the development versions.
okd_version_tag="$(skopeo list-tags "docker://${OKD_AMD64_REGISTRY}/scos-release" \
    | jq -r '.Tags[]' \
    | grep -E "^${BASE_VERSION_REGEX}\." \
    | grep -Ev '\.rc\.|\.ec\.' \
    | sort -V | tail -n 1 || true)"
if [ -z "${okd_version_tag}" ]; then
    echo "ERROR: No stable OKD version tag found for the base version '${BASE_VERSION}' in '${OKD_AMD64_REGISTRY}'" >&2
    exit 1
fi

echo "ushift-tag=${ushift_tag}"
echo "okd-version-tag=${okd_version_tag}"
