## MicroShift Web Console (`microshift-console`)

MicroShift Upstream ships the OKD Web Console (`openshift/console`) as the optional `microshift-console` and `microshift-console-release-info` RPM packages, protected by an HAProxy Basic Auth sidecar (reusing MicroShift's `haproxy-router-haproxy32` image) over `service-ca` TLS and a `reencrypt` OpenShift Route.

### Architecture & Security

- **Pod `openshift-console/console`** runs under `restricted` Pod Security Admission and `restricted-v2` SCC (`runAsNonRoot: true`, `allowPrivilegeEscalation: false`, `readOnlyRootFilesystem: true`):
  - `init-auth` (`initContainer`): on first boot, creates `Secret/console-auth` in `openshift-console` with a cryptographically random 24-character password for user `admin` (if the secret does not already exist) and renders HAProxy's userlist into an in-memory `emptyDir`.
  - `console`: OKD `bridge` bound loopback-only (`127.0.0.1:9000`, unreachable outside the pod), `--branding=okd`, `--custom-product-name=MicroShift`, `--user-settings-location=localstorage`, `--user-auth=disabled`.
  - `auth-proxy`: HAProxy terminating `service-ca` TLS on `:8443`, enforcing HTTP Basic Auth against `Secret/console-auth`, and gating `/healthz` on `bridge` health.
- **Healthcheck**: `microshift-console` installs `/etc/greenboot/check/required.d/50_microshift_console_check.sh`, which runs `microshift healthcheck --custom '{"openshift-console":{"deployments": ["console"]}}'`.

---

### Build RPMs and Bootc Image with Web Console

The console manifests (`src/console/assets/`), greenboot check (`src/console/greenboot/`), and subpackage spec (`src/console/console.spec`) are packaged directly by this repository—no changes to `openshift/microshift` are required.

```bash
make rpm
make image WITH_CONSOLE=1
```

> **Note:** The Web Console is currently supported on `x86_64` only. Support for `aarch64` will be added once [OKD-215](https://issues.redhat.com/browse/OKD-215) provides a native `arm64` OKD `console` image.

---

### Run & Access

#### Bootc Container (`quickstart.sh` or `make run`)

```bash
sudo IMAGE=localhost/microshift-okd TAG=latest ./src/quickstart.sh
```

`quickstart.sh` detects `WITH_CONSOLE=1`, forwards `8443 -> 443` (override with `CONSOLE_HTTPS_PORT`), configures `dns.baseDomain: localhost`, and prints the console URL and password retrieval command:

- **URL:** `https://console.apps.localhost:8443/`
- **Username:** `admin`
- **Password:**
  ```bash
  sudo podman exec -it microshift-okd \
    kubectl -n openshift-console get secret console-auth \
    -o jsonpath='{.data.password}' | base64 -d; echo
  ```

To start a cluster with `make run` and retrieve the console password:

```bash
make run
sudo podman exec -it microshift-okd-1 \
  kubectl -n openshift-console get secret console-auth \
  -o jsonpath='{.data.password}' | base64 -d; echo
```

> **Note:** With `ISOLATED_NETWORK=0` (the default), `make run` creates the primary container as `microshift-okd-1`, configures `localhost` DNS, and automatically exposes the console HTTPS port (`8443 -> 443`) whenever the image was built with `WITH_CONSOLE=1` (override the host port with `CONSOLE_HTTPS_PORT`). When `ISOLATED_NETWORK=1`, the console port is not published on the host and `localhost` DNS is not configured.

#### Host RPM Install (`quickrpm.sh`)

```bash
sudo WITH_CONSOLE=1 ./src/quickrpm.sh
```

`postinstall.sh` automatically opens `firewalld` port `443/tcp` when `microshift-console` is installed.

#### Rotating / Changing the Console Password

Passwords must be 1–128 characters and use only letters, digits, `.`, `_`, `@`, `+`, or `-` (other characters are rejected by `init-auth` to prevent HAProxy config interpolation).

On a host RPM install (or inside the Bootc container):

```bash
kubectl -n openshift-console patch secret console-auth \
  -p '{"stringData":{"password":"<new-strong-password>"}}'
kubectl -n openshift-console rollout restart deployment/console
```

From the host against a Bootc container (replace `microshift-okd` with `microshift-okd-1` when using `make run`):

```bash
sudo podman exec microshift-okd kubectl -n openshift-console patch secret console-auth \
  -p '{"stringData":{"password":"<new-strong-password>"}}'
sudo podman exec microshift-okd kubectl -n openshift-console rollout restart deployment/console
```
