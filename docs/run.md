# MicroShift Host Deployment

MicroShift can be run on the host or inside a Bootc container.
This document describes how to run MicroShift on the host.

See [MicroShift Bootc Deployment](./run-bootc.md) on how to run MicroShift
inside a Bootc container.

## MicroShift RPM Packages

### Install RPM

The following optional RPM packages are available in the repository. It is
mandatory to install either `microshift-kindnet` or `microshift-networking`
to enable the Kindnet or OVN-K networking support.

| Package               | Description                | Comments |
|-----------------------|----------------------------|----------|
| microshift-kindnet    | Kindnet CNI                | Overrides OVN-K |
| microshift-networking | OVN-K CNI                  | Uninstall Kindnet to enable OVN-K |
| microshift-topolvm    | TopoLVM CSI                | Install to enable storage support |
| microshift-olm        | Operator Lifecycle Manager | See [Operator Hub Catalogs](https://okd.io/docs/operators/) |
| microshift-console    | OKD Web Console            | `x86_64` only. See [MicroShift Web Console](./console.md) |

#### RPMs from Releases or built locally

Run the following commands to install MicroShift RPM packages from a local repository.
This repository should be either [built locally](../docs/build.md#create-rpm-packages)
or downloaded from [Releases](https://github.com/microshift-io/microshift/releases).

```bash
RPM_REPO_DIR=/tmp/microshift-rpms

sudo ./src/rpm/create_repos.sh -create "${RPM_REPO_DIR}"
sudo dnf install -y microshift microshift-kindnet
sudo ./src/rpm/create_repos.sh -delete
```

#### RPMs from the COPR

Run the following commands to install MicroShift nightly RPM packages from the COPR.

```bash
sudo dnf copr enable -y @microshift-io/microshift-nightly
# microshift-io-dependencies must be installed
# before microshift in order to setup dependencies repositories.
sudo dnf install -y microshift-io-dependencies
sudo dnf install -y microshift microshift-kindnet
```

### Start MicroShift Service

Run the following commands to configure the minimum required firewall rules,
disable LVMS, and start the MicroShift service.

```bash
sudo ./src/rpm/postinstall.sh
sudo systemctl start microshift.service
```

Note that `postinstall.sh` also adapts the container configuration for older
CRI-O versions on distributions that ship `containers-common` 6.0+ (CentOS
Stream 10). It copies the signature policy and `registries.d` defaults from
`/usr/share/containers` to `/etc/containers` and generates a single
`/etc/crio/storage.conf` from the split vendor defaults, so that
settings such as `metacopy` and the additional image store are not lost.
A CRI-O systemd drop-in selects this private file through
`CONTAINERS_STORAGE_CONF`; Podman's storage configuration lookup is unchanged.
Generation is skipped when `/etc/containers/storage.conf` already exists.
Existing private configuration and compatibility service drop-ins are preserved.
Previously generated shared files are not migrated or removed automatically.

Verify that all the MicroShift pods are up and running successfully.

```bash
mkdir -p ~/.kube
sudo cat /var/lib/microshift/resources/kubeadmin/kubeconfig > ~/.kube/config

kubectl get pods -A
```

## MicroShift DEB Packages

### Install DEB

Run the following commands to install MicroShift DEB packages from the RPM repository.
This repository should be either [built locally](../docs/build.md#create-deb-packages)
or downloaded from [Releases](https://github.com/microshift-io/microshift/releases).

```bash
DEB_REPO_DIR=/tmp/microshift-rpms/deb
sudo ./src/deb/install.sh "${DEB_REPO_DIR}"
```

The following optional DEB packages are available in the repository.

| Package            | Description                | Comments |
|--------------------|----------------------------|----------|
| microshift-topolvm | TopoLVM CSI                | Install to enable storage support |
| microshift-olm     | Operator Lifecycle Manager | See [Operator Hub Catalogs](https://okd.io/docs/operators/) |
| microshift-console | OKD Web Console            | `x86_64` only. See [MicroShift Web Console](./console.md) |

> Note: All of the optional packages are installed by default.
> To access `microshift-console` remotely on DEB hosts where `ufw` is enabled by `src/deb/install.sh`, allow HTTPS traffic: `sudo ufw allow 443/tcp`.

### Start MicroShift Service

Run the following command to start the MicroShift service. All the necessary system
configuration was performed during the installation step.

```bash
sudo systemctl start microshift.service
```

Verify that all the MicroShift pods are up and running successfully.

```bash
mkdir -p ~/.kube
sudo cat /var/lib/microshift/resources/kubeadmin/kubeconfig > ~/.kube/config

kubectl get pods -A
```

## Cleanup

### RPM

Run the following commands to delete all the MicroShift data and uninstall the
MicroShift RPM packages.

```bash
echo y | sudo microshift-cleanup-data --all
sudo dnf remove -y 'microshift*'
```

### DEB

Run the following commands to delete all the MicroShift data and uninstall the
MicroShift DEB packages.

```bash
echo y | sudo microshift-cleanup-data --all
sudo apt purge -y 'microshift*'
```
