output "instance_id" {
  description = "GitHub Environment variable EC2_INSTANCE_ID."
  value       = aws_instance.app.id
}

output "app_url" {
  description = "GitHub Environment variable APP_URL."
  value       = "http://${aws_instance.app.public_dns}"
}

output "github_deploy_role_arn" {
  description = "GitHub Environment variable AWS_DEPLOY_ROLE_ARN."
  value       = aws_iam_role.github_deploy.arn
}

output "log_group" {
  value = aws_cloudwatch_log_group.app.name
}
