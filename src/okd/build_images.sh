#!/bin/bash
set -euo pipefail

export LC_ALL=C.UTF-8
export LANG=C.UTF-8

# Production registry - must be provided via TARGET_REGISTRY environment variable
# or defaults to the upstream registry if not specified
PRODUCTION_REGISTRY="${TARGET_REGISTRY:-ghcr.io/microshift-io/okd}"
SCRIPTDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Automatically derive staging registry by appending '/okd-staging' subpath
STAGING_REGISTRY="$(dirname "${PRODUCTION_REGISTRY}")/okd-staging"
PULL_SECRET=${PULL_SECRET:-~/.pull-secret.json}

WORKDIR=$(mktemp -d /tmp/okd-build-images-XXXXXX)
trap 'cd ; rm -rf "${WORKDIR}"' EXIT

# Declare associative arrays (populated in Main after argument parsing)
declare -A images
declare -A images_sha

usage() {
  echo "Usage: $(basename "$0") <mode> [options]"
  echo ""
  echo "Modes:"
  echo "  staging <okd-version> <ocp-branch> <target-arch>"
  echo "      Build OKD images locally and push to staging registry"
  echo "      (${STAGING_REGISTRY})"
  echo ""
  echo "  production <okd-version> <ocp-branch> <target-arch>"
  echo "      Push previously built images to production registry"
  echo "      (${PRODUCTION_REGISTRY})"
  echo ""
  echo "  list-packages <okd-version>"
  echo "      Output list of staging package names for cleanup"
  echo ""
  echo "  list-images <okd-version> [target-arch] [registry]"
  echo "      Output list of the component image references of the release"
  echo ""
  echo "Arguments:"
  echo "  okd-version: The version of OKD (see https://amd64.origin.releases.ci.openshift.org/)"
  echo "  ocp-branch:  The branch of OCP to build (e.g. release-4.19)"
  echo "  target-arch: The architecture of the target images (amd64 or arm64)"
  exit 1
}

check_prereqs() {
  for tool in git oc skopeo podman ; do
    if ! which "${tool}" >/dev/null ; then
      echo "ERROR: Cannot find '${tool}' in the PATH"
      exit 1
    fi
  done
}

check_podman_login() {
  if ! podman login --get-login "${TARGET_REGISTRY}" &>/dev/null ; then
    echo "ERROR: Login to the registry using 'podman login ${TARGET_REGISTRY}' and try again"
    exit 1
  fi
}

check_release_image_exists() {
  # Use the same completeness check as the workflow. An existing wrapper is
  # insufficient: missing or invalid component images must be republished.
  if "${SCRIPTDIR}/release_exists.sh" "${OKD_VERSION}" "${TARGET_ARCH}" "${TARGET_REGISTRY}" ; then
    echo "The '${OKD_RELEASE_IMAGE}' release and its component images already exist. Exiting..."
    exit 0
  fi
}

git_clone_repo() {
  local -r repo_url="$1"
  local    branch="$2"
  local -r repo_dir="$3"

  if [ "${branch}" == "main" ] || [ "${branch}" == "master" ] ; then
    branch="$(git ls-remote --symref "${repo_url}" HEAD 2>/dev/null \
      | grep 'ref: refs/heads/' \
      | awk '{print $2}' \
      | sed 's#refs/heads/##')"
  fi

  git clone --branch "${branch}" --single-branch "${repo_url}" "${repo_dir}"
  cd "${repo_dir}" || { echo "Failed to access repository directory"; return 1; }
}

# Function to handle base-image repository
base_image() {
  local -r repo_url="https://github.com/openshift/images"
  local -r dockerfile_path="base/Dockerfile.rhel9"
  local -r repo="${WORKDIR}/$(basename "${repo_url}")"

  git_clone_repo "${repo_url}" "${OCP_BRANCH}" "${repo}"
  sed -i 's|^FROM registry.ci.openshift.org/ocp/.* AS builder|FROM quay.io/centos/centos:stream9 AS builder|' "${dockerfile_path}"
  sed -i 's|^FROM registry.ci.openshift.org/ocp/.*|FROM quay.io/centos/centos:stream9|' "${dockerfile_path}"

  podman build --platform "linux/${TARGET_ARCH}" -t "${images[base]}" -f "${dockerfile_path}" .
}

