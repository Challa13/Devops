output "control_node_public_ip" {
  value = aws_instance.ansible_control.public_ip
}

output "web_server_public_ip" {
  value = aws_instance.managed["web-01"].public_ip
}

output "managed_private_ips" {
  value = { for k, v in aws_instance.managed : k => v.private_ip }
}
