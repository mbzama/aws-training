# ---------------------------------------------------------------------------
# Flow:  client --HTTPS:443--> ALB --HTTPS:${var.app_port}--> EC2 (Express)
#
# TLS is terminated at the ALB with an ACM certificate and re-established on
# the way to the instance, where Express serves HTTPS itself.
# ---------------------------------------------------------------------------

data "aws_vpc" "default" {
  default = true
}

data "aws_subnets" "default" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.default.id]
  }
  filter {
    name   = "defaultForAz"
    values = ["true"]
  }
}

# Latest Amazon Linux 2023 AMI via SSM Parameter Store
data "aws_ssm_parameter" "al2023_ami" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
}

locals {
  app_source_dir = "${path.module}/../../../apps/alb-https-ec2-express"

  # Wildcard matching the ALB's generated DNS name, e.g.
  # express-api-alb-1234567890.us-east-1.elb.amazonaws.com
  alb_cert_common_name = "*.${var.aws_region}.elb.amazonaws.com"
}

# ---------------------------------------------------------------------------
# ALB certificate — self-signed, imported into ACM
#
# Self-signed means clients must skip verification (curl -k, browser warning).
# Swap aws_lb_listener.https.certificate_arn for a real ACM cert when you have
# a domain.
# ---------------------------------------------------------------------------

resource "tls_private_key" "alb" {
  algorithm = "RSA"
  rsa_bits  = 2048
}

resource "tls_self_signed_cert" "alb" {
  private_key_pem = tls_private_key.alb.private_key_pem

  subject {
    common_name  = local.alb_cert_common_name
    organization = "AWS Training"
  }

  dns_names             = [local.alb_cert_common_name]
  validity_period_hours = 8760 # 1 year

  allowed_uses = [
    "key_encipherment",
    "digital_signature",
    "server_auth",
  ]
}

resource "aws_acm_certificate" "alb" {
  private_key      = tls_private_key.alb.private_key_pem
  certificate_body = tls_self_signed_cert.alb.cert_pem

  lifecycle {
    create_before_destroy = true
  }

  tags = {
    Name = "${var.name_prefix}-alb-cert"
  }
}

# ---------------------------------------------------------------------------
# Security groups
# ---------------------------------------------------------------------------

resource "aws_security_group" "alb" {
  name        = "${var.name_prefix}-alb-sg"
  description = "ALB - HTTPS (443) from clients"
  vpc_id      = data.aws_vpc.default.id

  ingress {
    description = "HTTPS from clients"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = [var.allowed_client_cidr]
  }

  dynamic "ingress" {
    for_each = var.enable_http_redirect ? [1] : []
    content {
      description = "HTTP from clients (redirected to HTTPS)"
      from_port   = 80
      to_port     = 80
      protocol    = "tcp"
      cidr_blocks = [var.allowed_client_cidr]
    }
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "${var.name_prefix}-alb-sg"
  }
}

resource "aws_security_group" "ec2" {
  name        = "${var.name_prefix}-ec2-sg"
  description = "EC2 - app port from the ALB only"
  vpc_id      = data.aws_vpc.default.id

  ingress {
    description     = "App HTTPS from ALB only"
    from_port       = var.app_port
    to_port         = var.app_port
    protocol        = "tcp"
    security_groups = [aws_security_group.alb.id]
  }

  dynamic "ingress" {
    for_each = var.enable_instance_connect ? [1] : []
    content {
      description = "SSH via EC2 Instance Connect"
      from_port   = 22
      to_port     = 22
      protocol    = "tcp"
      cidr_blocks = [var.instance_connect_cidr]
    }
  }

  egress {
    description = "Outbound for dnf and npm"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "${var.name_prefix}-ec2-sg"
  }
}

# ---------------------------------------------------------------------------
# EC2 instance running the Express API
# ---------------------------------------------------------------------------