# Function to handle router-image repository
router_image() {
  local -r repo_url="https://github.com/openshift/router"
  local -r dockerfile_base_path="images/router/base/Dockerfile.ocp"
  local -r dockerfile_haproxy_path="images/router/haproxy/Dockerfile.ocp"
  local -r repo="${WORKDIR}/$(basename "${repo_url}")"

  git_clone_repo "${repo_url}" "${OCP_BRANCH}" "${repo}"
  sed -i 's|FROM registry.ci.openshift.org/ocp/builder:rhel-9-golang|FROM registry.ci.openshift.org/openshift/release:rhel-9-release-golang|' "$dockerfile_base_path"
  sed -i "s|^FROM registry.ci.openshift.org/ocp/.*:base-rhel9|FROM ${images[base]}|" "${dockerfile_base_path}"

  podman build --platform "linux/${TARGET_ARCH}" -t "${images[haproxy-router-base]}" -f "${dockerfile_base_path}" .

  # TODO: Implement a proper way to handle the haproxy-router for the amd64 architecture
  if [ "${TARGET_ARCH}" != "arm64" ] ; then
    return
  fi

  # Preserve the test-extension builder stage and only replace the runtime base.
  sed -i 's|^FROM registry.ci.openshift.org/ocp/builder:rhel-9-golang|FROM registry.ci.openshift.org/openshift/release:rhel-9-release-golang|' "${dockerfile_haproxy_path}"
  sed -i "s|^FROM registry.ci.openshift.org/ocp/.*:haproxy-router-base|FROM ${images[haproxy-router-base]}|" "${dockerfile_haproxy_path}"

  # Newer upstream Dockerfiles omit HAProxy, but our image is also used for the
  # haproxy-router-haproxy32 sidecar and must still provide the binary.
  local haproxy_pkg
  haproxy_pkg=$(grep -m1 -oE 'haproxy[0-9]+' "${dockerfile_haproxy_path}" | head -1 || true)

  if [ "${haproxy_pkg}" = "haproxy28" ] ; then
    # Use the pre-built haproxy28 RPM for aarch64
    sed -i "s|haproxy28|https://github.com/praveenkumar/minp/releases/download/v0.0.1/haproxy28-2.8.10-1.rhaos4.17.el9.aarch64.rpm|" "${dockerfile_haproxy_path}"
  else
    # Build HAProxy from source when the package is absent or only available
    # in RHAOS repos (e.g. haproxy32), not in CentOS Stream 9.
    local -r haproxy_version="3.2.21"
    local -r haproxy_dir="haproxy-${haproxy_version}"
    local -r haproxy_tarball="${haproxy_dir}.tar.gz"
    local -r haproxy_sha256="0cb8818a26c5f888e0cb1c40f1b3acb9fb952527d1733f769ce688fedd680339"
    curl --fail -sL "https://www.haproxy.org/download/3.2/src/${haproxy_tarball}" -o "${repo}/${haproxy_tarball}"
    printf '%s  %s\n' "${haproxy_sha256}" "${repo}/${haproxy_tarball}" | sha256sum --check --
    # shellcheck disable=SC2016
    podman run --rm --platform "linux/${TARGET_ARCH}" \
      -v "${repo}/${haproxy_tarball}:/tmp/${haproxy_tarball}:Z" \
      -v "${repo}/images/router/haproxy:/output:Z" \
      "${images[haproxy-router-base]}" \
      bash -c 'set -euo pipefail && \
        dnf --disablerepo=rt install -y gcc make openssl-devel pcre2-devel && \
        cd /tmp && tar xzf '"${haproxy_tarball}"' && \
        cd '"${haproxy_dir}"' && \
        make -j$(nproc) TARGET=linux-glibc USE_OPENSSL=1 USE_PCRE2=1 && \
        cp haproxy /output/haproxy-bin'
    if [ -n "${haproxy_pkg}" ] ; then
      sed -i "s|${haproxy_pkg} ||" "${dockerfile_haproxy_path}"
    fi
    # Match the upstream HAProxy image: non-root sidecars must bind ports 80/443.
    sed -i "/^FROM.*haproxy-router-base/a COPY images/router/haproxy/haproxy-bin /usr/sbin/haproxy\nRUN setcap 'cap_net_bind_service=ep' /usr/sbin/haproxy" "${dockerfile_haproxy_path}"
  fi

  # shellcheck disable=SC2016
  sed -i 's|yum install -y\( --setopt=install_weak_deps=0\)\{0,1\} $INSTALL_PKGS|yum --disablerepo=rt install -y $INSTALL_PKGS|' "${dockerfile_haproxy_path}"

  podman build --platform "linux/${TARGET_ARCH}" -t "${images[haproxy-router]}" -f "${dockerfile_haproxy_path}" .
}

