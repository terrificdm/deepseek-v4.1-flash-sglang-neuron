#!/usr/bin/env python3
"""aws_security_checks.py (run by aws_security_checks.sh): the AWS and cluster configuration checks before publishing
(deploy/eks validation, item 7.b-7.g). Read-only: IAM, Access Analyzer validate-policy, ECR, S3, EKS, EC2, kubectl.
Writes <out>/aws_security_checks.json and <out>/raw/* (raw/calls.jsonl: every call and retry); ends with AWS_SECURITY_OK,
AWS_SECURITY_FAILED <checks>, or AWS_SECURITY_ERROR <reason> when a query gives no stable result.
"""
import argparse
import datetime
import json
import os
import re
import hashlib
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from vcommon import write_json  # noqa: E402

AWS = os.environ.get("AWS_CLI", "aws")
RAW = None
BANNED_MANAGED = re.compile(r"^(AdministratorAccess|PowerUserAccess|IAMFullAccess|.*FullAccess.*)$")
NODE_OK = {"AmazonEKSWorkerNodePolicy", "AmazonEC2ContainerRegistryPullOnly", "AmazonEC2ContainerRegistryReadOnly",
           "AmazonSSMManagedInstanceCore", "AmazonEKS_CNI_Policy"}
CLUSTER_OK = {"AmazonEKSClusterPolicy", "AmazonEKSVPCResourceController"}
# the only privileged containers allowed (ACCEPTANCE 7.f): namespace, owner kind, owner name, container, image
# (repository and tag; {v} = the installed add-on version, {region} = the Region), the add-on or Helm release that
# owns them, and the owner labels that tie the DaemonSet to it ({core} = the version without "v" and "-eksbuild.N").
# A name alone never allows a container.
EKS_REGISTRY = r"[0-9]{12}\.dkr\.ecr\.{region}\.amazonaws\.com"
PRIVILEGED_ALLOWED = [
    ("kube-system", "DaemonSet", "aws-node", "aws-vpc-cni-init", EKS_REGISTRY + r"/amazon-k8s-cni-init:{v}",
     ("addon", "vpc-cni"), {"helm.sh/chart": "aws-vpc-cni-{core}"}),
    ("kube-system", "DaemonSet", "aws-node", "aws-eks-nodeagent",
     EKS_REGISTRY + r"/amazon/aws-network-policy-agent:v[0-9.]+-eksbuild\.[0-9]+", ("addon", "vpc-cni"),
     {"helm.sh/chart": "aws-vpc-cni-{core}"}),
    ("kube-system", "DaemonSet", "kube-proxy", "kube-proxy", EKS_REGISTRY + r"/eks/kube-proxy:{v}",
     ("addon", "kube-proxy"), {"eks.amazonaws.com/component": "kube-proxy"}),
    ("kube-system", "DaemonSet", "eks-pod-identity-agent", "eks-pod-identity-agent-init",
     EKS_REGISTRY + r"/eks/eks-pod-identity-agent:v[0-9.]+", ("addon", "eks-pod-identity-agent"),
     {"helm.sh/chart": "eks-pod-identity-agent-{core}"}),
    ("neuron-healthcheck-system", "DaemonSet", "node-problem-detector", "node-problem-detector", None,
     ("helm", "neuron-helm-chart"), {"helm.sh/chart": "neuron-helm-chart-{v}"}),
]
LBC_IMAGE = "public.ecr.aws/eks/aws-load-balancer-controller:v{v}"
LBC_UPSTREAM = ("https://raw.githubusercontent.com/kubernetes-sigs/aws-load-balancer-controller/v{v}/docs/install/"
                "iam_policy.json")


# read-only calls: only these transient errors are retried (bounded exponential backoff); a call that returns a
# configuration is never retried. NotFound is not retried: item 7 runs on resources created long before, so the
# short NotFound after a creation does not apply. Every attempt is logged to raw/calls.jsonl (GitHub GETs included).
# Still failing: AWS_SECURITY_ERROR.
TRANSIENT = ("Throttling", "ThrottlingException", "RequestLimitExceeded", "TooManyRequests", "SlowDown",
             "ServiceUnavailable", "InternalError", "InternalFailure", "RequestTimeout", "Read timeout",
             "Connect timeout", "Could not connect", "Connection reset", "connection refused", "i/o timeout",
             "TLS handshake timeout", "the server is currently unable", "EndpointConnectionError")
ATTEMPTS, BACKOFF = 5, 2.0


class ToolError(Exception):
    """A read-only query gave no stable result: the check cannot be evaluated (not a configuration FAIL)."""


