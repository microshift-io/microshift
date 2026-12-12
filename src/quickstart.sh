#!/bin/bash
set -euo pipefail

OWNER=${OWNER:-microshift-io}
REPO=${REPO:-microshift}
IMAGE=${IMAGE:-"ghcr.io/${OWNER}/${REPO}"}
TAG=${TAG:-latest}

CONTAINER_NAME="${CONTAINER_NAME:-microshift-okd}"
LVM_DISK="/var/lib/microshift-okd/lvmdisk.image"
VG_NAME="myvg1"
PODMAN_VMAJOR=4
CONSOLE_HTTPS_PORT="${CONSOLE_HTTPS_PORT:-8443}"
CONSOLE_HTTP_PORT="${CONSOLE_HTTP_PORT:-8080}"
EXPOSE_CONSOLE="${EXPOSE_CONSOLE:-auto}"
# Set by run_bootc_image(): whether the console ports and nip.io DNS were configured.
CONSOLE_EXPOSED="0"

function check_prerequisites() {
    for tool in "$@"; do
        if ! command -v "${tool}" &>/dev/null; then
            echo "ERROR: '${tool}' is not installed."
            echo "Install it with:"
            if command -v dnf &>/dev/null; then
                echo "  sudo dnf install -y ${tool}"
            elif command -v brew &>/dev/null; then
                echo "  brew install ${tool}"
            elif command -v apt-get &>/dev/null; then
                echo "  sudo apt-get install -y ${tool}"
            elif command -v zypper &>/dev/null; then
                echo "  sudo zypper install -y ${tool}"
            else
                echo "  Install '${tool}' using your system package manager"
            fi
            exit 1
        fi
    done
}

function check_podman_version() {
    local podman_version
    podman_version="$(podman --version | awk '/^podman version /{print $3}')"
    local podman_major
    podman_major="$(echo "${podman_version}" | cut -d. -f1)"
    if [ -z "${podman_major}" ] || [ "${podman_major}" -lt "${PODMAN_VMAJOR}" ]; then
        echo "ERROR: podman ${podman_version:-unknown} is too old (minimum required: ${PODMAN_VMAJOR}.0)"
        echo "Please upgrade podman and try again."
        exit 1
    fi
}

