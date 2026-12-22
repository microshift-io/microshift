#
# Beginning of the header copied from microshift/packaging/rpm/microshift.spec
#
%global shortcommit %(c=%{commit}; echo ${c:0:7})
# Debug info not supported with Go
%global debug_package %{nil}

Name: microshift
Version: %{version}
Release: %{release}%{dist}
Summary: MicroShift service
License: ASL 2.0
URL: https://github.com/openshift/microshift
Source0: https://github.com/openshift/microshift/archive/%{commit}/microshift-%{shortcommit}.tar.gz

ExclusiveArch: x86_64 aarch64

%description
The microshift package provides an OpenShift Kubernetes distribution optimized for small form factor and edge computing.

%prep
%setup -n microshift-%{commit}
#
# End of the header copied from microshift/packaging/rpm/microshift.spec
#

%package console
Summary: Web Console for MicroShift
ExclusiveArch: x86_64 aarch64
Requires: microshift = %{version}

%description console
The microshift-console package provides the OKD Web Console manifests and HAProxy Basic Auth
sidecar to be deployed on MicroShift.

%files console
%dir %{_prefix}/lib/microshift/manifests.d/090-microshift-console
%{_prefix}/lib/microshift/manifests.d/090-microshift-console/*
%{_sysconfdir}/greenboot/check/required.d/50_microshift_console_check.sh

%package console-release-info
Summary: Release information for Web Console for MicroShift
BuildArch: noarch
Requires: microshift-release-info = %{version}

%description console-release-info
The microshift-console-release-info package provides release information files for this
release. These files contain the list of container image references used by the Web Console.

%files console-release-info
%{_datadir}/microshift/release/release-console-{x86_64,aarch64}.json

%install
# console
install -d -m755 %{buildroot}/%{_prefix}/lib/microshift/manifests.d/090-microshift-console
# Copy all the manifests except the arch specific ones
install -p -m644 assets/optional/console/0* %{buildroot}/%{_prefix}/lib/microshift/manifests.d/090-microshift-console
install -p -m644 assets/optional/console/kustomization.yaml %{buildroot}/%{_prefix}/lib/microshift/manifests.d/090-microshift-console

%ifarch x86_64
cat assets/optional/console/kustomization.x86_64.yaml >> %{buildroot}/%{_prefix}/lib/microshift/manifests.d/090-microshift-console/kustomization.yaml
%endif

%ifarch %{arm} aarch64
cat assets/optional/console/kustomization.aarch64.yaml >> %{buildroot}/%{_prefix}/lib/microshift/manifests.d/090-microshift-console/kustomization.yaml
%endif

install -d -m755 %{buildroot}%{_sysconfdir}/greenboot/check/required.d
install -p -m755 packaging/greenboot/microshift-console-check.sh %{buildroot}%{_sysconfdir}/greenboot/check/required.d/50_microshift_console_check.sh

# console-release-info
install -d -m755 %{buildroot}%{_datadir}/microshift/release
install -p -m644 assets/optional/console/release-console-{x86_64,aarch64}.json %{buildroot}%{_datadir}/microshift/release
