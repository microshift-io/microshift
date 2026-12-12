## MicroShift Web Console (`microshift-console`)

MicroShift Upstream can optionally ship the OpenShift/OKD Web Console (`openshift/console`) as the `microshift-console` RPM, protected by an HAProxy Basic Auth sidecar (reusing MicroShift's `haproxy-router-haproxy32` image) over `service-ca` TLS and a `reencrypt` OpenShift Route.

### Architecture & Security

- **Pod `openshift-console/console`** runs under `restricted` Pod Security Admission and `restricted-v2` SCC (`runAsNonRoot: true`, `allowPrivilegeEscalation: false`, `readOnlyRootFilesystem: true`):
  - `init-auth` (`initContainer`): on first boot, creates `Secret/console-auth` in `openshift-console` with a cryptographically random 24-character password for user `admin` (if the secret does not already exist) and renders HAProxy's userlist into an in-memory `emptyDir`.
  - `console`: `openshift/console` `bridge` bound loopback-only (`127.0.0.1:9000`, unreachable outside the pod), `--branding=okd`, `--custom-product-name=MicroShift`, `--user-settings-location=localstorage`.
  - `auth-proxy`: HAProxy terminating `service-ca` TLS on `:8443`, enforcing HTTP Basic Auth against `Secret/console-auth`, and gating `/healthz` on `bridge` health.
- **Healthcheck**: `microshift healthcheck` automatically waits for `openshift-console/console` when `microshift-console` is installed and skips it when absent.

---

### Build a Bootc Image with Web Console

```bash
make rpm
make image WITH_CONSOLE=1
```

To build from a custom `openshift/microshift` fork/branch:

```bash
make rpm USHIFT_GIT_URL="https://github.com/<user>/microshift.git" USHIFT_GITREF="feat/optional-console"
make image WITH_CONSOLE=1
```

> **Note (`aarch64`):** Until [OKD-215](https://issues.redhat.com/browse/OKD-215) adds a native `arm64` `console` image to OKD, `src/image/prebuild.sh --replace-console` detects that the OKD `console` image is `amd64`-only, swaps `haproxy-router-haproxy32` to the OKD `arm64` image, and preserves the existing `arm64` `console` reference. On `x86_64`, both images are replaced with public OKD `scos-content` images.
>
> Because that retained `console` image lives in the OCP payload, an `arm64` node needs
> registry credentials to pull it. Provide the pull secret before starting MicroShift:
>
> ```bash
> # bootc container
> sudo podman cp ~/.pull-secret.json microshift-okd:/etc/crio/openshift-pull-secret
> sudo podman exec microshift-okd chmod 0600 /etc/crio/openshift-pull-secret
> sudo podman exec microshift-okd systemctl restart crio microshift
>
> # RPM install on the host
> sudo install -m 0600 ~/.pull-secret.json /etc/crio/openshift-pull-secret
> sudo systemctl restart crio microshift
> ```
>
> The alternative is to build offline: `EMBED_CONTAINER_IMAGES=1 make image WITH_CONSOLE=1`
> copies the payload images into the bootc image, so the node never pulls them at runtime.

---

### Run & Access

#### Bootc Container (`quickstart.sh`)

```bash
sudo IMAGE=localhost/microshift-okd TAG=latest ./src/quickstart.sh
```

`quickstart.sh` detects `WITH_CONSOLE=1`, forwards `8443 -> 443` and `8080 -> 80` (override with `CONSOLE_HTTPS_PORT=443`), configures `dns.baseDomain: 127.0.0.1.nip.io`, and prints the console URL and password retrieval command:

- **URL:** `https://console-openshift-console.apps.127.0.0.1.nip.io:8443/`
- **Username:** `admin`
- **Password:**
  ```bash
  sudo podman exec -it microshift-okd \
    kubectl -n openshift-console get secret console-auth \
    -o jsonpath='{.data.password}' | base64 -d; echo
  ```

#### Host RPM Install (`quickrpm.sh`)

```bash
sudo WITH_CONSOLE=1 ./src/quickrpm.sh
```

`postinstall.sh` automatically opens `firewalld` ports `80/tcp` and `443/tcp` when `microshift-console` is installed.

#### Rotating / Changing the Console Password

```bash
kubectl -n openshift-console patch secret console-auth \
  -p '{"stringData":{"password":"<new-strong-password>"}}'
kubectl -n openshift-console rollout restart deployment/console
```

---

### Automated Smoke Test

With a `WITH_CONSOLE=1` bootc container running (`microshift-okd`):

```bash
# The quickstart workflow creates the container as root.
sudo ./src/console_smoke_test.sh
```

> On macOS the Podman machine is rootful for the invoking user, so `sudo` is usually not
> required there; keep it when the container was created with `sudo podman` (Linux/RPM flow).

Verifies RPM installation, `microshift healthcheck`, `restricted-v2` SCC, `service-ca` TLS secret, `reencrypt` Route, HTTP→HTTPS redirect, Basic Auth enforcement (`401`/`200`), and credential persistence across pod restarts.
