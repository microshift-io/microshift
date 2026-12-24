#!/bin/bash
set -euo pipefail

readonly CONTAINER="${CONTAINER:-microshift-okd-1}"
readonly CONSOLE_NS="openshift-console"
readonly CONSOLE_HOST="console.apps.localhost"
readonly CONSOLE_HTTPS_PORT="${CONSOLE_HTTPS_PORT:-8443}"
readonly KUBECONFIG_PATH="/var/lib/microshift/resources/kubeadmin/kubeconfig"

log() {
    echo "INFO: [console-smoke] $*"
}

fail() {
    echo "ERROR: [console-smoke] $*" >&2
    exit 1
}

run_on_node() {
    sudo podman exec -i "${CONTAINER}" "$@"
}

kube() {
    run_on_node kubectl --kubeconfig="${KUBECONFIG_PATH}" --request-timeout=30s "$@"
}

http_code() {
    local -r path=$1
    shift

    curl -ksS --connect-timeout 10 --max-time 30 \
        -o /dev/null -w '%{http_code}' \
        --resolve "${CONSOLE_HOST}:${CONSOLE_HTTPS_PORT}:127.0.0.1" \
        "$@" "https://${CONSOLE_HOST}:${CONSOLE_HTTPS_PORT}${path}"
}

wait_for_http_code() {
    local -r path=$1
    local -r expected=$2
    shift 2

    local code=""
    for _ in $(seq 1 30); do
        code="$(http_code "${path}" "$@" || true)"
        if [ "${code}" = "${expected}" ]; then
            return 0
        fi
        sleep 2
    done
    fail "expected HTTP ${expected} for ${path}, got '${code}'"
}

log "1/4 Verifying microshift-console RPMs"
run_on_node rpm -q microshift-console microshift-console-release-info >/dev/null \
    || fail "microshift-console RPMs are not installed in ${CONTAINER}"

log "2/4 Verifying Deployment, SCC, service-ca TLS, and reencrypt Route"
kube -n "${CONSOLE_NS}" rollout status deployment/console --timeout=180s >/dev/null \
    || fail "deployment/console did not become ready"

pod_name="$(kube -n "${CONSOLE_NS}" get pods -l app.kubernetes.io/name=console \
    -o jsonpath='{.items[0].metadata.name}')"
[ -n "${pod_name}" ] || fail "no console pod found"

scc="$(kube -n "${CONSOLE_NS}" get pod "${pod_name}" \
    -o jsonpath='{.metadata.annotations.openshift\.io/scc}')"
[ "${scc}" = "restricted-v2" ] || fail "expected SCC restricted-v2, got '${scc}'"

tls_crt="$(kube -n "${CONSOLE_NS}" get secret console-tls -o jsonpath='{.data.tls\.crt}')"
tls_key="$(kube -n "${CONSOLE_NS}" get secret console-tls -o jsonpath='{.data.tls\.key}')"
[ -n "${tls_crt}" ] && [ -n "${tls_key}" ] || fail "service-ca Secret/console-tls is missing certificate data"

route_term="$(kube -n "${CONSOLE_NS}" get route console -o jsonpath='{.spec.tls.termination}')"
[ "${route_term}" = "reencrypt" ] || fail "expected Route termination 'reencrypt', got '${route_term}'"

route_host="$(kube -n "${CONSOLE_NS}" get route console -o jsonpath='{.status.ingress[0].host}')"
[ "${route_host}" = "${CONSOLE_HOST}" ] || fail "expected Route host '${CONSOLE_HOST}', got '${route_host}'"
log "Route admitted: https://${route_host}:${CONSOLE_HTTPS_PORT}/ (SCC=${scc}, TLS=${route_term})"

log "3/4 Verifying Basic Auth enforcement (401/401/200) via Route"
username="$(kube -n "${CONSOLE_NS}" get secret console-auth -o jsonpath='{.data.username}' | base64 -d)"
password="$(kube -n "${CONSOLE_NS}" get secret console-auth -o jsonpath='{.data.password}' | base64 -d)"
[ -n "${username}" ] && [ -n "${password}" ] || fail "Secret/console-auth is missing username or password"

wait_for_http_code "/" "401"
wait_for_http_code "/" "401" -u "${username}:wrong-password"
wait_for_http_code "/" "200" -u "${username}:${password}"
wait_for_http_code "/k8s/all-namespaces/core~v1~Pod" "200" -u "${username}:${password}"

log "4/4 Verifying credential persistence across pod restart"
# The old pod is gone once delete returns, so a 200 with the original password
# proves the replacement pod's init-auth reused Secret/console-auth.
kube -n "${CONSOLE_NS}" delete pod "${pod_name}" --wait=true >/dev/null
wait_for_http_code "/" "200" -u "${username}:${password}"

password_after="$(kube -n "${CONSOLE_NS}" get secret console-auth -o jsonpath='{.data.password}' | base64 -d)"
[ "${password_after}" = "${password}" ] || fail "console-auth password changed across pod restart"

log "PASS: all 4 console smoke checks succeeded"