function pull_bootc_image() {
    local -r image_ref="$1"

    # Skip pulling the local container images
    if [[ "${image_ref}" == localhost/* ]]; then
        echo "Skipping pull of local container image: ${image_ref}"
        return 0
    fi
    echo "Pulling '${image_ref}'"
    podman pull "${image_ref}"
}

function prepare_lvm_disk() {
    local -r lvm_disk="$1"
    local -r vg_name="$2"

    if [[ "$(uname -s)" == "Darwin" ]]; then
        local lvm_dir
        lvm_dir="$(dirname "${lvm_disk}")"
        # Podman machine is per-user; run as the invoking user, not root
        sudo -u "${SUDO_USER}" podman machine ssh "
            sudo mkdir -p '${lvm_dir}'
            if [ -f '${lvm_disk}' ]; then
                echo 'INFO: LVM disk already exists. Clearing and reusing it.'
                sudo dd if=/dev/zero of='${lvm_disk}' bs=1M count=100 >/dev/null
            else
                sudo truncate --size=1G '${lvm_disk}'
            fi
            if sudo vgs '${vg_name}' &>/dev/null; then
                echo 'INFO: Volume group ${vg_name} already exists, reusing'
            else
                DEVICE=\$(sudo losetup --find --show --nooverlap '${lvm_disk}')
                sudo vgcreate -f -y '${vg_name}' \"\${DEVICE}\"
                echo 'INFO: Created volume group ${vg_name}'
            fi
        " </dev/null
    else
        if [ -f "${lvm_disk}" ]; then
            echo "INFO: '${lvm_disk}' already exists. Clearing and reusing it."
            dd if=/dev/zero of="${lvm_disk}" bs=1M count=100 >/dev/null
            return 0
        fi

        mkdir -p "$(dirname "${lvm_disk}")"
        truncate --size=1G "${lvm_disk}"

        local -r device_name="$(losetup --find --show --nooverlap "${lvm_disk}")"
        vgcreate -f -y "${vg_name}" "${device_name}"
    fi
}

function run_bootc_image() {
    local -r image_ref="$1"

    # Prerequisites for running the MicroShift container:
    # - If the OVN-K CNI driver is used (`WITH_KINDNET=0` non-default image build
    #   option), the `openvswitch` module must be loaded on the host.
    # - If the TopoLVM CSI driver is used (`WITH_TOPOLVM=1` default image build
    #   option), the /dev/dm-* device must be shared with the container.
    echo "Running '${image_ref}'"
    if [[ "$(uname -s)" != "Darwin" ]]; then
        modprobe openvswitch || true
    fi

    # Share the /dev directory with the container to enable TopoLVM CSI driver.
    # Mask the devices that may conflict with the host by sharing them on a
    # temporary file system. Note that a pseudo-TTY is also allocated to
    # prevent the container from using host consoles.
    local vol_opts="--tty --volume /dev:/dev"
    for device in input snd dri; do
        [ -d "/dev/${device}" ] && vol_opts="${vol_opts} --tmpfs /dev/${device}"
    done
    local with_console="0"
    if [ "${EXPOSE_CONSOLE}" = "1" ]; then
        with_console="1"
    elif [ "${EXPOSE_CONSOLE}" = "auto" ]; then
        with_console="$(podman image inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "${image_ref}" 2>/dev/null | sed -n 's/^WITH_CONSOLE=//p' || true)"
        with_console="${with_console:-0}"
    fi

    CONSOLE_EXPOSED="${with_console}"

    local port_opts=""
    if [ "${with_console}" = "1" ]; then
        port_opts="-p ${CONSOLE_HTTPS_PORT}:443 -p ${CONSOLE_HTTP_PORT}:80"
    fi

    # shellcheck disable=SC2086
    podman run --privileged --rm -d \
        --replace \
        ${vol_opts} \
        ${port_opts} \
        --name "${CONTAINER_NAME}" \
        --hostname 127.0.0.1.nip.io \
        "${image_ref}"

    if [ "${with_console}" = "1" ]; then
        # Wait for systemd dbus, set baseDomain to 127.0.0.1.nip.io so Routes resolve on host
        local dbus_ready=false
        for _ in {1..30}; do
            if podman exec "${CONTAINER_NAME}" systemctl is-active -q dbus.service &>/dev/null; then
                dbus_ready=true
                break
            fi
            sleep 1
        done
        if ! ${dbus_ready}; then
            echo "ERROR: The container did not activate the dbus service within 30 seconds"
            echo
            echo "Stopping the container..."
            podman stop "${CONTAINER_NAME}" &>/dev/null || true
            exit 1
        fi
        podman exec "${CONTAINER_NAME}" bash -c '
            mkdir -p /etc/microshift/config.d
            printf "dns:\n  baseDomain: 127.0.0.1.nip.io\n" > /etc/microshift/config.d/02-dns-nip.io.yaml
            systemctl restart microshift
        '
    fi
    echo "Waiting for MicroShift to start"
    local -r kubeconfig="/var/lib/microshift/resources/kubeadmin/kubeconfig"
    local -r max_wait=300
    local waited=0
    while [ "${waited}" -lt "${max_wait}" ] ; do
        if podman exec "${CONTAINER_NAME}" /bin/test -f "${kubeconfig}" &>/dev/null ; then
            break
        fi
        sleep 1
        waited=$((waited + 1))
    done
    if [ "${waited}" -ge "${max_wait}" ]; then
        echo "ERROR: Timed out waiting for MicroShift to start after ${max_wait}s"
        echo
        echo "Stopping the container..."
        podman stop "${CONTAINER_NAME}" &>/dev/null || true
        exit 1
    fi

    # Verify that DNS resolution works inside the container.
    # VPN connections or custom DNS configurations on the host may
    # prevent the container from resolving external hostnames, causing
    # pods to stay in ContainerCreating while image pulls time out.
    if ! podman exec "${CONTAINER_NAME}" getent hosts quay.io &>/dev/null ; then
        echo
        echo "ERROR: DNS resolution for 'quay.io' failed inside the container."
        echo "MicroShift pods will not be able to pull container images."
        echo
        echo "This is commonly caused by VPN connections or custom DNS settings"
        echo "on the host that are not available inside the container."
        echo "Consider disconnecting from VPN or configuring DNS manually."
        echo
        echo "Stopping the container..."
        podman stop "${CONTAINER_NAME}" &>/dev/null || true
        exit 1
    fi
}

# Check if the script is running as root
if [ "$(id -u)" -ne 0 ]; then
    echo "ERROR: This script must be run as root (use sudo)"
    exit 1
fi

# Platform-specific initialization
if [[ "$(uname -s)" == "Darwin" ]]; then
    if [ -z "${SUDO_USER:-}" ]; then
        echo "ERROR: SUDO_USER is not set. Run this script with 'sudo', not as root directly."
        exit 1
    fi

    # Podman machine is per-user; run as the invoking user, not root
    if ! sudo -u "${SUDO_USER}" podman info &>/dev/null </dev/null; then
        echo "ERROR: Cannot connect to podman."
        echo "Set up a podman machine with rootful mode (as ${SUDO_USER}, not root):"
        echo "  podman machine init --memory 4096"
        echo "  podman machine set --rootful"
        echo "  podman machine start"
        exit 1
    fi

    # Podman machine is per-user; run as the invoking user, not root
    local_rootful="$(sudo -u "${SUDO_USER}" podman machine inspect --format '{{.Rootful}}' 2>/dev/null || echo "false")"
    if [[ "${local_rootful}" != "true" ]]; then
        echo "ERROR: Podman machine must be in rootful mode (required for MicroShift)."
        echo "  podman machine stop && podman machine set --rootful && podman machine start"
        exit 1
    fi
fi

check_prerequisites podman
check_podman_version

# For remote images with the 'latest' tag, update the tag to the latest released version
if [[ "${IMAGE}" != localhost/* ]] && [ "${TAG}" == "latest" ]; then
    check_prerequisites curl jq
    curl_args=(-fsSL --max-time 60)
    # If the GITHUB_TOKEN is available use it to authN and avoid anonymous request limits
    [ -n "${GITHUB_TOKEN:-}" ] && curl_args+=(-H "Authorization: token ${GITHUB_TOKEN}")
    response=""
    if ! response="$(curl "${curl_args[@]}" "https://api.github.com/repos/${OWNER}/${REPO}/releases/latest")"; then
        echo "ERROR: Failed to query GitHub API for the latest release"
        echo "${response}"
        exit 1
    fi
    TAG="$(echo "${response}" | jq -r .tag_name)"
    if [ -z "${TAG}" ] || [ "${TAG}" == "null" ] ; then
        echo "ERROR: Could not determine the latest release tag from GitHub"
        echo "${response}"
        exit 1
    fi
fi

# Run the procedures
pull_bootc_image     "${IMAGE}:${TAG}"
prepare_lvm_disk     "${LVM_DISK}" "${VG_NAME}"
run_bootc_image      "${IMAGE}:${TAG}"

# Follow-up instructions
echo
echo "MicroShift is running in a bootc container"
echo "Hostname:  127.0.0.1.nip.io"
echo "Container: ${CONTAINER_NAME}"
echo "LVM disk:  ${LVM_DISK}"
echo "VG name:   ${VG_NAME}"
echo
echo "To access the container, run the following command:"
echo " - sudo podman exec -it ${CONTAINER_NAME} /bin/bash -l"
echo
echo "To verify that MicroShift pods are up and running, run the following command:"
echo " - sudo podman exec -it ${CONTAINER_NAME} kubectl get pods -A"
echo
if [ "${CONSOLE_EXPOSED}" = "1" ]; then
    echo "Web Console (after pods are Ready):"
    if [ "${CONSOLE_HTTPS_PORT}" = "443" ]; then
        echo " - URL:      https://console-openshift-console.apps.127.0.0.1.nip.io/"
    else
        echo " - URL:      https://console-openshift-console.apps.127.0.0.1.nip.io:${CONSOLE_HTTPS_PORT}/"
    fi
    echo " - Username: admin"
    echo " - Password: sudo podman exec -it ${CONTAINER_NAME} kubectl -n openshift-console get secret console-auth -o jsonpath='{.data.password}' | base64 -d; echo"
    echo
fi
echo "To uninstall MicroShift, run the following command:"
echo " - curl -s https://${OWNER}.github.io/${REPO}/quickclean.sh | sudo CONTAINER_NAME=${CONTAINER_NAME} bash"
