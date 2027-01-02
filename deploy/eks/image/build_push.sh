#!/bin/bash
# build_push.sh build|check|repo|push|scan|all: build the serving image from this repository's checkout and push it
# to a private Amazon ECR repository. Run the docker steps as a user that can use docker, on a Linux x86_64 host with
# about 80 GB free under docker's root and outbound access to GitHub, PyPI and download.pytorch.org (a trn2 node
# works; the build needs no Neuron device).
#   build  makes the build context (git archive of HEAD + this directory's Dockerfile and setup_image.sh) and runs
#          docker build; the local image is $LOCAL_IMAGE. Prints BUILD_OK <local image> <image id>.
#   check  on a trn2 host: runs the finished image with one Neuron device (/dev/neuron0) and imports torch_neuronx
#          in the serving venv (setup_image.sh check; the build itself has no device). Prints IMAGE_CHECK_OK.
#   repo   (AWS CLI only) creates the ECR repository if it does not exist: private, immutable tags, scan on push, KMS
#          encryption with the AWS managed key. An existing repository must have these controls and no repository
#          policy statement that allows everyone, another account, or an AWS service without an aws:SourceAccount or
#          aws:SourceArn condition; otherwise it stops with REPO REFUSED and changes nothing (fix the repository or
#          use another ECR_REPOSITORY).
#   push   runs the same repository check first, then logs docker in to the registry (skipped with SKIP_LOGIN=1),
#          tags $LOCAL_IMAGE and pushes it. Prints PUSH_OK <repository URI>:<tag> <digest>. Because of the check,
#          the push host needs ecr:DescribeRepositories and ecr:GetRepositoryPolicy on the repository, and
#          sts:GetCallerIdentity unless AWS_ACCOUNT_ID is set, also with SKIP_LOGIN=1.
#   scan   (AWS CLI only) waits for the scan on push of the pushed image and prints its finding counts. docker
#          pushes an OCI image index (the image and buildx's provenance attestation); ECR scans the image manifest
#          in it, so the scan is looked up by that manifest's digest.
#   all    build, check, repo, push, scan on one host.
# Settings (environment):
#   AWS_REGION       region of the repository (repo, push, scan)
#   AWS_ACCOUNT_ID   account of the repository (default: from aws sts get-caller-identity)
#   ECR_REPOSITORY   repository name (default dsv41-sglang-neuron)
#   IMAGE_TAG        tag (default 6b157ec-layer1-sdk2.34.0-<UTC time>; tags are immutable, so each build gets its
#                    own). Give the same IMAGE_TAG to every step when you run the steps one by one.
#   BASE_IMAGE       the DLC by digest (default: the Dockerfile's, Neuron SDK 2.34.0 torch-neuronx)
#   LOCAL_IMAGE      local name (default dsv41-sglang-neuron:$IMAGE_TAG)
#   SKIP_LOGIN=1     push without docker login (docker is already logged in to the registry, for example with
#                    `aws ecr get-login-password` run on another host and piped to `docker login --password-stdin`).
#                    The repository check still runs: the AWS CLI on this host needs the read rights named under push
# IAM for the AWS steps: ecr:CreateRepository, ecr:DescribeRepositories, ecr:GetRepositoryPolicy,
# ecr:GetAuthorizationToken, the layer and image
# upload actions (ecr:BatchCheckLayerAvailability, ecr:InitiateLayerUpload, ecr:UploadLayerPart,
# ecr:CompleteLayerUpload, ecr:PutImage), ecr:BatchGetImage, ecr:DescribeImages and ecr:DescribeImageScanFindings on
# the repository.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../../.." && pwd)
MODE=${1:?usage: build_push.sh build|check|repo|push|scan|all}
ECR_REPOSITORY=${ECR_REPOSITORY:-dsv41-sglang-neuron}
IMAGE_TAG=${IMAGE_TAG:-6b157ec-layer1-sdk2.34.0-$(date -u +%Y%m%dT%H%MZ)}
LOCAL_IMAGE=${LOCAL_IMAGE:-dsv41-sglang-neuron:$IMAGE_TAG}
log() { echo "[$(date -u +%FT%TZ)] $*"; }
die() { echo "ERROR: $*" >&2; exit 1; }
registry() {
  : "${AWS_REGION:?set AWS_REGION}"
  AWS_ACCOUNT_ID=${AWS_ACCOUNT_ID:-$(aws sts get-caller-identity --query Account --output text)}
  echo "$AWS_ACCOUNT_ID.dkr.ecr.$AWS_REGION.amazonaws.com"
}