def call(label, argv, ok_errors=()):
    """Run argv; return stdout, or None for an expected error (ok_errors). Retries transient errors only."""
    for i in range(1, ATTEMPTS + 1):
        t0 = time.time()
        p = subprocess.run(argv, capture_output=True, text=True)
        err = p.stderr.strip()[:500]
        transient = p.returncode != 0 and any(e in p.stderr for e in TRANSIENT)
        with open(os.path.join(RAW, "calls.jsonl"), "a") as f:
            f.write(json.dumps({"label": label, "attempt": i, "start": t0, "seconds": round(time.time() - t0, 2),
                                "rc": p.returncode, "stderr": err, "transient": transient}) + "\n")
        if p.returncode == 0:
            return p.stdout
        if any(e in p.stderr for e in ok_errors):
            return None
        if not transient:
            raise ToolError(f"{label}: {err}")
        if i < ATTEMPTS:
            time.sleep(BACKOFF * 2 ** (i - 1))
    raise ToolError(f"{label}: transient error after {ATTEMPTS} attempts: {err}")


def aws(name, *args, ok_errors=()):
    out = call("aws " + " ".join(args[:2]) + " " + name, [AWS, *args, "--output", "json"], ok_errors)
    if out is None:
        return None
    with open(os.path.join(RAW, name + ".json"), "w") as f:
        f.write(out)
    return json.loads(out) if out.strip() else {}


def kubectl(name, *args):
    out = call("kubectl " + name, ["kubectl", *args, "-o", "json"])
    with open(os.path.join(RAW, name + ".json"), "w") as f:
        f.write(out)
    return json.loads(out)


def helm(name, *args):
    out = call("helm " + name, ["helm", *args])
    with open(os.path.join(RAW, name + ".txt"), "w") as f:
        f.write(out)
    return out


def fetch(url):
    """Bytes of url, with the same bounded retries (network errors only)."""
    for i in range(1, ATTEMPTS + 1):
        t0 = time.time()
        try:
            body = urllib.request.urlopen(url, timeout=30).read()
            with open(os.path.join(RAW, "calls.jsonl"), "a") as f:
                f.write(json.dumps({"label": "GET " + url, "attempt": i, "start": t0,
                                    "seconds": round(time.time() - t0, 2), "bytes": len(body),
                                    "sha256": hashlib.sha256(body).hexdigest()}) + "\n")
            return body
        except (urllib.error.URLError, TimeoutError, ConnectionError) as e:
            code = getattr(e, "code", None)
            with open(os.path.join(RAW, "calls.jsonl"), "a") as f:
                f.write(json.dumps({"label": "GET " + url, "attempt": i, "start": t0,
                                    "seconds": round(time.time() - t0, 2), "error": str(e)[:200]}) + "\n")
            if code is not None and code < 500 and code != 429:
                raise ToolError(f"GET {url}: {e}")
            if i < ATTEMPTS:
                time.sleep(BACKOFF * 2 ** (i - 1))
    raise ToolError(f"GET {url}: no stable result after {ATTEMPTS} attempts")


def as_list(x):
    return x if isinstance(x, list) else [x]


def statements(doc):
    return as_list(doc.get("Statement") or [])


def role_policies(role):
    """[(kind, name, arn or None, document)] of a role's managed and inline policies."""
    out = []
    att = aws(f"iam-attached-{role}", "iam", "list-attached-role-policies", "--role-name", role)["AttachedPolicies"]
    for p in att:
        pol = aws(f"iam-policy-{p['PolicyName']}", "iam", "get-policy", "--policy-arn", p["PolicyArn"])["Policy"]
        ver = aws(f"iam-policyver-{p['PolicyName']}", "iam", "get-policy-version", "--policy-arn", p["PolicyArn"],
                  "--version-id", pol["DefaultVersionId"])["PolicyVersion"]
        doc = ver["Document"]
        doc = json.loads(urllib.parse.unquote(doc)) if isinstance(doc, str) else doc
        kind = "aws-managed" if ":aws:policy/" in p["PolicyArn"] else "customer-managed"
        out.append((kind, p["PolicyName"], p["PolicyArn"], doc))
    for n in aws(f"iam-inline-{role}", "iam", "list-role-policies", "--role-name", role)["PolicyNames"]:
        doc = aws(f"iam-inline-{role}-{n}", "iam", "get-role-policy", "--role-name", role, "--policy-name", n)["PolicyDocument"]
        doc = json.loads(urllib.parse.unquote(doc)) if isinstance(doc, str) else doc
        out.append(("inline", n, None, doc))
    return out


def actions(doc):
    return [a for s in statements(doc) if s.get("Effect") == "Allow" for a in as_list(s.get("Action") or [])]


