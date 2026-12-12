#!/bin/bash
set -euxo pipefail

PRIVATE_IP="10.0.1.10"
TOKEN=$(curl -s -X PUT "http://169.254.169.254/latest/api/token" -H "X-aws-ec2-metadata-token-ttl-seconds: 21600")
PUBLIC_IP=$(curl -s -H "X-aws-ec2-metadata-token: $TOKEN" http://169.254.169.254/latest/meta-data/public-ipv4)

kubeadm init \
  --apiserver-advertise-address="$PRIVATE_IP" \
  --apiserver-cert-extra-sans="$PUBLIC_IP,master" \
  --pod-network-cidr="192.168.0.0/16" \
  --node-name="master"

# Configure kubeconfig for ubuntu user
mkdir -p /home/ubuntu/.kube
cp -i /etc/kubernetes/admin.conf /home/ubuntu/.kube/config
chown -R ubuntu:ubuntu /home/ubuntu/.kube

# Install Calico CNI
su - ubuntu -c "kubectl apply -f https://raw.githubusercontent.com/projectcalico/calico/v3.28.0/manifests/calico.yaml"

# Install Metrics Server (patched for self-signed kubelet certs)
su - ubuntu -c "kubectl apply -f https://github.com/kubernetes-sigs/metrics-server/releases/latest/download/components.yaml"
su - ubuntu -c "kubectl patch deployment metrics-server -n kube-system --type='json' -p='[{\"op\": \"add\", \"path\": \"/spec/template/spec/containers/0/args/-\", \"value\": \"--kubelet-insecure-tls\"}]'"

# Generate join script for worker nodes
mkdir -p /opt/k8s-join
kubeadm token create --print-join-command > /opt/k8s-join/join.sh
chmod +x /opt/k8s-join/join.sh
cp /opt/k8s-join/join.sh /home/ubuntu/join-command.sh
chown ubuntu:ubuntu /home/ubuntu/join-command.sh

# Create dev-apps namespace, RBAC role, resource quota, and scoped kubeconfig BEFORE starting the HTTP server
cat <<'RBACEOF' > /home/ubuntu/dev-rbac.yaml
apiVersion: v1
kind: Namespace
metadata:
  name: dev-apps
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: dev-deployer
  namespace: dev-apps
---
apiVersion: v1
kind: Secret
metadata:
  name: dev-deployer-token
  namespace: dev-apps
  annotations:
    kubernetes.io/service-account.name: dev-deployer
type: kubernetes.io/service-account-token
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: dev-deployer-role
  namespace: dev-apps
rules:
  - apiGroups: ["", "apps", "autoscaling", "networking.k8s.io", "batch"]
    resources: ["deployments", "replicasets", "pods", "pods/log", "pods/exec", "services", "configmaps", "secrets", "ingresses", "horizontalpodautoscalers", "jobs", "cronjobs"]
    verbs: ["get", "list", "watch", "create", "update", "patch", "delete"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: dev-deployer-binding
  namespace: dev-apps
subjects:
  - kind: ServiceAccount
    name: dev-deployer
    namespace: dev-apps
roleRef:
  kind: Role
  name: dev-deployer-role
  apiGroup: rbac.authorization.k8s.io
---
apiVersion: v1
kind: ResourceQuota
metadata:
  name: dev-apps-quota
  namespace: dev-apps
spec:
  hard:
    requests.cpu: "1"
    requests.memory: 1536Mi
    limits.cpu: "2"
    limits.memory: 2Gi
    pods: "15"
RBACEOF
chown ubuntu:ubuntu /home/ubuntu/dev-rbac.yaml

su - ubuntu -c "kubectl apply -f /home/ubuntu/dev-rbac.yaml"
sleep 3

CA_DATA=$(kubectl --kubeconfig=/etc/kubernetes/admin.conf config view --raw --minify --flatten -o jsonpath='{.clusters[0].cluster.certificate-authority-data}')
DEV_TOKEN=$(kubectl --kubeconfig=/etc/kubernetes/admin.conf get secret dev-deployer-token -n dev-apps -o jsonpath='{.data.token}' | base64 -d)

cat <<KCFGEOF > /opt/k8s-join/dev-kubeconfig.yaml
apiVersion: v1
kind: Config
clusters:
  - name: k8s-dev-cluster
    cluster:
      server: https://10.0.1.10:6443
      certificate-authority-data: ${CA_DATA}
contexts:
  - name: dev-context
    context:
      cluster: k8s-dev-cluster
      namespace: dev-apps
      user: dev-deployer
current-context: dev-context
users:
  - name: dev-deployer
    user:
      token: ${DEV_TOKEN}
KCFGEOF
chmod 644 /opt/k8s-join/dev-kubeconfig.yaml

# Serve join.sh and dev-kubeconfig.yaml internally on port 8080 for 10 minutes
nohup bash -c 'timeout 600 python3 -m http.server 8080 --bind 10.0.1.10 --directory /opt/k8s-join' >/var/log/k8s-join-server.log 2>&1 &

# Configure NFS server share across the entire VPC (10.0.0.0/16)
apt-get update
apt-get install -y nfs-kernel-server
mkdir -p /srv/nfs/shared /mnt/nfs
chown nobody:nogroup /srv/nfs/shared
chmod 777 /srv/nfs/shared
ln -sfn /srv/nfs/shared /mnt/nfs/shared

echo "/srv/nfs/shared 10.0.0.0/16(rw,sync,no_subtree_check,no_root_squash)" >> /etc/exports
exportfs -ra
systemctl enable --now nfs-kernel-server

# Wait for at least 1 worker node to join before deploying workloads
echo "Waiting for worker nodes to join the cluster..."
until [ "$(su - ubuntu -c 'kubectl get nodes --no-headers | wc -l')" -ge 2 ]; do
  sleep 10
done

# Install Helm 3
curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | bash

# Deploy Prometheus & Grafana (kube-prometheus-stack) via Helm
su - ubuntu -c "helm repo add prometheus-community https://prometheus-community.github.io/helm-charts"
su - ubuntu -c "helm repo update"
su - ubuntu -c "kubectl create namespace monitoring"

cat <<'MONEOF' > /home/ubuntu/monitoring-values.yaml
grafana:
  adminPassword: "Admin@123"
  service:
    type: NodePort
    nodePort: 30300
  resources:
    requests:
      cpu: 100m
      memory: 256Mi
    limits:
      memory: 512Mi

prometheus:
  service:
    type: NodePort
    nodePort: 30900
  prometheusSpec:
    retention: 2d
    resources:
      requests:
        cpu: 200m
        memory: 512Mi
      limits:
        memory: 1Gi

alertmanager:
  enabled: false
MONEOF
chown ubuntu:ubuntu /home/ubuntu/monitoring-values.yaml

su - ubuntu -c "helm install monitoring prometheus-community/kube-prometheus-stack --namespace monitoring -f /home/ubuntu/monitoring-values.yaml"

# Deploy 2048 Gaming Application using unthrottled AWS Public ECR Nginx + ConfigMap
cat <<'GAMEEOF' > /home/ubuntu/game-2048.yaml
apiVersion: v1
kind: Namespace
metadata:
  name: games
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: game-2048-html
  namespace: games
data:
  index.html: |
    <!DOCTYPE html>
    <html>
    <head>
      <meta charset="utf-8">
      <title>2048 on Kubernetes</title>
      <style>
        body { font-family: Arial, sans-serif; background: #faf8ef; color: #776e65; display: flex; flex-direction: column; align-items: center; justify-content: center; height: 100vh; margin: 0; }
        h1 { font-size: 48px; margin: 0 0 10px; }
        .info { display: flex; gap: 20px; align-items: center; margin-bottom: 15px; }
        .score-box { background: #bbada0; color: #fff; padding: 8px 18px; border-radius: 6px; font-weight: bold; }
        button { background: #8f7a66; color: #fff; border: none; padding: 10px 18px; border-radius: 6px; font-weight: bold; cursor: pointer; }
        #board { display: grid; grid-template-columns: repeat(4, 85px); gap: 10px; background: #bbada0; padding: 10px; border-radius: 8px; }
        .cell { width: 85px; height: 85px; background: #cdc1b4; border-radius: 6px; display: flex; align-items: center; justify-content: center; font-size: 28px; font-weight: bold; }
        .v2 { background: #eee4da; } .v4 { background: #ede0c8; } .v8 { background: #f2b179; color: #f9f6f2; }
        .v16 { background: #f59563; color: #f9f6f2; } .v32 { background: #f67c5f; color: #f9f6f2; } .v64 { background: #f65e3b; color: #f9f6f2; }
        .v128, .v256, .v512, .v1024, .v2048 { background: #edcf72; color: #f9f6f2; }
      </style>
    </head>
    <body>
      <h1>2048</h1>
      <div class="info">
        <div class="score-box">Score: <span id="score">0</span></div>
        <button onclick="init()">New Game</button>
      </div>
      <div id="board"></div>
      <p>Use Arrow Keys to play</p>
      <script>
        let grid, score;
        function init() { grid = Array(16).fill(0); score = 0; addTile(); addTile(); draw(); }
        function addTile() {
          let empty = grid.map((v, i) => v === 0 ? i : -1).filter(i => i !== -1);
          if (empty.length) grid[empty[Math.floor(Math.random() * empty.length)]] = Math.random() < 0.9 ? 2 : 4;
        }
        function draw() {
          document.getElementById('score').innerText = score;
          const b = document.getElementById('board'); b.innerHTML = '';
          grid.forEach(v => {
            const d = document.createElement('div');
            d.className = 'cell' + (v ? ' v' + v : '');
            d.innerText = v || '';
            b.appendChild(d);
          });
        }
        function slide(row) {
          let arr = row.filter(v => v);
          for (let i = 0; i < arr.length - 1; i++) {
            if (arr[i] === arr[i + 1]) { arr[i] *= 2; score += arr[i]; arr.splice(i + 1, 1); }
          }
          while (arr.length < 4) arr.push(0);
          return arr;
        }
        function move(dir) {
          let prev = grid.join(',');
          for (let i = 0; i < 4; i++) {
            let line = [];
            for (let j = 0; j < 4; j++) {
              let idx = dir < 2 ? i * 4 + j : j * 4 + i;
              line.push(grid[idx]);
            }
            if (dir === 1 || dir === 3) line.reverse();
            line = slide(line);
            if (dir === 1 || dir === 3) line.reverse();
            for (let j = 0; j < 4; j++) {
              let idx = dir < 2 ? i * 4 + j : j * 4 + i;
              grid[idx] = line[j];
            }
          }
          if (grid.join(',') !== prev) { addTile(); draw(); }
        }
        window.addEventListener('keydown', e => {
          if (e.key === 'ArrowLeft') move(0);
          if (e.key === 'ArrowRight') move(1);
          if (e.key === 'ArrowUp') move(2);
          if (e.key === 'ArrowDown') move(3);
        });
        init();
      </script>
    </body>
    </html>
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: game-2048
  namespace: games
spec:
  replicas: 2
  selector:
    matchLabels:
      app: game-2048
  template:
    metadata:
      labels:
        app: game-2048
    spec:
      containers:
        - name: game-2048
          image: public.ecr.aws/nginx/nginx:alpine
          ports:
            - containerPort: 80
          volumeMounts:
            - name: game-html
              mountPath: /usr/share/nginx/html
          resources:
            requests:
              cpu: 50m
              memory: 64Mi
            limits:
              cpu: 200m
              memory: 128Mi
      volumes:
        - name: game-html
          configMap:
            name: game-2048-html
---
apiVersion: v1
kind: Service
metadata:
  name: game-2048-svc
  namespace: games
spec:
  type: NodePort
  selector:
    app: game-2048
  ports:
    - port: 80
      targetPort: 80
      nodePort: 30080
GAMEEOF
chown ubuntu:ubuntu /home/ubuntu/game-2048.yaml

su - ubuntu -c "kubectl apply -f /home/ubuntu/game-2048.yaml"