# Function to handle kube-proxy repository
kube_proxy_image() {
  local -r repo_url="https://github.com/openshift/sdn"
  local -r dockerfile_path="images/kube-proxy/Dockerfile.rhel"
  local -r repo="${WORKDIR}/$(basename "${repo_url}")"

  # Use the main branch of the sdn repository as a fallback because
  # it may not have all the OpenShift release tags
  if ! git_clone_repo "${repo_url}" "${OCP_BRANCH}" "${repo}" ; then
    echo "WARNING: Failed to clone the sdn repository for the branch '${OCP_BRANCH}'. Using the main branch as a fallback."
    git_clone_repo "${repo_url}" main "${repo}"
  fi

  # This is a special case because the 4.17 image is not available in the registry
  # for the ARM64 platform, so we use the 4.19 image instead.
  sed -i 's|^FROM registry.ci.openshift.org/ocp/builder.*|FROM registry.ci.openshift.org/openshift/release:rhel-9-release-golang-1.22-openshift-4.19 AS builder|' "${dockerfile_path}"
  sed -i "s|^FROM registry.ci.openshift.org/ocp/.*:base-rhel9|FROM ${images[base]}|" "${dockerfile_path}"
  # shellcheck disable=SC2016
  sed -i 's|yum install -y --setopt=tsflags=nodocs $INSTALL_PKGS|yum --disablerepo=rt install -y --setopt=tsflags=nodocs $INSTALL_PKGS|' "${dockerfile_path}"

  podman build --platform "linux/${TARGET_ARCH}" -t "${images[kube-proxy]}" -f "${dockerfile_path}" .
}

# Function to handle coredns-image repository
coredns_image() {
  local -r repo_url="https://github.com/openshift/coredns"
  local -r dockerfile_path="Dockerfile.ocp"
  local -r repo="${WORKDIR}/$(basename "${repo_url}")"

  git_clone_repo "${repo_url}" "${OCP_BRANCH}" "${repo}"
  sed -i 's|FROM registry.ci.openshift.org/ocp/builder:rhel-9-golang|FROM registry.ci.openshift.org/openshift/release:rhel-9-release-golang|' "${dockerfile_path}"
  sed -i "s|^FROM registry.ci.openshift.org/ocp/.*:base-rhel9|FROM ${images[base]}|" "${dockerfile_path}"

  podman build --platform "linux/${TARGET_ARCH}" -t "${images[coredns]}" -f "${dockerfile_path}" .
}

# Function to handle csi-external-snapshotter-image repository
csi_external_snapshotter_image() {
  local -r repo_url="https://github.com/openshift/csi-external-snapshotter"
  local -r dockerfile_snapshot_controller_path="Dockerfile.snapshot-controller.openshift.rhel7"
  local -r repo="${WORKDIR}/$(basename "${repo_url}")"

  git_clone_repo "${repo_url}" "${OCP_BRANCH}" "${repo}"
  sed -i 's|FROM registry.ci.openshift.org/ocp/builder:rhel-9-golang|FROM registry.ci.openshift.org/openshift/release:rhel-9-release-golang|' "${dockerfile_snapshot_controller_path}"
  sed -i "s|^FROM registry.ci.openshift.org/ocp/.*:base-rhel9|FROM ${images[base]}|" "${dockerfile_snapshot_controller_path}"

  podman build --platform "linux/${TARGET_ARCH}" -t "${images[csi-snapshot-controller]}" -f "${dockerfile_snapshot_controller_path}" .
}

# Function to handle kube-rbac-proxy-image repository
kube_rbac_proxy_image() {
  local -r repo_url="https://github.com/openshift/kube-rbac-proxy"
  local -r dockerfile_path="Dockerfile.ocp"
  local -r repo="${WORKDIR}/$(basename "${repo_url}")"

  git_clone_repo "${repo_url}" "${OCP_BRANCH}" "${repo}"
  sed -i 's|FROM registry.ci.openshift.org/ocp/builder:rhel-9-golang|FROM registry.ci.openshift.org/openshift/release:rhel-9-release-golang|' "${dockerfile_path}"
  sed -i "s|^FROM registry.ci.openshift.org/ocp/.*:base-rhel9|FROM ${images[base]}|" "${dockerfile_path}"

  podman build --platform "linux/${TARGET_ARCH}" -t "${images[kube-rbac-proxy]}" -f "${dockerfile_path}" .
}

