#!/bin/bash
set -euo pipefail

# Determine the CentOS Bootc base image stream for building the MicroShift
# bootc container image of the specified git ref.
#
# Prior to version 4.21, crio depends on containernetworking-plugins which is
# not available in CentOS Stream 10, so those versions must use CentOS Stream 9
# as the bootc base image.

usage() {
    echo "Usage: $(basename "$0") <ushift-gitref>" >&2
    echo "" >&2
    echo "Output the bootc base image tag ('stream9' or 'stream10') for the specified" >&2
    echo "MicroShift git ref (branch, tag or commit)." >&2
    exit 1
}

#
# Main
#
if [ $# -ne 1 ]; then
    usage
fi

USHIFT_GITREF="$1"

# Extract the major and minor version numbers from the 'release-X.Y' branch
# names and from the 'X.Y.Z-...' release tags. Anything else (e.g. 'main' or a
# commit hash) is treated as the latest development sources.
xver=""
yver=""
if [[ "${USHIFT_GITREF}" =~ ^release-([0-9]+)\.([0-9]+) ]]; then
    xver="${BASH_REMATCH[1]}"
    yver="${BASH_REMATCH[2]}"
elif [[ "${USHIFT_GITREF}" =~ ^([0-9]+)\.([0-9]+)\. ]]; then
    xver="${BASH_REMATCH[1]}"
    yver="${BASH_REMATCH[2]}"
fi

tag="stream10"
if [ -n "${xver}" ] && { [ "${xver}" -lt 4 ] || { [ "${xver}" -eq 4 ] && [ "${yver}" -lt 21 ]; }; }; then
    tag="stream9"
fi

echo "${tag}"
