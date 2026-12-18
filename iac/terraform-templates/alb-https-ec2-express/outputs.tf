output "aws_region" {
  description = "Region the stack is deployed in (read by setup-infra.sh and deploy-app.sh)"
  value       = var.aws_region
}

output "default_vpc_id" {
  description = "Auto-detected default VPC ID"
  value       = data.aws_vpc.default.id
}

output "alb_dns_name" {
  description = "ALB DNS name"
  value       = aws_lb.main.dns_name
}

output "api_base_url" {
  description = "Base URL of the API (self-signed cert, so pass -k to curl)"
  value       = "https://${aws_lb.main.dns_name}"
}

output "health_check_command" {
  description = "Verify the full ALB -> EC2 HTTPS flow"
  value       = "curl -k https://${aws_lb.main.dns_name}/health"
}

output "info_command" {
  description = "Show which instance served the request and what the ALB forwarded"
  value       = "curl -k https://${aws_lb.main.dns_name}/api/info"
}

output "ec2_instance_id" {
  description = "EC2 instance running the Express API"
  value       = aws_instance.app.id
}

output "ec2_public_ip" {
  description = "EC2 public IP (not reachable on the app port - the SG only allows the ALB)"
  value       = aws_instance.app.public_ip
}

output "app_port" {
  description = "Port Express serves HTTPS on, and the target group's port"
  value       = var.app_port
}

output "target_group_arn" {
  description = "Target group ARN (check target health here if the API 502s)"
  value       = aws_lb_target_group.app.arn
}

output "alb_certificate_arn" {
  description = "ACM ARN of the imported self-signed ALB certificate"
  value       = aws_acm_certificate.alb.arn
}

output "ec2_connect_info" {
  description = "How to reach the instance for troubleshooting"
  value       = "aws ssm start-session --target ${aws_instance.app.id} --region ${var.aws_region}  (then: journalctl -u express-api -f)"
}
