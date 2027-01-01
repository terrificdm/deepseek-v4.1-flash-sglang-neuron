#!/bin/bash
# cluster_checks.sh <evidence dir> [--trn2-count 1]: the cluster and node checks (cluster version and add-ons, node
# groups, the trn2 nodes on the Capacity Block, Neuron and EFA DRA devices, NVMe RAID0, CPU nodes, CoreDNS placement).
# Reads the site values from $EKS_ENV (deploy/eks/scripts/env.example). Needs aws, kubectl and python3.
# Ends with CLUSTER_CHECKS_OK or CLUSTER_CHECKS_FAILED <checks>.
set -euo pipefail
OUT=${1:?evidence dir}; shift
: "${EKS_ENV:?set EKS_ENV to your filled-in copy of deploy/eks/scripts/env.example}"
# shellcheck disable=SC1090
source "$EKS_ENV"
export CLUSTER_NAME TRN2_CAPACITY_RESERVATION_ID PD_AZ K8S_VERSION AWS_REGION AWS_DEFAULT_REGION=$AWS_REGION
export NAMESPACE=${NAMESPACE:-dsv41} TRN2_NODEGROUP=${TRN2_NODEGROUP:-trn2-pd} CPU_NODEGROUP=${CPU_NODEGROUP:-cpu-system}
exec python3 "$(dirname "$0")/cluster_checks.py" --out "$OUT" "$@"
