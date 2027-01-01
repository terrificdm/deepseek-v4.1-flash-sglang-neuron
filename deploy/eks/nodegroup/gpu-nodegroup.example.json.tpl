{
  "_comment": "UNTESTED EXAMPLE (documentation only; not created in the validation). A GPU managed node group next to the CPU and trn2 groups in the same cluster: EKS AL2023 NVIDIA AMI, its own label and taint so only GPU pods land there. Install the NVIDIA DRA driver (or the NVIDIA device plugin) per https://docs.aws.amazon.com/eks/latest/userguide/device-management-nvidia.html. For EFA on GPU instances use a launch template like nodegroup/launch-template-data.json.tpl (1 ENA + efa-only interfaces). Remove this _comment key before use: aws eks create-nodegroup --cli-input-json file://gpu-nodegroup.json",
  "clusterName": "${CLUSTER_NAME}",
  "nodegroupName": "gpu",
  "capacityType": "ON_DEMAND",
  "amiType": "AL2023_x86_64_NVIDIA",
  "instanceTypes": ["${GPU_INSTANCE_TYPE}"],
  "nodeRole": "${GPU_NODE_ROLE_ARN}",
  "subnets": ["${GPU_SUBNET_ID}"],
  "scalingConfig": { "minSize": 0, "maxSize": 2, "desiredSize": 1 },
  "diskSize": 200,
  "labels": { "dsv41.io/pool": "gpu" },
  "taints": [ { "key": "nvidia.com/gpu", "value": "true", "effect": "NO_SCHEDULE" } ],
  "tags": { "project": "dsv41-eks" }
}
