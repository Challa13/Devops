# Manual Multi-Node Kubernetes Cluster on AWS (Ubuntu 24.04 + kubeadm)

A production-style, multi-node Kubernetes (`v1.31.14`) cluster provisioned manually on AWS using the AWS CLI and `kubeadm`. The architecture separates public and private network tiers, isolates control plane and worker security groups, configures shared NFS storage across nodes, deploys full observability (`kube-prometheus-stack`), hosts a playable 2048 web application, and enforces namespace-scoped RBAC and `ResourceQuota` limits via a dedicated developer bastion host (`dev-bastion`).

> **Security Notice:** All AWS IAM credentials, Kubernetes CA certificates, bootstrap tokens, and ServiceAccount tokens from the raw deployment logs (`Master_Node_2.txt`, `Worker_Node1_2.txt`, `Worker_Node2_2.txt`, `Dev_Bastion.txt`) have been sanitized. Rotate any exposed AWS IAM access keys before pushing raw log files to GitHub, or add `*.txt` to `.gitignore`.

---

## Architecture Overview

### Network & Security Design

* **Region & VPC:** `us-east-1` (`k8s-vpc` — `10.0.0.0/16` with DNS resolution and DNS hostnames enabled)
* **Subnets:**
  * **Public Subnet (`10.0.1.0/24`, `us-east-1a`):** Auto-assign public IPv4 enabled; routes `0.0.0.0/0` via Internet Gateway (`k8s-igw`). Hosts `master` and `dev-bastion`.
  * **Private Subnet (`10.0.2.0/24`, `us-east-1a`):** No public IP assignment; routes `0.0.0.0/0` outbound via NAT Gateway (`k8s-nat`) in the public subnet. Hosts `worker1` and `worker2`.
* **Dual Security Group Isolation:**
  * **`k8s-master-sg`:** Allows SSH (`22`), Kubernetes API (`6443`), and NodePorts (`30000-32767`) from the administrator's public IP (`/32`), plus internal cross-group communication with `k8s-worker-sg`.
  * **`k8s-worker-sg`:** Blocks all direct inbound internet traffic; permits internal traffic exclusively from `k8s-master-sg` and peer worker nodes (`k8s-worker-sg`).

### Cluster Inventory

| Hostname | Role | Subnet | Private IP | Instance Type | Disk | OS & Container Runtime |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| `master` | Control Plane & NFS Server | Public (`10.0.1.0/24`) | `10.0.1.10` | `t3.medium` | 30 GB `gp3` | Ubuntu 24.04.5 LTS / `containerd 2.2.1` |
| `worker1` | Worker Node | Private (`10.0.2.0/24`) | `10.0.2.11` | `t3.small` | 30 GB `gp3` | Ubuntu 24.04.5 LTS / `containerd 2.2.1` |
| `worker2` | Worker Node | Private (`10.0.2.0/24`) | `10.0.2.12` | `t3.small` | 30 GB `gp3` | Ubuntu 24.04.5 LTS / `containerd 2.2.1` |
| `dev-bastion` | Developer Jump Host | Public (`10.0.1.0/24`) | `10.0.1.20` | `t3.micro` | 20 GB `gp3` | Ubuntu 24.04.5 LTS / `kubectl` + `helm` |

---

## Step-by-Step Deployment Guide

### Phase 1: Provision AWS VPC, Subnets, NAT Gateway & Security Groups

