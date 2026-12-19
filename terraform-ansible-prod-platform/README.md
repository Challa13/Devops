# Production Multi-Tier Web Application Automation (Terraform + Ansible)

An end-to-end Infrastructure-as-Code (IaC) and Configuration Management project that provisions a multi-tier AWS environment using **Terraform** and automates full-stack application configuration, security hardening, zero-downtime rolling updates, and custom health validation using **Ansible** and **Python**.

## Architecture Overview

All infrastructure is provisioned inside a custom VPC (`10.0.0.0/16`) in `us-east-1` (`us-east-1a`) using `t3.micro` Ubuntu 24.04 LTS instances:

| Node | Role Tag | Private IP | Responsibilities |
| :--- | :--- | :--- | :--- |
| **`ansible-control`** | `control` | `10.0.1.88` | Ansible Control Node with IAM Instance Profile (`AmazonEC2ReadOnlyAccess`) for credential-free AWS EC2 dynamic inventory discovery. |
| **`web-01`** | `web` | `10.0.1.78` | Nginx reverse proxy load balancing HTTP traffic across backend application instances with production security headers. |
| **`app-01`** | `app` | `10.0.1.70` | Python HTTP microservice (`port 8080`) deployed via `serial: 1` rolling updates with `systemd` service management. |
| **`app-02`** | `app` | `10.0.1.81` | Python HTTP microservice (`port 8080`) providing high availability and round-robin load distribution behind Nginx. |
| **`db-01`** | `db` | `10.0.1.121` | PostgreSQL 16 database server configured with SCRAM-SHA-256 VPC authentication and custom local facts for service discovery. |

## Key DevOps & Ansible Engineering Highlights

* **Credential-Free AWS Dynamic Inventory (`amazon.aws.aws_ec2`)**: Automatically discovers running EC2 instances tagged `Env=prod` and dynamically groups them into `tag_Role_web`, `tag_Role_app`, and `tag_Role_db` via an IAM Instance Profile.
* **Modular Role-Based Architecture**: Separation of concerns across four reusable roles (`common`, `postgres`, `app`, `nginx`) with idempotent tasks, handlers, and Jinja2 templates.
* **Secrets Management (`Ansible Vault`)**: Database credentials (`vault_db_password`) are encrypted at rest inside `inventories/prod/group_vars/tag_Role_db/vault.yml` with `no_log: true` enforced on sensitive tasks.
* **Cross-Host Service Discovery via Custom Local Facts**: The `postgres` role writes `/etc/ansible/facts.d/db_metadata.fact` on `db-01`, allowing the `app` role's Jinja2 `systemd` unit template (`webapp.service.j2`) to dynamically inject `DB_HOST` without hardcoding IP addresses.
* **Zero-Downtime Rolling Updates & Error Handling**: Uses `serial: 1` and `max_fail_percentage: 0` alongside `block / rescue / always` deployment safeguards and control-node deployment locks (`delegate_to: localhost`).
* **Custom Python Ansible Module (`library/check_app_health.py`)**: Validates each application node's `/health` JSON payload (`status == "healthy"` and HTTP `200`) with a retry loop before advancing the rolling deployment.

## Repository Structure

```text
terraform-ansible-prod-platform/
├── .gitignore
├── README.md
├── Command_execution_output.txt
├── terraform/
│   ├── versions.tf
│   ├── variables.tf
│   ├── vpc.tf
│   ├── main.tf
│   └── outputs.tf
└── ansible/
    ├── ansible.cfg
    ├── site.yml
    ├── inventories/prod/
    │   ├── aws_ec2.yml
    │   └── group_vars/
    │       ├── all.yml
    │       └── tag_Role_db/
    │           ├── vars.yml
    │           └── vault.yml.example
    ├── library/
    │   └── check_app_health.py
    └── roles/
        ├── common/
        ├── postgres/
        ├── app/
        └── nginx/
```

## Quick Start

1. **Provision Infrastructure (`terraform/`):**

   ```bash
   cd terraform
   terraform init
   terraform apply -auto-approve -var="key_name=<your-key>" -var="my_ip_cidr=$(curl -4 -s ifconfig.me)/32"
   ```

2. **Transfer Files & Bootstrap Ansible on Control Node:**

   ```bash
   cd ..
   CONTROL_IP=$(terraform -chdir=terraform output -raw control_node_public_ip)
   scp -i ~/Downloads/<your-key>.pem ~/Downloads/<your-key>.pem ubuntu@${CONTROL_IP}:~/.ssh/id_rsa
   scp -i ~/Downloads/<your-key>.pem -r ansible ubuntu@${CONTROL_IP}:~/ansible
   ```

3. **Encrypt Vault & Run Master Playbook:**

   ```bash
   cd ~/ansible
   cp inventories/prod/group_vars/tag_Role_db/vault.yml.example inventories/prod/group_vars/tag_Role_db/vault.yml
   ansible-vault encrypt inventories/prod/group_vars/tag_Role_db/vault.yml
   ansible-playbook site.yml --ask-vault-pass
   ```

4. **Verify Load Balancing & Teardown:**

   ```bash
   WEB_IP=$(terraform -chdir=terraform output -raw web_server_public_ip)
   for i in {1..6}; do curl -s http://${WEB_IP}/; echo ""; done
   
   cd terraform
   terraform destroy -auto-approve -var="key_name=<your-key>" -var="my_ip_cidr=0.0.0.0/0"
   ```