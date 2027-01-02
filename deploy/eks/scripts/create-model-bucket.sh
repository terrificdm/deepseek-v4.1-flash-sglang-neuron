#!/bin/bash
# create-model-bucket.sh [create|check] (control host, before Step 7): the S3 bucket of MODEL_S3_URI.
#   create  a bucket that does not exist yet: creates it in AWS_REGION, then S3 Block Public Access (all four
#           settings), versioning, default encryption SSE-S3 with an S3 Bucket Key, and the bucket policy
#           iam/model-bucket-policy.json.tpl (denies every request that does not use TLS); then runs the check.
#           It refuses a bucket that exists: configure your own bucket yourself and run check.
#   check   read-only: Block Public Access all true, versioning Enabled, default encryption (SSE-S3 or SSE-KMS), a
#           Deny statement for aws:SecureTransport=false on the bucket and its objects, no Allow for every principal,
#           policy status not public.
# Ends with MODEL_BUCKET OK <bucket> or MODEL_BUCKET FAIL (<n> checks).
source "$(dirname "$0")/lib.sh"
MODE=${1:-check}
B=$MODEL_BUCKET
case $MODE in
  create)
    ! $AWS s3api head-bucket --bucket "$B" > /dev/null 2>&1 || die "bucket $B exists; this script only sets up a new bucket (run: $0 check)"
    if [ "$AWS_REGION" = us-east-1 ]; then
      $AWS s3api create-bucket --bucket "$B" --region "$AWS_REGION" > /dev/null
    else
      $AWS s3api create-bucket --bucket "$B" --region "$AWS_REGION" --create-bucket-configuration "LocationConstraint=$AWS_REGION" > /dev/null
    fi
    $AWS s3api wait bucket-exists --bucket "$B"
    $AWS s3api put-public-access-block --bucket "$B" --public-access-block-configuration \
      BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
    $AWS s3api put-bucket-versioning --bucket "$B" --versioning-configuration Status=Enabled
    $AWS s3api put-bucket-encryption --bucket "$B" --server-side-encryption-configuration \
      '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"},"BucketKeyEnabled":true}]}'
    $AWS s3api put-bucket-policy --bucket "$B" --policy "$(render "$EKS_DIR/iam/model-bucket-policy.json.tpl")"
    log "created $B" ;;
  check) ;;
  *) die "usage: $0 [create|check]" ;;
esac

bad=0
chk() { if [ "$2" = "$3" ]; then printf '  %-34s %s\n' "$1" "$2"; else printf '  %-34s %s   <-- expected %s\n' "$1" "$2" "$3"; bad=$((bad+1)); fi; }
ARN="arn:${AWS_PARTITION}:s3:::$B"
PAB=$($AWS s3api get-public-access-block --bucket "$B" --output json 2> /dev/null || echo '{}')
chk "block public access (4 settings)" "$(jq -c '.PublicAccessBlockConfiguration // {} | [.BlockPublicAcls, .IgnorePublicAcls, .BlockPublicPolicy, .RestrictPublicBuckets]' <<<"$PAB")" '[true,true,true,true]'
chk "versioning" "$($AWS s3api get-bucket-versioning --bucket "$B" --query Status --output text)" Enabled
ENC=$($AWS s3api get-bucket-encryption --bucket "$B" --query 'ServerSideEncryptionConfiguration.Rules[0].ApplyServerSideEncryptionByDefault.SSEAlgorithm' --output text 2> /dev/null || echo none)
case $ENC in AES256|aws:kms|aws:kms:dsse) chk "default encryption" "$ENC" "$ENC" ;; *) chk "default encryption" "$ENC" "AES256 or aws:kms" ;; esac
POL=$($AWS s3api get-bucket-policy --bucket "$B" --query Policy --output text 2> /dev/null || echo '{}')
PUB='def pub: .Principal | if type == "object" then [.AWS] | flatten | any(. == "*") else . == "*" end;'
chk "policy denies non-TLS requests" "$(jq --arg b "$ARN" "$PUB"' [.Statement[]? | select(.Effect == "Deny"
    and pub
    and ([.Action] | flatten | any(. == "s3:*"))
    and (.Condition.Bool["aws:SecureTransport"] | tostring) == "false"
    and ([.Resource] | flatten | (any(. == $b) and any(. == $b + "/*"))))] | length > 0' <<<"$POL")" true
chk "policy allows no public principal" "$(jq "$PUB"' [.Statement[]? | select(.Effect == "Allow" and pub)] | length' <<<"$POL")" 0
chk "policy status public" "$($AWS s3api get-bucket-policy-status --bucket "$B" --query PolicyStatus.IsPublic --output text 2> /dev/null || echo unknown)" False
[ $bad = 0 ] || die "MODEL_BUCKET FAIL ($bad checks)"
echo "MODEL_BUCKET OK $B"
