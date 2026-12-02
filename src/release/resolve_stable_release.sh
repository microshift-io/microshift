#!/bin/bash
set -euo pipefail

# Resolve the versions for a regular stable release:
# - the MicroShift release tag from the latest stable (non-prerelease)
#   release published by the upstream repository
# - the OKD release version from the corresponding major.minor stream
#
# The development versions ('ec'/'rc' tags) are published as prereleases and
# are excluded from the selection. The upstream OKD releases are queried
# independently of the ARM availability. The release workflow builds the
# matching ARM payload when it is not available yet.

USHIFT_RELEASES_API=${USHIFT_RELEASES_API:-https://api.github.com/repos/openshift/microshift/releases}
OKD_AMD64_REGISTRY=${OKD_AMD64_REGISTRY:-quay.io/okd}

usage() {
    echo "Usage: $(basename "$0")" >&2
    echo "" >&2
    echo "Resolve the latest stable MicroShift release tag and the matching stable OKD" >&2
    echo "version of the same major.minor stream." >&2
    exit 1
}

#
# Main
#
if [ $# -ne 0 ]; then
    usage
fi

# Select the latest stable MicroShift release. The '/latest' endpoint returns
# the most recently published release that is neither a draft nor a
# prerelease, so the development ('ec'/'rc') versions are excluded. The tag
# pattern is verified as well to not depend solely on the release flags.
auth_args=()
if [ -n "${GITHUB_TOKEN:-}" ]; then
    auth_args+=(--header "Authorization: Bearer ${GITHUB_TOKEN}")
fi
ushift_tag="$(curl -fsSL "${auth_args[@]}" "${USHIFT_RELEASES_API}/latest" | jq -r '.tag_name')" || {
    echo "ERROR: Failed to query the latest MicroShift release from '${USHIFT_RELEASES_API}'" >&2
    exit 1
}
if [ -z "${ushift_tag}" ] || [ "${ushift_tag}" = "null" ]; then
    echo "ERROR: No stable MicroShift release found at '${USHIFT_RELEASES_API}/latest'" >&2
    exit 1
fi
if [[ "${ushift_tag}" =~ \.ec\.|\.rc\. ]]; then
    echo "ERROR: The latest MicroShift release '${ushift_tag}' is a development version" >&2
    exit 1
fi

# The major.minor stream of the selected release, e.g. '5.0' of
# '5.0.3-202611271454.p0'
if ! [[ "${ushift_tag}" =~ ^([0-9]+)\.([0-9]+)\. ]]; then
    echo "ERROR: Cannot determine the major.minor version of the MicroShift release '${ushift_tag}'" >&2
    exit 1
fi
BASE_VERSION="${BASH_REMATCH[1]}.${BASH_REMATCH[2]}"
# Escape the dot for the regular expressions below
BASE_VERSION_REGEX="${BASH_REMATCH[1]}\.${BASH_REMATCH[2]}"

# Select the latest stable OKD version of the corresponding major.minor
# stream, excluding the development versions. The workflow fails rather than
# selecting a version of a different stream.
okd_version_tag="$(skopeo list-tags "docker://${OKD_AMD64_REGISTRY}/scos-release" \
    | jq -r '.Tags[]' \
    | grep -E "^${BASE_VERSION_REGEX}\." \
    | grep -Ev '\.rc\.|\.ec\.' \
    | sort -V | tail -n 1 || true)"
if [ -z "${okd_version_tag}" ]; then
    echo "ERROR: No stable OKD version tag found for the base version '${BASE_VERSION}' in '${OKD_AMD64_REGISTRY}'" >&2
    echo "       The base version was derived from the MicroShift release '${ushift_tag}'" >&2
    exit 1
fi

echo "ushift-tag=${ushift_tag}"
echo "okd-version-tag=${okd_version_tag}"
echo "ocp-branch=release-${BASE_VERSION}"
