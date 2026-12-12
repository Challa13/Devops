output "master_public_ip" {
  description = "Public IP address of the Kubernetes master node"
  value       = aws_instance.master.public_ip
}

output "master_private_ip" {
  description = "Private IP address of the Kubernetes master node"
  value       = aws_instance.master.private_ip
}

output "worker_private_ips" {
  description = "Private IP addresses of the Kubernetes worker nodes in the private subnet"
  value       = aws_instance.workers[*].private_ip
}

output "nat_gateway_public_ip" {
  description = "Elastic IP of the NAT Gateway used by private worker nodes for outbound internet"
  value       = aws_eip.nat_eip.public_ip
}

output "grafana_url" {
  description = "Grafana UI URL (admin / Admin@123)"
  value       = "http://${aws_instance.master.public_ip}:30300"
}

output "prometheus_url" {
  description = "Prometheus UI URL"
  value       = "http://${aws_instance.master.public_ip}:30900"
}

output "game_2048_url" {
  description = "2048 Browser Game URL"
  value       = "http://${aws_instance.master.public_ip}:30080"
}

output "ssh_master_command" {
  description = "Command to SSH into the master node using your local private key"
  value       = "ssh -i ${replace(var.ssh_public_key_path, ".pub", "")} ubuntu@${aws_instance.master.public_ip}"
}

output "dev_bastion_public_ip" {
  description = "Public IP address of the Developer Bastion server"
  value       = aws_instance.dev_bastion.public_ip
}

output "ssh_dev_bastion_command" {
  description = "SSH command to hand over to the development team"
  value       = "ssh -i Output/dev-bastion-key.pem ubuntu@${aws_instance.dev_bastion.public_ip}"
}

output "ssh_dev_bastion_admin_command" {
  description = "Command to SSH into dev-bastion using your personal laptop private key"
  value       = "ssh -i ${replace(var.ssh_public_key_path, ".pub", "")} ubuntu@${aws_instance.dev_bastion.public_ip}"
}