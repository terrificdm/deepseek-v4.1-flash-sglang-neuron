#!/bin/bash
# install-tools.sh (control host, Linux x86_64, no root): installs the official release binaries of eksctl, kubectl
# and helm into $BIN_DIR (default ~/.local/bin) and checks each download against the checksum its project publishes.
# Versions are pinned below; change them together with deploy/eks/env.example. Ends with INSTALL_TOOLS OK.
set -euo pipefail
EKSCTL_VERSION=${EKSCTL_VERSION:-v0.234.0}   # https://github.com/eksctl-io/eksctl/releases
KUBECTL_VERSION=${KUBECTL_VERSION:-v1.37.4}  # within one minor version of the cluster (EKS 1.37)
HELM_VERSION=${HELM_VERSION:-v3.22.2}        # https://github.com/helm/helm/releases (Helm 3 line)
BIN_DIR=${BIN_DIR:-$HOME/.local/bin}
[ "$(uname -s)/$(uname -m)" = Linux/x86_64 ] || { echo "this script is for Linux x86_64" >&2; exit 1; }
mkdir -p "$BIN_DIR"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
cd "$T"

# eksctl: tarball + eksctl_checksums.txt from the same GitHub release
curl -fsSLO "https://github.com/eksctl-io/eksctl/releases/download/${EKSCTL_VERSION}/eksctl_Linux_amd64.tar.gz"
curl -fsSLO "https://github.com/eksctl-io/eksctl/releases/download/${EKSCTL_VERSION}/eksctl_checksums.txt"
grep ' eksctl_Linux_amd64.tar.gz$' eksctl_checksums.txt | sha256sum -c -
tar -xzf eksctl_Linux_amd64.tar.gz eksctl
install -m 0755 eksctl "$BIN_DIR/eksctl"

# kubectl: binary + .sha256 from dl.k8s.io
curl -fsSLO "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/amd64/kubectl"
curl -fsSLO "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/amd64/kubectl.sha256"
echo "$(cat kubectl.sha256)  kubectl" | sha256sum -c -
install -m 0755 kubectl "$BIN_DIR/kubectl"

# helm: tarball + .sha256sum from get.helm.sh
curl -fsSLO "https://get.helm.sh/helm-${HELM_VERSION}-linux-amd64.tar.gz"
curl -fsSLO "https://get.helm.sh/helm-${HELM_VERSION}-linux-amd64.tar.gz.sha256sum"
sha256sum -c "helm-${HELM_VERSION}-linux-amd64.tar.gz.sha256sum"
tar -xzf "helm-${HELM_VERSION}-linux-amd64.tar.gz" linux-amd64/helm
install -m 0755 linux-amd64/helm "$BIN_DIR/helm"

"$BIN_DIR/eksctl" version
"$BIN_DIR/kubectl" version --client
"$BIN_DIR/helm" version --short
echo INSTALL_TOOLS OK
