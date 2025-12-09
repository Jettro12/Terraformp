provider "aws" {
  region = "us-east-1"
}

# 1. VPC y Subnets
data "aws_vpc" "default" {
  default = true
}

data "aws_subnets" "default" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.default.id]
  }
}

# 2. Security Groups
resource "aws_security_group" "lb_sg" {
  name        = "example-lb-sg"
  description = "Allow HTTP to Load Balancer"
  vpc_id      = data.aws_vpc.default.id

  ingress {
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "aws_security_group" "instance_sg" {
  name        = "example-instance-sg"
  description = "Allow HTTP from LB"
  vpc_id      = data.aws_vpc.default.id

  ingress {
    from_port       = 80
    to_port         = 80
    protocol        = "tcp"
    security_groups = [aws_security_group.lb_sg.id]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

# 3. Application Load Balancer
resource "aws_lb" "app_lb" {
  name               = "my-app-lb"
  internal           = false
  load_balancer_type = "application"
  security_groups    = [aws_security_group.lb_sg.id]
  subnets            = data.aws_subnets.default.ids
}

resource "aws_lb_target_group" "app_tg" {
  name     = "my-app-tg"
  port     = 80
  protocol = "HTTP"
  vpc_id   = data.aws_vpc.default.id

  health_check {
    path    = "/"
    matcher = "200"
    # Ajustes para que no marque unhealthy mientras docker arranca
    healthy_threshold   = 2
    unhealthy_threshold = 5
    timeout             = 5
    interval            = 10
  }
}

resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.app_lb.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.app_tg.arn
  }
}

# 4. Launch Template
# CORRECCIÓN: Usamos Amazon Linux 2023 para compatibilidad con 'dnf'
data "aws_ami" "amazon_linux" {
  most_recent = true
  owners      = ["amazon"]
  filter {
    name   = "name"
    values = ["al2023-ami-2023.*-x86_64"] # Actualizado a AL2023
  }
}

resource "aws_launch_template" "app_lt" {
  name_prefix   = "app-lt-"
  image_id      = data.aws_ami.amazon_linux.id
  instance_type = "t3.micro"

  network_interfaces {
    associate_public_ip_address = true
    security_groups             = [aws_security_group.instance_sg.id]
  }

  # User Data Corregido
  user_data = base64encode(<<-EOF
    #!/bin/bash
    # Actualizar e instalar Docker
    dnf update -y
    dnf install -y docker

    systemctl enable docker
    systemctl start docker
    usermod -aG docker ec2-user

    # Descargar y correr contenedor
    docker pull jairff/hello-world-cloud
    
    # Limpieza preventiva
    docker rm -f $(docker ps -aq) 2>/dev/null

    # Ejecutar mapeando puerto 80 del host al 3000 del container
    docker run -d -p 80:3000 --restart always --name hello jairff/hello-world-cloud
  EOF
  )
}

# 5. Auto Scaling Group
resource "aws_autoscaling_group" "app_asg" {
  name                = "my-app-asg"
  desired_capacity    = 3
  max_size            = 7
  min_size            = 3
  vpc_zone_identifier = data.aws_subnets.default.ids
  target_group_arns   = [aws_lb_target_group.app_tg.arn]

  launch_template {
    id      = aws_launch_template.app_lt.id
    version = "$Latest"
  }
  
  health_check_type         = "ELB"
  health_check_grace_period = 300
}

# 6. Scaling Policy
resource "aws_autoscaling_policy" "network_policy" {
  name                   = "scale-on-network"
  autoscaling_group_name = aws_autoscaling_group.app_asg.name
  policy_type            = "TargetTrackingScaling"

  target_tracking_configuration {
    predefined_metric_specification {
      predefined_metric_type = "ASGAverageNetworkIn"
    }
    target_value = 500000.0 
  }
}

output "alb_dns_name" {
  value = aws_lb.app_lb.dns_name
}