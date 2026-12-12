#!/bin/bash
set -euo pipefail

CONTAINER_NAME="${CONTAINER_NAME:-microshift-okd}"
CONSOLE_HTTPS_PORT="${CONSOLE_HTTPS_PORT:-8443}"
CONSOLE_HTTP_PORT="${CONSOLE_HTTP_PORT:-8080}"
KUBECONFIG_PATH="/var/lib/microshift/resources/kubeadmin/kubeconfig"
CONSOLE_NS="openshift-console"

log() {
    echo "[console-smoke] $*"
}

fail() {
    echo "[console-smoke] FAIL: $*" >&2
    exit 1
}

kube() {
    podman exec "${CONTAINER_NAME}" kubectl --kubeconfig "${KUBECONFIG_PATH}" "$@"
}

log "1/7 Checking installed console RPMs in container '${CONTAINER_NAME}'"
podman exec "${CONTAINER_NAME}" rpm -q microshift-console microshift-console-release-info

log "2/7 Running microshift healthcheck and confirming 090-microshift-console is checked"
hc_out="$(podman exec "${CONTAINER_NAME}" microshift healthcheck -v=2 2>&1)"
echo "${hc_out}" | grep -q "090-microshift-console" || fail "healthcheck did not check 090-microshift-console"
echo "${hc_out}" | grep -q "MicroShift is ready" || fail "microshift healthcheck did not report ready"

log "3/7 Verifying console Deployment, restricted-v2 SCC, and service-ca TLS Secret"
ready_replicas="$(kube -n "${CONSOLE_NS}" get deployment console -o jsonpath='{.status.readyReplicas}')"
[ "${ready_replicas}" = "1" ] || fail "expected 1 ready replica, got '${ready_replicas}'"

scc="$(kube -n "${CONSOLE_NS}" get pod -l app.kubernetes.io/name=console -o jsonpath='{.items[0].metadata.annotations.openshift\.io/scc}')"
[ "${scc}" = "restricted-v2" ] || fail "expected SCC restricted-v2, got '${scc}'"

tls_type="$(kube -n "${CONSOLE_NS}" get secret console-tls -o jsonpath='{.type}')"
[ "${tls_type}" = "kubernetes.io/tls" ] || fail "expected console-tls type kubernetes.io/tls, got '${tls_type}'"

log "4/7 Verifying Route admission and reencrypt TLS termination"
route_host="$(kube -n "${CONSOLE_NS}" get route console -o jsonpath='{.spec.host}')"
route_tls="$(kube -n "${CONSOLE_NS}" get route console -o jsonpath='{.spec.tls.termination}')"
[ -n "${route_host}" ] || fail "console route host is empty"
[ "${route_tls}" = "reencrypt" ] || fail "expected route termination reencrypt, got '${route_tls}'"
log "Route host: ${route_host}"

log "5/7 Verifying per-cluster generated password and HTTP -> HTTPS redirect"
pw_before="$(kube -n "${CONSOLE_NS}" get secret console-auth -o jsonpath='{.data.password}' | base64 -d)"
[ "${#pw_before}" -ge 20 ] || fail "generated password too short (${#pw_before} chars)"

redirect_code="$(curl -sS -o /dev/null -w '%{http_code}' \
    --resolve "${route_host}:${CONSOLE_HTTP_PORT}:127.0.0.1" \
    "http://${route_host}:${CONSOLE_HTTP_PORT}/")"
[ "${redirect_code}" = "302" ] || fail "expected HTTP 302 redirect, got ${redirect_code}"

log "6/7 Verifying Basic Auth enforcement (401 unauth/wrong, 200 valid on / and K8s API proxy)"
check_status() {
    local -r expected=$1
    local -r path=$2
    local -r creds=${3:-}
    local -a curl_args=(-ksS -o /dev/null -w '%{http_code}' --resolve "${route_host}:${CONSOLE_HTTPS_PORT}:127.0.0.1")
    if [ -n "${creds}" ]; then
        curl_args+=(-u "${creds}")
    fi
    local got
    got="$(curl "${curl_args[@]}" "https://${route_host}:${CONSOLE_HTTPS_PORT}${path}")"
    [ "${got}" = "${expected}" ] || fail "GET ${path} expected HTTP ${expected}, got ${got}"
}

check_status 401 "/"
check_status 401 "/api/kubernetes/api/v1/nodes"
check_status 401 "/" "admin:wrong-password"
check_status 200 "/" "admin:${pw_before}"
check_status 200 "/api/kubernetes/api/v1/nodes" "admin:${pw_before}"

log "7/7 Verifying credential persistence across pod restart"
old_pod="$(kube -n "${CONSOLE_NS}" get pods -l app.kubernetes.io/name=console \
    -o jsonpath='{.items[0].metadata.name}')"
[ -n "${old_pod}" ] || fail "could not determine the current console pod name"

kube -n "${CONSOLE_NS}" delete pod "${old_pod}" --wait=true >/dev/null

# Deleting a pod does not change the Deployment generation, so `rollout status`
# may return while the old replica counters are still valid. Wait for a Ready
# pod whose name differs from the one that was deleted.
new_pod=""
for _ in $(seq 1 60); do
    # A failed kubectl call is retried; an empty or single-pod list must not
    # abort the loop (grep would exit 1 under `set -e`).
    if ! pod_names="$(kube -n "${CONSOLE_NS}" get pods -l app.kubernetes.io/name=console \
            -o jsonpath='{.items[*].metadata.name}')"; then
        sleep 2
        continue
    fi
    read -r -a pod_list <<< "${pod_names}"
    new_pod=""
    for pod in "${pod_list[@]}"; do
        if [ "${pod}" != "${old_pod}" ]; then
            new_pod="${pod}"
            break
        fi
    done
    if [ -n "${new_pod}" ] && \
       kube -n "${CONSOLE_NS}" wait --for=condition=Ready "pod/${new_pod}" --timeout=120s >/dev/null 2>&1; then
        break
    fi
    sleep 2
done
[ -n "${new_pod}" ] || fail "the console pod was not replaced after the restart"

pw_after="$(kube -n "${CONSOLE_NS}" get secret console-auth -o jsonpath='{.data.password}' | base64 -d)"
[ "${pw_before}" = "${pw_after}" ] || fail "console-auth password changed after pod restart"
check_status 200 "/" "admin:${pw_after}"

log "PASS: all 7 console smoke checks succeeded!"
