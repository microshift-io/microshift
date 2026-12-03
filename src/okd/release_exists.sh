#!/bin/bash
set -euo pipefail

# Verify that the OKD release images of the specified version and architecture
# exist in the target registry, and that the release payload provides the
# images for the target architecture.
#
# Note that the release image itself always declares the 'amd64' architecture
# regardless of the payload content, because it is created from the 'amd64'
# upstream release by the 'oc adm release new' command. Therefore, the
# component images referenced by the release are checked for the target
# architecture instead of the release image itself.

OKD_TARGET_REGISTRY=${OKD_TARGET_REGISTRY:-ghcr.io/microshift-io/okd}
SCRIPTDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
    echo "Usage: $(basename "$0") <okd-version-tag> <target-arch> [registry]" >&2
    echo "" >&2
    echo "Exit with the 0 status when the OKD release images exist and provide the" >&2
    echo "payload for the target architecture, 1 otherwise." >&2
    exit 1
}

# Verify that the image provides a manifest for the target architecture
check_image_arch() {
    local -r image=$1
    local -r arch=$2
    local raw

    if ! raw="$(skopeo inspect --raw "docker://${image}" 2>/dev/null)" ; then
        echo "The '${image}' image does not exist"
        return 1
    fi

    if jq -e 'has("manifests")' >/dev/null 2>&1 <<<"${raw}" ; then
        # Manifest list: verify it contains an entry for the target architecture
        if ! jq -e --arg arch "${arch}" \
            '[.manifests[]? | select(.platform.os == "linux" and .platform.architecture == $arch)] | length > 0' \
            >/dev/null 2>&1 <<<"${raw}" ; then
            echo "The '${image}' image has no 'linux/${arch}' manifest"
            return 1
        fi
    else
        # Single manifest: verify its architecture
        local image_arch
        if ! image_arch="$(skopeo inspect --format "{{.Architecture}}" "docker://${image}" 2>/dev/null)" ; then
            echo "ERROR: Failed to inspect the '${image}' image"
            return 1
        fi
        if [ "${image_arch}" != "${arch}" ]; then
            echo "The '${image}' image is for the '${image_arch}' architecture, not '${arch}'"
            return 1
        fi
    fi
    return 0
}

#
# Main
#
if [ $# -lt 2 ] || [ $# -gt 3 ]; then
    usage
fi

OKD_VERSION_TAG="$1"
TARGET_ARCH="$2"
if [ $# -eq 3 ]; then
    OKD_TARGET_REGISTRY="$3"
fi

# The release image must exist and be tagged with the expected OKD version
RELEASE_IMAGE="${OKD_TARGET_REGISTRY}/okd-release-${TARGET_ARCH}:${OKD_VERSION_TAG}"
release_label="$(skopeo inspect --format "{{index .Labels \"io.openshift.release\"}}" "docker://${RELEASE_IMAGE}" 2>/dev/null)" || {
    echo "The '${RELEASE_IMAGE}' release image does not exist"
    exit 1
}
if [ "${release_label}" != "${OKD_VERSION_TAG}" ]; then
    echo "ERROR: The '${RELEASE_IMAGE}' release image is labeled '${release_label}', expected '${OKD_VERSION_TAG}'"
    exit 1
fi

# The component images must exist and provide the manifests for the target
# architecture. The list of the images is provided by the build script to keep
# a single source of truth for the component names.
images_list="$("${SCRIPTDIR}/build_images.sh" list-images "${OKD_VERSION_TAG}" "${TARGET_ARCH}" "${OKD_TARGET_REGISTRY}")" || {
    echo "ERROR: Failed to list the OKD component images"
    exit 1
}
# shellcheck disable=SC2206
images=(${images_list})

for image in "${images[@]}" ; do
    check_image_arch "${image}" "${TARGET_ARCH}"
done

echo "The '${RELEASE_IMAGE}' release and its component images exist for the '${TARGET_ARCH}' architecture"
