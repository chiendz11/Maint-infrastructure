locals {
  service_accounts = {
    external-secrets   = "external-secrets:external-secrets"
    external-dns       = "external-dns:external-dns"
    load-balancer      = "kube-system:aws-load-balancer-controller"
    cluster-autoscaler = "kube-system:cluster-autoscaler"
    ebs-csi            = "kube-system:ebs-csi-controller-sa"
    fluent-bit         = "monitoring:aws-for-fluent-bit"
    otel-collector     = "monitoring:opentelemetry-collector"
    sqs-events         = "argo-events:sqs-eventsource"
    training           = "argo:maintai-training"
    image-updater      = "argocd:argocd-image-updater-controller"
    mlflow             = "maintai:mlflow"
    ml-service         = "maintai:ml-service"
    drift-worker       = "maintai:drift-worker"
    storage-consumer   = "maintai:storage-consumer"
    rag-service        = "maintai:rag-service"
    business-api       = "maintai:business-api"
    business-consumer  = "maintai:business-consumer"
    business-worker    = "maintai:business-worker"
    redpanda-connect   = "maintai:redpanda-connect"
  }
}
resource "aws_iam_role" "workload" {
  for_each = local.service_accounts
  name     = "${local.name}-${each.key}"
  assume_role_policy = jsonencode({ Version = "2012-10-17", Statement = [{
    Effect    = "Allow"
    Action    = ["sts:AssumeRole", "sts:TagSession"]
    Principal = { Service = "pods.eks.amazonaws.com" }
  }] })
}
resource "aws_eks_pod_identity_association" "workload" {
  for_each        = local.service_accounts
  cluster_name    = aws_eks_cluster.this.name
  namespace       = split(":", each.value)[0]
  service_account = split(":", each.value)[1]
  role_arn        = aws_iam_role.workload[each.key].arn
}
resource "aws_iam_role_policy_attachment" "ebs" {
  role       = aws_iam_role.workload["ebs-csi"].name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy"
}
resource "aws_iam_role_policy" "alb" {
  role   = aws_iam_role.workload["load-balancer"].id
  policy = file("${path.module}/policies/aws-load-balancer-controller-v2.14.0.json")
}
resource "aws_iam_role_policy" "dns" {
  role = aws_iam_role.workload["external-dns"].id
  policy = jsonencode({ Version = "2012-10-17", Statement = [
    { Effect = "Allow", Action = ["route53:ChangeResourceRecordSets"], Resource = data.terraform_remote_state.domain.outputs.hosted_zone_arn },
    { Effect = "Allow", Action = ["route53:ListHostedZones", "route53:ListHostedZonesByName", "route53:ListResourceRecordSets", "route53:ListTagsForResource"], Resource = "*" }
  ] })
}
resource "aws_iam_role_policy" "secrets" {
  role = aws_iam_role.workload["external-secrets"].id
  policy = jsonencode({ Version = "2012-10-17", Statement = [
    { Effect = "Allow", Action = ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"], Resource = concat([for secret in aws_secretsmanager_secret.runtime : secret.arn], [aws_db_instance.this.master_user_secret[0].secret_arn], tolist(var.additional_external_secret_arns)) },
    { Effect = "Allow", Action = ["ssm:GetParameter", "ssm:GetParameters", "ssm:GetParametersByPath"], Resource = "arn:aws:ssm:${var.aws_region}:${data.aws_caller_identity.current.account_id}:parameter/maintai/*" },
    { Effect = "Allow", Action = ["kms:Decrypt", "kms:DescribeKey"], Resource = aws_kms_key.data.arn }
  ] })
}
resource "aws_iam_role_policy" "sqs" {
  role   = aws_iam_role.workload["sqs-events"].id
  policy = jsonencode({ Version = "2012-10-17", Statement = [{ Effect = "Allow", Action = ["sqs:ReceiveMessage", "sqs:DeleteMessage", "sqs:ChangeMessageVisibility", "sqs:GetQueueAttributes", "sqs:GetQueueUrl"], Resource = aws_sqs_queue.dataset.arn }] })
}
resource "aws_iam_role_policy" "cluster_autoscaler" {
  role = aws_iam_role.workload["cluster-autoscaler"].id
  policy = jsonencode({ Version = "2012-10-17", Statement = [
    { Effect = "Allow", Action = ["autoscaling:DescribeAutoScalingGroups", "autoscaling:DescribeAutoScalingInstances", "autoscaling:DescribeLaunchConfigurations", "autoscaling:DescribeScalingActivities", "autoscaling:DescribeTags", "ec2:DescribeImages", "ec2:DescribeInstanceTypes", "ec2:DescribeLaunchTemplateVersions", "ec2:GetInstanceTypesFromInstanceRequirements", "eks:DescribeNodegroup"], Resource = "*" },
    { Effect = "Allow", Action = ["autoscaling:SetDesiredCapacity", "autoscaling:TerminateInstanceInAutoScalingGroup"], Resource = "*", Condition = { StringEquals = { "aws:ResourceTag/eks:cluster-name" = aws_eks_cluster.this.name } } }
  ] })
}
resource "aws_iam_role_policy" "fluent_bit" {
  role   = aws_iam_role.workload["fluent-bit"].id
  policy = jsonencode({ Version = "2012-10-17", Statement = [{ Effect = "Allow", Action = ["logs:CreateLogGroup", "logs:CreateLogStream", "logs:PutLogEvents", "logs:DescribeLogGroups", "logs:DescribeLogStreams"], Resource = "arn:aws:logs:${var.aws_region}:${data.aws_caller_identity.current.account_id}:log-group:/aws/eks/${local.name}/*" }] })
}
resource "aws_iam_role_policy" "otel_collector" {
  role = aws_iam_role.workload["otel-collector"].id
  policy = jsonencode({ Version = "2012-10-17", Statement = [
    { Effect = "Allow", Action = ["xray:PutTraceSegments", "xray:PutTelemetryRecords", "xray:GetSamplingRules", "xray:GetSamplingTargets"], Resource = "*" },
    { Effect = "Allow", Action = ["cloudwatch:PutMetricData"], Resource = "*" }
  ] })
}
locals {
  s3_grants = {
    ml-service       = { read = ["${aws_s3_bucket.data["artifacts"].arn}/models/*"], write = [] }
    drift-worker     = { read = ["${aws_s3_bucket.data["datasets"].arn}/curated/*", "${aws_s3_bucket.data["artifacts"].arn}/models/*", "${aws_s3_bucket.data["drift"].arn}/*"], write = ["${aws_s3_bucket.data["artifacts"].arn}/drift-reports/*", "${aws_s3_bucket.data["drift"].arn}/*"] }
    business-api     = { read = ["${aws_s3_bucket.data["drift"].arn}/*"], write = [] }
    business-worker  = { read = ["${aws_s3_bucket.data["drift"].arn}/*"], write = [] }
    storage-consumer = { read = ["${aws_s3_bucket.data["raw"].arn}/raw-sensor/*", "${aws_s3_bucket.data["raw"].arn}/raw-catalog/*"], write = ["${aws_s3_bucket.data["raw"].arn}/raw-sensor/*", "${aws_s3_bucket.data["raw"].arn}/raw-catalog/*"] }
    rag-service      = { read = ["${aws_s3_bucket.data["knowledge"].arn}/manuals/*"], write = [] }
    training         = { read = ["${aws_s3_bucket.data["datasets"].arn}/datasets/*", "${aws_s3_bucket.data["datasets"].arn}/curated/*", "${aws_s3_bucket.data["artifacts"].arn}/models/*"], write = ["${aws_s3_bucket.data["artifacts"].arn}/models/*", "${aws_s3_bucket.data["artifacts"].arn}/training/*"] }
    mlflow           = { read = ["${aws_s3_bucket.data["artifacts"].arn}/mlflow/*"], write = ["${aws_s3_bucket.data["artifacts"].arn}/mlflow/*"] }
  }
}
resource "aws_iam_role_policy" "s3" {
  for_each = local.s3_grants
  role     = aws_iam_role.workload[each.key].id
  policy = jsonencode({ Version = "2012-10-17", Statement = concat([
    { Effect = "Allow", Action = ["s3:GetObject", "s3:GetObjectVersion"], Resource = each.value.read },
    { Effect = "Allow", Action = ["kms:Decrypt", "kms:DescribeKey"], Resource = [aws_kms_key.data.arn] }
    ], length(each.value.write) == 0 ? tolist([]) : tolist([
      { Effect = "Allow", Action = ["s3:PutObject"], Resource = each.value.write },
      { Effect = "Allow", Action = ["kms:Encrypt", "kms:GenerateDataKey"], Resource = [aws_kms_key.data.arn] }
  ])) })
}
resource "aws_iam_role_policy" "mlflow_list" {
  role   = aws_iam_role.workload["mlflow"].id
  policy = jsonencode({ Version = "2012-10-17", Statement = [{ Effect = "Allow", Action = ["s3:ListBucket"], Resource = aws_s3_bucket.data["artifacts"].arn, Condition = { StringLike = { "s3:prefix" = ["mlflow", "mlflow/*"] } } }] })
}
resource "aws_iam_role_policy" "storage_raw_bucket" {
  role   = aws_iam_role.workload["storage-consumer"].id
  policy = jsonencode({ Version = "2012-10-17", Statement = [{ Effect = "Allow", Action = ["s3:ListBucket", "s3:GetBucketVersioning"], Resource = aws_s3_bucket.data["raw"].arn }] })
}
resource "aws_iam_role_policy" "drift_list" {
  for_each = toset(["business-api", "business-worker", "drift-worker"])
  role     = aws_iam_role.workload[each.key].id
  policy   = jsonencode({ Version = "2012-10-17", Statement = [{ Effect = "Allow", Action = ["s3:ListBucket"], Resource = aws_s3_bucket.data["drift"].arn, Condition = { StringLike = { "s3:prefix" = ["drift-reports/*", "drift-report-manifests/*"] } } }] })
}
resource "aws_iam_role_policy" "image_updater_ecr" {
  role = aws_iam_role.workload["image-updater"].id
  policy = jsonencode({ Version = "2012-10-17", Statement = [
    { Effect = "Allow", Action = ["ecr:GetAuthorizationToken"], Resource = "*" },
    { Effect = "Allow", Action = ["ecr:BatchCheckLayerAvailability", "ecr:GetDownloadUrlForLayer", "ecr:BatchGetImage", "ecr:DescribeImages", "ecr:ListImages"], Resource = [for repo in aws_ecr_repository.workload : repo.arn] }
  ] })
}
resource "aws_iam_role_policy" "training_ledger" {
  for_each = toset(["training"])
  role     = aws_iam_role.workload[each.value].id
  policy   = jsonencode({ Version = "2012-10-17", Statement = [{ Effect = "Allow", Action = ["dynamodb:GetItem", "dynamodb:PutItem", "dynamodb:UpdateItem"], Resource = aws_dynamodb_table.training.arn }] })
}
locals {
  publishers = {
    app = { repository = var.app_repository, components = tolist(local.components) }
  }
}
resource "aws_iam_role" "publisher" {
  for_each           = local.publishers
  name               = "${local.name}-${each.key}-publisher"
  assume_role_policy = jsonencode({ Version = "2012-10-17", Statement = [{ Effect = "Allow", Action = "sts:AssumeRoleWithWebIdentity", Principal = { Federated = var.github_oidc_provider_arn }, Condition = { StringEquals = { "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com", "token.actions.githubusercontent.com:sub" = "repo:${var.github_owner}/${each.value.repository}:environment:prod" } } }] })
}
resource "aws_iam_role_policy" "publisher" {
  for_each = local.publishers
  role     = aws_iam_role.publisher[each.key].id
  policy = jsonencode({ Version = "2012-10-17", Statement = [
    { Effect = "Allow", Action = ["ecr:GetAuthorizationToken"], Resource = "*" },
    { Effect = "Allow", Action = ["ecr:BatchCheckLayerAvailability", "ecr:CompleteLayerUpload", "ecr:GetDownloadUrlForLayer", "ecr:InitiateLayerUpload", "ecr:PutImage", "ecr:UploadLayerPart", "ecr:BatchGetImage", "ecr:DescribeImages"], Resource = [for component in each.value.components : aws_ecr_repository.workload[component].arn] }
  ] })
}
resource "aws_iam_role" "gitops_reader" {
  name               = "${local.name}-gitops-reader"
  assume_role_policy = jsonencode({ Version = "2012-10-17", Statement = [{ Effect = "Allow", Action = "sts:AssumeRoleWithWebIdentity", Principal = { Federated = var.github_oidc_provider_arn }, Condition = { StringEquals = { "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com", "token.actions.githubusercontent.com:sub" = "repo:${var.github_owner}/${var.gitops_repository}:ref:refs/heads/main" } } }] })
}
resource "aws_iam_role_policy" "gitops_reader" {
  role = aws_iam_role.gitops_reader.id
  policy = jsonencode({ Version = "2012-10-17", Statement = [
    { Effect = "Allow", Action = ["s3:GetObjectVersion"], Resource = ["${aws_s3_bucket.data["artifacts"].arn}/models/*", "${aws_s3_bucket.data["artifacts"].arn}/training/*"] },
    { Effect = "Allow", Action = ["kms:Decrypt"], Resource = aws_kms_key.data.arn },
    { Effect = "Allow", Action = ["ecr:GetAuthorizationToken"], Resource = "*" },
    { Effect = "Allow", Action = ["ecr:BatchGetImage", "ecr:GetDownloadUrlForLayer", "ecr:DescribeImages"], Resource = [for repo in aws_ecr_repository.workload : repo.arn] }
  ] })
}

resource "aws_iam_role" "dataset_publisher" {
  name               = "${local.name}-dataset-publisher"
  assume_role_policy = jsonencode({ Version = "2012-10-17", Statement = [{ Effect = "Allow", Action = "sts:AssumeRoleWithWebIdentity", Principal = { Federated = var.github_oidc_provider_arn }, Condition = { StringEquals = { "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com", "token.actions.githubusercontent.com:sub" = "repo:${var.github_owner}/${var.app_repository}:environment:prod" } } }] })
}
resource "aws_iam_role_policy" "dataset_publisher" {
  role = aws_iam_role.dataset_publisher.id
  policy = jsonencode({ Version = "2012-10-17", Statement = [
    { Effect = "Allow", Action = ["s3:PutObject", "s3:GetObjectVersion"], Resource = ["${aws_s3_bucket.data["datasets"].arn}/datasets/*", "${aws_s3_bucket.data["datasets"].arn}/curated/*"] },
    { Effect = "Allow", Action = ["sqs:SendMessage"], Resource = aws_sqs_queue.dataset.arn },
    { Effect = "Allow", Action = ["kms:Decrypt", "kms:Encrypt", "kms:GenerateDataKey"], Resource = aws_kms_key.data.arn }
  ] })
}