```bash
export REGION="us-east-1"

# 1. Create VPC with DNS support
VPC_ID=$(aws ec2 create-vpc \
  --cidr-block 10.0.0.0/16 \
  --region $REGION \
  --tag-specifications 'ResourceType=vpc,Tags=[{Key=Name,Value=k8s-vpc}]' \
  --query 'Vpc.VpcId' --output text)

aws ec2 modify-vpc-attribute --vpc-id $VPC_ID --enable-dns-support '{"Value":true}' --region $REGION
aws ec2 modify-vpc-attribute --vpc-id $VPC_ID --enable-dns-hostnames '{"Value":true}' --region $REGION

# 2. Create Public & Private Subnets
PUB_SUBNET_ID=$(aws ec2 create-subnet \
  --vpc-id $VPC_ID --cidr-block 10.0.1.0/24 --availability-zone ${REGION}a --region $REGION \
  --tag-specifications 'ResourceType=subnet,Tags=[{Key=Name,Value=k8s-public-subnet}]' \
  --query 'Subnet.SubnetId' --output text)
aws ec2 modify-subnet-attribute --subnet-id $PUB_SUBNET_ID --map-public-ip-on-launch --region $REGION

PRIV_SUBNET_ID=$(aws ec2 create-subnet \
  --vpc-id $VPC_ID --cidr-block 10.0.2.0/24 --availability-zone ${REGION}a --region $REGION \
  --tag-specifications 'ResourceType=subnet,Tags=[{Key=Name,Value=k8s-private-subnet}]' \
  --query 'Subnet.SubnetId' --output text)

# 3. Create Internet Gateway & NAT Gateway
IGW_ID=$(aws ec2 create-internet-gateway --region $REGION \
  --tag-specifications 'ResourceType=internet-gateway,Tags=[{Key=Name,Value=k8s-igw}]' \
  --query 'InternetGateway.InternetGatewayId' --output text)
aws ec2 attach-internet-gateway --vpc-id $VPC_ID --internet-gateway-id $IGW_ID --region $REGION

EIP_ALLOC_ID=$(aws ec2 allocate-address --domain vpc --region $REGION --query 'AllocationId' --output text)
NAT_ID=$(aws ec2 create-nat-gateway \
  --subnet-id $PUB_SUBNET_ID --allocation-id $EIP_ALLOC_ID --region $REGION \
  --tag-specifications 'ResourceType=natgateway,Tags=[{Key=Name,Value=k8s-nat}]' \
  --query 'NatGateway.NatGatewayId' --output text)
aws ec2 wait nat-gateway-available --nat-gateway-ids $NAT_ID --region $REGION

# 4. Configure Route Tables
PUB_RT_ID=$(aws ec2 create-route-table --vpc-id $VPC_ID --region $REGION \
  --tag-specifications 'ResourceType=route-table,Tags=[{Key=Name,Value=k8s-public-rt}]' \
  --query 'RouteTable.RouteTableId' --output text)
aws ec2 create-route --route-table-id $PUB_RT_ID --destination-cidr-block 0.0.0.0/0 --gateway-id $IGW_ID --region $REGION
aws ec2 associate-route-table --subnet-id $PUB_SUBNET_ID --route-table-id $PUB_RT_ID --region $REGION

PRIV_RT_ID=$(aws ec2 create-route-table --vpc-id $VPC_ID --region $REGION \
  --tag-specifications 'ResourceType=route-table,Tags=[{Key=Name,Value=k8s-private-rt}]' \
  --query 'RouteTable.RouteTableId' --output text)
aws ec2 create-route --route-table-id $PRIV_RT_ID --destination-cidr-block 0.0.0.0/0 --nat-gateway-id $NAT_ID --region $REGION
aws ec2 associate-route-table --subnet-id $PRIV_SUBNET_ID --route-table-id $PRIV_RT_ID --region $REGION

# 5. Create Dual Security Groups (k8s-master-sg & k8s-worker-sg)
MY_IP=$(curl -s https://checkip.amazonaws.com)/32

MASTER_SG_ID=$(aws ec2 create-security-group \
  --group-name k8s-master-sg --description "Kubernetes Master SG" --vpc-id $VPC_ID --region $REGION \
  --tag-specifications 'ResourceType=security-group,Tags=[{Key=Name,Value=k8s-master-sg}]' \
  --query 'GroupId' --output text)

WORKER_SG_ID=$(aws ec2 create-security-group \
  --group-name k8s-worker-sg --description "Kubernetes Worker SG" --vpc-id $VPC_ID --region $REGION \
  --tag-specifications 'ResourceType=security-group,Tags=[{Key=Name,Value=k8s-worker-sg}]' \
  --query 'GroupId' --output text)

aws ec2 authorize-security-group-ingress --group-id $MASTER_SG_ID --protocol tcp --port 22 --cidr $MY_IP --region $REGION
aws ec2 authorize-security-group-ingress --group-id $MASTER_SG_ID --protocol tcp --port 6443 --cidr $MY_IP --region $REGION
aws ec2 authorize-security-group-ingress --group-id $MASTER_SG_ID --protocol tcp --port 30000-32767 --cidr $MY_IP --region $REGION
aws ec2 authorize-security-group-ingress --group-id $MASTER_SG_ID --protocol -1 --source-group $MASTER_SG_ID --region $REGION
aws ec2 authorize-security-group-ingress --group-id $MASTER_SG_ID --protocol -1 --source-group $WORKER_SG_ID --region $REGION

aws ec2 authorize-security-group-ingress --group-id $WORKER_SG_ID --protocol -1 --source-group $WORKER_SG_ID --region $REGION
aws ec2 authorize-security-group-ingress --group-id $WORKER_SG_ID --protocol -1 --source-group $MASTER_SG_ID --region $REGION
```

---

### Phase 2: Launch EC2 Instances