build() {
  git -C "$REPO" rev-parse --git-dir > /dev/null 2>&1 || die "$REPO is not a git checkout"
  local commit
  commit=$(git -C "$REPO" rev-parse HEAD)
  ctx=$(mktemp -d)
  trap 'rm -rf "$ctx"' EXIT
  mkdir -p "$ctx/tutorial"
  # committed files only, so local edits of the tutorial's scripts never reach the image
  git -C "$REPO" archive --format=tar HEAD config scripts patches requirements data LICENSE NOTICE PROVENANCE.md \
    CHANGELOG.md README.md README.zh-CN.md | tar -x -C "$ctx/tutorial"
  cp "$HERE/Dockerfile" "$HERE/setup_image.sh" "$ctx/"
  local args=(--build-arg "TUTORIAL_COMMIT=$commit")
  [ -z "${BASE_IMAGE:-}" ] || args+=(--build-arg "BASE_IMAGE=$BASE_IMAGE")
  log "docker build $LOCAL_IMAGE (tutorial commit $commit)"
  docker build --progress=plain "${args[@]}" -t "$LOCAL_IMAGE" "$ctx"
  rm -rf "$ctx"
  echo "BUILD_OK $LOCAL_IMAGE $(docker image inspect --format '{{.Id}}' "$LOCAL_IMAGE")"
}

check() {
  [ -e /dev/neuron0 ] || die "no /dev/neuron0 on this host: run check on a trn2 host"
  docker run --rm --device /dev/neuron0 "$LOCAL_IMAGE" bash /opt/dsv41-image/setup_image.sh check
}

