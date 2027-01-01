{
  "clusterName": "${CLUSTER_NAME}",
  "nodegroupName": "${TRN2_NODEGROUP}",
  "capacityType": "CAPACITY_BLOCK",
  "amiType": "AL2023_x86_64_NEURON",
  "releaseVersion": "${TRN2_AMI_RELEASE_VERSION}",
  "nodeRole": "${TRN2_NODE_ROLE_ARN}",
  "subnets": ["${PD_SUBNET_ID}"],
  "launchTemplate": { "id": "${TRN2_LT_ID}", "version": "${TRN2_LT_VERSION}" },
  "scalingConfig": { "minSize": 0, "maxSize": ${TRN2_NODES}, "desiredSize": ${TRN2_DESIRED} },
  "updateConfig": { "maxUnavailable": 1 },
  "nodeRepairConfig": { "enabled": false },
  "labels": { "dsv41.io/pool": "trn2" },
  "taints": [ { "key": "aws.amazon.com/neuron", "value": "true", "effect": "NO_SCHEDULE" } ],
  "tags": { "project": "dsv41-eks" }
}