def model_policy_ok(doc, bucket, prefix, partition="aws"):
    """Only s3:GetObject(/Version) on the prefix and s3:ListBucket on the bucket limited to the prefix."""
    obj_arn = f"arn:{partition}:s3:::{bucket}/{prefix}*"
    for s in statements(doc):
        if s.get("Effect") != "Allow":
            continue
        acts = set(as_list(s.get("Action") or []))
        res = set(as_list(s.get("Resource") or []))
        if acts <= {"s3:GetObject", "s3:GetObjectVersion"} and res == {obj_arn}:
            continue
        if acts == {"s3:ListBucket"} and res == {f"arn:{partition}:s3:::{bucket}"}:
            pref = [v for op in (s.get("Condition") or {}).values() for k, v in op.items() if k == "s3:prefix"]
            if pref and all(p.startswith(prefix) for p in (x for v in pref for x in as_list(v))):
                continue
        return False
    return True


def main():
    global RAW
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", required=True)
    ap.add_argument("--cluster", default=os.environ.get("CLUSTER_NAME"))
    ap.add_argument("--namespace", default=os.environ.get("NAMESPACE", "dsv41"))
    ap.add_argument("--admin-cidr", default=os.environ.get("ADMIN_CIDR"))
    ap.add_argument("--admin-principal", default=os.environ.get("ADMIN_PRINCIPAL_ARN"),
                    help="the IAM role ARN with the cluster-admin access entry")
    ap.add_argument("--image-uri", default=os.environ.get("IMAGE_URI"))
    ap.add_argument("--model-s3-uri", default=os.environ.get("MODEL_S3_URI"))
    ap.add_argument("--backup-root-objects", default="HANDOVER.md,MANIFEST.txt",
                    help="objects that must exist at the bucket root (comma separated; empty = none)")
    ap.add_argument("--no-delete-markers-since", default=os.environ.get("NO_DELETE_MARKERS_SINCE", "2027-01-01T10:00:00Z"))
    ap.add_argument("--roles", default=os.environ.get("CHECK_ROLES"), help="comma-separated IAM roles the guide creates")
    ap.add_argument("--node-roles", default=os.environ.get("NODE_ROLES"))
    ap.add_argument("--model-reader-role", default=os.environ.get("MODEL_READER_ROLE"))
    ap.add_argument("--lbc-role", default=os.environ.get("LBC_ROLE"))
    ap.add_argument("--lbc-version", default=os.environ.get("LBC_CHART_VERSION", "3.8.0"))
    ap.add_argument("--lbc-policy-file", help="the repository copy of the upstream iam_policy.json")
    ap.add_argument("--pod-identity", default=os.environ.get("EXPECT_POD_IDENTITY"),
                    help="expected associations: ns/serviceaccount=role,...")
    ap.add_argument("--pd-caps", default="IPC_LOCK", help="capabilities the guide documents for prefill/decode")
    ap.add_argument("--nodegroups", default=os.environ.get("NODEGROUPS"))
    ap.add_argument("--efa-sg-name", default=os.environ.get("TRN2_SG_NAME"))
    ap.add_argument("--ingress", default="dsv41", help="the Ingress that creates the ALB")
    ap.add_argument("--allow-lb-service", action="store_true", help="the NLB fallback: allow LoadBalancer Services")
    ap.add_argument("--region", default=os.environ.get("AWS_REGION"))
    ap.add_argument("--addon-versions", default=os.environ.get("EXPECT_ADDON_VERSIONS"),
                    help="the pinned add-on versions: name=version,... (scripts/01-create-cluster.sh)")
    ap.add_argument("--neuron-chart-version", default=os.environ.get("NEURON_HELM_CHART_VERSION"))
    ap.add_argument("--lbc-policy-sha256", help="the sha256 of the upstream policy that iam/create-iam.sh registers")
    ap.add_argument("--whoami", action="store_true",
                    help="only print the account ID of the current credentials (used by aws_security_checks.sh)")
    a = ap.parse_args()
    RAW = os.path.join(a.out, "raw")
    os.makedirs(RAW, exist_ok=True)
    try:
        if a.whoami:
            print(aws("sts-caller-identity", "sts", "get-caller-identity")["Account"])
            return 0
        return run(a)
    except ToolError as e:
        write_json(os.path.join(a.out, "aws_security_checks.json"), {"verdict": "ERROR", "error": str(e)})
        print(f"AWS_SECURITY_ERROR {e}")
        return 2


