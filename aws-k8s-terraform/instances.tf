data "aws_ami" "ubuntu" {
  most_recent = true
  owners      = ["099720109477"] # Canonical

  filter {
    name   = "name"
    values = ["ubuntu/images/hvm-ssd-gp3/ubuntu-noble-24.04-amd64-server-*"]
  }

  filter {
    name   = "virtualization-type"
    values = ["hvm"]
  }
}

locals {
  master_private_ip  = "10.0.1.10"
  worker_private_ips = ["10.0.2.11", "10.0.2.12"]
}

# Internal SSH keypair for master -> worker SSH access
resource "tls_private_key" "cluster_internal" {
  algorithm = "ED25519"
}

# Control Plane (Master) Node in Public Subnet
resource "aws_instance" "master" {
  ami                         = data.aws_ami.ubuntu.id
  instance_type               = var.master_instance_type
  subnet_id                   = aws_subnet.public.id
  private_ip                  = local.master_private_ip
  vpc_security_group_ids      = [aws_security_group.k8s_sg.id]
  associate_public_ip_address = true

  root_block_device {
    volume_size = 30
    volume_type = "gp3"
  }

  user_data = replace(<<-EOF
    #!/bin/bash
    set -euxo pipefail

    # Inject your local laptop SSH public key
    mkdir -p /home/ubuntu/.ssh
    echo "${trimspace(file(pathexpand(var.ssh_public_key_path)))}" >> /home/ubuntu/.ssh/authorized_keys

    # Install internal private key & SSH config on master for worker1/worker2 access across 10.0.1.x and 10.0.2.x
    echo "${base64encode(tls_private_key.cluster_internal.private_key_openssh)}" | base64 -d > /home/ubuntu/.ssh/cluster_id_ed25519
    printf "Host worker1 worker2 10.0.*\n  IdentityFile ~/.ssh/cluster_id_ed25519\n  StrictHostKeyChecking no\n" > /home/ubuntu/.ssh/config

    chmod 700 /home/ubuntu/.ssh
    chmod 600 /home/ubuntu/.ssh/authorized_keys /home/ubuntu/.ssh/cluster_id_ed25519 /home/ubuntu/.ssh/config
    chown -R ubuntu:ubuntu /home/ubuntu/.ssh

    hostnamectl set-hostname master
    ${file("${path.module}/scripts/common.sh")}
    ${file("${path.module}/scripts/master.sh")}
  EOF
  , "\r\n", "\n")

  tags = {
    Name = "${var.cluster_name}-master"
    Role = "master"
  }
}

# Worker Nodes in Private Subnet (No Public IP, Outbound via NAT Gateway)
resource "aws_instance" "workers" {
  count                       = var.worker_count
  ami                         = data.aws_ami.ubuntu.id
  instance_type               = var.worker_instance_type
  subnet_id                   = aws_subnet.private.id
  private_ip                  = local.worker_private_ips[count.index]
  vpc_security_group_ids      = [aws_security_group.k8s_sg.id]
  associate_public_ip_address = false

  depends_on = [
    aws_instance.master,
    aws_nat_gateway.nat
  ]

  root_block_device {
    volume_size = 30
    volume_type = "gp3"
  }

  user_data = replace(<<-EOF
    #!/bin/bash
    set -euxo pipefail

    # Inject internal cluster public key so master can SSH into private workers
    mkdir -p /home/ubuntu/.ssh
    echo "${trimspace(tls_private_key.cluster_internal.public_key_openssh)}" >> /home/ubuntu/.ssh/authorized_keys
    chmod 700 /home/ubuntu/.ssh
    chmod 600 /home/ubuntu/.ssh/authorized_keys
    chown -R ubuntu:ubuntu /home/ubuntu/.ssh

    hostnamectl set-hostname worker${count.index + 1}
    ${file("${path.module}/scripts/common.sh")}
    ${file("${path.module}/scripts/worker.sh")}
  EOF
  , "\r\n", "\n")

  tags = {
    Name = "${var.cluster_name}-worker${count.index + 1}"
    Role = "worker"
  }
}

# Separate SSH keypair for the Development Team Bastion
resource "tls_private_key" "dev_bastion_key" {
  algorithm = "ED25519"
}

resource "local_file" "dev_bastion_pem" {
  content         = tls_private_key.dev_bastion_key.private_key_openssh
  filename        = "${path.module}/Output/dev-bastion-key.pem"
  file_permission = "0600"
}

# Dedicated Developer Bastion / Jump Host EC2
resource "aws_instance" "dev_bastion" {
  ami                         = data.aws_ami.ubuntu.id
  instance_type               = "t3.micro"
  subnet_id                   = aws_subnet.public.id
  private_ip                  = "10.0.1.20"
  vpc_security_group_ids      = [aws_security_group.k8s_sg.id]
  associate_public_ip_address = true

  depends_on = [aws_instance.master]

  root_block_device {
    volume_size = 20
    volume_type = "gp3"
  }

  user_data = replace(<<-EOF
    #!/bin/bash
    set -euxo pipefail

    # Authorize BOTH your personal laptop public key and the dev team's public key
    mkdir -p /home/ubuntu/.ssh
    echo "${trimspace(file(pathexpand(var.ssh_public_key_path)))}" >> /home/ubuntu/.ssh/authorized_keys
    echo "${trimspace(tls_private_key.dev_bastion_key.public_key_openssh)}" >> /home/ubuntu/.ssh/authorized_keys
    chmod 700 /home/ubuntu/.ssh
    chmod 600 /home/ubuntu/.ssh/authorized_keys
    chown -R ubuntu:ubuntu /home/ubuntu/.ssh

    hostnamectl set-hostname dev-bastion

    # Install kubectl and Helm
    apt-get update
    apt-get install -y apt-transport-https ca-certificates curl gpg
    mkdir -p -m 755 /etc/apt/keyrings
    curl -fsSL https://pkgs.k8s.io/core:/stable:/v1.31/deb/Release.key | gpg --dearmor -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
    echo 'deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/v1.31/deb/ /' > /etc/apt/sources.list.d/kubernetes.list
    apt-get update
    apt-get install -y kubectl
    curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | bash

    # Fetch the namespace-scoped dev-kubeconfig.yaml from master once ready
    mkdir -p /home/ubuntu/.kube
    until curl -sf http://10.0.1.10:8080/dev-kubeconfig.yaml -o /home/ubuntu/.kube/config; do
      sleep 10
    done
    chmod 600 /home/ubuntu/.kube/config
    chown -R ubuntu:ubuntu /home/ubuntu/.kube
  EOF
  , "\r\n", "\n")

  tags = {
    Name = "${var.cluster_name}-dev-bastion"
    Role = "dev-bastion"
  }
}