```bash
# Import admin key & generate separate developer bastion key
aws ec2 import-key-pair --key-name k8s-admin-key \
  --public-key-material fileb://~/.ssh/id_ed25519.pub --region $REGION

aws ec2 create-key-pair --key-name dev-bastion-key --region $REGION \
  --query 'KeyMaterial' --output text > ~/.ssh/dev-bastion-key.pem
chmod 400 ~/.ssh/dev-bastion-key.pem

# Fetch latest Canonical Ubuntu 24.04 LTS AMI
UBUNTU_AMI=$(aws ec2 describe-images --owners 099720109477 --region $REGION \
  --filters "Name=name,Values=ubuntu/images/hvm-ssd-gp3/ubuntu-noble-24.04-amd64-server-*" "Name=state,Values=available" \
  --query 'sort_by(Images, &CreationDate)[-1].ImageId' --output text)

# Launch master, worker1, worker2, and dev-bastion
MASTER_ID=$(aws ec2 run-instances --image-id $UBUNTU_AMI --instance-type t3.medium \
  --key-name k8s-admin-key --subnet-id $PUB_SUBNET_ID --security-group-ids $MASTER_SG_ID \
  --private-ip-address 10.0.1.10 \
  --block-device-mappings '[{"DeviceName":"/dev/sda1","Ebs":{"VolumeSize":30,"VolumeType":"gp3"}}]' \
  --tag-specifications 'ResourceType=instance,Tags=[{Key=Name,Value=master}]' \
  --region $REGION --query 'Instances[0].InstanceId' --output text)

WORKER1_ID=$(aws ec2 run-instances --image-id $UBUNTU_AMI --instance-type t3.small \
  --key-name k8s-admin-key --subnet-id $PRIV_SUBNET_ID --security-group-ids $WORKER_SG_ID \
  --private-ip-address 10.0.2.11 \
  --block-device-mappings '[{"DeviceName":"/dev/sda1","Ebs":{"VolumeSize":30,"VolumeType":"gp3"}}]' \
  --tag-specifications 'ResourceType=instance,Tags=[{Key=Name,Value=worker1}]' \
  --region $REGION --query 'Instances[0].InstanceId' --output text)

WORKER2_ID=$(aws ec2 run-instances --image-id $UBUNTU_AMI --instance-type t3.small \
  --key-name k8s-admin-key --subnet-id $PRIV_SUBNET_ID --security-group-ids $WORKER_SG_ID \
  --private-ip-address 10.0.2.12 \
  --block-device-mappings '[{"DeviceName":"/dev/sda1","Ebs":{"VolumeSize":30,"VolumeType":"gp3"}}]' \
  --tag-specifications 'ResourceType=instance,Tags=[{Key=Name,Value=worker2}]' \
  --region $REGION --query 'Instances[0].InstanceId' --output text)

BASTION_ID=$(aws ec2 run-instances --image-id $UBUNTU_AMI --instance-type t3.micro \
  --key-name dev-bastion-key --subnet-id $PUB_SUBNET_ID --security-group-ids $MASTER_SG_ID \
  --private-ip-address 10.0.1.20 \
  --block-device-mappings '[{"DeviceName":"/dev/sda1","Ebs":{"VolumeSize":20,"VolumeType":"gp3"}}]' \
  --tag-specifications 'ResourceType=instance,Tags=[{Key=Name,Value=dev-bastion}]' \
  --region $REGION --query 'Instances[0].InstanceId' --output text)

aws ec2 wait instance-status-ok --instance-ids $MASTER_ID $WORKER1_ID $WORKER2_ID $BASTION_ID --region $REGION
```

---

### Phase 3: Bootstrap Kubernetes Prerequisites (`master`, `worker1`, `worker2`)

Connect to `master` using SSH agent forwarding (`eval $(ssh-agent -s) && ssh-add ~/.ssh/id_ed25519 && ssh -A ubuntu@<MASTER_PUBLIC_IP>`) and run the following setup across all three cluster nodes:

