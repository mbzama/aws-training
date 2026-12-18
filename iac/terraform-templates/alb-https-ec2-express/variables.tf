variable "aws_region" {
  description = "AWS region to deploy resources into"
  type        = string
  default     = "us-east-1"
}

variable "name_prefix" {
  description = "Prefix for resource names (also used for ALB/TG naming)"
  type        = string
  default     = "express-api"

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,20}$", var.name_prefix))
    error_message = "Lowercase letters, digits and hyphens only, 2-21 chars, starting with a letter (ALB and target group names are length-limited)."
  }
}

variable "ec2_instance_type" {
  description = "EC2 instance type. Allowed: t2/t3/t3a micro|small|medium"
  type        = string
  default     = "t3.small"

  validation {
    condition     = contains(["t2.micro", "t2.small", "t2.medium", "t3.micro", "t3.small", "t3.medium", "t3a.micro", "t3a.small", "t3a.medium"], var.ec2_instance_type)
    error_message = "Allowed values: t2/t3/t3a micro|small|medium only."
  }
}

variable "app_port" {
  description = "Port the Express API listens on over HTTPS (the ALB -> EC2 hop)"
  type        = number
  default     = 8860
}

variable "allowed_client_cidr" {
  description = "CIDR allowed to reach the ALB on 443/80. Narrow this to your own IP for a private demo."
  type        = string
  default     = "0.0.0.0/0"
}

variable "enable_http_redirect" {
  description = "Also create a port 80 listener that 301-redirects to HTTPS"
  type        = bool
  default     = true
}

variable "enable_instance_connect" {
  description = "Open port 22 so you can shell in from the console with EC2 Instance Connect"
  type        = bool
  default     = true
}

variable "instance_connect_cidr" {
  description = "CIDR allowed to SSH when enable_instance_connect is true. EC2 Instance Connect in us-east-1 comes from 18.206.107.24/29."
  type        = string
  default     = "18.206.107.24/29"
}
