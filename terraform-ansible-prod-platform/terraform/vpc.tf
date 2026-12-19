# 1. Virtual Private Cloud (65,536 private IPs: 10.0.0.0 - 10.0.255.255)
resource "aws_vpc" "ansible_vpc" {
  cidr_block           = "10.0.0.0/16"
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = {
    Name = "ansible-lab-vpc"
  }
}

# 2. Public Subnet (256 IPs in ap-south-1a with auto-assigned Public IPs)
resource "aws_subnet" "ansible_public_subnet" {
  vpc_id                  = aws_vpc.ansible_vpc.id
  cidr_block              = "10.0.1.0/24"
  availability_zone       = "${var.aws_region}a"
  map_public_ip_on_launch = true

  tags = {
    Name = "ansible-public-subnet"
  }
}

# 3. Internet Gateway (Provides internet access to the VPC)
resource "aws_internet_gateway" "ansible_igw" {
  vpc_id = aws_vpc.ansible_vpc.id

  tags = {
    Name = "ansible-lab-igw"
  }
}

# 4. Public Route Table (Routes all outbound traffic 0.0.0.0/0 to the IGW)
resource "aws_route_table" "ansible_public_rt" {
  vpc_id = aws_vpc.ansible_vpc.id

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.ansible_igw.id
  }

  tags = {
    Name = "ansible-public-rt"
  }
}

# 5. Associate the Route Table with the Public Subnet
resource "aws_route_table_association" "ansible_public_rta" {
  subnet_id      = aws_subnet.ansible_public_subnet.id
  route_table_id = aws_route_table.ansible_public_rt.id
}
