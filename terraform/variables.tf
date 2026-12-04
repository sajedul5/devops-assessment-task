variable "project" {
  description = "Name prefix for all resources."
  type        = string
  default     = "devops-task"
}

variable "environment" {
  description = "Deployment environment."
  type        = string
  validation {
    condition     = contains(["staging", "production"], var.environment)
    error_message = "environment must be staging or production."
  }
}

variable "region" {
  type    = string
  default = "ap-southeast-1"
}

variable "instance_type" {
  description = "EC2 instance type (t3.micro is Free Tier eligible)."
  type        = string
  default     = "t3.micro"
}

variable "root_volume_size_gb" {
  type    = number
  default = 16
}

variable "app_image" {
  description = "Initial container image. Later releases are rolled out by CI via SSM."
  type        = string
  default     = "ghcr.io/sajedul5/devops-assessment-task:1.0.0"
}

variable "app_log_level" {
  type    = string
  default = "INFO"
}

variable "allowed_http_cidrs" {
  description = "CIDRs allowed to reach the app on port 80."
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "log_retention_days" {
  description = "CloudWatch Logs retention for container logs."
  type        = number
  default     = 14
}

variable "github_repository" {
  description = "owner/repo allowed to assume the deploy role through GitHub OIDC."
  type        = string
  default     = "sajedul5/devops-assessment-task"
}
