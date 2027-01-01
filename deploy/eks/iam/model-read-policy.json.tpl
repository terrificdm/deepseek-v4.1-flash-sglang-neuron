{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "ReadModelObjects",
      "Effect": "Allow",
      "Action": "s3:GetObject",
      "Resource": "arn:${AWS_PARTITION}:s3:::${MODEL_BUCKET}/${MODEL_PREFIX}*"
    },
    {
      "Sid": "ListModelPrefix",
      "Effect": "Allow",
      "Action": "s3:ListBucket",
      "Resource": "arn:${AWS_PARTITION}:s3:::${MODEL_BUCKET}",
      "Condition": { "StringLike": { "s3:prefix": ["${MODEL_PREFIX}*"] } }
    }
  ]
}
