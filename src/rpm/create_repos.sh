#!/bin/bash
set -euo pipefail

YUM_REPOS_D=/etc/yum.repos.d
USHIFT_LOCAL_REPO_FILE=microshift-local.repo
OCP_MIRROR_REPO_FILE_PREFIX=microshift-deps

function usage() {
    echo "Usage: $(basename "$0") [-create <repo_path>] | [-rhocp-mirror] | [-delete]"
    exit 1
}

function previous_minor_version() {
    local -r major=${1%.*}
    local -r minor=${1#*.}

    if (( 10#${minor} > 0 )); then
        printf '%s.%s\n' "${major}" "$((10#${minor} - 1))"
    elif [[ "${major}" == 5 ]]; then
        # MicroShift went from 4.22 to 5.0.
        echo 4.22
    else
        return 1
    fi
}

function create_rhocp_repo() {
    local -r requested_version=$1
    local -r mirror="https://mirror.openshift.com/pub/openshift-v4/$(uname -m)/dependencies/rpms"
    local repo_version="${requested_version}" baseurl metadata status

    if [[ ! "${requested_version}" =~ ^[0-9]+\.[0-9]+$ ]]; then
        echo "ERROR: Invalid MicroShift major.minor version: '${requested_version}'" >&2
        return 1
    fi

    while :; do
        baseurl="${mirror}/${repo_version}-el9-beta/"
        metadata="${baseurl}repodata/repomd.xml"
        if ! status=$(curl --head --location --silent --show-error --output /dev/null \
            --write-out '%{http_code}' --connect-timeout 10 --max-time 30 "${metadata}"); then
            echo "ERROR: Could not check OpenShift RPM metadata at ${metadata}" >&2
            return 1
        fi
        case "${status}" in
        200) break ;;
        404)
            if [[ "${repo_version}" == "${requested_version}" ]] &&
                repo_version=$(previous_minor_version "${repo_version}"); then
                echo "WARNING: OpenShift ${requested_version} RPM mirror not found; trying ${repo_version}" >&2
                continue
            fi
            ;;
        esac
        echo "ERROR: OpenShift RPM metadata at ${metadata} returned HTTP ${status}" >&2
        return 1
    done

    # Keep the same file when the matching mirror later becomes available.
    local -r file="${YUM_REPOS_D}/${OCP_MIRROR_REPO_FILE_PREFIX}-${requested_version}.repo"
    cat > "${file}" <<EOF
[openshift-mirror-beta]
name=OpenShift Mirror Beta Repository
baseurl=${baseurl}
enabled=1
gpgcheck=0
skip_if_unavailable=0
EOF
}

function create_local_microshift_repo() {
    local -r repo_path=$1

    cat > "${YUM_REPOS_D}/${USHIFT_LOCAL_REPO_FILE}" <<EOF
[microshift-local]
name=MicroShift Local Repository
baseurl=${repo_path}
enabled=1
gpgcheck=0
skip_if_unavailable=0
EOF
}

function delete_repos() {
    rm -vf "${YUM_REPOS_D}/${USHIFT_LOCAL_REPO_FILE}"
    find "${YUM_REPOS_D}/" -iname "${OCP_MIRROR_REPO_FILE_PREFIX}*" -delete -print
}

if [ $# -lt 1 ] ; then
    usage
fi

# Check if the script is running as root
if [ "$(id -u)" -ne 0 ]; then
    echo "ERROR: This script must be run as root (use sudo)"
    exit 1
fi

case $1 in
-create)
    repo_path="$2"
    if [ ! -d "${repo_path}" ] ; then
        echo "ERROR: The RPM repository path '${repo_path}' does not exist"
        exit 1
    fi
    repo_version="$(dnf --quiet --disablerepo="*" \
        --repofrompath=ushift,file://"${repo_path}" \
        --enablerepo=ushift repoquery --qf "%{VERSION}" microshift | cut -d. -f1,2)"
    if [ -z "${repo_version:-}" ] ; then
        echo "ERROR: Could not determine the MicroShift version from the RPM repository at '${repo_path}'"
        exit 1
    fi
    create_rhocp_repo "${repo_version}"
    create_local_microshift_repo "${repo_path}"
    ;;

-rhocp-mirror)
    repo_version=$(dnf repoquery --qf '%{VERSION}' --latest-limit=1 microshift 2>/dev/null | cut -d. -f1,2)
    if [ -z "${repo_version}" ] ; then
        echo "ERROR: Failed to find version of MicroShift available in the repositories"
        usage
    fi
    create_rhocp_repo "${repo_version}"
    ;;

-delete)
    delete_repos
    ;;

*)
    usage
esac