# Function to handle pod-image repository
pod_image() {
  local -r repo_url="https://github.com/openshift/kubernetes"
  local -r dockerfile_path="build/pause/Dockerfile.Rhel"
  local -r repo="${WORKDIR}/$(basename "${repo_url}")"

  git_clone_repo "${repo_url}" "${OCP_BRANCH}" "${repo}"
  sed -i 's|^FROM registry.ci.openshift.org/ocp/builder.*AS builder|FROM quay.io/centos/centos:stream9 AS builder|' "${dockerfile_path}"
  sed -i 's|RUN dnf install -y glibc-static|RUN dnf install -y dnf-plugins-core \&\& dnf config-manager --set-enabled crb \&\& dnf install -y gcc glibc-static|' "${dockerfile_path}"
  sed -i "s|^FROM registry.ci.openshift.org/ocp/.*:base-rhel9|FROM ${images[base]}|" "${dockerfile_path}"

  pushd build/pause &>/dev/null
  podman build --platform "linux/${TARGET_ARCH}" -t "${images[pod]}" -f "$(basename "${dockerfile_path}")" .
  popd &>/dev/null
}

# Function to handle cli-image repository
cli_image() {
  local -r repo_url="https://github.com/openshift/oc"
  local -r dockerfile_path="images/cli/Dockerfile.rhel"
  local -r repo="${WORKDIR}/$(basename "${repo_url}")"

  git_clone_repo "${repo_url}" "${OCP_BRANCH}" "${repo}"
  sed -i 's|FROM registry.ci.openshift.org/ocp/builder:rhel-9-golang|FROM registry.ci.openshift.org/openshift/release:rhel-9-release-golang|' "${dockerfile_path}"
  sed -i "s|^FROM registry.ci.openshift.org/ocp/.*:base-rhel9|FROM ${images[base]}|" "${dockerfile_path}"

  podman build --platform "linux/${TARGET_ARCH}" -t "${images[cli]}" -f "${dockerfile_path}" .
}

# Function to handle cli-artifacts-image repository (same repo as cli)
cli_artifacts_image() {
  local -r dockerfile_path="images/cli-artifacts/Dockerfile.rhel"
  local -r repo="${WORKDIR}/oc"

  # Reuse the already cloned oc repository from cli_image()
  cd "${repo}" || { echo "Failed to access oc repository directory"; return 1; }
  sed -i 's|FROM registry.ci.openshift.org/ocp/builder:rhel-8-golang|FROM registry.ci.openshift.org/openshift/release:rhel-8-release-golang|' "${dockerfile_path}"
  sed -i 's|FROM registry.ci.openshift.org/ocp/builder:rhel-9-golang|FROM registry.ci.openshift.org/openshift/release:rhel-9-release-golang|' "${dockerfile_path}"
  sed -i "s|^FROM registry.ci.openshift.org/ocp/.*:base-rhel9|FROM ${images[base]}|" "${dockerfile_path}"
  sed -i "s|^FROM registry.ci.openshift.org/ocp/.*:cli|FROM ${images[cli]}|" "${dockerfile_path}"
  # Drop the Go cache before committing each cross-build layer to save disk space.
  sed -i '/^RUN make cross-build/s|$| \&\& go clean -cache|' "${dockerfile_path}"

  podman build --platform "linux/${TARGET_ARCH}" -t "${images[cli-artifacts]}" -f "${dockerfile_path}" .
}

# Function to handle service-ca-operator-image repository
service_ca_operator_image() {
  local -r repo_url="https://github.com/openshift/service-ca-operator"
  local -r dockerfile_path="Dockerfile.rhel7"
  local -r repo="${WORKDIR}/$(basename "${repo_url}")"

  git_clone_repo "${repo_url}" "${OCP_BRANCH}" "${repo}"
  sed -i 's|FROM registry.ci.openshift.org/ocp/builder:rhel-9-golang|FROM registry.ci.openshift.org/openshift/release:rhel-9-release-golang|' "${dockerfile_path}"
  sed -i "s|^FROM registry.ci.openshift.org/ocp/.*:base-rhel9|FROM ${images[base]}|" "${dockerfile_path}"

  podman build --platform "linux/${TARGET_ARCH}" -t "${images[service-ca-operator]}" -f "${dockerfile_path}" .
}

