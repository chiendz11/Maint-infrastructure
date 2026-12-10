# Edge MQTTS (TCP 8883) perimeter for EMQX NLB Service in EKS.
resource "aws_security_group" "emqx_nlb" {
  name_prefix = "${local.name}-emqx-nlb-"
  description = "Restrict inbound MQTTS 8883 traffic to reviewed edge/simulator CIDRs"
  vpc_id      = aws_vpc.this.id

  dynamic "ingress" {
    for_each = length(var.mqtt_ingress_cidrs) > 0 ? [var.mqtt_ingress_cidrs] : []
    content {
      from_port   = 8883
      to_port     = 8883
      protocol    = "tcp"
      cidr_blocks = ingress.value
    }
  }

  egress {
    from_port   = 8883
    to_port     = 8883
    protocol    = "tcp"
    cidr_blocks = [var.vpc_cidr]
  }

  egress {
    from_port   = 18083
    to_port     = 18083
    protocol    = "tcp"
    cidr_blocks = [var.vpc_cidr]
  }
}

resource "aws_security_group_rule" "eks_cluster_emqx_mqtts_from_nlb" {
  type                     = "ingress"
  from_port                = 8883
  to_port                  = 8883
  protocol                 = "tcp"
  security_group_id        = aws_eks_cluster.this.vpc_config[0].cluster_security_group_id
  source_security_group_id = aws_security_group.emqx_nlb.id
  description              = "Allow MQTTS 8883 from EMQX NLB security group to EKS worker pods"
}

resource "aws_security_group_rule" "eks_cluster_emqx_health_from_nlb" {
  type                     = "ingress"
  from_port                = 18083
  to_port                  = 18083
  protocol                 = "tcp"
  security_group_id        = aws_eks_cluster.this.vpc_config[0].cluster_security_group_id
  source_security_group_id = aws_security_group.emqx_nlb.id
  description              = "Allow NLB HTTP /status health checks on port 18083 to EMQX pods"
}
