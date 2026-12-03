## GitHub Workflows

The GitHub Workflows are defined at the `.github/workflows` folder, including
pre-submit tests and software release procedures.

* Pre-submit tests are run automatically before a pull request can be merged
* Software release procedures can be run under the [Actions](https://github.com/microshift-io/microshift/actions)
  tab by the repository maintainers, or scheduled for regular automatic execution

> Note: Contributors can create a fork from the [MicroShift Upstream](https://github.com/microshift-io/microshift)
> repository and run software release workflows in their private repository branches.

The remainder of this document describes the existing workflows and their functionality.

### Pre-submit Workflows

The workflows described in this section are run as a prerequisite for merging a
pull request into the main branch. If any of these procedures exit with errors,
the pull request cannot be merged before all the errors are fixed.

#### Builders

Build a MicroShift Bootc image from the `main` MicroShift source branch and the
latest published OKD version tag. Run this image to verify that all the MicroShift
services are functional.

The following operating systems are tested:
* Fedora for RPM packages and Bootc images on the `x86_64` and `aarch64` architectures
* CentOS 9 and CentOS 10 for RPM packages and Bootc images on the `x86_64` architecture
* Ubuntu for DEB packages on the `x86_64` architecture

The following configurations are tested:
* Multi-node (2-node) clusters for all online Bootc image tests
* Online networking for the Kindnet CNI and isolated networking for the OVN-K
  and Kindnet CNIs, including primary pod traffic and cluster DNS. Isolated tests
  also verify that node egress is blocked.
  The OVN-K with Multus variant verifies same-node traffic over a bridge network
  with host-local IP address management.

#### Installers

Run the [Quick Start](../README.md#quick-start) procedures to verify:
* The latest published RPM packages on the supported operating systems and
  architectures
* The latest published Bootc images on the supported architectures

The [quick clean](./quickclean.sh) script is called in the end to verify the
uninstall procedure.

#### Linters

Run [ShellCheck](https://github.com/koalaman/shellcheck) on all shell scripts and
[hadolint](https://github.com/hadolint/hadolint) on all container files in the repository.

### Software Release Procedures

#### MicroShift

The workflow implements a build process producing MicroShift RPM packages, DEB
packages and Bootc container image artifacts. It is executed manually by the
repository maintainers, or automatically on the first day of each month at 05:00 UTC to publish
regular stable releases.

The scheduled runs are built from the highest stable MicroShift release
published by the upstream repository (the development `ec`/`rc` prereleases are
excluded). The releases are compared by version rather than by their
publication date, so a z-stream update of an older stream does not override a
newer stable stream. The major.minor stream of that release selects the
matching stable OKD version. The workflow fails without publishing anything if
no stable versions are available, for example when the corresponding OKD
stream has no stable release yet. The OKD version is selected from upstream
AMD64 releases, even if its ARM payload has not been built yet.

Manual runs can enable the boolean `stable` input to use the same resolution
and build path as scheduled runs. This overrides the explicit MicroShift ref,
OKD version and artifact selection, and always builds all artifacts. For
example:

```bash
gh workflow run release.yaml --repo microshift-io/microshift \
  --ref <branch> -f stable=true
```

This is a real release run, not a dry run: it can publish release assets and
container images.

Before building MicroShift, the workflow ensures that the OKD release images of
the selected version are available for all of the supported architectures,
building and testing them first when they are missing (see [OKD on Arm](#okd-on-arm)).
The OpenShift component repositories are built from the branch derived from
the MicroShift ref: release tags map to `release-<X.Y>`, and branch names are
used as-is. A commit hash cannot be mapped to a component branch, so it is
usable only when the OKD images of the selected version already exist.

The following parameters determine the MicroShift source code branch and the OKD
container image dependencies used during the build process. Manual runs with
`stable` disabled use the explicitly provided inputs; stable runs resolve the
parameters automatically as described above.
* [MicroShift (OpenShift) branch](https://github.com/openshift/microshift/branches)
* [OKD version tag](https://quay.io/repository/okd/scos-release?tab=tags), the
  same for all architectures

The following actions are supported:
* `packages`: Build MicroShift RPM and DEB packages
* `bootc-image`: Build a MicroShift Bootc container image
* `all`: Build all of the above

> Note: After the Bootc container image is built, a workflow step checks it by
> attempting to run the container image and verifying that all the MicroShift
> services are functional.

If the build job finishes successfully, the artifact download and installation
instructions are available at [Releases](https://github.com/microshift-io/microshift/releases).

> Note: The available container images can be listed at [Packages](https://github.com/microshift-io/microshift/packages)
> and pulled from the `ghcr.io/microshift-io` registry.

#### OKD on ARM

The workflow implements a build process producing a subset of OKD container image
artifacts that are required by MicroShift on the `aarch64` architecture. It runs
every day at 03:00 UTC to make sure ARM artifacts are available for the latest
OKD releases.

The workflow verifies whether the production OKD release images of the selected
version already exist, and reuses them without rebuilding. The missing images
are built and pushed to a staging registry first, tested by building and running
a MicroShift Bootc image with them, and only then promoted to the production
registry. The workflow is also called as a reusable workflow by the MicroShift
release procedure to ensure the OKD images are available before the build.
`ushift-gitref` selects the MicroShift source that is built with the generated
OKD image references and deployed to verify that the combination works. It
defaults to `main` for standalone runs. The OpenShift component repositories
are built from the branch derived from that ref: release tags map to
`release-<X.Y>`, and branch names are used as-is. A commit hash cannot be
mapped to a component branch.

When the workflow runs from a repository other than `microshift-io/microshift`
and the target registry is left at its default, the registry is automatically
redirected to `ghcr.io/<owner>/okd`, keeping the availability check, build and
promotion within the fork. Explicitly provided non-default registries are
preserved. The MicroShift release procedure consumes the ARM payload from the
same effective registry.

> Note: The OKD packages published by a fork are private by default. They must
> be made public (a one-time manual step in the package settings after the
> first push) for the build containers and the runtime to consume them without
> additional credentials.

The router build keeps the upstream test-extension builder stage, using the
OpenShift release Go builder image. Only the router runtime base is replaced
with the locally built `haproxy-router-base` image, so the test extension can
still be copied into the final image.

The CLI artifact build keeps all upstream platform outputs. Each cross-build
clears its Go build cache in the same `RUN` step, before Podman saves the layer,
to reduce disk use on the runner.

> Note: OKD `aarch64` builds are performed using MicroShift-specific build procedure
> until [OKD Build of OpenShift on Arm](https://issues.redhat.com/browse/OKD-215)
> is implemented by the OKD team.

The following parameters determine the MicroShift source code branch and the OKD
container image dependencies used during the build process.
* [MicroShift (OpenShift) branch](https://github.com/openshift/microshift/branches)
* [OKD version tag](https://quay.io/repository/okd/scos-release?tab=tags)

The default target registry for publishing OKD container image artifacts is
`ghcr.io/microshift-io/okd`.

> Note: After the OKD container images are built, a workflow step checks them by
> creating a MicroShift Bootc image with the new artifacts, attempting to run it,
> and verifying that all the MicroShift services work.

If the build job finishes successfully, the available container images can be listed
at [Packages](https://github.com/microshift-io/microshift/packages) and pulled from
the `ghcr.io/microshift-io` registry.

#### COPR Nightly

The workflow builds and publishes MicroShift RPM packages to the
[Fedora COPR](https://copr.fedorainfracloud.org/) `@microshift-io/microshift-nightly`
repository every day at 01:00 UTC. It can also be triggered manually with a custom
COPR repository name.

The build process includes MicroShift RPMs, dependency RPMs and CNI plugin RPMs.
After the RPMs are built, a Bootc image is created from the COPR packages and
tested using the quick-start procedure on both `x86_64` and `aarch64` architectures.

> Note: This workflow uses the reusable `copr-build-and-test` workflow internally.

#### COPR Experimental

The workflow allows contributors to build MicroShift RPM packages from a fork
repository branch and publish them to a specified COPR repository. It is executed
manually by the repository maintainers.

The following parameters are required:
* Fork repository (e.g., `user/microshift`)
* Branch name to build
* COPR repository name (e.g., `@microshift-io/experimental-name`)

> Note: This workflow uses the reusable `copr-build-and-test` workflow internally.

### Scheduled Tests

#### CNCF Conformance

The workflow runs the [CNCF conformance](https://github.com/cncf/k8s-conformance)
test suite using [Sonobuoy](https://sonobuoy.io/) in `certified-conformance` mode
for official Kubernetes conformance certification. It runs every day at 04:00 UTC
and can also be triggered manually.

The tests are executed on a 2-node MicroShift cluster using pre-built Bootc images
from the latest published release. Both `x86_64` and `aarch64` architectures are
tested. Test results are uploaded as workflow artifacts with 30-day retention.

The following parameters can be configured for manual runs:
* MicroShift version to test (default: `latest` published release)
* Container registry to pull Bootc images from (default: `ghcr.io/microshift-io`)
* Sonobuoy test timeout in seconds (default: `8400`)