# Function to handle operator-lifecycle-manager-image repository
operator_lifecycle_manager_image() {
  local -r repo_url="https://github.com/openshift/operator-framework-olm"
  local -r dockerfile_base_path="operator-lifecycle-manager.Dockerfile"
  local -r dockerfile_reg_path="operator-registry.Dockerfile"
  local -r repo="${WORKDIR}/$(basename "${repo_url}")"

  git_clone_repo "${repo_url}" "${OCP_BRANCH}" "${repo}"
  sed -i 's|FROM registry.ci.openshift.org/ocp/builder:rhel-9-golang|FROM registry.ci.openshift.org/openshift/release:rhel-9-release-golang|' "${dockerfile_base_path}"
  sed -i "s|^FROM registry.ci.openshift.org/ocp/.*:base-rhel9|FROM ${images[base]}|" "${dockerfile_base_path}"

  podman build --platform "linux/${TARGET_ARCH}" -t "${images[operator-lifecycle-manager]}" -f "${dockerfile_base_path}" .

  sed -i 's|FROM registry.ci.openshift.org/ocp/builder:rhel-9-golang|FROM registry.ci.openshift.org/openshift/release:rhel-9-release-golang|' "${dockerfile_reg_path}"
  sed -i "s|^FROM registry.ci.openshift.org/ocp/.*:base-rhel9|FROM ${images[base]}|" "${dockerfile_reg_path}"

  podman build --platform "linux/${TARGET_ARCH}" -t "${images[operator-registry]}" -f "${dockerfile_reg_path}" .
}

# Function to handle ovn-kubernetes-image repository
ovn_kubernetes_microshift_image() {
  local -r repo_url="https://github.com/openshift/ovn-kubernetes"
  local -r dockerfile_base_path="Dockerfile.base"
  local -r dockerfile_microshift_path="Dockerfile.microshift"
  local -r repo="${WORKDIR}/$(basename "${repo_url}")"

  git_clone_repo "${repo_url}" "${OCP_BRANCH}" "${repo}"
  sed -i 's|FROM registry.ci.openshift.org/ocp/builder:rhel-9-golang|FROM registry.ci.openshift.org/openshift/release:rhel-9-release-golang|' "${dockerfile_base_path}"
  sed -i "s|^FROM registry.ci.openshift.org/ocp/.*:base-rhel9|FROM ${images[base]}|" "${dockerfile_base_path}"

  podman build --platform "linux/${TARGET_ARCH}" -t "${images[ovn-kubernetes-base]}" -f "${dockerfile_base_path}" .

  sed -i 's|FROM registry.ci.openshift.org/ocp/builder:rhel-9-golang|FROM registry.ci.openshift.org/openshift/release:rhel-9-release-golang|' "${dockerfile_microshift_path}"
  sed -i "s|^FROM registry.ci.openshift.org/ocp/.*:ovn-kubernetes-base|FROM ${images[ovn-kubernetes-base]}|" "${dockerfile_microshift_path}"

  podman build --platform "linux/${TARGET_ARCH}" -t "${images[ovn-kubernetes-microshift]}" -f "${dockerfile_microshift_path}" .
}

# Function to handle multus-cni-microshift image repository
multus_cni_microshift_image() {
  local -r repo_url="https://github.com/openshift/multus-cni"
  local -r dockerfile_path="Dockerfile.microshift"
  local -r repo="${WORKDIR}/$(basename "${repo_url}")"

  git_clone_repo "${repo_url}" "${OCP_BRANCH}" "${repo}"
  sed -i 's|FROM registry.ci.openshift.org/ocp/builder:rhel-9-golang|FROM registry.ci.openshift.org/openshift/release:rhel-9-release-golang|' "${dockerfile_path}"
  sed -i "s|^FROM registry.ci.openshift.org/ocp/.*:base-rhel9|FROM ${images[base]}|" "${dockerfile_path}"

  podman build --platform "linux/${TARGET_ARCH}" -t "${images[multus-cni-microshift]}" -f "${dockerfile_path}" .
}

# Function to handle containernetworking-plugins-microshift image repository
containernetworking_plugins_microshift_image() {
  local -r repo_url="https://github.com/openshift/containernetworking-plugins"
  local -r dockerfile_path="Dockerfile.microshift"
  local -r repo="${WORKDIR}/$(basename "${repo_url}")"

  git_clone_repo "${repo_url}" "${OCP_BRANCH}" "${repo}"
  sed -i 's|FROM registry.ci.openshift.org/ocp/builder:rhel-9-golang|FROM registry.ci.openshift.org/openshift/release:rhel-9-release-golang|' "${dockerfile_path}"
  sed -i "s|^FROM registry.ci.openshift.org/ocp/.*:base-rhel9|FROM ${images[base]}|" "${dockerfile_path}"

  podman build --platform "linux/${TARGET_ARCH}" -t "${images[containernetworking-plugins-microshift]}" -f "${dockerfile_path}" .
}

