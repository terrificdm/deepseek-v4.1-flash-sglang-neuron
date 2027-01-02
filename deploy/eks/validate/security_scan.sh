#!/bin/bash
# security_scan.sh <evidence dir> [base commit]: the pre-push content checks of the repository (deploy/eks validation,
# item 7.a). Scans, for secrets, kubeconfig content, account IDs (and this account, from $ACCOUNT_ID or the AWS
# credentials), load-balancer DNS names, internal IPs, resource IDs and private paths:
#   - the lines that each commit of base..HEAD adds, one commit at a time (content added by one commit and removed by a
#     later one is still pushed with the history);
#   - the commit messages;
#   - every file under deploy/eks at HEAD, read from Git.
# Every Git blob that these commits introduce must be strict UTF-8 without NUL bytes (no exceptions).
# The built-in patterns include private paths and internal names; $EXTRA_PATTERNS_FILE (required; one name|regex per
# line, kept outside the repository) adds this site's own values, and $SITE_ENV (required; this deployment's
# KEY=VALUE file, kept outside the repository) its literal site values. Also: clean working tree, commit identity
# ($EXPECT_IDENTITY), .gitignore coverage and, with $TAGS_BEFORE, the tags layer0-text and layer1 unchanged locally
# and on origin.
# Ends with SECURITY_SCAN_OK or SECURITY_SCAN_FAILED <checks>.
set -uo pipefail
OUT=${1:?evidence dir}; BASE=${2:-f67f4eb939af8f70f21ae5ae932c8617dddb1813}
REPO=$(cd "$(dirname "$0")" && git rev-parse --show-toplevel)
EXPECT_IDENTITY=${EXPECT_IDENTITY:-terrificdm <62762145+terrificdm@users.noreply.github.com>}
mkdir -p "$OUT"
G() { git -C "$REPO" "$@"; }
FAILED=()
check() { if [ "$2" = 0 ]; then echo "$1 OK"; else echo "$1 FAILED ($3)"; FAILED+=("$1"); fi; }
die() { echo "SECURITY_SCAN_FAILED $*"; exit 2; }

[ -n "${EXTRA_PATTERNS_FILE:-}" ] && [ -f "$EXTRA_PATTERNS_FILE" ] || die "EXTRA_PATTERNS_FILE not set or missing"
[ -n "${SITE_ENV:-}" ] && [ -f "$SITE_ENV" ] || die "SITE_ENV not set or missing"
HEAD=$(G rev-parse HEAD)
G rev-list --reverse "$BASE..HEAD" > "$OUT/commits.txt" || die "rev-list $BASE..HEAD"
echo "commits: $(wc -l < "$OUT/commits.txt") ($BASE..$HEAD)"

# --- the scanned text, one line per source line, prefixed with where it comes from
: > "$OUT/added_lines.txt"
while read -r c; do
  G show --no-color --unified=0 --format= "$c" | grep -a '^+' | grep -av '^+++ ' | sed "s|^|${c:0:12} |" >> "$OUT/added_lines.txt"
done < "$OUT/commits.txt"
G log --format='%H%n%B' "$BASE"..HEAD > "$OUT/commit_messages.txt"
: > "$OUT/deploy_files.txt"
while IFS=$'\t' read -r meta path; do
  G cat-file blob "${meta##* }" | sed "s|^|$path: |" >> "$OUT/deploy_files.txt"
done < <(G ls-tree -r HEAD -- deploy/eks)

# --- every blob introduced by base..HEAD: strict UTF-8, no NUL
G rev-list --objects "$BASE..HEAD" | G cat-file --batch-check='%(objecttype) %(objectname) %(rest)' \
  | sed -n 's/^blob //p' > "$OUT/new_blobs.txt"
: > "$OUT/non_text_blobs.txt"
while read -r oid path; do
  G cat-file blob "$oid" | python3 -c 'import sys
b = sys.stdin.buffer.read()
try:
    b.decode("utf-8", "strict"); ok = b"\0" not in b
except UnicodeDecodeError:
    ok = False
sys.exit(0 if ok else 1)' || echo "$oid $path" >> "$OUT/non_text_blobs.txt"
done < "$OUT/new_blobs.txt"
nt=$(grep -c . "$OUT/non_text_blobs.txt")
echo "new blobs: $(wc -l < "$OUT/new_blobs.txt")"
check text_blobs "$nt" "$nt blobs not strict UTF-8 or with NUL, see $OUT/non_text_blobs.txt"

