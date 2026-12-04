data "cloudinit_config" "app" {
  gzip          = true # keeps user data well under the 16 KB limit
  base64_encode = true

  part {
    content_type = "text/x-shellscript"
    content = templatefile("${path.module}/templates/user_data.sh.tftpl", {
      region        = var.region
      log_group     = aws_cloudwatch_log_group.app.name
      app_image     = var.app_image
      app_env       = var.environment
      app_log_level = var.app_log_level
      deploy_script = file("${path.module}/templates/deploy-app.sh")
      health_script = file("${path.module}/../scripts/system_health.sh")
      health_svc    = file("${path.module}/../scripts/systemd/system-health.service")
      health_timer  = file("${path.module}/../scripts/systemd/system-health.timer")
    })
  }
}

resource "aws_instance" "app" {
  ami                    = data.aws_ssm_parameter.al2023.value
  instance_type          = var.instance_type
  subnet_id              = data.aws_subnets.default.ids[0]
  vpc_security_group_ids = [aws_security_group.app.id]
  iam_instance_profile   = aws_iam_instance_profile.instance.name
  user_data_base64       = data.cloudinit_config.app.rendered

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required" # IMDSv2 only
    http_put_response_hop_limit = 1          # containers cannot reach IMDS
  }

  root_block_device {
    volume_type           = "gp3"
    volume_size           = var.root_volume_size_gb
    encrypted             = true
    delete_on_termination = true
  }

  tags = {
    Name = local.name
  }

  lifecycle {
    # A newer AMI or bootstrap script must not silently replace a running
    # server on the next plan; roll those deliberately (-replace).
    ignore_changes = [ami, user_data_base64]
  }
}
