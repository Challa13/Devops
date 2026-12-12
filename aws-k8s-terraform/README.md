# AWS EC2 Kubernetes (`kubeadm`) Cluster with Terraform, Monitoring & Developer Bastion

Automated Terraform infrastructure provisioning a multi-tier Kubernetes (`kubeadm`) cluster on AWS EC2 (Ubuntu 24.04 LTS) with public/private subnet isolation, NAT Gateway outbound routing, Calico CNI, NFS shared storage, Helm-based Prometheus/Grafana observability, a sample workload (`2048`), and a namespace-scoped Developer Bastion host.

---

## Architecture Overview

```text
                        ┌──────────────────────────────────────────────┐
                        │               AWS VPC (10.0.0.0/16)          │
                        │                                              │
  Admin SSH / API ──────┼──► ┌──────────────────────────────────────┐  │
  (Restricted CIDR)     │    │      Public Subnet (10.0.1.0/24)     │  │
                        │    │                                      │  │
                        │    │  • Master Node (10.0.1.10)           │  │
                        │    │    Control Plane, NFS Server,        │  │
                        │    │    NodePort Proxy (30000-32767)      │  │
                        │    │                                      │  │
  Dev Team SSH ─────────┼──► │  • Dev Bastion (10.0.1.20)           │  │
                        │    │    kubectl + Helm + Scoped RBAC      │  │
                        │    │    (dev-apps namespace only)         │  │
                        │    │                                      │  │
                        │    │  • NAT Gateway + Elastic IP          │  │
                        │    └──────────────────┬───────────────────┘  │
                        │                       │ Outbound Internet    │
                        │    ┌──────────────────▼───────────────────┐  │
                        │    │     Private Subnet (10.0.2.0/24)     │  │
                        │    │                                      │  │
                        │    │  • Worker 1 (10.0.2.11) - Private IP │  │
                        │    │  • Worker 2 (10.0.2.12) - Private IP │  │
                        │    │    Prometheus, Grafana, 2048,        │  │
                        │    │    dev-apps workloads                │  │
                        │    └──────────────────────────────────────┘  │
                        └──────────────────────────────────────────────┘
```

### Key Design Highlights
- **Network Segmentation:** Control plane (`10.0.1.10`) and Developer Bastion (`10.0.1.20`) reside in the public subnet; worker nodes (`10.0.2.11`, `10.0.2.12`) reside in a private subnet with no public IPs and route outbound traffic through an AWS NAT Gateway.
- **Role-Based Access Isolation:** Administrators retain SSH and `cluster-admin` access on `master`, while developers connect exclusively to `dev-bastion` with a pre-configured `kubeconfig` restricted via Kubernetes `Role`, `RoleBinding`, and `ResourceQuota` to the `dev-apps` namespace.
- **Zero Docker Hub Rate-Limit Dependencies:** Workloads use AWS Public ECR (`public.ecr.aws/nginx/nginx:alpine`) and Kubernetes `ConfigMap` manifests to prevent unauthenticated image pull throttling over the NAT Gateway.
- **Shared Storage & Observability:** NFS export (`/srv/nfs/shared` on `master`) mounted across private workers, Metrics Server (`--kubelet-insecure-tls`), and `kube-prometheus-stack` deployed automatically via Helm.

---

## Repository Structure

```text
k8s-terraform/
├── vpc.tf                  # VPC, Internet Gateway, Public/Private Subnets, NAT Gateway, Route Tables
├── security_groups.tf      # Security group rules (internal VPC traffic, SSH, K8s API 6443, NodePorts)
├── instances.tf            # EC2 instances (master, workers, dev-bastion) & internal/dev TLS SSH keys
├── variables.tf            # Configurable inputs (region, CIDRs, instance types, SSH key path/CIDR)
├── outputs.tf              # Public/private IPs, Grafana/Prometheus/Game URLs, and SSH commands
├── scripts/
│   ├── common.sh           # containerd, kubeadm, kubelet, kubectl, kernel modules, /etc/hosts setup
│   ├── master.sh           # kubeadm init, Calico, Metrics Server, NFS, RBAC, Helm, Prometheus/Grafana, 2048
│   └── worker.sh           # Fetches join.sh from master over private network and mounts NFS share
├── .gitignore              # Excludes Terraform state files, plan binaries, and generated private keys
├── README.md               # Project architecture, deployment, verification, and cleanup guide
└── Output/                 # Local logs, plan binaries, and generated dev-bastion-key.pem (gitignored)
```

---

## Prerequisites

- **Terraform** `>= 1.5.0`
- **AWS CLI** configured with credentials permitted to manage VPC, EC2, EIP, and NAT Gateway resources
- **Local SSH Key Pair** (`~/.ssh/id_ed25519` and `~/.ssh/id_ed25519.pub`, or update `ssh_public_key_path` in `variables.tf`)

---

## Deployment Guide

### 1. Initialize and Validate Terraform
```powershell
terraform init
terraform validate
```

### 2. Plan and Apply with Your Current Public IP
```powershell
mkdir Output -Force
$MY_IP = (Invoke-RestMethod -Uri "https://api.ipify.org").Trim()

terraform plan -no-color `
  -var="ssh_allowed_cidr=$MY_IP/32" `
  -out="Output\tfplan.binary" 2>&1 | Tee-Object -FilePath "Output\terraform_plan.log"

terraform apply -no-color "Output\tfplan.binary" 2>&1 | Tee-Object -FilePath "Output\terraform_apply.log"
```
> **Note:** Allow ~5–6 minutes after `Apply complete!` for `cloud-init` on `master`, `workers`, and `dev-bastion` to finish pulling container images and configuring Helm charts.

---

## Accessing Services & Verification

Once provisioning completes, Terraform outputs direct URLs and SSH commands:

| Service / Host | Endpoint / Command | Credentials / Scope |
| :--- | :--- | :--- |
| **Grafana Dashboard** | `http://<MASTER_PUBLIC_IP>:30300` | `admin` / `Admin@123` |
| **Prometheus UI** | `http://<MASTER_PUBLIC_IP>:30900` | Read/Query UI |
| **2048 Web Game** | `http://<MASTER_PUBLIC_IP>:30080` | `games` namespace (2 replicas) |
| **Master Node (Admin)** | `ssh -i ~/.ssh/id_ed25519 ubuntu@<MASTER_PUBLIC_IP>` | `cluster-admin` + NFS server |
| **Dev Bastion (Team)** | `ssh -i Output/dev-bastion-key.pem ubuntu@<DEV_BASTION_IP>` | Scoped to `dev-apps` namespace only |

### Verify Cluster & Developer Isolation
- **On `master`:**
  ```bash
  kubectl get nodes -o wide
  kubectl get pods -A
  ```
- **On `dev-bastion`:**
  ```bash
  kubectl get pods                 # Lists workloads in dev-apps (Allowed)
  kubectl get pods -n monitoring   # Returns Forbidden (Namespace isolation enforced)
  ```

---

## Cleanup / Tear Down

To avoid ongoing AWS charges (specifically for EC2 instances, NAT Gateway, and Elastic IPs), destroy all resources when finished:

```powershell
terraform destroy -no-color -auto-approve `
  -var="ssh_allowed_cidr=0.0.0.0/0" 2>&1 | Tee-Object -FilePath "Output\terraform_destroy.log"
```