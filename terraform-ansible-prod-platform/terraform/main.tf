# Latest Ubuntu 24.04 LTS AMI
data "aws_ami" "ubuntu_24_04" {
  most_recent = true
  owners      = ["099720109477"]

  filter {
    name   = "name"
    values = ["ubuntu/images/hvm-ssd-gp3/ubuntu-noble-24.04-amd64-server-*"]
  }

  filter {
    name   = "virtualization-type"
    values = ["hvm"]
  }
}

# IAM Role for Ansible Dynamic Inventory (No hardcoded AWS credentials needed)
resource "aws_iam_role" "ansible_control_role" {
  name = "ansible-dynamic-inventory-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Action    = "sts:AssumeRole"
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "ec2_readonly" {
  role       = aws_iam_role.ansible_control_role.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEC2ReadOnlyAccess"
}

resource "aws_iam_instance_profile" "ansible_control_profile" {
  name = "ansible-dynamic-inventory-profile"
  role = aws_iam_role.ansible_control_role.name
}

# Security Group 1: Ansible Control Node
resource "aws_security_group" "control_sg" {
  name        = "ansible-control-sg"
  description = "Allow SSH from your IP"
  vpc_id      = aws_vpc.ansible_vpc.id

  ingress {
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = [var.my_ip_cidr]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

# Security Group 2: Managed Nodes (web-01, app-01, app-02, db-01)
resource "aws_security_group" "managed_sg" {
  name        = "ansible-managed-nodes-sg"
  description = "Allow SSH from control node, public HTTP, and internal cluster traffic"
  vpc_id      = aws_vpc.ansible_vpc.id

  ingress {
    description     = "SSH from Control Node"
    from_port       = 22
    to_port         = 22
    protocol        = "tcp"
    security_groups = [aws_security_group.control_sg.id]
  }

  ingress {
    description = "Public HTTP to Nginx"
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  ingress {
    description = "Internal cluster traffic (App 8080 & Postgres 5432)"
    from_port   = 0
    to_port     = 65535
    protocol    = "tcp"
    self        = true
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

# EC2 Instance 1: Ansible Control Node
resource "aws_instance" "ansible_control" {
  ami                    = data.aws_ami.ubuntu_24_04.id
  instance_type          = var.instance_type
  key_name               = var.key_name
  subnet_id              = aws_subnet.ansible_public_subnet.id
  vpc_security_group_ids = [aws_security_group.control_sg.id]
  iam_instance_profile   = aws_iam_instance_profile.ansible_control_profile.name

  tags = {
    Name = "ansible-control"
    Role = "control"
  }
}

# EC2 Instances 2-5: Managed Target Nodes
locals {
  managed_nodes = {
    "web-01" = "web"
    "app-01" = "app"
    "app-02" = "app"
    "db-01"  = "db"
  }
}

resource "aws_instance" "managed" {
  for_each               = local.managed_nodes
  ami                    = data.aws_ami.ubuntu_24_04.id
  instance_type          = var.instance_type
  key_name               = var.key_name
  subnet_id              = aws_subnet.ansible_public_subnet.id
  vpc_security_group_ids = [aws_security_group.managed_sg.id]

  tags = {
    Name = each.key
    Role = each.value
    Env  = "prod"
  }
}
