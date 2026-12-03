#!/bin/bash
set -euo pipefail

if [ $# -ne 1 ]; then
    echo "Usage: GITHUB_REPOSITORY=<owner>/<name> $(basename "$0") <release-tag>" >&2
    exit 1
fi
repository="${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is not set}"
tag="$1"

# Compare MicroShift X.Y.Z, OKD X.Y.Z, OKD maturity (ec < rc < stable),
# OKD revision, then the MicroShift build timestamp and patch level.
# Accept the timestamped and older non-timestamped release tag formats.
version_key() {
    local maturity
    if ! [[ "$1" =~ ^([0-9]+\.[0-9]+\.[0-9]+)(_([0-9]+)(\.p[0-9]+)?)?_g[0-9a-f]+_([0-9]+\.[0-9]+\.[0-9]+)_okd_scos\.((ec|rc)\.)?([0-9]+)$ ]]; then
        echo "ERROR: Cannot parse release tag '$1'" >&2
        return 1
    fi
    case "${BASH_REMATCH[7]}" in
        ec) maturity=0 ;;
        rc) maturity=1 ;;
        *) maturity=2 ;;
    esac
    printf '%s.%s.%s.%s.%s%s\n' \
        "${BASH_REMATCH[1]}" "${BASH_REMATCH[5]}" "${maturity}" \
        "${BASH_REMATCH[8]}" "${BASH_REMATCH[3]:-0}" "${BASH_REMATCH[4]:-.p0}"
}

candidate_key="$(version_key "${tag}")"

# Include the status line to distinguish an absent latest release (404)
# from authentication, network, or server failures.
if response="$(gh api --include "repos/${repository}/releases/latest" --jq .tag_name)"; then
    latest="${response##*$'\n'}"
    latest_key="$(version_key "${latest}")"
    highest="$(printf '%s\n' "${candidate_key}" "${latest_key}" | LC_ALL=C sort -V | tail -n 1)"
    if [ "${candidate_key}" = "${latest_key}" ] || [ "${highest}" != "${candidate_key}" ]; then
        echo "Keeping '${latest}' as the latest release"
        exit 0
    fi
elif ! grep -Eq '^HTTP/[^ ]+ 404([[:space:]]|$)' <<<"${response}"; then
    echo "ERROR: Failed to query the latest release" >&2
    exit 1
fi

echo "Marking '${tag}' as the latest release"
gh release edit "${tag}" --repo "${repository}" --latest
