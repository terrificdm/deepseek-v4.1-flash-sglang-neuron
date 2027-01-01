# eksctl ClusterConfig template (rendered by deploy/eks/scripts/01-create-cluster.sh; ${VARS} come from EKS_ENV).
# Control plane + managed add-ons + the CPU managed node group. The trn2 node group is added later from
# deploy/eks/nodegroup/ (it needs the Capacity Block to have free capacity).
apiVersion: eksctl.io/v1alpha5
kind: ClusterConfig
metadata:
  name: ${CLUSTER_NAME}
  region: ${AWS_REGION}
  version: "${K8S_VERSION}"
  tags:
    project: dsv41-eks

# existing VPC: one subnet in the PD AZ and one in a second AZ (EKS needs two AZs for the control plane ENIs)
vpc:
  id: ${VPC_ID}
  subnets:
    ${SUBNET_KIND}:
      ${PD_AZ}: { id: ${PD_SUBNET_ID} }
      ${ALT_AZ}: { id: ${ALT_SUBNET_ID} }
  clusterEndpoints:
    publicAccess: true      # only from ADMIN_CIDR (below)
    privateAccess: true     # nodes reach the API inside the VPC
  publicAccessCIDRs: ["${ADMIN_CIDR}"]

# EKS access entries (API mode, no aws-auth ConfigMap); the identity that runs eksctl becomes cluster admin
accessConfig:
  authenticationMode: API
  bootstrapClusterCreatorAdminPermissions: true

# EKS Pod Identity instead of IRSA: no OIDC provider
iam:
  withOIDC: false

addonsConfig:
  disableDefaultAddons: true   # the four add-ons are listed explicitly below, pinned

addons:
  - name: eks-pod-identity-agent
    version: ${ADDON_POD_IDENTITY_VERSION}
  - name: vpc-cni              # >= 1.18.5 is required for efa-only interfaces
    version: ${ADDON_VPC_CNI_VERSION}
    podIdentityAssociations:
      - namespace: kube-system
        serviceAccountName: aws-node
        roleARN: ${VPC_CNI_ROLE_ARN}
  - name: kube-proxy
    version: ${ADDON_KUBE_PROXY_VERSION}
  - name: coredns              # pinned to the CPU node group, one replica per CPU node
    version: ${ADDON_COREDNS_VERSION}
    configurationValues: |-
      {
        "replicaCount": 2,
        "nodeSelector": {"dsv41.io/pool": "cpu"},
        "topologySpreadConstraints": [
          {"maxSkew": 1, "topologyKey": "kubernetes.io/hostname", "whenUnsatisfiable": "DoNotSchedule",
           "nodeTaintsPolicy": "Honor", "labelSelector": {"matchLabels": {"k8s-app": "kube-dns"}},
           "matchLabelKeys": ["pod-template-hash"]}
        ],
        "podDisruptionBudget": {"enabled": true, "maxUnavailable": 1}
      }

managedNodeGroups:
  - name: ${CPU_NODEGROUP}
    amiFamily: AmazonLinux2023
    instanceType: ${CPU_INSTANCE_TYPE}
    desiredCapacity: ${CPU_NODES}
    minSize: ${CPU_NODES}
    maxSize: ${CPU_NODES_MAX}
    subnets: ["${PD_SUBNET_ID}"]
    privateNetworking: ${PRIVATE_NETWORKING}
    volumeSize: 200          # the balancer runs from the serving image (tens of GB)
    volumeType: gp3
    volumeEncrypted: true
    disableIMDSv1: true
    disablePodIMDS: true       # IMDSv2 hop limit 1: pods cannot read the node role's credentials
    iam:
      instanceRoleARN: ${CPU_NODE_ROLE_ARN}
    labels:
      dsv41.io/pool: cpu
    updateConfig:
      maxUnavailable: 1
    tags:
      project: dsv41-eks

# Control plane logging to CloudWatch Logs is recommended for production (it adds CloudWatch charges); the validation
# run left it off. To turn it on, uncomment:
# cloudWatch:
#   clusterLogging:
#     enableTypes: ["api", "audit", "authenticator"]
#     logRetentionInDays: 30