# built-in patterns. Each regex is written so that it does not match its own text in this file.
PATTERNS=(
  'account_in_arn|arn:aws[a-z-]*:[^:]*:[^:]*:[0-9]{12}:'
  'account_in_ecr|[0-9]{12}\.dkr\.ecr\.'
  'access_key|(AKIA|ASIA)[A-Z0-9]{16}'
  'secret_key_name|aws_secret_acc[e]ss_key'
  'secret_key_value|SecretAccessKey"?[[:space:]]*[:=]'
  'private_key|-----BEGIN [A-Z ]*PRIVATE KEY-----'
  'github_token|gh[pousr]_[A-Za-z0-9]{20,}'
  'github_pat|github_pa[t]_'
  'hf_token|hf_[A-Za-z0-9]{30,}'
  'slack_token|xo[x][baprs]-'
  'kubeconfig_ca|certificate-authority-dat[a]'
  'kubeconfig_key|client-key-dat[a]'
  'kubeconfig_cert|client-certificate-dat[a]'
  'kubeconfig_token|token: [A-Za-z0-9._-]{20,}'
  'elb_dns|\.elb\.amazonaws\.com|\.elb\.[a-z0-9-]+\.amazonaws\.com'
  'ip_10|(^|[^0-9.])10\.[0-9]+\.[0-9]+\.[0-9]+'
  'ip_172|(^|[^0-9.])172\.(1[6-9]|2[0-9]|3[01])\.[0-9]+\.[0-9]+'
  'ip_192|(^|[^0-9.])192\.168\.[0-9]+\.[0-9]+'
  'resource_id|(^|[^A-Za-z0-9_-])(vpc|subnet|sg|igw|i|cr|eni|lt|rtb|acl|nat|ami|vol|snap)-[0-9a-f]{8,17}([^A-Za-z0-9_-]|$)'
  'private_path_users|/User[s]/'
  'private_path_home|/home/ubunt[u]'
  'private_path_agents|\.agent[s]/'
  'private_path_devcheckout|p4-de[v]'
  'internal_feishu_id|ou_[0-9a-f]{20,}'
  'internal_tool|opencla[w]'
)
while IFS= read -r l; do [[ -z $l || $l == \#* ]] || PATTERNS+=("$l"); done < "$EXTRA_PATTERNS_FILE"
echo "extra patterns: $(grep -cv '^#' "$EXTRA_PATTERNS_FILE")"
# the account the deployment runs in
ACCOUNT_ID=${ACCOUNT_ID:-$(${AWS_CLI:-aws} sts get-caller-identity --query Account --output text 2>/dev/null || true)}
if [[ $ACCOUNT_ID =~ ^[0-9]{12}$ ]]; then PATTERNS+=("this_account|$ACCOUNT_ID"); else
  echo "this_account NOT RUN (set ACCOUNT_ID or AWS credentials)"; FAILED+=("this_account_not_run"); fi
# AWS documentation placeholder accounts, allowed per match (only a match whose account is exactly one of these)
PLACEHOLDER_ACCOUNTS='^(123456789012|111122223333)$'
: > "$OUT/matches.txt"
total=0
for p in "${PATTERNS[@]}"; do
  name=${p%%|*}; re=${p#*|}
  for src in added_lines commit_messages deploy_files; do
    case $name in
      account_in_arn|account_in_ecr)   # every match separately; drop only the placeholder-account matches
        m=$(grep -a -n -o -E -e "$re" "$OUT/$src.txt" | while IFS= read -r x; do
              acct=$(echo "${x#*:}" | grep -oE '[0-9]{12}' | head -1)
              [[ $acct =~ $PLACEHOLDER_ACCOUNTS ]] || echo "$x"
            done) ;;
      *) m=$(grep -a -n -E -e "$re" "$OUT/$src.txt" || true) ;;
    esac
    [ -n "$m" ] || continue
    n=$(echo "$m" | wc -l); total=$((total + n))
    echo "$m" | sed "s|^|$name $src:|" >> "$OUT/matches.txt"
  done
done
check patterns "$total" "$total matches, see $OUT/matches.txt"

# --- literal site values (keys of site-specific values, and values that look like IDs, IPs or accounts)
lit=0
: > "$OUT/site_literal_matches.txt"
while IFS='=' read -r k v; do
  [[ $k =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
  v=${v%%#*}; v=$(echo "$v" | sed -E "s/^[[:space:]]*['\"]?//; s/['\"]?[[:space:]]*$//")
  [ -n "$v" ] || continue
  words=()
  if echo "$k" | grep -qE 'ACCOUNT|IP|CIDR|URI|ALB|DNS|HOST|ARN|BUCKET|ENDPOINT|VPC|SUBNET|SG|_ID$|_IDS$'; then
    words=("$v"); [[ $v == *" "* ]] && for one in $v; do words+=("$one"); done
  else   # other keys: only the words that are an account ID, an IPv4 address or a resource ID
    for one in $v; do
      echo "$one" | grep -qxE '[0-9]{12}|([0-9]{1,3}\.){3}[0-9]{1,3}(/[0-9]{1,2})?|(vpc|subnet|sg|igw|i|cr|eni|lt|rtb|acl|nat|ami|vol|snap)-[0-9a-f]{8,17}' \
        && words+=("$one")
    done
  fi
  for one in "${words[@]}"; do
    [ ${#one} -ge 4 ] || continue
    m=$(grep -a -n -F -e "$one" "$OUT/added_lines.txt" "$OUT/commit_messages.txt" "$OUT/deploy_files.txt" || true)
    [ -n "$m" ] && { echo "$m" | sed "s|^|$k: |" >> "$OUT/site_literal_matches.txt"; lit=$((lit + $(echo "$m" | wc -l))); }
  done
done < "$SITE_ENV"
check site_literals "$lit" "$lit matches, see $OUT/site_literal_matches.txt (values not printed here)"

# --- working tree, identity, .gitignore, tags
st=$(G status --porcelain | wc -l)
check clean_tree "$st" "$st uncommitted paths"
bad_id=$(G log --format='%an <%ae>|%cn <%ce>' "$BASE"..HEAD | awk -F'|' -v w="$EXPECT_IDENTITY" '$1!=w || $2!=w' | wc -l)
check identity "$bad_id" "$bad_id commits with another author or committer"
miss=0
for f in .env site.env x.kubeconfig kubeconfig key.pem deploy/eks/.env deploy/eks/site.env deploy/eks/x.kubeconfig; do
  G check-ignore -q --no-index "$f" || { echo "  not ignored: $f"; miss=$((miss + 1)); }
done
check gitignore "$miss" "$miss paths not ignored"
if [ -n "${TAGS_BEFORE:-}" ]; then
  tdiff=0
  for t in layer0-text layer1; do
    want=$(grep -E "^$t commit=" "$TAGS_BEFORE" | sed -E 's/.*commit=([0-9a-f]+).*/\1/')
    wobj=$(grep -E "^$t commit=" "$TAGS_BEFORE" | sed -E 's/.*tagobj=([0-9a-f]+).*/\1/')
    [ "$(G rev-parse "$t^{commit}")" = "$want" ] && [ "$(G rev-parse "$t")" = "$wobj" ] || { echo "  local $t moved"; tdiff=$((tdiff + 1)); }
    r=$(G ls-remote origin "refs/tags/$t" | cut -f1)
    [ "$r" = "$wobj" ] || { echo "  origin $t is $r"; tdiff=$((tdiff + 1)); }
  done
  check tags "$tdiff" "$tdiff tag differences"
else
  echo "tags SKIPPED (TAGS_BEFORE not set)"; FAILED+=("tags_not_run")
fi
if command -v gitleaks > /dev/null; then
  gitleaks git --log-opts="$BASE..HEAD" --report-path "$OUT/gitleaks.json" "$REPO" > "$OUT/gitleaks.log" 2>&1
  echo "gitleaks (record) exit $?"
else
  echo "gitleaks (record) not installed"
fi
{ echo "base $BASE head $HEAD"; echo "failed: ${FAILED[*]:-none}"; } > "$OUT/summary.txt"
if [ ${#FAILED[@]} -eq 0 ]; then echo SECURITY_SCAN_OK; else echo "SECURITY_SCAN_FAILED ${FAILED[*]}"; exit 1; fi