resource "aws_iam_role" "ec2" {
  name        = "${var.name_prefix}-ec2-role"
  description = "EC2 Instance Connect and SSM access for ${var.name_prefix}"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "ec2_instance_connect" {
  role       = aws_iam_role.ec2.name
  policy_arn = "arn:aws:iam::aws:policy/EC2InstanceConnect"
}

resource "aws_iam_role_policy_attachment" "ssm" {
  role       = aws_iam_role.ec2.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_instance_profile" "ec2" {
  name = "${var.name_prefix}-ec2-profile"
  role = aws_iam_role.ec2.name
}

resource "aws_instance" "app" {
  ami                    = data.aws_ssm_parameter.al2023_ami.value
  instance_type          = var.ec2_instance_type
  iam_instance_profile   = aws_iam_instance_profile.ec2.name
  subnet_id              = sort(data.aws_subnets.default.ids)[0]
  vpc_security_group_ids = [aws_security_group.ec2.id]

  metadata_options {
    http_tokens   = "required" # IMDSv2 only
    http_endpoint = "enabled"
  }

  root_block_device {
    volume_size           = 20
    volume_type           = "gp3"
    encrypted             = true
    delete_on_termination = true
  }

  # The app source lives in apps/alb-https-ec2-express and is baked in here, so
  # a fresh instance always boots running the current code.
  user_data = templatefile("${path.module}/user_data.sh.tftpl", {
    app_port        = var.app_port
    tls_common_name = "${var.name_prefix}.internal"
    package_json    = file("${local.app_source_dir}/package.json")
    server_js       = file("${local.app_source_dir}/server.js")
  })

  lifecycle {
    # Editing the app must NOT replace the instance: ./deploy-app.sh pushes new
    # code over SSM instead. Without this, every app edit would show up as a
    # pending replacement that deploy-app.sh has already carried out.
    #
    # Consequence: `terraform apply` alone does not redeploy app changes to a
    # running instance. Use ./deploy-app.sh for that.
    ignore_changes = [user_data]
  }

  tags = {
    Name = "${var.name_prefix}-ec2"
  }
}

# ---------------------------------------------------------------------------
# Application Load Balancer
# ---------------------------------------------------------------------------

resource "aws_lb" "main" {
  name               = "${var.name_prefix}-alb"
  internal           = false
  load_balancer_type = "application"
  subnets            = data.aws_subnets.default.ids
  security_groups    = [aws_security_group.alb.id]

  tags = {
    Name = "${var.name_prefix}-alb"
  }
}

# HTTPS to the target: the ALB encrypts this hop but does not verify the
# instance's self-signed certificate.
resource "aws_lb_target_group" "app" {
  name        = "${var.name_prefix}-tg"
  port        = var.app_port
  protocol    = "HTTPS"
  vpc_id      = data.aws_vpc.default.id
  target_type = "instance"

  health_check {
    protocol            = "HTTPS"
    path                = "/health"
    matcher             = "200"
    interval            = 30
    timeout             = 5
    healthy_threshold   = 2
    unhealthy_threshold = 3
  }

  tags = {
    Name = "${var.name_prefix}-tg"
  }
}

resource "aws_lb_target_group_attachment" "app" {
  target_group_arn = aws_lb_target_group.app.arn
  target_id        = aws_instance.app.id
  port             = var.app_port
}

resource "aws_lb_listener" "https" {
  load_balancer_arn = aws_lb.main.arn
  port              = 443
  protocol          = "HTTPS"
  ssl_policy        = "ELBSecurityPolicy-TLS13-1-2-2021-06"
  certificate_arn   = aws_acm_certificate.alb.arn

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.app.arn
  }
}

resource "aws_lb_listener" "http_redirect" {
  count = var.enable_http_redirect ? 1 : 0

  load_balancer_arn = aws_lb.main.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type = "redirect"

    redirect {
      protocol    = "HTTPS"
      port        = "443"
      status_code = "HTTP_301"
    }
  }
}
