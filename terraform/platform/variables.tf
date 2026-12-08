variable "aws_region" {
  type    = string
  default = "ap-southeast-1"
}
variable "vpc_cidr" {
  type    = string
  default = "10.76.0.0/16"
}
variable "kubernetes_version" {
  type    = string
  default = "1.35"
}
variable "eks_addon_versions" {
  type        = map(string)
  description = "Exact AWS region/Kubernetes-compatible builds, with no most_recent resolution."
  validation {
    condition     = alltrue([for key in ["coredns", "kube-proxy", "vpc-cni", "aws-ebs-csi-driver", "eks-pod-identity-agent"] : can(regex("^v[0-9]+\\.[0-9]+\\.[0-9]+-eksbuild\\.[0-9]+$", var.eks_addon_versions[key]))])
    error_message = "Pin all five add-ons to exact eksbuild versions."
  }
}
variable "node_ami_release_version" {
  type = string
  validation {
    condition     = can(regex("^[0-9]+\\.[0-9]+\\.[0-9]+-[0-9]{8}$", var.node_ami_release_version))
    error_message = "Pin an AL2023 EKS AMI release compatible with the chosen EKS minor."
  }
}
variable "node_instance_types" {
  type    = list(string)
  default = ["m6i.xlarge"]
}
variable "node_desired_size" {
  type    = number
  default = 3
}
variable "node_max_size" {
  type    = number
  default = 12
  validation {
    condition     = var.node_max_size >= 3
    error_message = "EKS general node group max size must be at least 3 for multi-AZ HA."
  }
}
variable "cluster_public_access_cidrs" {
  type        = list(string)
  description = "Reviewed operator and CI runner egress CIDRs. Private endpoint remains enabled."
  validation {
    condition     = length(var.cluster_public_access_cidrs) > 0 && !contains(var.cluster_public_access_cidrs, "0.0.0.0/0")
    error_message = "Provide explicit operator/runner CIDRs."
  }
}
variable "operator_role_arns" {
  type = set(string)
}
variable "terraform_apply_role_arn" {
  type = string
}
variable "github_oidc_provider_arn" {
  type = string
}
variable "github_owner" {
  type    = string
  default = "chiendz11"
}
variable "app_repository" {
  type    = string
  default = "MaintAI"
}
variable "gitops_repository" {
  type    = string
  default = "MaintAI-gitops"
}
variable "postgres_engine_version" {
  type = string
  validation {
    condition     = can(regex("^17\\.[0-9]+$", var.postgres_engine_version))
    error_message = "Pin an exact region-supported PostgreSQL 17 minor."
  }
}
variable "pgvector_extension_version" {
  type = string
}
variable "db_instance_class" {
  type    = string
  default = "db.m7g.large"
}
variable "db_multi_az" {
  type    = bool
  default = true
}
variable "state_bucket" {
  type = string
}
variable "state_kms_key_arn" {
  type = string
}
variable "additional_external_secret_arns" {
  type    = set(string)
  default = []
}
variable "msk_kafka_version" {
  type    = string
  default = "3.7.x"
}
variable "msk_instance_type" {
  type    = string
  default = "kafka.m7g.large"
}
variable "msk_broker_nodes" {
  type    = number
  default = 3
  validation {
    condition     = var.msk_broker_nodes >= 3 && var.msk_broker_nodes % 3 == 0
    error_message = "MSK broker count must be a multiple of 3 across the 3 AZ subnets."
  }
}
variable "cognito_domain_prefix" {
  type    = string
  default = ""
}
variable "mqtt_ingress_cidrs" {
  type    = list(string)
  default = []
  validation {
    condition     = !contains(var.mqtt_ingress_cidrs, "0.0.0.0/0")
    error_message = "Restrict MQTT ingress to explicit edge/simulator CIDRs instead of 0.0.0.0/0."
  }
}
variable "cache_node_type" {
  type    = string
  default = "cache.r7g.large"
}
variable "cache_engine_version" {
  type    = string
  default = "8.0"
}
variable "cache_num_cache_clusters" {
  type    = number
  default = 2
}
variable "cache_auth_token" {
  type        = string
  description = "Valkey/Redis AUTH token managed in Secrets Manager (maintai/v13/production/business-redis) and supplied out-of-band on apply/rotation."
  sensitive   = true
  default     = null
}