# Run all the image creation procedures
create_images() {
  base_image
  router_image
  kube_proxy_image
  coredns_image
  csi_external_snapshotter_image
  kube_rbac_proxy_image
  pod_image
  cli_image
  cli_artifacts_image
  service_ca_operator_image
  operator_lifecycle_manager_image
  multus_cni_microshift_image
  containernetworking_plugins_microshift_image
  # ovn_kubernetes_microshift_image
}

# Push the images and manifests to the registry
push_image_manifests() {
  local digest
  local manifest_name
  local alt_image

  for key in "${!images[@]}" ; do
    # TODO: Implement a proper way to handle the haproxy-router for the amd64 architecture
    if [ "${TARGET_ARCH}" != "arm64" ] && [ "${key}" = "haproxy-router" ] ; then
      echo "Skipping haproxy-router for ${TARGET_ARCH}"
      continue
    fi

    # Push the image to the registry and get its digest
    podman push "${images[$key]}"
    digest="$(skopeo inspect --format "{{.Name}}@{{.Digest}}" docker://"${images["${key}"]}")"
    images_sha["${key}"]="${digest}"

    # Create a manifest for the image without the architecture suffix
    manifest_name="${images[$key]//-${TARGET_ARCH}/}"
    alt_image="${images[$key]//-${TARGET_ARCH}/-${ALT_ARCH}}"

    # Create a manifest and add the target architecture image
    podman manifest create --amend "${manifest_name}"
    podman manifest add  "${manifest_name}" "${images_sha[$key]}"

    # Add the alternate architecture image to the manifest if it exists
    if skopeo inspect --raw docker://"${alt_image}" &>/dev/null ; then
      digest="$(skopeo inspect --format "{{.Name}}@{{.Digest}}" docker://"${alt_image}")"
      podman manifest add "${manifest_name}" "${digest}"
    fi
    podman manifest push "${manifest_name}"
  done
}

# Create a new release of OKD using oc
create_new_okd_release() {
  # TODO: Implement a proper way to handle the haproxy-router for the amd64 architecture
  local haproxy_router_image
  local haproxy_router_haproxy32_image
  if [ "${TARGET_ARCH}" != "arm64" ] ; then
    haproxy_router_image=""
    haproxy_router_haproxy32_image=""
  else
    haproxy_router_image="haproxy-router=${images_sha[haproxy-router]}"
    # The router deployment's "haproxy" sidecar pulls the separate
    # "haproxy-router-haproxy32" release component (see MicroShift's
    # assets/components/openshift-router/deployment.yaml). Our build only
    # produces one arm64 router image (which already bundles the haproxy32
    # binary), so register it under both component names to avoid falling
    # back to the amd64-only image from the base OKD release.
    haproxy_router_haproxy32_image="haproxy-router-haproxy32=${images_sha[haproxy-router]}"
  fi

  # shellcheck disable=SC2086
  oc adm release new --from-release "quay.io/okd/scos-release:${OKD_VERSION}" \
      --keep-manifest-list \
      "cli=${images_sha[cli]}" \
      "cli-artifacts=${images_sha[cli-artifacts]}" \
      ${haproxy_router_image} \
      ${haproxy_router_haproxy32_image} \
      "kube-proxy=${images_sha[kube-proxy]}" \
      "coredns=${images_sha[coredns]}" \
      "csi-snapshot-controller=${images_sha[csi-snapshot-controller]}" \
      "kube-rbac-proxy=${images_sha[kube-rbac-proxy]}" \
      "pod=${images_sha[pod]}" \
      "service-ca-operator=${images_sha[service-ca-operator]}" \
      "operator-lifecycle-manager=${images_sha[operator-lifecycle-manager]}" \
      "operator-registry=${images_sha[operator-registry]}" \
      "multus-cni-microshift=${images_sha[multus-cni-microshift]}" \
      "containernetworking-plugins-microshift=${images_sha[containernetworking-plugins-microshift]}" \
      --to-image "${OKD_RELEASE_IMAGE}"

      # "ovn-kubernetes-base=${images_sha[ovn-kubernetes-base]}" \
      # "ovn-kubernetes-microshift=${images_sha[ovn-kubernetes-microshift]}" \
}

# Build OKD images locally and populate images_sha array
build_okd_images() {
  echo "Building OKD images locally..."
  create_images

  for key in "${!images[@]}" ; do
    # Skip haproxy-router for non-ARM64 architectures (see TODO at line 99)
    # haproxy28 package implementation for amd64 is not yet available
    if [ "${TARGET_ARCH}" != "arm64" ] && [ "${key}" = "haproxy-router" ] ; then
      continue
    fi
    images_sha["${key}"]="${images[$key]}"
  done

  echo "Build completed successfully"
}

