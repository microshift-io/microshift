#!/bin/bash
set -euo pipefail

# Determine the branch of the OpenShift component repositories (router,
# coredns, ...) to build for a MicroShift git ref.
#
# The release tags ('X.Y.Z-...') map to the 'release-X.Y' branches of the
# component repositories. Any other ref (e.g. 'main' or a 'release-X.Y'
# branch name) is used as-is and must exist in the component repositories.
# Note that a commit hash cannot be mapped to a component branch.

usage() {
    echo "Usage: $(basename "$0") <ushift-gitref>" >&2
    echo "" >&2
    echo "Output the OpenShift component repository branch for the specified MicroShift" >&2
    echo "git ref (branch or tag). Release tags map to 'release-X.Y' branches, and other" >&2
    echo "refs are used as-is." >&2
    exit 1
}

#
# Main
#
if [ $# -ne 1 ]; then
    usage
fi

USHIFT_GITREF="$1"

# Extract the major and minor version numbers from the 'X.Y.Z-...' release
# tags. Anything else (e.g. 'main' or a 'release-X.Y' branch name) is used as
# the component branch as-is.
if [[ "${USHIFT_GITREF}" =~ ^([0-9]+)\.([0-9]+)\. ]]; then
    echo "release-${BASH_REMATCH[1]}.${BASH_REMATCH[2]}"
else
    echo "${USHIFT_GITREF}"
fi
