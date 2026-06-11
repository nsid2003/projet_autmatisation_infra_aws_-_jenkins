# provider

terraform {
  required_version = ">= 1.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

provider "aws" {
  region = var.aws_region
}

# variables
# aucune valeur par defaut — toutes les variables sont passees par deploy.sh via -var

variable "aws_region" {
  description = "Region AWS"
  type        = string
}

variable "vpc_cidr" {
  description = "CIDR du VPC"
  type        = string
}

variable "project_name" {
  description = "Nom du projet"
  type        = string
}

variable "ami_id" {
  description = "AMI Amazon Linux 2 pour eu-west-3"
  type        = string
}

variable "instance_type" {
  description = "Type des instances EC2"
  type        = string
}

# je restreins l'acces SSH a mon IP pour ne pas exposer l'admin machine a tout Internet
variable "admin_ssh_cidr" {
  description = "IP autorisee a se connecter en SSH sur l'admin machine"
  type        = string
}

variable "admin_public_key" {
  description = "Cle publique SSH de l'admin machine"
  type        = string
}

variable "shared_public_key" {
  description = "Cle publique SSH partagee pour le reverse proxy et les web servers"
  type        = string
}

# vpc

# je cree mon VPC principal avec le DNS active pour que les instances se resolvent par nom
resource "aws_vpc" "main" {
  cidr_block           = var.vpc_cidr
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = {
    Name = "${var.project_name}-vpc"
  }
}

# internet gateway

# je rattache une internet gateway a mon VPC pour que le subnet public ait acces a Internet
resource "aws_internet_gateway" "igw" {
  vpc_id = aws_vpc.main.id

  tags = {
    Name = "${var.project_name}-igw"
  }
}

# subnets

# mon subnet public contient l'admin machine et le reverse proxy
resource "aws_subnet" "public" {
  vpc_id                  = aws_vpc.main.id
  cidr_block              = cidrsubnet(var.vpc_cidr, 8, 1)
  availability_zone       = "${var.aws_region}a"
  map_public_ip_on_launch = true

  tags = {
    Name = "${var.project_name}-subnet-public"
  }
}

# je cree 3 subnets prives, un par AZ, chacun accueillera un web server
resource "aws_subnet" "private" {
  count             = 3
  vpc_id            = aws_vpc.main.id
  cidr_block        = cidrsubnet(var.vpc_cidr, 8, count.index + 2)
  availability_zone = element(["${var.aws_region}a", "${var.aws_region}b", "${var.aws_region}c"], count.index)

  tags = {
    Name = "${var.project_name}-subnet-private-${count.index + 1}"
  }
}

# nat gateway

# j'ai besoin d'une IP elastique pour associer mon NAT gateway
resource "aws_eip" "nat_eip" {
  domain = "vpc"

  tags = {
    Name = "${var.project_name}-nat-eip"
  }
}

# je place mon NAT gateway dans le subnet public pour que mes web servers prives
# puissent sortir sur Internet sans avoir d'IP publique
resource "aws_nat_gateway" "nat" {
  allocation_id = aws_eip.nat_eip.id
  subnet_id     = aws_subnet.public.id

  tags = {
    Name = "${var.project_name}-nat-gw"
  }
}

# route tables

# ma route table publique envoie tout le trafic sortant vers l'internet gateway
resource "aws_route_table" "public_rt" {
  vpc_id = aws_vpc.main.id

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.igw.id
  }

  tags = {
    Name = "${var.project_name}-rt-public"
  }
}

# j'associe mon subnet public a la route table publique
resource "aws_route_table_association" "public_rta" {
  subnet_id      = aws_subnet.public.id
  route_table_id = aws_route_table.public_rt.id
}

# la route table privee fait passer le trafic sortant par le NAT gateway
resource "aws_route_table" "private_rt" {
  vpc_id = aws_vpc.main.id

  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.nat.id
  }

  tags = {
    Name = "${var.project_name}-rt-private"
  }
}

# j'associe mes 3 subnets prives a la route table privee
resource "aws_route_table_association" "private_rta" {
  count          = 3
  subnet_id      = aws_subnet.private[count.index].id
  route_table_id = aws_route_table.private_rt.id
}

# security groups

# le SG admin autorise uniquement le SSH depuis l'IP passee en parametre
resource "aws_security_group" "sg_admin" {
  vpc_id      = aws_vpc.main.id
  name        = "${var.project_name}-sg-admin"
  description = "SSH depuis Internet"

  ingress {
    description = "SSH depuis Internet"
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = [var.admin_ssh_cidr]
  }

  egress {
    description = "Tout le trafic sortant autorise"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "${var.project_name}-sg-admin"
  }
}