# Push images and manifests to registry, then create OKD release
push_okd_images() {
  echo "Pushing images to registry: ${TARGET_REGISTRY}"
  push_image_manifests
  create_new_okd_release
  echo "Push completed successfully"
  echo "OKD release image published to: ${OKD_RELEASE_IMAGE}"
}

# Retag staging images to production names
retag_staging_to_production() {
  local staging_image
  local production_image

  echo "Re-tagging staging images to production names..."

  for key in "${!images[@]}" ; do
    # Skip haproxy-router for non-ARM64 architectures (see TODO at line 99)
    # haproxy28 package implementation for amd64 is not yet available
    if [ "${TARGET_ARCH}" != "arm64" ] && [ "${key}" = "haproxy-router" ] ; then
      continue
    fi

    production_image="${images[$key]}"
    staging_image="${production_image/${PRODUCTION_REGISTRY}/${STAGING_REGISTRY}}"

    if ! podman image exists "${staging_image}" ; then
      echo "ERROR: Local staging image ${staging_image} not found."
      echo "Run staging build first: $0 staging ${OKD_VERSION} ${OCP_BRANCH} ${TARGET_ARCH}"
      exit 1
    fi

    echo "Re-tagging ${staging_image} to ${production_image}"
    podman tag "${staging_image}" "${production_image}"
    images_sha["${key}"]="${production_image}"
  done
}

# Staging mode: build images locally and push to staging registry
push_staging() {
  check_podman_login
  # Promotion needs local staging images, so rebuild even if an earlier run
  # left a complete staging release in the registry.
  build_okd_images
  push_okd_images
  echo ""
  echo "Images built and pushed to staging registry: ${STAGING_REGISTRY}"
  echo "OKD release image available at: ${OKD_RELEASE_IMAGE}"
  echo "After successful testing, push to production with:"
  echo "  $0 production ${OKD_VERSION} ${OCP_BRANCH} ${TARGET_ARCH}"
}

# Production mode: retag staging images and push to production registry
push_production() {
  check_podman_login
  check_release_image_exists
  retag_staging_to_production
  push_okd_images
  # Do not report success until the production release is complete.
  "${SCRIPTDIR}/release_exists.sh" "${OKD_VERSION}" "${TARGET_ARCH}" "${TARGET_REGISTRY}"
}

# List packages mode: output staging package names for cleanup
list_packages() {
  local packages=()

  # Derive package names from the images array keys
  # This ensures the package list stays in sync with actual builds
  for key in "${!images[@]}"; do
    if [[ "${key}" == "base" ]]; then
      # base image maps to scos-${OKD_VERSION}
      packages+=("okd-staging/scos-${OKD_VERSION}")
    else
      # All other images use their key as the package name
      packages+=("okd-staging/${key}")
    fi
  done

  # Add release images for both architectures
  packages+=(
    "okd-staging/okd-release-arm64"
    "okd-staging/okd-release-amd64"
  )

  # Output one package per line
  printf '%s\n' "${packages[@]}"
}

# List images mode: output the component image references of the release
list_images() {
  # Derive the image references from the images array
  # This ensures the image list stays in sync with actual builds
  for key in "${!images[@]}"; do
    # Skip haproxy-router for non-ARM64 architectures (see TODO at line 99)
    # haproxy28 package implementation for amd64 is not yet available
    if [ "${TARGET_ARCH}" != "arm64" ] && [ "${key}" = "haproxy-router" ] ; then
      continue
    fi

    echo "${images[$key]}"
  done
}