```bash
# 1. Disable swap and configure static /etc/hosts entries
sudo swapoff -a
sudo sed -i '/ swap / s/^\(.*\)$/#\1/g' /etc/fstab

cat <<EOF | sudo tee -a /etc/hosts
10.0.1.10 master
10.0.2.11 worker1
10.0.2.12 worker2
EOF

# 2. Load kernel modules & sysctl networking parameters
cat <<EOF | sudo tee /etc/modules-load.d/k8s.conf
overlay
br_netfilter
EOF
sudo modprobe overlay
sudo modprobe br_netfilter

cat <<EOF | sudo tee /etc/sysctl.d/k8s.conf
net.bridge.bridge-nf-call-iptables  = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward                 = 1
EOF
sudo sysctl --system

# 3. Install containerd, conntrack, and NFS client utilities
sudo apt-get update
sudo apt-get install -y containerd conntrack apt-transport-https ca-certificates curl gpg nfs-common
sudo mkdir -p /etc/containerd
containerd config default | sudo tee /etc/containerd/config.toml >/dev/null
sudo sed -i 's/SystemdCgroup = false/SystemdCgroup = true/g' /etc/containerd/config.toml
sudo systemctl restart containerd
sudo systemctl enable containerd

# 4. Install kubelet, kubeadm, and kubectl (v1.31)
sudo mkdir -p -m 755 /etc/apt/keyrings
curl -fsSL https://pkgs.k8s.io/core:/stable:/v1.31/deb/Release.key | sudo gpg --dearmor -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
echo 'deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/v1.31/deb/ /' | sudo tee /etc/apt/sources.list.d/kubernetes.list
sudo apt-get update
sudo apt-get install -y kubelet kubeadm kubectl
sudo apt-mark hold kubelet kubeadm kubectl
sudo systemctl enable --now kubelet
```

---

### Phase 4: Initialize Control Plane & Join Worker Nodes

#### 1. Initialize `master` (`10.0.1.10`)

```bash
sudo hostnamectl set-hostname master
TOKEN=$(curl -s -X PUT "http://169.254.169.254/latest/api/token" -H "X-aws-ec2-metadata-token-ttl-seconds: 21600")
PUBLIC_IP=$(curl -s -H "X-aws-ec2-metadata-token: $TOKEN" http://169.254.169.254/latest/meta-data/public-ipv4)

sudo kubeadm init \
  --apiserver-advertise-address="10.0.1.10" \
  --apiserver-cert-extra-sans="$PUBLIC_IP,master" \
  --pod-network-cidr="192.168.0.0/16" \
  --node-name="master"

mkdir -p ~/.kube
sudo cp -i /etc/kubernetes/admin.conf ~/.kube/config
sudo chown $(id -u):$(id -g) ~/.kube/config

# Deploy Calico CNI (v3.28.0) & Metrics Server
kubectl apply -f https://raw.githubusercontent.com/projectcalico/calico/v3.28.0/manifests/calico.yaml
kubectl apply -f https://github.com/kubernetes-sigs/metrics-server/releases/latest/download/components.yaml
kubectl patch deployment metrics-server -n kube-system --type='json' \
  -p='[{"op": "add", "path": "/spec/template/spec/containers/0/args/-", "value": "--kubelet-insecure-tls"}]'

# Generate join command for workers
kubeadm token create --print-join-command
```

#### 2. Join `worker1` (`10.0.2.11`) and `worker2` (`10.0.2.12`)

Run on each worker node with `sudo`:

```bash
sudo hostnamectl set-hostname <worker1|worker2>
sudo kubeadm join 10.0.1.10:6443 --token <BOOTSTRAP_TOKEN> \
  --discovery-token-ca-cert-hash sha256:<CA_CERT_HASH>
```

---

### Phase 5: Configure Shared NFS Storage

1. **On `master` (NFS Server):**
   ```bash
   sudo apt-get install -y nfs-kernel-server
   sudo mkdir -p /srv/nfs/shared /mnt/nfs
   sudo chown nobody:nogroup /srv/nfs/shared
   sudo chmod 777 /srv/nfs/shared
   sudo ln -sfn /srv/nfs/shared /mnt/nfs/shared
   echo "/srv/nfs/shared 10.0.0.0/16(rw,sync,no_subtree_check,no_root_squash)" | sudo tee -a /etc/exports
   sudo exportfs -ra
   sudo systemctl enable --now nfs-kernel-server
   ```

2. **On `worker1` and `worker2` (NFS Clients):**
   ```bash
   sudo mkdir -p /mnt/nfs/shared
   echo "10.0.1.10:/srv/nfs/shared /mnt/nfs/shared nfs defaults,_netdev 0 0" | sudo tee -a /etc/fstab
   sudo mount -a
   df -h /mnt/nfs/shared
   ```

---

### Phase 6: Deploy Observability Stack & Playable 2048 App

#### 1. Monitoring Stack (`kube-prometheus-stack` via Helm)

```bash
curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | bash
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts
helm repo update
kubectl create namespace monitoring

cat <<'EOF' > ~/monitoring-values.yaml
grafana:
  adminPassword: "<GRAFANA_ADMIN_PASSWORD>"
  service:
    type: NodePort
    nodePort: 30300
prometheus:
  service:
    type: NodePort
    nodePort: 30900
alertmanager:
  enabled: false
EOF

helm install monitoring prometheus-community/kube-prometheus-stack \
  --namespace monitoring -f ~/monitoring-values.yaml
```