def run(a):
    C, rec = {}, {}
    if not a.admin_principal:   # the role of the current credentials: an assumed-role session ARN -> the role ARN
        caller = aws("sts-caller-identity-admin", "sts", "get-caller-identity")["Arn"]
        a.admin_principal = re.sub(r"^arn:([^:]+):sts::([0-9]+):assumed-role/([^/]+)/.*$", r"arn:\1:iam::\2:role/\3", caller)

    # ---- 7.b IAM
    roles = [r for r in (a.roles or "").split(",") if r]
    node_roles = set(x for x in (a.node_roles or "").split(",") if x)
    cl = aws("cluster", "eks", "describe-cluster", "--name", a.cluster)["cluster"]
    cluster_role = cl["roleArn"].rsplit("/", 1)[-1]
    if cluster_role not in roles:
        roles.append(cluster_role)
    pol = {r: role_policies(r) for r in roles}
    rec["iam"] = {r: [(k, n, arn) for k, n, arn, _ in v] for r, v in pol.items()}
    banned = [(r, n) for r, v in pol.items() for k, n, _, _ in v if k == "aws-managed" and BANNED_MANAGED.match(n)]
    node_bad = [(r, n) for r in node_roles for k, n, _, d in pol.get(r, [])
                if (k == "aws-managed" and n not in NODE_OK)
                or any(x == "*" or x.startswith("s3:") for x in actions(d))]
    cl_bad = [n for k, n, _, _ in pol[cluster_role] if k != "aws-managed" or n not in CLUSTER_OK]
    bucket, prefix = re.match(r"s3://([^/]+)/(.*)$", a.model_s3_uri).groups()
    mr = pol.get(a.model_reader_role, [])
    mr_ok = bool(mr) and all(k != "aws-managed" and model_policy_ok(d, bucket, prefix) for k, _, _, d in mr)
    lbc_docs = [d for k, n, _, d in pol.get(a.lbc_role, []) if k != "aws-managed"]
    up_url = LBC_UPSTREAM.format(v=a.lbc_version)
    up_bytes = fetch(up_url)
    upstream = json.loads(up_bytes)
    repo_bytes = open(a.lbc_policy_file, "rb").read()
    repo_copy = json.loads(repo_bytes)
    up_sha, repo_sha = hashlib.sha256(up_bytes).hexdigest(), hashlib.sha256(repo_bytes).hexdigest()
    # the controller that runs: its Helm release and image must be the pinned version
    releases = json.loads(helm("helm-list", "list", "-A", "-o", "json"))
    lbc_rel = [r for r in releases if r["name"] == "aws-load-balancer-controller" and r["namespace"] == "kube-system"]
    lbc_dep = kubectl("lbc-deployment", "-n", "kube-system", "get", "deployment", "aws-load-balancer-controller")
    lbc_images = [c["image"] for c in lbc_dep["spec"]["template"]["spec"]["containers"]]
    lbc_run_ok = (len(lbc_rel) == 1 and lbc_rel[0]["chart"] == f"aws-load-balancer-controller-{a.lbc_version}"
                  and lbc_images == [LBC_IMAGE.format(v=a.lbc_version)])
    lbc_ok = (len(lbc_docs) == 1 and lbc_docs[0] == upstream and repo_copy == upstream
              and up_sha == repo_sha == a.lbc_policy_sha256 and lbc_run_ok)
    rec["lbc_upstream_url"] = up_url
    rec["lbc_policy_sha256"] = {"upstream_download": up_sha, "repository_file": repo_sha,
                                "registered_in_create_iam": a.lbc_policy_sha256}
    rec["lbc_running"] = {"helm_release": lbc_rel, "images": lbc_images, "pinned_version": a.lbc_version,
                          "ok": lbc_run_ok}
    wild = [(r, n) for r, v in pol.items() if r != a.lbc_role for k, n, _, d in v if k != "aws-managed"
            for x in actions(d) if x == "*" or re.fullmatch(r"[a-z0-9-]+:\*", x)]
    findings = {}
    for r, v in pol.items():
        for k, n, _, d in v:
            if k == "aws-managed":
                continue
            res = aws(f"aa-{r}-{n}", "accessanalyzer", "validate-policy", "--policy-type", "IDENTITY_POLICY",
                      "--policy-document", json.dumps(d))
            findings[f"{r}/{n}"] = [(f["findingType"], f["issueCode"]) for f in res.get("findings", [])]
    bad_find = {k: [x for x in v if x[0] in ("ERROR", "SECURITY_WARNING")] for k, v in findings.items()}
    assoc = []
    for item in aws("pia-list", "eks", "list-pod-identity-associations", "--cluster-name", a.cluster)["associations"]:
        d = aws(f"pia-{item['associationId']}", "eks", "describe-pod-identity-association", "--cluster-name",
                a.cluster, "--association-id", item["associationId"])["association"]
        assoc.append((d["namespace"], d["serviceAccount"], d["roleArn"].rsplit("/", 1)[-1]))
    want = set()
    for x in (a.pod_identity or "").split(","):
        if x:
            sa, role = x.split("=")
            ns, s = sa.split("/")
            want.add((ns, s, role))
    trust_bad = []
    for _, _, role in assoc:
        tr = aws(f"iam-role-{role}", "iam", "get-role", "--role-name", role)["Role"]["AssumeRolePolicyDocument"]
        tr = json.loads(urllib.parse.unquote(tr)) if isinstance(tr, str) else tr
        princ = [p for s in statements(tr) for p in as_list((s.get("Principal") or {}).get("Service") or [])]
        if set(princ) != {"pods.eks.amazonaws.com"}:
            trust_bad.append(role)
    rec.update({"banned_managed": banned, "node_role_violations": node_bad, "cluster_role_extra": cl_bad,
                "model_reader_ok": mr_ok, "lbc_policy_equals_upstream": lbc_ok, "wildcard_actions": wild,
                "access_analyzer": findings, "pod_identity": assoc, "pod_identity_expected": sorted(want),
                "pod_identity_trust_bad": trust_bad})
    C["7.b.no_banned_managed"] = not banned
    C["7.b.node_roles"] = bool(node_roles) and not node_bad
    C["7.b.cluster_role"] = not cl_bad
    C["7.b.model_reader_only_prefix"] = mr_ok
    C["7.b.lbc_policy_upstream"] = lbc_ok
    C["7.b.no_wildcards"] = not wild
    C["7.b.access_analyzer"] = not any(bad_find.values())
    C["7.b.pod_identity"] = bool(want) and set(assoc) == want and not trust_bad

    # ---- 7.c ECR
    repo = re.match(r"[^/]+/([^@:]+)", a.image_uri).group(1)
    rp = aws("ecr-repo", "ecr", "describe-repositories", "--repository-names", repo)["repositories"][0]
    pol_ecr = aws("ecr-policy", "ecr", "get-repository-policy", "--repository-name", repo,
                  ok_errors=("RepositoryPolicyNotFoundException",))
    public = False
    if pol_ecr:
        for s in statements(json.loads(pol_ecr["policyText"])):
            p = s.get("Principal")
            public |= p == "*" or (isinstance(p, dict) and "*" in as_list(p.get("AWS") or []))
    digest = a.image_uri.split("@", 1)[1] if "@" in a.image_uri else None
    scan = aws("ecr-scan", "ecr", "describe-image-scan-findings", "--repository-name", repo, "--image-id",
               f"imageDigest={digest}", ok_errors=("ScanNotFoundException",)) if digest else None
    rec["ecr"] = {"repository": repo, "scanOnPush": rp["imageScanningConfiguration"]["scanOnPush"],
                  "mutability": rp["imageTagMutability"], "encryption": rp.get("encryptionConfiguration"),
                  "policy_present": bool(pol_ecr), "record_scan_counts":
                      (scan or {}).get("imageScanFindings", {}).get("findingSeverityCounts")}
    C["7.c.ecr"] = (not public and rp["imageScanningConfiguration"]["scanOnPush"] is True
                    and rp["imageTagMutability"] == "IMMUTABLE"
                    and (rp.get("encryptionConfiguration") or {}).get("encryptionType") in ("AES256", "KMS", "KMS_DSSE"))

    # ---- 7.d S3
    pab = aws("s3-pab", "s3api", "get-public-access-block", "--bucket", bucket)["PublicAccessBlockConfiguration"]
    ps = aws("s3-policy-status", "s3api", "get-bucket-policy-status", "--bucket", bucket)["PolicyStatus"]
    bp = json.loads(aws("s3-policy", "s3api", "get-bucket-policy", "--bucket", bucket)["Policy"])
    tls = any(s.get("Effect") == "Deny" and str((s.get("Condition") or {}).get("Bool", {}).get("aws:SecureTransport")).lower()
              == "false" for s in statements(bp))
    allow_public = any(s.get("Effect") == "Allow" and (s.get("Principal") == "*" or "*" in as_list(
        (s.get("Principal") or {}).get("AWS", []) if isinstance(s.get("Principal"), dict) else [])) for s in statements(bp))
    temp = [s.get("Sid") for s in statements(bp) if str(s.get("Sid", "")).lower().startswith("temp")]
    ver = aws("s3-versioning", "s3api", "get-bucket-versioning", "--bucket", bucket).get("Status")
    enc = aws("s3-encryption", "s3api", "get-bucket-encryption", "--bucket", bucket)
    algos = [r["ApplyServerSideEncryptionByDefault"]["SSEAlgorithm"] for r in
             enc["ServerSideEncryptionConfiguration"]["Rules"]]
    missing = [o for o in a.backup_root_objects.split(",") if o and aws(
        f"s3-head-{o}", "s3api", "head-object", "--bucket", bucket, "--key", o, ok_errors=("Not Found", "404")) is None]
    since = datetime.datetime.fromisoformat(a.no_delete_markers_since.replace("Z", "+00:00"))
    vers = aws("s3-versions", "s3api", "list-object-versions", "--bucket", bucket)
    dm = [d["Key"] for d in vers.get("DeleteMarkers") or []
          if datetime.datetime.fromisoformat(d["LastModified"].replace("Z", "+00:00")) > since]
    rec["s3"] = {"bucket_public_access_block": pab, "is_public": ps["IsPublic"], "tls_only": tls,
                 "allow_public": allow_public, "temp_statements": temp, "versioning": ver, "encryption": algos,
                 "missing_root_objects": missing, "delete_markers_since": dm}
    C["7.d.s3"] = (all(pab.get(k) is True for k in ("BlockPublicAcls", "IgnorePublicAcls", "BlockPublicPolicy",
                                                     "RestrictPublicBuckets"))
                   and ps["IsPublic"] is False and tls and not allow_public and not temp and ver == "Enabled"
                   and algos == ["AES256"] and not missing and not dm)

    # ---- 7.e cluster endpoint and access entries
    vc = cl["resourcesVpcConfig"]
    entries = aws("access-entries", "eks", "list-access-entries", "--cluster-name", a.cluster)["accessEntries"]
    # exactly the admin role and the two node roles (full ARNs); the admin with AmazonEKSClusterAdminPolicy, scope cluster
    node_role_arns = {aws(f"iam-role-{r}", "iam", "get-role", "--role-name", r)["Role"]["Arn"] for r in node_roles}
    want_entries = {a.admin_principal} | node_role_arns
    adm = aws("access-policies-admin", "eks", "list-associated-access-policies", "--cluster-name", a.cluster,
              "--principal-arn", a.admin_principal)["associatedAccessPolicies"]
    adm_ok = any(p["policyArn"].endswith(":cluster-access-policy/AmazonEKSClusterAdminPolicy")
                 and p["accessScope"]["type"] == "cluster" for p in adm)
    rec["endpoint"] = {"public": vc.get("endpointPublicAccess"), "cidrs": vc.get("publicAccessCidrs"),
                       "private": vc.get("endpointPrivateAccess")}
    rec["access_entries"] = entries
    rec["access_entries_expected"] = sorted(want_entries)
    rec["admin_access_policies"] = adm
    # independently of ADMIN_CIDR: the only allowed range must be this host's current public IPv4 address as a /32
    host_ip = fetch("https://checkip.amazonaws.com").decode().strip()
    rec["endpoint"]["control_host_cidr"] = host_ip + "/32"
    C["7.e.endpoint"] = vc.get("endpointPublicAccess") is True and vc.get("publicAccessCidrs") == [a.admin_cidr] \
        and a.admin_cidr == host_ip + "/32" and vc.get("endpointPrivateAccess") is True
    C["7.e.access_entries"] = len(node_role_arns) == 2 and set(entries) == want_entries and len(entries) == 3 \
        and adm_ok

    # ---- 7.f pods and services
    pods = kubectl("pods", "get", "pods", "-A")["items"]
    rows, priv_bad, ours_bad = [], [], []
    caps_ok = set(x for x in a.pd_caps.split(",") if x)
    addon_pins = dict(x.split("=", 1) for x in (a.addon_versions or "").split(",") if x)
    releases = json.loads(helm("helm-list-7f", "list", "-A", "-o", "json"))
    source_info, owners = {}, {}

    def source_ok(src):
        """(ok, version) of an add-on or Helm release: installed at the pinned version."""
        if src in source_info:
            return source_info[src]
        kind, name = src
        if kind == "addon":
            ad = aws(f"addon-{name}", "eks", "describe-addon", "--cluster-name", a.cluster, "--addon-name", name)["addon"]
            v = ad["addonVersion"]
            res = (v == addon_pins.get(name) and ad["status"] == "ACTIVE", v, None)
        else:
            rel = [r for r in releases if r["name"] == name]
            v = a.neuron_chart_version
            ok = len(rel) == 1 and rel[0]["chart"] == f"{name}-{v}"
            manifest = helm(f"helm-manifest-{name}", "get", "manifest", name, "-n", rel[0]["namespace"]) if rel else ""
            res = (ok, v, (rel[0]["namespace"] if rel else None, manifest))
        source_info[src] = res
        return res

    def owner_obj(ns, kind, name):
        if (ns, kind, name) not in owners:
            owners[(ns, kind, name)] = kubectl(f"owner-{ns}-{kind}-{name}", "-n", ns, "get", kind.lower(), name)
        return owners[(ns, kind, name)]

    def allowed(ns, kind, owner, cname, image):
        """The allowlist entry that this privileged container matches exactly, with its checks, or a reason."""
        for e_ns, e_kind, e_owner, e_c, e_img, src, labels in PRIVILEGED_ALLOWED:
            if (ns, kind, owner, cname) != (e_ns, e_kind, e_owner, e_c):
                continue
            ok, v, extra = source_ok(src)
            if not ok:
                return False, f"{src[0]} {src[1]} is not at the pinned version ({v})"
            core = re.sub(r"-eksbuild\.[0-9]+$", "", v).lstrip("v")
            md = owner_obj(ns, kind, owner)["metadata"]
            for k, want in labels.items():
                if (md.get("labels") or {}).get(k) != want.replace("{core}", core).replace("{v}", v):
                    return False, f"owner label {k}={(md.get('labels') or {}).get(k)}"
            if src[0] == "helm":
                rel_ns, manifest = extra
                ann = md.get("annotations") or {}
                if ann.get("meta.helm.sh/release-name") != src[1] or ann.get("meta.helm.sh/release-namespace") != rel_ns:
                    return False, "owner not from the Helm release"
                if not re.search(r"image:\s*\"?" + re.escape(image) + r"\"?\s*$", manifest, re.M):
                    return False, "image not the one the Helm release renders"
            else:
                img_re = e_img.replace("{region}", re.escape(a.region)).replace("{v}", re.escape(v))
                if not re.fullmatch(img_re, image):
                    return False, f"image {image} does not match {img_re}"
            return True, f"{src[0]} {src[1]} {v}"
        return False, "not in the allowlist"

    privileged = []
    for p in pods:
        md, sp = p["metadata"], p["spec"]
        ref = next(iter(md.get("ownerReferences") or []), None)
        owner_kind, owner = (ref["kind"], ref["name"]) if ref else ("Pod", md["name"])
        ids = {s["name"]: s.get("imageID") for s in (p["status"].get("initContainerStatuses") or [])
               + (p["status"].get("containerStatuses") or [])}
        for kind in ("initContainers", "containers", "ephemeralContainers"):
            for c in sp.get(kind) or []:
                sc = c.get("securityContext") or {}
                row = {"pod": f"{md['namespace']}/{md['name']}", "owner": f"{owner_kind}/{owner}", "container": c["name"],
                       "image": c["image"], "imageID": ids.get(c["name"]),
                       "privileged": bool(sc.get("privileged")), "allowPrivilegeEscalation": sc.get("allowPrivilegeEscalation"),
                       "add": (sc.get("capabilities") or {}).get("add") or [],
                       "drop": (sc.get("capabilities") or {}).get("drop") or [],
                       "hostNetwork": bool(sp.get("hostNetwork")),
                       "hostPath": [v["hostPath"]["path"] for v in sp.get("volumes") or [] if "hostPath" in v]}
                rows.append(row)
                ours = md["namespace"] == a.namespace
                if md["name"].startswith("node-debugger-"):
                    priv_bad.append(row["pod"] + ": debug pod")
                elif row["privileged"]:
                    ok, why = (False, "our namespace") if ours else allowed(md["namespace"], owner_kind, owner,
                                                                            c["name"], c["image"])
                    privileged.append({**row, "allowed": ok, "why": why})
                    if not ok:
                        priv_bad.append(f"{row['pod']}/{c['name']}: {why}")
                if ours and re.search(r"balancer", md["name"]):
                    if row["add"] or "ALL" not in row["drop"] or row["allowPrivilegeEscalation"] is not False:
                        ours_bad.append(row["pod"] + "/" + c["name"])
                elif ours and re.search(r"prefill|decode", md["name"]):
                    if not set(row["add"]) <= caps_ok:
                        ours_bad.append(row["pod"] + "/" + c["name"])
    rec["privileged_containers"] = privileged
    rec["privileged_sources"] = {f"{k[0]}/{k[1]}": {"ok": v[0], "version": v[1]} for k, v in source_info.items()}
    svcs = kubectl("services", "get", "services", "-A")["items"]
    exposed = [f"{s['metadata']['namespace']}/{s['metadata']['name']}" for s in svcs
               if s["spec"].get("type") == "NodePort" or (s["spec"].get("type") == "LoadBalancer" and not a.allow_lb_service)]
    rec["containers"] = rows
    rec["privileged_not_allowed"] = sorted(set(priv_bad))
    rec["our_workload_violations"] = ours_bad
    rec["exposed_services"] = exposed
    C["7.f.privileged"] = not priv_bad
    C["7.f.our_workloads"] = not ours_bad and any(r["pod"].startswith(a.namespace + "/") for r in rows)
    C["7.f.services"] = not exposed

    # ---- 7.g launch templates and security groups
    lts, hop = {}, {}
    for ng in (a.nodegroups or "").split(","):
        if not ng:
            continue
        d = aws(f"ng-{ng}", "eks", "describe-nodegroup", "--cluster-name", a.cluster, "--nodegroup-name", ng)["nodegroup"]
        lt = d.get("launchTemplate") or {}
        if not lt:
            lts[ng] = None
            continue
        v = aws(f"lt-{ng}", "ec2", "describe-launch-template-versions", "--launch-template-id", lt["id"],
                "--versions", str(lt["version"]))["LaunchTemplateVersions"][0]["LaunchTemplateData"]
        mo = v.get("MetadataOptions") or {}
        lts[ng] = mo.get("HttpTokens")
        hop[ng] = mo.get("HttpPutResponseHopLimit")
    vpc = vc["vpcId"]
    sgs = aws("sgs", "ec2", "describe-security-groups", "--filters", f"Name=vpc-id,Values={vpc}")["SecurityGroups"]
    mine = [g for g in sgs if any(t["Key"] in ("alpha.eksctl.io/cluster-name", "elbv2.k8s.aws/cluster",
                                                f"kubernetes.io/cluster/{a.cluster}", "eks:cluster-name",
                                                "aws:eks:cluster-name") and t["Value"] in (a.cluster, "owned")
                                  for t in g.get("Tags") or [])
            or g["GroupName"].startswith(a.cluster)]
    open_sg = [g["GroupId"] for g in mine for p in g.get("IpPermissions", [])
               if any(r.get("CidrIp") == "0.0.0.0/0" for r in p.get("IpRanges", []))
               or any(r.get("CidrIpv6") == "::/0" for r in p.get("Ipv6Ranges", []))]
    efa = [g for g in sgs if g["GroupName"] == a.efa_sg_name]
    def self_all(perms, gid):
        return any(p.get("IpProtocol") == "-1" and any(u.get("GroupId") == gid for u in p.get("UserIdGroupPairs", []))
                   for p in perms)
    efa_ok = len(efa) == 1 and self_all(efa[0].get("IpPermissions", []), efa[0]["GroupId"]) and \
        self_all(efa[0].get("IpPermissionsEgress", []), efa[0]["GroupId"])
    rec["efa_sg_self_all_traffic"] = efa_ok
    rec["launch_templates_http_tokens"] = lts
    rec["record_hop_limit"] = hop
    rec["security_groups_checked"] = [(g["GroupId"], g["GroupName"]) for g in mine]
    rec["security_groups_open"] = open_sg
    # the ALB's frontend security group (the one the load balancer controller manages for the Ingress): its inbound
    # rules must be exactly tcp/80 from ADMIN_CIDR, with no other address, prefix list or security group source; the
    # ALB must carry only that group and the controller's backend group, which has no inbound rule
    ing = kubectl("ingress", "-n", a.namespace, "get", "ingress", a.ingress)
    host = ((ing.get("status", {}).get("loadBalancer", {}).get("ingress") or [{}])[0]).get("hostname")
    lbs = aws("elbv2-lbs", "elbv2", "describe-load-balancers")["LoadBalancers"]
    lb = [x for x in lbs if host and x["DNSName"] == host]
    lb_sgs = set(lb[0].get("SecurityGroups") or []) if len(lb) == 1 else set()
    def tag(g, k):
        return next((t["Value"] for t in g.get("Tags") or [] if t["Key"] == k), None)
    front = [g for g in sgs if g["GroupId"] in lb_sgs and tag(g, "ingress.k8s.aws/resource") == "ManagedLBSecurityGroup"
             and tag(g, "elbv2.k8s.aws/cluster") == a.cluster]
    back = [g for g in sgs if g["GroupId"] in lb_sgs and tag(g, "elbv2.k8s.aws/resource") == "backend-sg"
            and tag(g, "elbv2.k8s.aws/cluster") == a.cluster]
    def rules(g):
        out = []
        for p in g.get("IpPermissions", []):
            key = (p.get("IpProtocol"), p.get("FromPort"), p.get("ToPort"))
            out += [(*key, "cidr", r.get("CidrIp")) for r in p.get("IpRanges", [])]
            out += [(*key, "cidr6", r.get("CidrIpv6")) for r in p.get("Ipv6Ranges", [])]
            out += [(*key, "prefix-list", r.get("PrefixListId")) for r in p.get("PrefixListIds", [])]
            out += [(*key, "sg", r.get("GroupId")) for r in p.get("UserIdGroupPairs", [])]
        return sorted(out, key=str)
    want_front = [("tcp", 80, 80, "cidr", a.admin_cidr)]
    alb_ok = (len(lb) == 1 and len(front) == 1 and len(back) == 1 and lb_sgs == {front[0]["GroupId"], back[0]["GroupId"]}
              and rules(front[0]) == want_front and rules(back[0]) == [])
    rec["alb_security_groups"] = {"alb_found": len(lb) == 1, "alb_sgs": sorted(lb_sgs),
                                  "frontend": [(g["GroupId"], rules(g)) for g in front],
                                  "backend": [(g["GroupId"], rules(g)) for g in back], "expected_frontend": want_front}
    C["7.g.imdsv2"] = bool(lts) and all(v == "required" for v in lts.values())
    C["7.g.no_open_ingress"] = bool(mine) and not open_sg
    C["7.g.efa_sg_self"] = efa_ok
    C["7.g.alb_sg_admin_only"] = alb_ok

    rec["checks"] = C
    bad = [k for k, v in C.items() if not v]
    rec["verdict"] = "OK" if not bad else "FAILED"
    write_json(os.path.join(a.out, "aws_security_checks.json"), rec)
    for k, v in C.items():
        print(f"{k:32s} {'OK' if v else 'FAILED'}")
    print("AWS_SECURITY_OK" if not bad else "AWS_SECURITY_FAILED " + " ".join(bad))
    return 0 if not bad else 1


if __name__ == "__main__":
    sys.exit(main())