#
# Main
#
if [[ $# -eq 0 ]]; then
  usage
fi

MODE="$1"

# Handle list-packages mode (only needs 2 arguments: mode + version)
if [[ "${MODE}" == "list-packages" ]]; then
  if [[ $# -ne 2 ]]; then
    echo "ERROR: 'list-packages' requires 2 arguments: mode and okd-version"
    usage
  fi
  OKD_VERSION="$2"
  TARGET_REGISTRY="${STAGING_REGISTRY}"
  TARGET_ARCH="arm64"
fi

# Handle list-images mode (mode + version + optional architecture and registry)
if [[ "${MODE}" == "list-images" ]]; then
  if [[ $# -lt 2 || $# -gt 4 ]]; then
    echo "ERROR: 'list-images' requires 2 to 4 arguments: mode, okd-version, [target-arch] and [registry]"
    usage
  fi
  OKD_VERSION="$2"
  TARGET_ARCH="${3:-arm64}"
  TARGET_REGISTRY="${4:-${PRODUCTION_REGISTRY}}"
  OKD_RELEASE_IMAGE="${TARGET_REGISTRY}/okd-release-${TARGET_ARCH}:${OKD_VERSION}"
fi

# Staging/production modes require exactly 4 arguments
if [[ "${MODE}" != "list-packages" && "${MODE}" != "list-images" ]]; then
  if [[ $# -ne 4 ]]; then
    usage
  fi

  OKD_VERSION="$2"
  OCP_BRANCH="$3"
  TARGET_ARCH="$4"

  # Validate mode
  if [[ "${MODE}" != "staging" ]] && [[ "${MODE}" != "production" ]]; then
    echo "ERROR: Invalid mode '${MODE}'. Must be 'staging' or 'production'"
    usage
  fi

  # Determine the alternate architecture
  case "${TARGET_ARCH}" in
    "amd64")
      ALT_ARCH="arm64"
      ;;
    "arm64")
      ALT_ARCH="amd64"
      ;;
    *)
      echo "ERROR: Invalid target architecture: ${TARGET_ARCH}"
      exit 1
      ;;
  esac

  # Set target registry based on mode
  if [[ "${MODE}" == "staging" ]]; then
    TARGET_REGISTRY="${STAGING_REGISTRY}"
  elif [[ "${MODE}" == "production" ]]; then
    TARGET_REGISTRY="${PRODUCTION_REGISTRY}"
  fi

  OKD_RELEASE_IMAGE="${TARGET_REGISTRY}/okd-release-${TARGET_ARCH}:${OKD_VERSION}"
fi

# Populate images array (single source of truth)
images=(
    [base]="${TARGET_REGISTRY}/scos-${OKD_VERSION}:base-stream9-${TARGET_ARCH}"
    [cli]="${TARGET_REGISTRY}/cli:${OKD_VERSION}-${TARGET_ARCH}"
    [cli-artifacts]="${TARGET_REGISTRY}/cli-artifacts:${OKD_VERSION}-${TARGET_ARCH}"
    [haproxy-router-base]="${TARGET_REGISTRY}/haproxy-router-base:${OKD_VERSION}-${TARGET_ARCH}"
    [haproxy-router]="${TARGET_REGISTRY}/haproxy-router:${OKD_VERSION}-${TARGET_ARCH}"
    [kube-proxy]="${TARGET_REGISTRY}/kube-proxy:${OKD_VERSION}-${TARGET_ARCH}"
    [coredns]="${TARGET_REGISTRY}/coredns:${OKD_VERSION}-${TARGET_ARCH}"
    [csi-snapshot-controller]="${TARGET_REGISTRY}/csi-snapshot-controller:${OKD_VERSION}-${TARGET_ARCH}"
    [kube-rbac-proxy]="${TARGET_REGISTRY}/kube-rbac-proxy:${OKD_VERSION}-${TARGET_ARCH}"
    [pod]="${TARGET_REGISTRY}/pod:${OKD_VERSION}-${TARGET_ARCH}"
    [service-ca-operator]="${TARGET_REGISTRY}/service-ca-operator:${OKD_VERSION}-${TARGET_ARCH}"
    [operator-lifecycle-manager]="${TARGET_REGISTRY}/operator-lifecycle-manager:${OKD_VERSION}-${TARGET_ARCH}"
    [operator-registry]="${TARGET_REGISTRY}/operator-registry:${OKD_VERSION}-${TARGET_ARCH}"
    [multus-cni-microshift]="${TARGET_REGISTRY}/multus-cni-microshift:${OKD_VERSION}-${TARGET_ARCH}"
    [containernetworking-plugins-microshift]="${TARGET_REGISTRY}/containernetworking-plugins-microshift:${OKD_VERSION}-${TARGET_ARCH}"
    # [ovn-kubernetes-base]="${TARGET_REGISTRY}/ovn-kubernetes-base:${OKD_VERSION}-${TARGET_ARCH}"
    # [ovn-kubernetes-microshift]="${TARGET_REGISTRY}/ovn-kubernetes-microshift:${OKD_VERSION}-${TARGET_ARCH}"
)

# Execute based on mode
if [[ "${MODE}" == "list-packages" ]]; then
  list_packages
elif [[ "${MODE}" == "list-images" ]]; then
  list_images
elif [[ "${MODE}" == "staging" ]]; then
  check_prereqs
  push_staging
elif [[ "${MODE}" == "production" ]]; then
  check_prereqs
  push_production
fi
