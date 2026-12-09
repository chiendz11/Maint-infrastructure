"""Safe teardown script for MaintAI AWS production Terraform stacks.

Supports both GitHub Actions (env vars TFVARS_*_JSON, TF_STATE_BUCKET,
TF_STATE_KMS_KEY_ARN, AWS_REGION) and local CLI execution (--tfvars-dir).
Operates on ephemeral temporary copies when unlocking prevent_destroy /
deletion_protection so tracked Terraform files in Git are never altered.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
REQUIRED_CONFIRM = "DESTROY-MAINTAI-PROD"
CLUSTER_NAME = "maintai-v13-prod"
DB_IDENTIFIER = "maintai-v13-prod"
DDB_TABLE = "maintai-v13-prod-training-ledger"
DATA_BUCKET_ROLES = ("datasets", "artifacts", "raw", "knowledge", "drift")
ECR_COMPONENTS = (
    "ingestion-connect",
    "processing-worker",
    "processing-read-api",
    "processing-outbox-relay",
    "business-api",
    "business-consumer",
    "storage-consumer",
    "ml-service",
    "training",
    "mlflow",
    "rag-service",
    "frontend",
    "drift-worker",
    "automation",
)


def log(msg: str) -> None:
    print(f"[destroy] {msg}", flush=True)


def run(
    cmd: list[str],
    *,
    cwd: Path | None = None,
    check: bool = True,
    capture: bool = False,
) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        cmd,
        cwd=cwd or ROOT,
        check=check,
        text=True,
        stdout=subprocess.PIPE if capture else None,
        stderr=subprocess.PIPE if capture else None,
    )


def aws_json(args: list[str], *, region: str, check: bool = True):
    res = run(["aws", *args, "--region", region, "--output", "json"], check=False, capture=True)
    if res.returncode != 0:
        if check:
            raise RuntimeError(f"aws {' '.join(args)} failed: {res.stderr.strip()}")
        return None
    out = (res.stdout or "").strip()
    return json.loads(out) if out else {}


def s3_object_exists(bucket: str, key: str, region: str) -> bool:
    res = run(
        ["aws", "s3api", "head-object", "--bucket", bucket, "--key", key, "--region", region],
        check=False,
        capture=True,
    )
    return res.returncode == 0


def s3_bucket_exists(bucket: str, region: str) -> bool:
    res = run(
        ["aws", "s3api", "head-bucket", "--bucket", bucket, "--region", region],
        check=False,
        capture=True,
    )
    return res.returncode == 0


def empty_versioned_bucket(bucket: str, region: str) -> None:
    if not s3_bucket_exists(bucket, region):
        log(f"Bucket s3://{bucket} does not exist; skipping.")
        return
    log(f"Emptying all versions & delete markers from s3://{bucket}...")
    while True:
        data = aws_json(
            ["s3api", "list-object-versions", "--bucket", bucket, "--max-items", "500"],
            region=region,
            check=False,
        )
        if not data:
            break
        objects: list[dict[str, str]] = []
        for item in data.get("Versions") or []:
            objects.append({"Key": item["Key"], "VersionId": item["VersionId"]})
        for item in data.get("DeleteMarkers") or []:
            objects.append({"Key": item["Key"], "VersionId": item["VersionId"]})
        if not objects:
            break
        payload = json.dumps({"Objects": objects[:1000], "Quiet": True})
        res = run(
            [
                "aws",
                "s3api",
                "delete-objects",
                "--bucket",
                bucket,
                "--delete",
                payload,
                "--region",
                region,
            ],
            check=False,
            capture=True,
        )
        if res.returncode != 0:
            raise RuntimeError(f"Failed deleting objects from {bucket}: {res.stderr}")
    log(f"Bucket s3://{bucket} emptied.")


def empty_ecr_repositories(region: str) -> None:
    for comp in ECR_COMPONENTS:
        repo = f"{CLUSTER_NAME}/{comp}"
        listed = aws_json(["ecr", "list-images", "--repository-name", repo], region=region, check=False)
        if not listed:
            continue
        image_ids = listed.get("imageIds") or []
        if not image_ids:
            continue
        log(f"Deleting {len(image_ids)} image(s) from ECR repo {repo}...")
        for i in range(0, len(image_ids), 100):
            chunk = json.dumps(image_ids[i : i + 100])
            run(
                [
                    "aws",
                    "ecr",
                    "batch-delete-image",
                    "--repository-name",
                    repo,
                    "--image-ids",
                    chunk,
                    "--region",
                    region,
                ],
                check=False,
                capture=True,
            )


def disable_rds_and_ddb_protection(region: str) -> None:
    db_info = aws_json(
        ["rds", "describe-db-instances", "--db-instance-identifier", DB_IDENTIFIER],
        region=region,
        check=False,
    )
    if db_info and db_info.get("DBInstances"):
        inst = db_info["DBInstances"][0]
        if inst.get("DeletionProtection"):
            log(f"Disabling DeletionProtection on RDS instance {DB_IDENTIFIER}...")
            run(
                [
                    "aws",
                    "rds",
                    "modify-db-instance",
                    "--db-instance-identifier",
                    DB_IDENTIFIER,
                    "--no-deletion-protection",
                    "--apply-immediately",
                    "--region",
                    region,
                ],
                check=True,
                capture=True,
            )
            for _ in range(30):
                cur = aws_json(
                    ["rds", "describe-db-instances", "--db-instance-identifier", DB_IDENTIFIER],
                    region=region,
                    check=False,
                )
                if not cur or not cur.get("DBInstances") or not cur["DBInstances"][0].get("DeletionProtection"):
                    break
                time.sleep(5)
        log(f"RDS DeletionProtection is disabled for {DB_IDENTIFIER}.")

    ddb_info = aws_json(
        ["dynamodb", "describe-table", "--table-name", DDB_TABLE],
        region=region,
        check=False,
    )
    if ddb_info and ddb_info.get("Table", {}).get("DeletionProtectionEnabled"):
        log(f"Disabling DeletionProtection on DynamoDB table {DDB_TABLE}...")
        run(
            [
                "aws",
                "dynamodb",
                "update-table",
                "--table-name",
                DDB_TABLE,
                "--no-deletion-protection-enabled",
                "--region",
                region,
            ],
            check=True,
            capture=True,
        )


def unlock_terraform_dir(src: Path, dst: Path) -> None:
    shutil.copytree(src, dst, ignore=shutil.ignore_patterns(".terraform", "terraform.tfstate*"))
    for tf_file in dst.rglob("*.tf"):
        txt = tf_file.read_text(encoding="utf-8")
        txt = re.sub(r"prevent_destroy\s*=\s*true", "prevent_destroy = false", txt)
        txt = re.sub(r"deletion_protection\s*=\s*true", "deletion_protection = false", txt)
        txt = re.sub(r"skip_final_snapshot\s*=\s*false", "skip_final_snapshot = true", txt)
        txt = re.sub(r"deletion_protection_enabled\s*=\s*true", "deletion_protection_enabled = false", txt)
        txt = re.sub(r"force_destroy\s*=\s*false", "force_destroy = true", txt)
        txt = re.sub(r"force_delete\s*=\s*false", "force_delete = true", txt)
        tf_file.write_text(txt, encoding="utf-8")


def ensure_kubectl_for_cluster(region: str) -> tuple[bool, str | None]:
    cluster = aws_json(["eks", "describe-cluster", "--name", CLUSTER_NAME], region=region, check=False)
    if not cluster or not cluster.get("cluster"):
        return False, None
    c = cluster["cluster"]
    vpc_id = (c.get("resourcesVpcConfig") or {}).get("vpcId")
    run(["aws", "eks", "update-kubeconfig", "--name", CLUSTER_NAME, "--region", region], check=False, capture=True)
    probe = run(["kubectl", "get", "ns", "--request-timeout=10s"], check=False, capture=True)
    if probe.returncode == 0:
        return True, vpc_id

    # If endpoint is private-only, try allowing the current runner IP /32 temporarily if possible.
    vpc_cfg = c.get("resourcesVpcConfig") or {}
    if not vpc_cfg.get("endpointPublicAccess"):
        try:
            with urllib.request.urlopen("https://checkip.amazonaws.com", timeout=5) as resp:
                my_ip = resp.read().decode("utf-8").strip()
            cidr = f"{my_ip}/32"
            log(f"EKS endpoint is private; temporarily enabling public access for {cidr} to clean K8s LBs/PVCs...")
            run(
                [
                    "aws",
                    "eks",
                    "update-cluster-config",
                    "--name",
                    CLUSTER_NAME,
                    "--resources-vpc-config",
                    f"endpointPublicAccess=true,endpointPrivateAccess=true,publicAccessCidrs={cidr}",
                    "--region",
                    region,
                ],
                check=False,
                capture=True,
            )
            for _ in range(36):
                cur = aws_json(["eks", "describe-cluster", "--name", CLUSTER_NAME], region=region, check=False)
                if cur and cur["cluster"].get("status") == "ACTIVE":
                    break
                time.sleep(10)
            run(["aws", "eks", "update-kubeconfig", "--name", CLUSTER_NAME, "--region", region], check=False, capture=True)
            probe2 = run(["kubectl", "get", "ns", "--request-timeout=10s"], check=False, capture=True)
            return probe2.returncode == 0, vpc_id
        except Exception as exc:
            log(f"Could not open temporary EKS access: {exc}")
    return False, vpc_id


def cleanup_k8s_and_load_balancers(region: str, vpc_id: str | None) -> None:
    reachable, detected_vpc = ensure_kubectl_for_cluster(region)
    vpc_id = vpc_id or detected_vpc
    if reachable:
        log("Removing Argo CD Applications, Ingresses, LoadBalancer Services, and PVCs...")
        run(["kubectl", "-n", "argocd", "delete", "applications.argoproj.io", "--all", "--wait=false"], check=False, capture=True)
        apps_res = run(["kubectl", "-n", "argocd", "get", "applications.argoproj.io", "-o", "name"], check=False, capture=True)
        for app_name in (apps_res.stdout or "").splitlines():
            if app_name.strip():
                run(
                    ["kubectl", "-n", "argocd", "patch", app_name.strip(), "--type=merge", "-p", '{"metadata":{"finalizers":null}}'],
                    check=False,
                    capture=True,
                )
        run(["kubectl", "delete", "ingress", "--all", "-A", "--timeout=60s"], check=False, capture=True)
        svc_res = run(
            ["kubectl", "get", "svc", "-A", "-o", "json"],
            check=False,
            capture=True,
        )
        if svc_res.returncode == 0 and svc_res.stdout:
            for item in json.loads(svc_res.stdout).get("items", []):
                if item.get("spec", {}).get("type") == "LoadBalancer":
                    ns = item["metadata"]["namespace"]
                    name = item["metadata"]["name"]
                    log(f"Deleting LoadBalancer Service {ns}/{name}...")
                    run(["kubectl", "-n", ns, "delete", "svc", name, "--timeout=90s"], check=False, capture=True)
        for ns in ("maintai", "monitoring", "argo", "argo-events"):
            run(["kubectl", "-n", ns, "delete", "pvc", "--all", "--timeout=90s"], check=False, capture=True)

    # AWS-level ELBv2 / orphan TargetGroup cleanup inside cluster VPC
    if vpc_id:
        lbs = aws_json(["elbv2", "describe-load-balancers"], region=region, check=False) or {}
        cluster_lbs = [lb["LoadBalancerArn"] for lb in lbs.get("LoadBalancers", []) if lb.get("VpcId") == vpc_id]
        for arn in cluster_lbs:
            log(f"Waiting/deleting remaining ELBv2 {arn} in VPC {vpc_id}...")
            run(["aws", "elbv2", "delete-load-balancer", "--load-balancer-arn", arn, "--region", region], check=False, capture=True)
        if cluster_lbs:
            for _ in range(24):
                cur_lbs = aws_json(["elbv2", "describe-load-balancers"], region=region, check=False) or {}
                rem = [lb for lb in cur_lbs.get("LoadBalancers", []) if lb.get("VpcId") == vpc_id]
                if not rem:
                    break
                time.sleep(10)
        tgs = aws_json(["elbv2", "describe-target-groups"], region=region, check=False) or {}
        for tg in tgs.get("TargetGroups", []):
            if tg.get("VpcId") == vpc_id:
                run(["aws", "elbv2", "delete-target-group", "--target-group-arn", tg["TargetGroupArn"], "--region", region], check=False, capture=True)


def load_tfvars(root: str, tfvars_dir: Path | None) -> dict:
    env_key = f"TFVARS_{root.upper()}_JSON"
    raw = os.environ.get(env_key, "").strip()
    if raw:
        return json.loads(raw)
    if tfvars_dir is not None:
        candidate = tfvars_dir / f"{root}.tfvars.json"
        if candidate.is_file():
            return json.loads(candidate.read_text(encoding="utf-8"))
    return {}


def terraform_destroy_root(
    root_name: str,
    *,
    region: str,
    state_bucket: str,
    state_kms_key_arn: str,
    tfvars: dict,
    unlock_guards: bool = False,
) -> None:
    src_dir = ROOT / "terraform" / root_name
    with tempfile.TemporaryDirectory() as tmp:
        tmp_path = Path(tmp)
        work_dir = tmp_path / root_name
        if unlock_guards:
            unlock_terraform_dir(src_dir, work_dir)
        else:
            shutil.copytree(src_dir, work_dir, ignore=shutil.ignore_patterns(".terraform", "terraform.tfstate*"))
        if root_name == "bootstrap":
            backend_example = work_dir / "backend.tf.example"
            if backend_example.exists() and not (work_dir / "backend.tf").exists():
                (work_dir / "backend.tf").write_text(backend_example.read_text(encoding="utf-8"), encoding="utf-8")

        var_file = tmp_path / "destroy.tfvars.json"
        var_file.write_text(json.dumps(tfvars), encoding="utf-8")
        var_file.chmod(0o600)

        log(f"Initializing Terraform for destroy on terraform/{root_name}...")
        run(
            [
                "terraform",
                f"-chdir={work_dir}",
                "init",
                "-input=false",
                "-lockfile=readonly",
                f"-backend-config=bucket={state_bucket}",
                f"-backend-config=region={region}",
                f"-backend-config=kms_key_id={state_kms_key_arn}",
            ],
            check=True,
        )
        log(f"Running terraform destroy on terraform/{root_name}...")
        run(
            [
                "terraform",
                f"-chdir={work_dir}",
                "destroy",
                "-input=false",
                "-lock-timeout=5m",
                "-auto-approve",
                f"-var-file={var_file}",
            ],
            check=True,
        )


def print_post_destroy_audit(region: str) -> None:
    log("=== Post-Destroy Billing Resource Audit ===")
    checks = [
        ("EKS clusters", ["eks", "list-clusters"], lambda d: len(d.get("clusters", []))),
        ("RDS instances", ["rds", "describe-db-instances"], lambda d: len([x for x in d.get("DBInstances", []) if x.get("DBInstanceIdentifier") == DB_IDENTIFIER])),
        ("Valkey groups", ["elasticache", "describe-replication-groups"], lambda d: len([x for x in d.get("ReplicationGroups", []) if x.get("ReplicationGroupId") == CLUSTER_NAME])),
        ("ELBv2 LBs", ["elbv2", "describe-load-balancers"], lambda d: len(d.get("LoadBalancers", []))),
        ("Available NAT GWs", ["ec2", "describe-nat-gateways", "--filter", "Name=state,Values=available"], lambda d: len(d.get("NatGateways", []))),
        ("Running EC2", ["ec2", "describe-instances", "--filters", "Name=instance-state-name,Values=running"], lambda d: sum(len(r.get("Instances", [])) for r in d.get("Reservations", []))),
    ]
    for label, cmd, count_fn in checks:
        data = aws_json(cmd, region=region, check=False) or {}
        log(f"  {label:<20}: {count_fn(data)}")


def main() -> None:
    parser = argparse.ArgumentParser(description="Safely destroy MaintAI AWS production infrastructure.")
    parser.add_argument("--region", default=os.environ.get("AWS_REGION", "ap-southeast-2"))
    parser.add_argument("--state-bucket", default=os.environ.get("TF_STATE_BUCKET", ""))
    parser.add_argument("--state-kms-key-arn", default=os.environ.get("TF_STATE_KMS_KEY_ARN", ""))
    parser.add_argument("--tfvars-dir", type=Path, default=None)
    parser.add_argument("--destroy-domain", action="store_true", default=os.environ.get("DESTROY_DOMAIN", "false").lower() == "true")
    parser.add_argument("--destroy-bootstrap", action="store_true", default=os.environ.get("DESTROY_BOOTSTRAP", "false").lower() == "true")
    parser.add_argument("--confirm", default=os.environ.get("CONFIRM_DESTROY", ""))
    args = parser.parse_args()

    if args.confirm != REQUIRED_CONFIRM:
        raise SystemExit(f"Refusing to destroy without exact confirmation '{REQUIRED_CONFIRM}'.")
    if not args.state_bucket or not args.state_kms_key_arn:
        raise SystemExit("TF_STATE_BUCKET / --state-bucket and TF_STATE_KMS_KEY_ARN / --state-kms-key-arn are required.")

    identity = aws_json(["sts", "get-caller-identity"], region=args.region)
    account_id = identity["Account"]
    log(f"Authenticated to AWS account {account_id} in region {args.region}.")

    # Phase A: K8s LBs / Argo CD & argocd stack
    argocd_vars = load_tfvars("argocd", args.tfvars_dir)
    if not argocd_vars:
        argocd_vars = {
            "aws_region": args.region,
            "state_bucket": args.state_bucket,
            "state_kms_key_arn": args.state_kms_key_arn,
            "enable_gitops_root": False,
        }
    cleanup_k8s_and_load_balancers(args.region, None)
    if s3_object_exists(args.state_bucket, "maintai-v13/argocd.tfstate", args.region):
        # Update kubeconfig before terraform/argocd destroy initializes Helm/K8s providers.
        run(["aws", "eks", "update-kubeconfig", "--name", CLUSTER_NAME, "--region", args.region], check=False, capture=True)
        terraform_destroy_root(
            "argocd",
            region=args.region,
            state_bucket=args.state_bucket,
            state_kms_key_arn=args.state_kms_key_arn,
            tfvars=argocd_vars,
            unlock_guards=False,
        )
    else:
        log("No maintai-v13/argocd.tfstate found; skipping terraform/argocd destroy.")

    # Phase B: Platform pre-destroy unlocks + destroy
    if s3_object_exists(args.state_bucket, "maintai-v13/platform.tfstate", args.region):
        platform_vars = load_tfvars("platform", args.tfvars_dir)
        if not platform_vars:
            raise SystemExit("TFVARS_PLATFORM_JSON or platform.tfvars.json is required to destroy platform root.")
        disable_rds_and_ddb_protection(args.region)
        for role in DATA_BUCKET_ROLES:
            empty_versioned_bucket(f"{CLUSTER_NAME}-{role}-{account_id}-{args.region}", args.region)
        empty_ecr_repositories(args.region)
        terraform_destroy_root(
            "platform",
            region=args.region,
            state_bucket=args.state_bucket,
            state_kms_key_arn=args.state_kms_key_arn,
            tfvars=platform_vars,
            unlock_guards=True,
        )
    else:
        log("No maintai-v13/platform.tfstate found; skipping terraform/platform destroy.")

    # Phase C: Domain
    if args.destroy_domain and s3_object_exists(args.state_bucket, "maintai-v13/domain.tfstate", args.region):
        domain_vars = load_tfvars("domain", args.tfvars_dir)
        if not domain_vars:
            raise SystemExit("TFVARS_DOMAIN_JSON or domain.tfvars.json is required to destroy domain root.")
        terraform_destroy_root(
            "domain",
            region=args.region,
            state_bucket=args.state_bucket,
            state_kms_key_arn=args.state_kms_key_arn,
            tfvars=domain_vars,
            unlock_guards=False,
        )
    elif args.destroy_domain:
        log("No maintai-v13/domain.tfstate found; skipping terraform/domain destroy.")

    # Phase D: Optional bootstrap (must pull state locally before emptying state bucket)
    if args.destroy_bootstrap and s3_object_exists(args.state_bucket, "maintai-v13/bootstrap.tfstate", args.region):
        bootstrap_vars = load_tfvars("bootstrap", args.tfvars_dir) or {
            "aws_region": args.region,
            "state_bucket_name": args.state_bucket,
        }
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            b_dir = tmp_path / "bootstrap"
            unlock_terraform_dir(ROOT / "terraform/bootstrap", b_dir)
            state_res = run(
                [
                    "aws",
                    "s3",
                    "cp",
                    f"s3://{args.state_bucket}/maintai-v13/bootstrap.tfstate",
                    str(b_dir / "terraform.tfstate"),
                    "--region",
                    args.region,
                ],
                check=True,
                capture=True,
            )
            _ = state_res
            empty_versioned_bucket(args.state_bucket, args.region)
            vf = tmp_path / "bootstrap.tfvars.json"
            vf.write_text(json.dumps(bootstrap_vars), encoding="utf-8")
            run(["terraform", f"-chdir={b_dir}", "init", "-input=false", "-lockfile=readonly"], check=True)
            run(["terraform", f"-chdir={b_dir}", "destroy", "-input=false", "-auto-approve", f"-var-file={vf}"], check=True)
    elif args.destroy_bootstrap:
        log("No maintai-v13/bootstrap.tfstate found; skipping terraform/bootstrap destroy.")

    print_post_destroy_audit(args.region)


if __name__ == "__main__":
    main()
