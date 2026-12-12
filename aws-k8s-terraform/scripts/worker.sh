#!/bin/bash
set -euxo pipefail

echo "Waiting for master control-plane initialization to complete..."
until curl -sf http://master:8080/join.sh -o /tmp/join.sh; do
  sleep 10
done

chmod +x /tmp/join.sh
bash /tmp/join.sh
rm -f /tmp/join.sh

echo "Node $(hostname) successfully joined the Kubernetes cluster."

# Install NFS client and mount shared directory from master (retry until NFS server is ready)
apt-get update
apt-get install -y nfs-common
mkdir -p /mnt/nfs/shared
grep -q 'master:/srv/nfs/shared' /etc/fstab || echo "master:/srv/nfs/shared /mnt/nfs/shared nfs defaults,_netdev 0 0" >> /etc/fstab

until mount -a; do
  echo "Waiting for master NFS export to become available..."
  sleep 5
done