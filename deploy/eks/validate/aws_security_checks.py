#!/usr/bin/env python3
"""aws_security_checks.py (run by aws_security_checks.sh): the AWS and cluster configuration checks before publishing
(deploy/eks validation, item 7.b-7.g). Read-only: IAM, Access Analyzer validate-policy, ECR, S3, EKS, EC2, kubectl.
Writes <out>/aws_security_checks.json and <out>/raw/*; ends with AWS_SECURITY_OK or AWS_SECURITY_FAILED <checks>.
"""
import argparse
import datetime
import json
import os
import re
import subprocess
import sys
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
PRIV_OK = re.compile(r"^(neuron|aws-dranet|dranet|aws-node|kube-proxy|eks-pod-identity-agent)")
LBC_UPSTREAM = ("https://raw.githubusercontent.com/kubernetes-sigs/aws-load-balancer-controller/v{v}/docs/install/"
                "iam_policy.json")


def aws(name, *args, ok_errors=()):
    p = subprocess.run([AWS, *args, "--output", "json"], capture_output=True, text=True)
    if p.returncode != 0:
        if any(e in p.stderr for e in ok_errors):
            return None
        raise RuntimeError(f"aws {' '.join(args)}: {p.stderr.strip()[:500]}")
    with open(os.path.join(RAW, name + ".json"), "w") as f:
        f.write(p.stdout)
    return json.loads(p.stdout) if p.stdout.strip() else {}


def kubectl(name, *args):
    out = subprocess.run(["kubectl", *args, "-o", "json"], capture_output=True, text=True, check=True).stdout
    with open(os.path.join(RAW, name + ".json"), "w") as f:
        f.write(out)
    return json.loads(out)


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
    ap.add_argument("--allow-lb-service", action="store_true", help="the NLB fallback: allow LoadBalancer Services")
    a = ap.parse_args()
    RAW = os.path.join(a.out, "raw")
    os.makedirs(RAW, exist_ok=True)
    C, rec = {}, {}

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
                or (k != "aws-managed" and any(x == "*" or x.startswith("s3:") for x in actions(d)))]
    cl_bad = [n for k, n, _, _ in pol[cluster_role] if k != "aws-managed" or n not in CLUSTER_OK]
    bucket, prefix = re.match(r"s3://([^/]+)/(.*)$", a.model_s3_uri).groups()
    mr = pol.get(a.model_reader_role, [])
    mr_ok = bool(mr) and all(k != "aws-managed" and model_policy_ok(d, bucket, prefix) for k, _, _, d in mr)
    lbc_docs = [d for k, n, _, d in pol.get(a.lbc_role, []) if k != "aws-managed"]
    up_url = LBC_UPSTREAM.format(v=a.lbc_version)
    try:
        upstream = json.loads(urllib.request.urlopen(up_url, timeout=30).read())
    except Exception as e:
        upstream = None
        rec["lbc_upstream_error"] = str(e)[:200]
    repo_copy = json.load(open(a.lbc_policy_file)) if a.lbc_policy_file else None
    lbc_ok = upstream is not None and len(lbc_docs) == 1 and lbc_docs[0] == upstream and (
        repo_copy is None or repo_copy == upstream)
    rec["lbc_upstream_url"] = up_url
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
    node_arns = {e for e in entries if e.rsplit("/", 1)[-1] in node_roles}
    extra = [e for e in entries if e != a.admin_principal and e not in node_arns]
    rec["endpoint"] = {"public": vc.get("endpointPublicAccess"), "cidrs": vc.get("publicAccessCidrs"),
                       "private": vc.get("endpointPrivateAccess")}
    rec["access_entries"] = entries
    C["7.e.endpoint"] = vc.get("endpointPublicAccess") is True and vc.get("publicAccessCidrs") == [a.admin_cidr] \
        and vc.get("endpointPrivateAccess") is True
    C["7.e.access_entries"] = a.admin_principal in entries and not extra

    # ---- 7.f pods and services
    pods = kubectl("pods", "get", "pods", "-A")["items"]
    rows, priv_bad, ours_bad = [], [], []
    caps_ok = set(x for x in a.pd_caps.split(",") if x)
    for p in pods:
        md, sp = p["metadata"], p["spec"]
        owner = next((o["name"] for o in md.get("ownerReferences") or []), md["name"])
        for kind in ("initContainers", "containers", "ephemeralContainers"):
            for c in sp.get(kind) or []:
                sc = c.get("securityContext") or {}
                row = {"pod": f"{md['namespace']}/{md['name']}", "owner": owner, "container": c["name"],
                       "privileged": bool(sc.get("privileged")), "allowPrivilegeEscalation": sc.get("allowPrivilegeEscalation"),
                       "add": (sc.get("capabilities") or {}).get("add") or [],
                       "drop": (sc.get("capabilities") or {}).get("drop") or [],
                       "hostNetwork": bool(sp.get("hostNetwork")),
                       "hostPath": [v["hostPath"]["path"] for v in sp.get("volumes") or [] if "hostPath" in v]}
                rows.append(row)
                ours = md["namespace"] == a.namespace
                if md["name"].startswith("node-debugger-"):
                    priv_bad.append(row["pod"])
                elif row["privileged"] and (ours or not PRIV_OK.match(owner)):
                    priv_bad.append(row["pod"])
                if ours and re.search(r"balancer", md["name"]):
                    if row["add"] or "ALL" not in row["drop"] or row["allowPrivilegeEscalation"] is not False:
                        ours_bad.append(row["pod"] + "/" + c["name"])
                elif ours and re.search(r"prefill|decode", md["name"]):
                    if not set(row["add"]) <= caps_ok:
                        ours_bad.append(row["pod"] + "/" + c["name"])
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
    C["7.g.imdsv2"] = bool(lts) and all(v == "required" for v in lts.values())
    C["7.g.no_open_ingress"] = bool(mine) and not open_sg
    C["7.g.efa_sg_self"] = efa_ok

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