# le SG reverse proxy accepte le HTTP depuis Internet et le SSH depuis le subnet public uniquement
resource "aws_security_group" "sg_reverse_proxy" {
  vpc_id      = aws_vpc.main.id
  name        = "${var.project_name}-sg-reverse-proxy"
  description = "HTTP depuis Internet et SSH depuis admin machine"

  ingress {
    description = "HTTP depuis Internet"
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  ingress {
    description = "SSH depuis admin machine"
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = [cidrsubnet(var.vpc_cidr, 8, 1)]
  }

  egress {
    description = "Tout le trafic sortant autorise"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "${var.project_name}-sg-reverse-proxy"
  }
}

# le SG web server n'accepte le HTTP que depuis le subnet public (reverse proxy)
# les web servers ne sont jamais accessibles directement depuis Internet
resource "aws_security_group" "sg_web_server" {
  vpc_id      = aws_vpc.main.id
  name        = "${var.project_name}-sg-web-server"
  description = "HTTP depuis reverse proxy et SSH depuis admin machine"

  ingress {
    description = "HTTP depuis le reverse proxy"
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = [cidrsubnet(var.vpc_cidr, 8, 1)]
  }

  ingress {
    description = "SSH depuis admin machine"
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = [cidrsubnet(var.vpc_cidr, 8, 1)]
  }

  egress {
    description = "Tout le trafic sortant autorise"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "${var.project_name}-sg-web-server"
  }
}

# cles ssh

# j'utilise une cle dediee a l'admin machine, differente des autres machines comme demande
resource "aws_key_pair" "admin_key" {
  key_name   = "${var.project_name}-admin-key"
  public_key = var.admin_public_key
}

# je cree une cle partagee pour le reverse proxy et les web servers
# cette cle sera placee sur la machine admin pour pouvoir s'y connecter en rebond
resource "aws_key_pair" "shared_key" {
  key_name   = "${var.project_name}-shared-key"
  public_key = var.shared_public_key
}

# instances ec2

# je deploie d'abord les web servers pour que leurs IPs soient connues avant de configurer le reverse proxy
resource "aws_instance" "web_server" {
  count                  = 3
  ami                    = var.ami_id
  instance_type          = var.instance_type
  subnet_id              = aws_subnet.private[count.index].id
  vpc_security_group_ids = [aws_security_group.sg_web_server.id]
  key_name               = aws_key_pair.shared_key.key_name

  user_data = <<-EOF
    #!/bin/bash
    # j'injecte la cle SSH en premier avant que cloud-init ne se termine
    echo "${aws_key_pair.shared_key.public_key}" >> /home/ec2-user/.ssh/authorized_keys
    chmod 600 /home/ec2-user/.ssh/authorized_keys
    chown ec2-user:ec2-user /home/ec2-user/.ssh/authorized_keys

    amazon-linux-extras install nginx1 -y
    systemctl start nginx
    systemctl enable nginx
    HOSTNAME=$(hostname)
    PRIVATE_IP=$(hostname -I | awk '{print $1}')
    SERVER_NUM=${count.index + 1}
    cat > /usr/share/nginx/html/index.html <<HTML
    <html>
      <body>
        <h1>Web Server $SERVER_NUM</h1>
        <p>Hostname : $HOSTNAME</p>
        <p>IP       : $PRIVATE_IP</p>
      </body>
    </html>
    HTML
  EOF

  tags = {
    Name = "${var.project_name}-web-server-${count.index + 1}"
  }
}

# le reverse proxy nginx distribue le trafic en round-robin vers les 3 web servers
# je depends_on les web servers pour que Terraform ait leurs IPs privees avant de creer cette instance
# j'utilise amazon-linux-extras car yum install nginx echoue silencieusement sur Amazon Linux 2
resource "aws_instance" "reverse_proxy" {
  ami                    = var.ami_id
  instance_type          = var.instance_type
  subnet_id              = aws_subnet.public.id
  vpc_security_group_ids = [aws_security_group.sg_reverse_proxy.id]
  key_name               = aws_key_pair.shared_key.key_name

  depends_on = [aws_instance.web_server]

  user_data = <<-EOF
    #!/bin/bash
    # j'injecte la cle SSH en premier avant que cloud-init ne se termine
    echo "${aws_key_pair.shared_key.public_key}" >> /home/ec2-user/.ssh/authorized_keys
    chmod 600 /home/ec2-user/.ssh/authorized_keys
    chown ec2-user:ec2-user /home/ec2-user/.ssh/authorized_keys

    amazon-linux-extras install nginx1 -y
    systemctl start nginx
    systemctl enable nginx

    cat > /etc/nginx/conf.d/load_balancer.conf <<'NGINX'
    upstream web_servers {
        server ${aws_instance.web_server[0].private_ip}:80;
        server ${aws_instance.web_server[1].private_ip}:80;
        server ${aws_instance.web_server[2].private_ip}:80;
    }

    server {
        listen 80;

        location / {
            proxy_pass http://web_servers;
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
        }
    }
    NGINX

    systemctl reload nginx
  EOF

  tags = {
    Name = "${var.project_name}-reverse-proxy"
  }
}

# la machine admin sert de bastion SSH pour acceder au reste de l'infrastructure
resource "aws_instance" "admin_machine" {
  ami                    = var.ami_id
  instance_type          = var.instance_type
  subnet_id              = aws_subnet.public.id
  vpc_security_group_ids = [aws_security_group.sg_admin.id]
  key_name               = aws_key_pair.admin_key.key_name

  tags = {
    Name = "${var.project_name}-admin-machine"
  }
}

# outputs

output "vpc_id" {
  description = "ID du VPC cree"
  value       = aws_vpc.main.id
}

output "admin_machine_ip" {
  description = "IP publique de l'admin machine"
  value       = aws_instance.admin_machine.public_ip
}

output "reverse_proxy_ip" {
  description = "IP publique du reverse proxy"
  value       = aws_instance.reverse_proxy.public_ip
}

output "web_server_ips" {
  description = "IPs privees des web servers"
  value       = aws_instance.web_server[*].private_ip
}
