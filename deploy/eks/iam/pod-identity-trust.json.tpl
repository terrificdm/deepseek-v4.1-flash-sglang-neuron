{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "EKSPodIdentityOneServiceAccount",
      "Effect": "Allow",
      "Principal": { "Service": "pods.eks.amazonaws.com" },
      "Action": ["sts:AssumeRole", "sts:TagSession"],
      "Condition": {
        "StringEquals": {
          "aws:SourceAccount": "${ACCOUNT_ID}",
          "aws:RequestTag/eks-cluster-arn": "${CLUSTER_ARN}",
          "aws:RequestTag/kubernetes-namespace": "${POD_NAMESPACE}",
          "aws:RequestTag/kubernetes-service-account": "${POD_SERVICE_ACCOUNT}"
        },
        "ArnEquals": { "aws:SourceArn": "${CLUSTER_ARN}" }
      }
    }
  ]
}
