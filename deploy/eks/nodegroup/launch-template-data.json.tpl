{
  "InstanceType": "${TRN2_INSTANCE_TYPE}",
  "InstanceMarketOptions": { "MarketType": "capacity-block" },
  "CapacityReservationSpecification": {
    "CapacityReservationTarget": { "CapacityReservationId": "${TRN2_CAPACITY_RESERVATION_ID}" }
  },
  "MetadataOptions": { "HttpTokens": "required", "HttpPutResponseHopLimit": 1, "HttpEndpoint": "enabled" },
  "BlockDeviceMappings": [
    { "DeviceName": "/dev/xvda", "Ebs": { "VolumeSize": 100, "VolumeType": "gp3", "Encrypted": true, "DeleteOnTermination": true } }
  ],
  "NetworkInterfaces": ${NETWORK_INTERFACES_JSON},
  "TagSpecifications": [
    { "ResourceType": "instance", "Tags": [ { "Key": "Name", "Value": "${CLUSTER_NAME}-trn2" }, { "Key": "project", "Value": "dsv41-eks" } ] },
    { "ResourceType": "volume", "Tags": [ { "Key": "project", "Value": "dsv41-eks" } ] },
    { "ResourceType": "network-interface", "Tags": [ { "Key": "project", "Value": "dsv41-eks" }, { "Key": "eks-cluster", "Value": "${CLUSTER_NAME}" } ] }
  ],
  ${KEY_NAME_JSON}
  "UserData": "${USER_DATA_B64}"
}
