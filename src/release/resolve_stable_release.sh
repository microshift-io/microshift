#!/bin/bash
set -euo pipefail

# Resolve the versions for a regular stable release:
# - the MicroShift release tag from the highest stable (non-prerelease)
#   release published by the upstream repository
# - the OKD release version from the corresponding major.minor stream
#
# The development versions ('ec'/'rc' tags) are published as prereleases and
# are excluded from the selection. The releases are compared by version, not
# by their publication date, so that a z-stream update of an older stream
# does not override a newer stable stream (the GitHub 'latest' designation
# follows the publication date and is not used). The upstream OKD releases
# are queried independently of the ARM availability. The release workflow
# builds the matching ARM payload when it is not available yet.

USHIFT_RELEASES_API=${USHIFT_RELEASES_API:-https://api.github.com/repos/openshift/microshift/releases}
OKD_AMD64_REGISTRY=${OKD_AMD64_REGISTRY:-quay.io/okd}

usage() {
    echo "Usage: $(basename "$0")" >&2
    echo "" >&2
    echo "Resolve the highest stable MicroShift release tag and the matching stable OKD" >&2
    echo "version of the same major.minor stream." >&2
    exit 1
}

#
# Main
#
if [ $# -ne 0 ]; then
    usage
fi

# Select the highest stable MicroShift release. List the releases page by
# page, keeping only the published (non-draft, non-prerelease) ones with the
# stable 'X.Y.Z[-<timestamp>.pN]' tag format, which also excludes the
# development ('ec'/'rc') and the legacy ('microshift-X.Y.Z', 'vN.N',
# 'nightly') tags.
auth_args=()
if [ -n "${GITHUB_TOKEN:-}" ]; then
    auth_args+=(--header "Authorization: Bearer ${GITHUB_TOKEN}")
fi
tags=""
page=1
while : ; do
    page_json="$(curl -fsSL "${auth_args[@]}" "${USHIFT_RELEASES_API}?per_page=100&page=${page}")" || {
        echo "ERROR: Failed to query the MicroShift releases from '${USHIFT_RELEASES_API}'" >&2
        exit 1
    }
    # An empty page marks the end of the release list. The termination is
    # based on the raw page length, not on the filtered output, so that a
    # page containing only drafts and prereleases does not end the scan
    # before the later pages are considered.
    [ "$(jq 'length' <<<"${page_json}")" -eq 0 ] && break
    batch="$(jq -r '.[] | select(.draft == false and .prerelease == false) | .tag_name' <<<"${page_json}")"
    tags="${tags}${batch}"$'\n'
    page=$((page + 1))
done
ushift_tag="$(grep -E '^[0-9]+\.[0-9]+\.[0-9]+(-[0-9]+\.p[0-9]+)?$' <<<"${tags}" | sort -V | tail -n 1 || true)"
if [ -z "${ushift_tag}" ]; then
    echo "ERROR: No stable MicroShift release found in '${USHIFT_RELEASES_API}'" >&2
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
