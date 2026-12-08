resource "aws_security_group" "msk" {
  name_prefix = "${local.name}-msk-"
  description = "Private Amazon MSK SASL/SCRAM TLS and Open Monitoring accessible from EKS nodes only"
  vpc_id      = aws_vpc.this.id
  ingress {
    from_port       = 9096
    to_port         = 9096
    protocol        = "tcp"
    security_groups = [aws_eks_cluster.this.vpc_config[0].cluster_security_group_id]
  }
  ingress {
    from_port       = 11001
    to_port         = 11002
    protocol        = "tcp"
    security_groups = [aws_eks_cluster.this.vpc_config[0].cluster_security_group_id]
  }
  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = [var.vpc_cidr]
  }
}

resource "aws_msk_configuration" "this" {
  name              = "${local.name}-msk-config"
  kafka_versions    = [var.msk_kafka_version]
  server_properties = <<-PROPERTIES
    auto.create.topics.enable=false
    default.replication.factor=3
    min.insync.replicas=2
    num.partitions=12
    unclean.leader.election.enable=false
    log.retention.hours=168
    log.retention.bytes=85899345920
  PROPERTIES
}

resource "aws_msk_cluster" "this" {
  cluster_name           = local.name
  kafka_version          = var.msk_kafka_version
  number_of_broker_nodes = var.msk_broker_nodes

  broker_node_group_info {
    instance_type   = var.msk_instance_type
    client_subnets  = aws_subnet.private[*].id
    security_groups = [aws_security_group.msk.id]
    storage_info {
      ebs_storage_info {
        volume_size = 100
      }
    }
  }

  open_monitoring {
    prometheus {
      jmx_exporter {
        enabled_in_broker = true
      }
      node_exporter {
        enabled_in_broker = true
      }
    }
  }

  encryption_info {
    encryption_at_rest_kms_key_arn = aws_kms_key.data.arn
    encryption_in_transit {
      client_broker = "TLS"
      in_cluster    = true
    }
  }

  client_authentication {
    sasl {
      scram = true
    }
  }

  configuration_info {
    arn      = aws_msk_configuration.this.arn
    revision = aws_msk_configuration.this.latest_revision
  }

  lifecycle {
    prevent_destroy = true
  }
}

# Secret metadata only (AmazonMSK_* prefix required for MSK SCRAM); seed credentials outside Terraform.
resource "aws_secretsmanager_secret" "msk_scram" {
  for_each                = toset(["processing", "business", "ingestion"])
  name                    = "AmazonMSK_${local.name}_${each.value}"
  kms_key_id              = aws_kms_key.data.arn
  recovery_window_in_days = 30
  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_msk_scram_secret_association" "this" {
  cluster_arn     = aws_msk_cluster.this.arn
  secret_arn_list = [for secret in aws_secretsmanager_secret.msk_scram : secret.arn]
}

resource "aws_appautoscaling_target" "msk_storage" {
  max_capacity       = 500
  min_capacity       = 100
  resource_id        = aws_msk_cluster.this.arn
  scalable_dimension = "kafka:broker-storage:VolumeSize"
  service_namespace  = "kafka"
}

resource "aws_appautoscaling_policy" "msk_storage" {
  name               = "${local.name}-msk-storage"
  policy_type        = "TargetTrackingScaling"
  resource_id        = aws_appautoscaling_target.msk_storage.resource_id
  scalable_dimension = aws_appautoscaling_target.msk_storage.scalable_dimension
  service_namespace  = aws_appautoscaling_target.msk_storage.service_namespace

  target_tracking_scaling_policy_configuration {
    predefined_metric_specification {
      predefined_metric_type = "KafkaBrokerStorageUtilization"
    }
    target_value = 70
  }
}

resource "aws_cloudwatch_metric_alarm" "msk_disk_used" {
  alarm_name          = "${local.name}-msk-disk-used-high"
  alarm_description   = "Amazon MSK KafkaDataLogsDiskUsed exceeded 75%"
  comparison_operator = "GreaterThanThreshold"
  evaluation_periods  = 2
  metric_name         = "KafkaDataLogsDiskUsed"
  namespace           = "AWS/Kafka"
  period              = 300
  statistic           = "Maximum"
  threshold           = 75
  dimensions = {
    "Cluster Name" = aws_msk_cluster.this.cluster_name
  }
}

resource "aws_cloudwatch_metric_alarm" "msk_under_replicated" {
  alarm_name          = "${local.name}-msk-under-replicated-partitions"
  alarm_description   = "Amazon MSK UnderReplicatedPartitions exceeded 0"
  comparison_operator = "GreaterThanThreshold"
  evaluation_periods  = 2
  metric_name         = "UnderReplicatedPartitions"
  namespace           = "AWS/Kafka"
  period              = 60
  statistic           = "Maximum"
  threshold           = 0
  dimensions = {
    "Cluster Name" = aws_msk_cluster.this.cluster_name
  }
}
