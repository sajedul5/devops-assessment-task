locals {
  name = "${var.project}-${var.environment}"
}

# The default VPC is enough for a single instance (the task allows it). A real
# production setup would use a dedicated VPC with private subnets behind an ALB.
data "aws_vpc" "default" {
  default = true
}

data "aws_subnets" "default" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.default.id]
  }
  filter {
    name   = "default-for-az"
    values = ["true"]
  }
}

# Latest Amazon Linux 2023 AMI, resolved at plan time (no hardcoded AMI IDs).
data "aws_ssm_parameter" "al2023" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
}

# ---------------- Security group ----------------
# Inbound: only HTTP (80) to the app. No SSH: shell access and deploys go
# through SSM Session Manager / Run Command.
# Outbound: only HTTPS (443) - image pulls (ghcr.io), dnf repos, SSM and
# CloudWatch endpoints. DNS to the VPC resolver is not filtered by SGs.
resource "aws_security_group" "app" {
  name        = "${local.name}-app"
  description = "${local.name}: HTTP in, HTTPS out"
  vpc_id      = data.aws_vpc.default.id
}

resource "aws_vpc_security_group_ingress_rule" "http" {
  for_each          = toset(var.allowed_http_cidrs)
  security_group_id = aws_security_group.app.id
  description       = "HTTP to app"
  ip_protocol       = "tcp"
  from_port         = 80
  to_port           = 80
  cidr_ipv4         = each.value
}

resource "aws_vpc_security_group_egress_rule" "https" {
  security_group_id = aws_security_group.app.id
  description       = "HTTPS out (registry, packages, AWS APIs)"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  cidr_ipv4         = "0.0.0.0/0"
}

# ---------------- Logs ----------------
resource "aws_cloudwatch_log_group" "app" {
  name              = "/${var.project}/${var.environment}/app"
  retention_in_days = var.log_retention_days
}