repo_guard() {  # the repository exists, in this account, with the controls repo creates and no public or cross-account policy
  local r pol err acct problems
  acct=${AWS_ACCOUNT_ID:-$(aws sts get-caller-identity --query Account --output text)} \
    || die "cannot read the account ID: set AWS_ACCOUNT_ID or allow sts:GetCallerIdentity"
  err=$(mktemp)
  if ! r=$(aws ecr describe-repositories --region "$AWS_REGION" --repository-names "$ECR_REPOSITORY" --query 'repositories[0]' --output json 2> "$err"); then
    if grep -q RepositoryNotFoundException "$err"; then rm -f "$err"; die "no ECR repository $ECR_REPOSITORY in $AWS_REGION: run build_push.sh repo first"; fi
    cat "$err" >&2; rm -f "$err"
    die "cannot describe the ECR repository $ECR_REPOSITORY (the repository check needs ecr:DescribeRepositories and ecr:GetRepositoryPolicy)"
  fi
  if pol=$(aws ecr get-repository-policy --region "$AWS_REGION" --repository-name "$ECR_REPOSITORY" --query policyText --output text 2> "$err"); then :
  elif grep -q RepositoryPolicyNotFoundException "$err"; then pol='{"Statement": []}'
  else cat "$err" >&2; rm -f "$err"; die "cannot read the repository policy of $ECR_REPOSITORY"; fi
  rm -f "$err"
  problems=$(jq -nr --argjson r "$r" --argjson p "$pol" --arg a "$acct" '
    ($r | if .registryId != $a then "registry \(.registryId), expected this account" else empty end),
    ($r | if .imageTagMutability != "IMMUTABLE" then "tag mutability \(.imageTagMutability), expected IMMUTABLE" else empty end),
    ($r | if .imageScanningConfiguration.scanOnPush != true then "scan on push off" else empty end),
    ($r | if (.encryptionConfiguration.encryptionType // "") | startswith("KMS") | not
          then "encryption \(.encryptionConfiguration.encryptionType // "none"), expected KMS" else empty end),
    ($p.Statement | if type == "array" then .[] else . end | select(.Effect == "Allow") |
      if has("NotPrincipal") then "a policy statement allows NotPrincipal (everyone but the listed ones)"
      elif .Principal == "*" then "a policy statement allows Principal *"
      else ((.Principal.AWS // []) | if type == "array" then .[] else . end
            | select(. == "*" or (test("^[0-9]{12}$") and . != $a) or (startswith("arn:") and (split(":")[4] != $a)))
            | "a policy statement allows \(if . == "*" then "AWS *" else "another account" end)"),
           (if (.Principal.Service // null) != null
               and ([(.Condition // {})[] | keys[] | ascii_downcase] | any(. == "aws:sourceaccount" or . == "aws:sourcearn") | not)
            then "a policy statement allows an AWS service without an aws:SourceAccount or aws:SourceArn condition"
            else empty end)
      end)') || die "cannot read the settings of $ECR_REPOSITORY"
  if [ -n "$problems" ]; then
    sed "s/^/  REFUSED: ECR repository $ECR_REPOSITORY: /" <<<"$problems"
    die "REPO REFUSED: nothing was changed or pushed (fix the repository or use another ECR_REPOSITORY)"
  fi
}

repo() {
  : "${AWS_REGION:?set AWS_REGION}"
  local err
  err=$(mktemp)
  if aws ecr describe-repositories --region "$AWS_REGION" --repository-names "$ECR_REPOSITORY" > /dev/null 2> "$err"; then
    rm -f "$err"
    repo_guard
    echo "REPO_OK $ECR_REPOSITORY exists (immutable tags, scan on push, KMS, no public or cross-account policy)"
  elif ! grep -q RepositoryNotFoundException "$err"; then   # access denied, throttling: not "does not exist"
    cat "$err" >&2; rm -f "$err"; die "cannot describe the ECR repository $ECR_REPOSITORY: nothing was created"
  else
    rm -f "$err"
    log "creating the ECR repository $ECR_REPOSITORY"
    aws ecr create-repository --region "$AWS_REGION" --repository-name "$ECR_REPOSITORY" \
      --image-tag-mutability IMMUTABLE --image-scanning-configuration scanOnPush=true \
      --encryption-configuration encryptionType=KMS > /dev/null
    repo_guard
    echo "REPO_OK $ECR_REPOSITORY created"
  fi
}

push() {
  local reg uri out digest
  : "${AWS_REGION:?set AWS_REGION}"
  repo_guard
  reg=$(registry); uri=$reg/$ECR_REPOSITORY
  docker image inspect "$LOCAL_IMAGE" > /dev/null || die "no local image $LOCAL_IMAGE: run build first"
  if [ "${SKIP_LOGIN:-0}" != 1 ]; then
    aws ecr get-login-password --region "$AWS_REGION" | docker login --username AWS --password-stdin "$reg"
  fi
  docker tag "$LOCAL_IMAGE" "$uri:$IMAGE_TAG"
  log "docker push $uri:$IMAGE_TAG"
  out=$(docker push "$uri:$IMAGE_TAG" | tee /dev/stderr)
  digest=$(echo "$out" | grep -o "$IMAGE_TAG: digest: sha256:[0-9a-f]*" | grep -o 'sha256:[0-9a-f]*')
  [ -n "$digest" ] || die "no digest in the docker push output"
  echo "PUSH_OK $uri:$IMAGE_TAG $digest"
  echo "pull by digest: $uri@$digest"
}

scan() {
  : "${AWS_REGION:?set AWS_REGION}"
  local man digest
  man=$(aws ecr batch-get-image --region "$AWS_REGION" --repository-name "$ECR_REPOSITORY" \
    --image-ids imageTag="$IMAGE_TAG" --query 'images[0].imageManifest' --output text)
  # an index: the linux/amd64 image manifest in it; a single manifest: the tag's own digest
  digest=$(echo "$man" | python3 -c '
import json, sys
m = json.load(sys.stdin)
for d in m.get("manifests", []):
    p = d.get("platform", {})
    if p.get("os") == "linux" and p.get("architecture") == "amd64":
        print(d["digest"]); break')
  [ -n "$digest" ] || digest=$(aws ecr describe-images --region "$AWS_REGION" --repository-name "$ECR_REPOSITORY" \
    --image-ids imageTag="$IMAGE_TAG" --query 'imageDetails[0].imageDigest' --output text)
  log "waiting for the scan on push of $digest"
  # the scan appears a little after the push; the waiter fails at once while it does not exist yet
  for _ in $(seq 60); do
    aws ecr describe-image-scan-findings --region "$AWS_REGION" --repository-name "$ECR_REPOSITORY" \
      --image-id imageDigest="$digest" > /dev/null 2>&1 && break
    sleep 5
  done
  aws ecr wait image-scan-complete --region "$AWS_REGION" --repository-name "$ECR_REPOSITORY" \
    --image-id imageDigest="$digest" || die "the scan of $digest did not complete"
  aws ecr describe-image-scan-findings --region "$AWS_REGION" --repository-name "$ECR_REPOSITORY" \
    --image-id imageDigest="$digest" --query 'imageScanFindings.findingSeverityCounts' --output json
  echo "SCAN_OK $ECR_REPOSITORY $digest"
}

case $MODE in
  build) build ;;
  check) check ;;
  repo) repo ;;
  push) push ;;
  scan) scan ;;
  all) build; check; repo; push; scan ;;
  *) die "usage: build_push.sh build|check|repo|push|scan|all" ;;
esac