#### 2. Playable 2048 Web Game (`games` namespace, NodePort `30080`)

Deployed via `~/game-2048.yaml` using `public.ecr.aws/nginx/nginx:alpine` (2 replicas) serving an interactive HTML/CSS/JavaScript 2048 tile game mounted from a Kubernetes `ConfigMap` (`game-2048-html`) and exposed via `NodePort` `30080`.

#### Exposed Service Endpoints

* **Grafana:** `http://<MASTER_PUBLIC_IP>:30300`
* **Prometheus:** `http://<MASTER_PUBLIC_IP>:30900`
* **2048 Game:** `http://<MASTER_PUBLIC_IP>:30080`

---

### Phase 7: Namespace-Scoped RBAC & Developer Bastion (`dev-bastion`)

#### 1. Configure RBAC & Quota on `master`

Created namespace `dev-apps` with:
* `ServiceAccount`: `dev-deployer`
* Long-lived token `Secret`: `dev-deployer-token`
* Namespace-scoped `Role` (`dev-apps-admin`) & `RoleBinding` (`dev-deployer-binding`)
* `ResourceQuota` (`dev-apps-quota`): max `10` pods, `2` CPU requests (`4` limit), and `2Gi` memory requests (`4Gi` limit)
* Exported `~/dev-kubeconfig.yaml` pointing to `https://10.0.1.10:6443` with default namespace `dev-apps`

#### 2. Bootstrap `dev-bastion` (`10.0.1.20`)

```bash
ssh -i ~/.ssh/dev-bastion-key.pem ubuntu@<BASTION_PUBLIC_IP>

sudo hostnamectl set-hostname dev-bastion
sudo apt-get update && sudo apt-get install -y apt-transport-https ca-certificates curl gpg
sudo mkdir -p -m 755 /etc/apt/keyrings
curl -fsSL https://pkgs.k8s.io/core:/stable:/v1.31/deb/Release.key | sudo gpg --dearmor -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
echo 'deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/v1.31/deb/ /' | sudo tee /etc/apt/sources.list.d/kubernetes.list
sudo apt-get update && sudo apt-get install -y kubectl
curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | bash

mkdir -p ~/.kube && chmod 700 ~/.kube
# Paste generated dev-kubeconfig.yaml into ~/.kube/config
chmod 600 ~/.kube/config
```

#### 3. Verification on `dev-bastion`

* **Namespace isolation:**
  * `kubectl get pods` → `No resources found in dev-apps namespace.`
  * `kubectl get pods -n monitoring` → `Error from server (Forbidden)`
  * `kubectl get ns` → `Error from server (Forbidden)`
* **ResourceQuota enforcement:**
  * Running `kubectl run test-nginx --image=public.ecr.aws/nginx/nginx:alpine` without CPU/memory requests and limits is rejected by `dev-apps-quota` (`must specify limits.cpu, limits.memory, requests.cpu, requests.memory`), confirming quota guardrails are actively enforced.

---

## Troubleshooting Lessons Learned

1. **Missing `conntrack` on Ubuntu 24.04 Minimal:** `kubeadm init` fails preflight checks with `[ERROR FileExisting-conntrack]: conntrack not found in system path`. Installing `conntrack` alongside `containerd` on all three cluster nodes resolves this before initialization.
2. **SSH Agent Forwarding Across Multi-Hop Connections:** Hopping from `master` to `worker1` succeeds with `ssh -A`, while chaining a second hop (`master -> worker1 -> worker2`) fails with `Permission denied (publickey)`. Returning to `master` before SSHing into `worker2` maintains agent forwarding cleanly.
3. **Privileged Execution for `kubeadm join`:** Running `kubeadm join` as the unprivileged `ubuntu` user triggers `[ERROR IsPrivilegedUser]: user is not running as root`; always prefix `kubeadm join` with `sudo`.
4. **ResourceQuota Requirements in `dev-apps`:** Because `dev-apps-quota` defines hard limits for CPU and memory, every pod or deployment created from `dev-bastion` must explicitly declare `resources.requests` and `resources.limits`.

---

## Cleanup / Teardown

To prevent ongoing AWS billing charges (4 EC2 instances, NAT Gateway hourly + data processing fees, and Elastic IP), terminate all four EC2 instances, delete the NAT Gateway, release the Elastic IP, and remove the VPC in `us-east-1` after completing testing.