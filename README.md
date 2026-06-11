# TP-EZ : Infrastructure AWS avec Terraform et Jenkins

## Table des matières

1. [Architecture](#architecture)
2. [Prérequis](#prérequis)
3. [Phase 1 - Déploiement manuel avec Terraform](#phase-1--déploiement-manuel-avec-terraform)
   - [Génération des clés SSH](#génération-des-clés-ssh)
   - [Initialisation Terraform](#initialisation-terraform)
   - [Plan Terraform](#plan-terraform)
   - [Apply Terraform](#apply-terraform)
4. [Infrastructure créée sur AWS](#infrastructure-créée-sur-aws)
   - [VPC](#vpc)
   - [Mappage réseau](#mappage-réseau)
   - [Subnets](#subnets)
   - [Route Tables](#route-tables)
   - [Internet Gateway](#internet-gateway)
   - [NAT Gateway](#nat-gateway)
   - [Security Groups](#security-groups)
   - [Instances EC2](#instances-ec2)
   - [Key Pairs](#key-pairs)
5. [Tests de connectivité](#tests-de-connectivité)
6. [Phase 2 - Automatisation avec Jenkins](#phase-2--automatisation-avec-jenkins)

---

## Architecture

![Architecture](screenshots/architecutre.png)

L'infrastructure repose sur un seul VPC divisé en quatre subnets :

- **Subnet public (`10.0.1.0/24`)** : contient la machine admin (bastion SSH) et le reverse proxy nginx. Ces deux machines ont une IP publique et sont accessibles depuis Internet selon leurs règles de sécurité respectives.
- **Subnets privés (`10.0.2.0/24`, `10.0.3.0/24`, `10.0.4.0/24`)** : chacun héberge un serveur web nginx dans une AZ différente. Ces machines n'ont pas d'IP publique et ne sont jamais directement accessibles depuis Internet.

Le flux réseau est le suivant :
- **HTTP** : Internet → Reverse Proxy (port 80) → Web Servers (round-robin)
- **SSH** : Internet → Admin Machine → Reverse Proxy / Web Servers (rebond)
- **Trafic sortant des web servers** : Web Servers → NAT Gateway → Internet (pour les mises à jour)

---

## Prérequis

![Prérequis](screenshots/00-prerequis.png)

- **Terraform** >= 1.0 installé en local
- **AWS CLI** configuré avec `aws configure` (clés d'accès, région `eu-west-3`)
- **Deux paires de clés SSH ED25519** générées avant le déploiement :
  - `~/.ssh/id_ed25519` + `id_ed25519.pub` : clé personnelle pour la machine admin uniquement
  - `~/.ssh/id_ed25519_shared` + `id_ed25519_shared.pub` : clé partagée pour le reverse proxy et les web servers, copiée sur l'admin pour permettre les rebonds SSH

Le choix d'avoir **deux clés distinctes** répond à une exigence de sécurité : la clé admin ne doit pas circuler sur les autres machines. Si une machine interne est compromise, l'attaquant n'obtient pas la clé qui donne accès au bastion.

---

## Phase 1 - Déploiement manuel avec Terraform

### Génération des clés SSH

```bash
# clé personnelle pour la machine admin
ssh-keygen -t ed25519 -f ~/.ssh/id_ed25519 -N "" -C "tp-ez-admin"

# clé partagée pour le reverse proxy et les web servers
ssh-keygen -t ed25519 -f ~/.ssh/id_ed25519_shared -N "" -C "tp-ez-shared"
```

![Clés SSH](screenshots/01-cles-ssh.png)

On utilise **ED25519** plutôt que RSA car il produit des clés plus courtes, plus rapides à vérifier, et considéré plus robuste cryptographiquement pour une sécurité équivalente.

---

### Initialisation Terraform

```bash
cd terraform/
terraform init
```

![Terraform Init](screenshots/02-terraform-init.png)

`terraform init` télécharge le provider AWS et initialise le backend local. Le fichier `.terraform.lock.hcl` généré verrouille la version du provider pour garantir la reproductibilité des déploiements.

---

### Plan Terraform

```bash
terraform plan
```

![Terraform Plan](screenshots/03-terraform-plan.png)

Le plan liste toutes les ressources qui vont être créées sans rien modifier sur AWS. C'est une étape de validation essentielle avant tout apply.

---

### Apply Terraform

```bash
terraform apply
```

![Terraform Apply](screenshots/04-terraform-apply.png)

Après confirmation, Terraform crée toutes les ressources dans l'ordre calculé par son graphe de dépendances. Les outputs affichés à la fin donnent les IPs publiques de l'admin machine et du reverse proxy, ainsi que les IPs privées des web servers.

---

## Infrastructure créée sur AWS

### VPC

```hcl
# je cree mon VPC principal avec le DNS active pour que les instances se resolvent par nom
resource "aws_vpc" "main" {
  cidr_block           = var.vpc_cidr
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = {
    Name = "${var.project_name}-vpc"
  }
}
```

![VPC](screenshots/05-aws-vpc.png)

`enable_dns_support` et `enable_dns_hostnames` sont activés pour que les instances EC2 obtiennent des noms DNS internes au VPC, ce qui facilite la résolution de noms entre machines.

---

### Mappage réseau

![Mappage réseau](screenshots/06-aws-mappage-vpc.png)

Le mappage réseau montre visuellement la répartition des subnets dans les AZs et leur association aux route tables. Le subnet public est en `eu-west-3a`, les trois subnets privés sont répartis sur `eu-west-3a`, `eu-west-3b` et `eu-west-3c`.

---

### Subnets

```hcl
# mon subnet public contient l'admin machine et le reverse proxy
resource "aws_subnet" "public" {
  vpc_id                  = aws_vpc.main.id
  cidr_block              = "10.0.1.0/24"
  availability_zone       = "eu-west-3a"
  map_public_ip_on_launch = true

  tags = {
    Name = "${var.project_name}-subnet-public"
  }
}

# je cree 3 subnets prives, un par AZ, chacun accueillera un web server
resource "aws_subnet" "private" {
  count             = 3
  vpc_id            = aws_vpc.main.id
  cidr_block        = "10.0.${count.index + 2}.0/24"
  availability_zone = element(["eu-west-3a", "eu-west-3b", "eu-west-3c"], count.index)

  tags = {
    Name = "${var.project_name}-subnet-private-${count.index + 1}"
  }
}
```

![Subnets](screenshots/07-aws-subnets.png)

`map_public_ip_on_launch = true` sur le subnet public assigne automatiquement une IP publique à chaque instance qui y est créée. Les subnets privés n'ont pas cette option, donc les web servers n'ont aucune IP publique et sont inaccessibles directement depuis Internet.

---

### Route Tables

```hcl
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
```

![Route tables](screenshots/08-aws-route-tables.png)

Deux route tables distinctes :
- **Route table publique** : tout le trafic sortant (`0.0.0.0/0`) passe par l'Internet Gateway. Les machines du subnet public communiquent directement avec Internet.
- **Route table privée** : tout le trafic sortant passe par le NAT Gateway. Les web servers peuvent télécharger des paquets comme nginx ou des mises à jour, mais restent injoignables depuis l'extérieur.

---

### Internet Gateway

```hcl
# je rattache une internet gateway a mon VPC pour que le subnet public ait acces a Internet
resource "aws_internet_gateway" "igw" {
  vpc_id = aws_vpc.main.id

  tags = {
    Name = "${var.project_name}-igw"
  }
}
```

![Internet Gateway](screenshots/09-aws-igw.png)

L'IGW est le point d'entrée et de sortie vers Internet pour le subnet public. Sans IGW, même les machines avec une IP publique ne peuvent pas communiquer avec Internet.

---

### NAT Gateway

```hcl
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
```

![NAT Gateway](screenshots/10-aws-nat-gateway.png)

Le NAT Gateway est placé dans le subnet **public** car il a besoin d'un accès Internet, et il dispose d'une **Elastic IP** fixe. Il traduit les adresses privées des web servers en sa propre IP publique pour les requêtes sortantes. Les connexions entrantes depuis Internet vers les web servers sont bloquées, seules les réponses aux requêtes initiées par les web servers peuvent passer.

---

### Security Groups

Les security groups fonctionnent comme des pare-feux au niveau des instances. Chaque instance n'accepte que le trafic strictement nécessaire.

**SG Admin** : SSH uniquement depuis l'IP autorisée (variable `admin_ssh_cidr`)

```hcl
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
}
```

![SG Admin](screenshots/11-aws-sg-admin.png)

---

**SG Reverse Proxy** : HTTP depuis Internet et SSH uniquement depuis le subnet public (`10.0.1.0/24`)

```hcl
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
    cidr_blocks = ["10.0.1.0/24"]
  }

  egress {
    description = "Tout le trafic sortant autorise"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}
```

![SG Reverse Proxy](screenshots/12-aws-sg-reverse-proxy.png)

---

**SG Web Server** : HTTP et SSH uniquement depuis le subnet public. Les web servers ne sont jamais accessibles directement depuis Internet.

```hcl
# le SG web server n'accepte le HTTP que depuis le subnet public (reverse proxy)
resource "aws_security_group" "sg_web_server" {
  vpc_id      = aws_vpc.main.id
  name        = "${var.project_name}-sg-web-server"
  description = "HTTP depuis reverse proxy et SSH depuis admin machine"

  ingress {
    description = "HTTP depuis le reverse proxy"
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["10.0.1.0/24"]
  }

  ingress {
    description = "SSH depuis admin machine"
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = ["10.0.1.0/24"]
  }

  egress {
    description = "Tout le trafic sortant autorise"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}
```

![SG Web Server](screenshots/13-aws-sg-web-server.png)

---

### Instances EC2

```hcl
# je deploie d'abord les web servers pour que leurs IPs soient connues
# avant de configurer le reverse proxy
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
    <html><body>
      <h1>Web Server $SERVER_NUM</h1>
      <p>Hostname : $HOSTNAME</p>
      <p>IP       : $PRIVATE_IP</p>
    </body></html>
    HTML
  EOF

  tags = {
    Name = "${var.project_name}-web-server-${count.index + 1}"
  }
}

# le reverse proxy est déployé après les web servers grâce à depends_on
# pour que Terraform ait les IPs privées à interpoler dans le user_data
resource "aws_instance" "reverse_proxy" {
  ami                    = var.ami_id
  instance_type          = var.instance_type
  subnet_id              = aws_subnet.public.id
  vpc_security_group_ids = [aws_security_group.sg_reverse_proxy.id]
  key_name               = aws_key_pair.shared_key.key_name

  depends_on = [aws_instance.web_server]

  user_data = <<-EOF
    #!/bin/bash
    echo "${aws_key_pair.shared_key.public_key}" >> /home/ec2-user/.ssh/authorized_keys
    chmod 600 /home/ec2-user/.ssh/authorized_keys
    chown ec2-user:ec2-user /home/ec2-user/.ssh/authorized_keys

    # j'utilise amazon-linux-extras car yum install nginx echoue silencieusement
    # sur Amazon Linux 2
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
```

![Instances EC2](screenshots/14-aws-ec2-instances.png)

**Points importants :**

- **`depends_on = [aws_instance.web_server]`** : force Terraform à créer les web servers avant le reverse proxy. Sans ce `depends_on`, Terraform pourrait créer le reverse proxy en parallèle alors que les IPs des web servers ne sont pas encore connues, rendant la configuration nginx invalide.
- **Injection de la clé SSH dans `user_data`** : cloud-init (le système d'initialisation d'AWS) place la clé SSH dans `authorized_keys` au démarrage, mais il y a une fenêtre de temps où la clé n'est pas encore présente. L'injection explicite en début de `user_data` garantit que la connexion SSH est possible immédiatement.
- **`amazon-linux-extras install nginx1 -y`** : sur Amazon Linux 2, `yum install nginx` échoue silencieusement car nginx n'est pas dans les dépôts de base. Il faut passer par `amazon-linux-extras` qui active le dépôt nginx1.

---

### Key Pairs

```hcl
# j'utilise une cle dediee a l'admin machine, differente des autres machines comme demande
# j'utilise pathexpand pour que Terraform resolve le ~ correctement
resource "aws_key_pair" "admin_key" {
  key_name   = "${var.project_name}-admin-key"
  public_key = file(pathexpand("~/.ssh/id_ed25519.pub"))
}

# je cree une cle partagee pour le reverse proxy et les web servers
# cette cle sera placee sur la machine admin pour pouvoir s'y connecter en rebond
resource "aws_key_pair" "shared_key" {
  key_name   = "${var.project_name}-shared-key"
  public_key = file(pathexpand("~/.ssh/id_ed25519_shared.pub"))
}
```

![Key Pairs](screenshots/15-aws-key-pairs.png)

`pathexpand("~/.ssh/...")` est utilisé car la fonction `file()` de Terraform ne résout pas le `~` automatiquement. Sans `pathexpand`, Terraform chercherait littéralement un fichier nommé `~/.ssh/id_ed25519.pub` et échouerait.

---

## Tests de connectivité

### SSH vers la machine admin (depuis Internet)

```bash
ssh -i ~/.ssh/id_ed25519 ec2-user@<admin_public_ip>
```

![SSH Admin](screenshots/16-test-ssh-admin.png)

---

### SSH vers le reverse proxy (rebond depuis admin)

Depuis la machine admin, on se connecte au reverse proxy via son IP **privée** (`10.0.1.x`). La clé partagée doit être présente sur l'admin machine.

```bash
# copier la clé partagée sur l'admin machine (depuis le poste local)
scp -i ~/.ssh/id_ed25519 ~/.ssh/id_ed25519_shared ec2-user@<admin_public_ip>:~/.ssh/

# depuis l'admin machine
ssh -i ~/.ssh/id_ed25519_shared ec2-user@<reverse_proxy_private_ip>
```

![SSH Reverse Proxy depuis Admin](screenshots/17-test-ssh-rp-depuis-admin.png)

---

### SSH vers les web servers (rebond depuis admin)

```bash
ssh -i ~/.ssh/id_ed25519_shared ec2-user@<ws1_private_ip>
ssh -i ~/.ssh/id_ed25519_shared ec2-user@<ws2_private_ip>
ssh -i ~/.ssh/id_ed25519_shared ec2-user@<ws3_private_ip>
```

![SSH Web Server 1](screenshots/18-test-ssh-ws1-depuis-admin.png)
![SSH Web Server 2](screenshots/19-test-ssh-ws2-depuis-admin.png)
![SSH Web Server 3](screenshots/20-test-ssh-ws3-depuis-admin.png)

---

### Test HTTP direct sur chaque web server (depuis admin)

```bash
curl http://<ws1_private_ip>
curl http://<ws2_private_ip>
curl http://<ws3_private_ip>
```

![Curl WS1](screenshots/21-test-curl-ws-1.png)
![Curl WS2](screenshots/22-test-curl-ws-2.png)
![Curl WS3](screenshots/23-test-curl-ws-3.png)

Chaque web server répond avec sa page identifiant son numéro, son hostname et son IP privée.

---

### Test du round-robin via le reverse proxy (depuis admin)

```bash
for i in $(seq 1 6); do curl -s http://<reverse_proxy_private_ip> | grep "Web Server"; done
```

![Round-robin](screenshots/24-test-round-robin.png)

Le reverse proxy distribue les requêtes successivement sur WS1 → WS2 → WS3 → WS1 → ... conformément à la configuration upstream nginx sans directive `weight` (équilibrage équitable par défaut).

---

### Test navigateur depuis Internet

```
http://<reverse_proxy_public_ip>
```

![Test navigateur](screenshots/25-test-navigateur.png)

En rafraîchissant plusieurs fois la page, le navigateur reçoit alternativement les pages de chacun des trois web servers.

---

### Destroy de l'infrastructure manuelle

```bash
terraform destroy
```

![Terraform Destroy](screenshots/26-terraform-destroy.png)

---

## Phase 2 - Automatisation avec Jenkins

### Choix du job freestyle

J'ai choisi un **job freestyle** plutôt qu'un pipeline Jenkinsfile pour deux raisons :

1. **Visibilité** : tous les paramètres sont configurables depuis l'interface graphique Jenkins sans toucher au code. Un utilisateur peut changer la région, le CIDR ou le type d'instance sans ouvrir un fichier.
2. **Simplicité d'entrée** : un job freestyle est plus accessible pour comprendre le mécanisme Jenkins. Le script bash `deploy.sh` est autonome et peut aussi être exécuté en dehors de Jenkins, ce qui n'est pas le cas d'un Jenkinsfile.

---

### Choix du Active Choices Parameter pour VPC_ID

Le paramètre `VPC_ID` utilise le plugin **Active Choices** avec un script Groovy qui interroge l'AWS CLI **au moment où l'utilisateur lance le build**. Cela apporte deux avantages :

- **Sécurité** : on ne peut sélectionner que les VPCs qui existent réellement dans AWS. Impossible de saisir un ID inventé ou celui d'un autre compte.
- **Confort** : pas besoin de connaître l'ID du VPC par cœur. La liste est générée dynamiquement.

```groovy
def cmd = "aws ec2 describe-vpcs --region eu-west-3 --query Vpcs[*].VpcId --output text"
def output = cmd.execute().text
return output.split('\t').collect { it.trim() }.findAll { it }
```

> **Important** : le sandbox Groovy doit être **désactivé** dans la configuration du paramètre. Le sandbox bloque l'exécution de commandes système comme `cmd.execute()`, ce qui empêche l'appel à l'AWS CLI.

---

### Choix du heredoc pour embarquer main2.tf

Le fichier `main2.tf` est embarqué directement dans `deploy.sh` via un heredoc `<<'TFEOF'`. À chaque exécution, le script recrée le dossier `/tmp/terraform-$PROJECT_NAME/` et génère le fichier Terraform dedans.

**Avantages :**
- Un seul fichier à maintenir et à coller dans Jenkins
- Le main2.tf est toujours synchronisé avec le script
- Pas besoin de cloner un dépôt Git dans Jenkins

**Pourquoi `<<'TFEOF'` avec les guillemets ?**  
Les guillemets simples autour du délimiteur empêchent le shell d'interpoler les variables Bash à l'intérieur du heredoc. Terraform a sa propre syntaxe `${...}` qui ressemble à celle de Bash. Sans les guillemets simples, le shell tenterait d'interpréter `${var.project_name}` comme une variable Bash et produirait une chaîne vide.

---

### Gestion des clés SSH dans Jenkins

Jenkins s'exécute en tant qu'utilisateur système `jenkins` dont le home est `/var/lib/jenkins/`. Les clés SSH de l'utilisateur `nsid2003` sont dans `/home/nsid2003/.ssh/` et inaccessibles par Jenkins.

Pour résoudre ce problème sans copier les clés dans le home de Jenkins, le script lit les clés directement depuis leur chemin absolu et les passe à Terraform via des **variables d'environnement `TF_VAR_`** :

```bash
# je lis les clés SSH depuis leurs chemins fixes
# NOTE pour réutilisation : modifier ces deux lignes avec vos propres chemins
ADMIN_PUBLIC_KEY=$(cat /home/nsid2003/.ssh/id_ed25519.pub)
SHARED_PUBLIC_KEY=$(cat /home/nsid2003/.ssh/id_ed25519_shared.pub)

# je passe les clés via TF_VAR_ pour éviter les problèmes d'espaces dans -var
export TF_VAR_admin_public_key="$ADMIN_PUBLIC_KEY"
export TF_VAR_shared_public_key="$SHARED_PUBLIC_KEY"
```

Les clés sont passées via `TF_VAR_` plutôt que via `-var` car les clés SSH contiennent des espaces (`ssh-ed25519 AAAA... commentaire`) qui cassent le parsing de `-var=key=value` en ligne de commande.

Pour que Jenkins puisse lire les fichiers `.pub`, les permissions suivantes sont nécessaires :

```bash
chmod 711 /home/nsid2003          # traversable par tous
chmod 711 /home/nsid2003/.ssh     # traversable par tous
chmod 644 /home/nsid2003/.ssh/id_ed25519.pub
chmod 644 /home/nsid2003/.ssh/id_ed25519_shared.pub
```

---

### Paramètres du job Jenkins

| Paramètre | Type | Valeur par défaut | Description |
|---|---|---|---|
| `ACTION` | Choice | `plan` | Action Terraform : `init` / `plan` / `apply` / `destroy` |
| `AWS_REGION` | String | `eu-west-3` | Région AWS cible |
| `VPC_CIDR` | String | `10.0.0.0/16` | CIDR block du VPC à créer |
| `PROJECT_NAME` | String | `tp-ez` | Nom du projet, utilisé comme préfixe de toutes les ressources AWS |
| `INSTANCE_TYPE` | String | `t3.micro` | Type d'instance EC2 pour toutes les machines |
| `AMI_ID` | String | `ami-082e37b44c606df7e` | AMI Amazon Linux 2 valide pour `eu-west-3` |
| `ADMIN_SSH_CIDR` | String | `0.0.0.0/0` | CIDR autorisé à se connecter en SSH sur l'admin machine |
| `VPC_ID` | Active Choices | (liste dynamique) | ID du VPC à cibler pour le destroy, généré depuis AWS |

---

### Lancement du build avec paramètres

![Paramètres du build](screenshots/27-jenkins-build-with-params.png)

---

### Action : init

`terraform init` télécharge le provider AWS dans le dossier de travail. Cette étape est exécutée automatiquement avant chaque action, mais peut être lancée seule pour vérifier la configuration.

```bash
terraform init
echo "[1/1] Init terminé."
```

![Console init](screenshots/28-jenkins-console-init.png)

---

### Action : plan

Le plan valide la configuration Terraform et affiche les ressources qui seraient créées ou modifiées, sans toucher à AWS.

```bash
echo "[1/2] Lancement du plan..."
terraform plan $TF_VARS
echo "[2/2] Plan terminé."
```

![Console plan](screenshots/29-jenkins-console-plan.png)

---

### Action : apply

L'apply crée toutes les ressources sur AWS et affiche les outputs en fin d'exécution. Le `vpc_id` affiché dans les outputs est celui à utiliser pour le destroy.

```bash
echo "[1/3] Lancement du déploiement..."
terraform apply -auto-approve $TF_VARS
echo "[2/3] Déploiement terminé."

echo "Outputs :"
terraform output
echo "[3/3] Outputs affichés."
```

![Console apply](screenshots/30-jenkins-console-apply.png)

---

### Action : destroy - sélection du VPC via Active Choices

L'utilisateur sélectionne le VPC à détruire depuis la liste déroulante générée dynamiquement par le script Groovy.

![Active Choices VPC](screenshots/31-jenkins-console-params-active-choise-approved.png)

---

### Action : destroy - paramètres du build

![Paramètres destroy](screenshots/32-jenkins-console-params-start-details.png)

---

### Action : destroy - confirmation du VPC ciblé

Avant de lancer le destroy, le script affiche les détails du VPC sélectionné pour confirmer qu'on cible bien la bonne infrastructure.

```bash
echo "[1/3] VPC ciblé : $VPC_ID"
aws ec2 describe-vpcs \
    --region "$AWS_REGION" \
    --vpc-ids "$VPC_ID" \
    --query "Vpcs[*].{ID:VpcId,CIDR:CidrBlock,Name:Tags[?Key=='Name']|[0].Value}" \
    --output table
echo "[2/3] VPC confirmé."
```

![Confirmation VPC](screenshots/33-jenkins-console-params-confirm-vpc-details.png)

---

### Action : destroy - exécution

```bash
terraform destroy -auto-approve $TF_VARS
echo "[3/3] Infrastructure $PROJECT_NAME (VPC $VPC_ID) détruite avec succès."
```

![Console destroy](screenshots/34-jenkins-console-destroy.png)
