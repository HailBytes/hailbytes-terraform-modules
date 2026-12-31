locals {

  # Load-balancer health probe path, per product. See the identical note in
  # modules/ha-hot-hot: "/health" matches no route in either product -- SAT
  # serves /api/health, ASM serves /api/ready -- so a hardcoded "/health" probe
  # never marks a backend healthy and the pool comes up empty.
  health_check_path = var.health_check_path != null ? var.health_check_path : (
    var.product == "sat" ? "/api/health" : "/api/ready"
  )
  # ----- Application ports -----
  #
  # Same derivation as every other tier: SAT serves its admin UI on 3333
  # (config.json `listen_url`) and ASM publishes 443 from its proxy container.
  # This tier hardcoded 443 on the target group, its health check, and both
  # sides of the ALB-to-instance hop, which meant a SAT autoscale deployment
  # health-checked a port no instance binds: an empty target group and an ALB
  # returning 503 to everything.
  #
  # The ALB's admin listener stays on 443 -- that is the public port and is not
  # what was broken.
  #
  # SAT also serves the phishing/landing surface, in plaintext, on phish_port
  # (hailbytes-sat/config.json: `phish_server.listen_url` 0.0.0.0:80,
  # `use_tls` false). That surface IS the product -- landing pages and the
  # click/open tracking behind them -- so the ALB fronts it on :80 for SAT,
  # mirroring the port-80 frontend rule in ha-hot-hot/azure. ASM has no
  # phishing surface and gets none of these resources.
  admin_port = coalesce(var.admin_port, var.product == "sat" ? 3333 : 443)
  phish_port = coalesce(var.phish_port, 80)

  # Who may reach the phishing/landing surface, as opposed to the admin
  # console. See the phish_allowed_cidrs variable: one shared list means an
  # operator who locks the console to an office range also locks every
  # simulation target out of the landing pages, and the campaign then sends and
  # records nothing. Null inherits allowed_cidrs, so an existing deployment
  # plans clean.
  phish_cidrs = var.phish_allowed_cidrs != null ? var.phish_allowed_cidrs : var.allowed_cidrs

  # SAT's :80 is the landing surface, so it cannot also be the HTTP->HTTPS
  # redirect: an HTTP 301 sent to a target who clicked a phishing link breaks
  # the simulation. var.enable_http_redirect therefore applies to ASM only.
  # Gating it here rather than erroring keeps the default (true) usable on
  # both products -- a validation error would fail plan for every SAT caller
  # until they edited their tfvars.
  enable_http_redirect = var.product == "asm" && var.enable_http_redirect

  name_prefix = coalesce(var.name_prefix, "hailbytes-${var.product}-${var.environment}")

  # AWS Marketplace listings (subscribe before applying):
  #   ASM: https://aws.amazon.com/marketplace/pp/prodview-66d5bswmbtfhs
  #   SAT: https://aws.amazon.com/marketplace/pp/prodview-yyk6iton3ghu4
  marketplace_product_codes = {
    asm = "1n57wg1f6735e30vj5fn420bp"
    sat = "d19hjbz3gakqdlonlf8twdmll"
  }

  ami_name_pattern = {
    asm = "hailbytes-asm-*"
    sat = "hailbytes-sat-*"
  }

  effective_product_code = coalesce(var.marketplace_product_code, local.marketplace_product_codes[var.product])

  common_tags = merge(
    {
      Name        = local.name_prefix
      Product     = "hailbytes-${var.product}"
      Environment = var.environment
      ManagedBy   = "terraform"
      Module      = "hailbytes-terraform-modules/unlimited-scale/aws"
    },
    var.tags,
  )

  # Shared session store: required by every horizontally-scaled SAT/ASM
  # deployment because every ASG instance has to read the same session map
  # and worker-lock heartbeat. Provisioned by default; can be overridden.
  provision_managed_redis = var.enable_managed_redis && var.redis_endpoint_override == null
  effective_redis_host    = local.provision_managed_redis ? one(aws_elasticache_replication_group.main[*].primary_endpoint_address) : var.redis_endpoint_override
  effective_redis_port    = local.provision_managed_redis ? 6379 : var.redis_endpoint_override_port
}

data "aws_region" "current" {}
data "aws_caller_identity" "current" {}

# Cross-variable constraints that cannot be expressed inside individual variable
# validation blocks (which only see the one variable being declared).
resource "terraform_data" "validate_asg_sizing" {
  lifecycle {
    precondition {
      condition     = var.asg_min_size <= var.asg_desired_capacity && var.asg_desired_capacity <= var.asg_max_size
      error_message = "asg_desired_capacity (${var.asg_desired_capacity}) must be between asg_min_size (${var.asg_min_size}) and asg_max_size (${var.asg_max_size})."
    }
    precondition {
      condition     = var.db_max_allocated_storage_gb >= var.db_allocated_storage_gb
      error_message = "db_max_allocated_storage_gb (${var.db_max_allocated_storage_gb}) must be >= db_allocated_storage_gb (${var.db_allocated_storage_gb})."
    }
  }
}

data "aws_ami" "hailbytes" {
  most_recent = true
  owners      = ["aws-marketplace"]

  filter {
    name   = "product-code"
    values = [local.effective_product_code]
  }

  filter {
    name   = "name"
    values = [local.ami_name_pattern[var.product]]
  }
}

# ----- KMS -----

# The Auto Scaling service-linked role is created the first time an Auto Scaling
# group is created, so it may not exist when this key is created. A key policy
# must name existing principals (KMS PutKeyPolicy docs), so the grant to the role
# is added only when the role exists. A missing role leaves the policy valid.
data "aws_iam_roles" "autoscaling_slr" {
  count       = var.enable_customer_managed_key ? 1 : 0
  path_prefix = "/aws-service-role/autoscaling.amazonaws.com/"
  name_regex  = "^AWSServiceRoleForAutoScaling$"
}

resource "aws_kms_key" "main" {
  count                   = var.enable_customer_managed_key ? 1 : 0
  description             = "${local.name_prefix} CMK for EBS, RDS, Secrets, S3 logs"
  deletion_window_in_days = 30
  enable_key_rotation     = true
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat([
      {
        Sid       = "EnableRootAccountAdministration"
        Effect    = "Allow"
        Principal = { AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root" }
        Action    = "kms:*"
        Resource  = "*"
      },
      {
        # CloudWatch Logs is a service principal: IAM policy alone cannot grant it.
        Sid       = "AllowCloudWatchLogsFlowLogGroup"
        Effect    = "Allow"
        Principal = { Service = "logs.${data.aws_region.current.name}.amazonaws.com" }
        Action    = ["kms:Encrypt", "kms:Decrypt", "kms:ReEncrypt*", "kms:GenerateDataKey*", "kms:Describe*"]
        Resource  = "*"
        Condition = { ArnLike = { "kms:EncryptionContext:aws:logs:arn" = "arn:aws:logs:${data.aws_region.current.name}:${data.aws_caller_identity.current.account_id}:log-group:/aws/vpc-flow-logs/${local.name_prefix}*" } }
      },
      {
        # CloudWatch alarms publish to the SSE-KMS alerts topic (SNS docs: "Enable
        # compatibility between event sources from AWS services and encrypted topics").
        Sid       = "AllowCloudWatchAlarmsToPublishToAlerts"
        Effect    = "Allow"
        Principal = { Service = "cloudwatch.amazonaws.com" }
        Action    = ["kms:GenerateDataKey*", "kms:Decrypt"]
        Resource  = "*"
        Condition = { StringEquals = { "aws:SourceAccount" = data.aws_caller_identity.current.account_id } }
      },
      ], length(data.aws_iam_roles.autoscaling_slr[0].arns) > 0 ? [
      {
        # EC2 Auto Scaling's service-linked role has no access to customer managed
        # keys by default (EC2 Auto Scaling: "Required AWS KMS key policy for use with
        # encrypted volumes"). Use the key, and CreateGrant for AWS resources only.
        Sid       = "AllowAutoScalingServiceLinkedRoleUseKey"
        Effect    = "Allow"
        Principal = { AWS = tolist(data.aws_iam_roles.autoscaling_slr[0].arns)[0] }
        Action    = ["kms:Encrypt", "kms:Decrypt", "kms:ReEncrypt*", "kms:GenerateDataKey*", "kms:DescribeKey"]
        Resource  = "*"
      },
      ] : [], length(data.aws_iam_roles.autoscaling_slr[0].arns) > 0 ? [
      {
        Sid       = "AllowAutoScalingServiceLinkedRoleAttachPersistentResources"
        Effect    = "Allow"
        Principal = { AWS = tolist(data.aws_iam_roles.autoscaling_slr[0].arns)[0] }
        Action    = "kms:CreateGrant"
        Resource  = "*"
        Condition = { Bool = { "kms:GrantIsForAWSResource" = true } }
      },
    ] : [])
  })
  tags = local.common_tags
}

resource "aws_kms_alias" "main" {
  count         = var.enable_customer_managed_key ? 1 : 0
  name          = "alias/${local.name_prefix}"
  target_key_id = aws_kms_key.main[0].key_id
}

# ----- Security groups -----

resource "aws_security_group" "alb" {
  name        = "${local.name_prefix}-alb-sg"
  description = "ALB ingress"
  vpc_id      = var.vpc_id
  tags        = local.common_tags
}

# 0.0.0.0/0 in allowed_cidrs opens the admin listener to the whole internet.
# This tier has no allow_internet_ingress gate (single-vm does), so the entry
# is applied as given. Filtering it here would strip the only ingress of an
# existing wide-open deployment on its next apply, so this check warns and
# never blocks. See SECURITY-DEFAULTS.md and issue #68.
check "admin_console_not_internet_open" {
  assert {
    condition     = !contains(var.allowed_cidrs, "0.0.0.0/0")
    error_message = "allowed_cidrs contains \"0.0.0.0/0\", so the admin console is reachable from the whole internet. This tier has no allow_internet_ingress gate and applies the entry as given. If that is intended, ignore this warning. Otherwise replace it with your own range, for example [\"203.0.113.10/32\"]."
  }
}

resource "aws_vpc_security_group_ingress_rule" "alb_https" {
  for_each = toset(var.allowed_cidrs)

  security_group_id = aws_security_group.alb.id
  cidr_ipv4         = each.value
  from_port         = 443
  to_port           = 443
  ip_protocol       = "tcp"
  description       = "HTTPS from ${each.value}"
}

resource "aws_vpc_security_group_ingress_rule" "alb_http_redirect" {
  for_each = local.enable_http_redirect ? toset(var.allowed_cidrs) : toset([])

  security_group_id = aws_security_group.alb.id
  cidr_ipv4         = each.value
  from_port         = 80
  to_port           = 80
  ip_protocol       = "tcp"
  description       = "HTTP (redirected to HTTPS) from ${each.value}"
}

# The phishing/landing frontend. A rule of its own, rather than a widened
# alb_https, so an operator can see and revoke the phishing surface
# independently of the admin surface -- mirroring
# aws_vpc_security_group_ingress_rule.phish in single-vm/aws.
resource "aws_vpc_security_group_ingress_rule" "alb_phish" {
  for_each = var.product == "sat" ? toset(local.phish_cidrs) : toset([])

  security_group_id = aws_security_group.alb.id
  cidr_ipv4         = each.value
  from_port         = 80
  to_port           = 80
  ip_protocol       = "tcp"
  description       = "Phishing/landing surface (80) from ${each.value}"
}

resource "aws_vpc_security_group_egress_rule" "alb_to_vm" {
  security_group_id            = aws_security_group.alb.id
  referenced_security_group_id = aws_security_group.vm.id
  from_port                    = local.admin_port
  to_port                      = local.admin_port
  ip_protocol                  = "tcp"
  description                  = "ALB to ASG instances ${local.admin_port}"
}

resource "aws_vpc_security_group_egress_rule" "alb_to_vm_phish" {
  count = var.product == "sat" ? 1 : 0

  security_group_id            = aws_security_group.alb.id
  referenced_security_group_id = aws_security_group.vm.id
  from_port                    = local.phish_port
  to_port                      = local.phish_port
  ip_protocol                  = "tcp"
  description                  = "ALB to ASG instances ${local.phish_port} (phishing/landing)"
}

resource "aws_security_group" "vm" {
  name        = "${local.name_prefix}-vm-sg"
  description = "ASG instance ingress from ALB"
  vpc_id      = var.vpc_id
  tags        = local.common_tags
}

resource "aws_vpc_security_group_ingress_rule" "vm_from_alb" {
  security_group_id            = aws_security_group.vm.id
  referenced_security_group_id = aws_security_group.alb.id
  from_port                    = local.admin_port
  to_port                      = local.admin_port
  ip_protocol                  = "tcp"
  description                  = "HTTPS from ALB on ${local.admin_port}"
}

resource "aws_vpc_security_group_ingress_rule" "vm_from_alb_phish" {
  count = var.product == "sat" ? 1 : 0

  security_group_id            = aws_security_group.vm.id
  referenced_security_group_id = aws_security_group.alb.id
  from_port                    = local.phish_port
  to_port                      = local.phish_port
  ip_protocol                  = "tcp"
  description                  = "Phishing/landing (plaintext) from ALB on ${local.phish_port}"
}

resource "aws_vpc_security_group_egress_rule" "vm_egress" {
  security_group_id = aws_security_group.vm.id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
  description       = "Egress for marketplace metering, updates, DB"
}

resource "aws_security_group" "db" {
  name        = "${local.name_prefix}-db-sg"
  description = "Postgres ingress from VMs"
  vpc_id      = var.vpc_id
  tags        = local.common_tags
}

resource "aws_vpc_security_group_ingress_rule" "db_from_vm" {
  security_group_id            = aws_security_group.db.id
  referenced_security_group_id = aws_security_group.vm.id
  from_port                    = 5432
  to_port                      = 5432
  ip_protocol                  = "tcp"
  description                  = "Postgres from ASG instances"
}

resource "aws_security_group" "redis" {
  count       = local.provision_managed_redis ? 1 : 0
  name        = "${local.name_prefix}-redis-sg"
  description = "ElastiCache Redis ingress from VMs (shared session store)"
  vpc_id      = var.vpc_id
  tags        = local.common_tags
}

resource "aws_vpc_security_group_ingress_rule" "redis_from_vm" {
  count                        = local.provision_managed_redis ? 1 : 0
  security_group_id            = aws_security_group.redis[0].id
  referenced_security_group_id = aws_security_group.vm.id
  from_port                    = 6379
  to_port                      = 6379
  ip_protocol                  = "tcp"
  description                  = "Redis from ASG instances"
}

# ----- Shared session store: ElastiCache for Redis (Multi-AZ) -----
#
# Required for horizontal scaling. Every instance in the ASG must share session
# state, otherwise sticky-session ALB stickiness becomes the only thing keeping
# users logged in across rolling refresh.

resource "aws_elasticache_subnet_group" "main" {
  count      = local.provision_managed_redis ? 1 : 0
  name       = "${local.name_prefix}-redis-subnets"
  subnet_ids = var.private_subnet_ids
  tags       = local.common_tags
}

resource "aws_elasticache_replication_group" "main" {
  count                      = local.provision_managed_redis ? 1 : 0
  replication_group_id       = "${local.name_prefix}-redis"
  description                = "HailBytes ${var.product} session store + worker lock (scale-out)"
  engine                     = "redis"
  engine_version             = var.redis_engine_version
  node_type                  = var.redis_node_type
  num_cache_clusters         = 2
  automatic_failover_enabled = true
  multi_az_enabled           = true
  port                       = 6379
  parameter_group_name       = "default.redis7"
  subnet_group_name          = aws_elasticache_subnet_group.main[0].name
  security_group_ids         = [aws_security_group.redis[0].id]
  at_rest_encryption_enabled = true
  transit_encryption_enabled = true
  kms_key_id                 = var.enable_customer_managed_key ? aws_kms_key.main[0].arn : null
  snapshot_retention_limit   = var.redis_snapshot_retention_days
  apply_immediately          = false
  tags                       = local.common_tags
}

# ----- IAM -----

resource "aws_iam_role" "vm" {
  name = "${local.name_prefix}-vm-role"
  tags = local.common_tags

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Action    = "sts:AssumeRole"
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "ssm" {
  role       = aws_iam_role.vm.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_role_policy_attachment" "cw_agent" {
  role       = aws_iam_role.vm.name
  policy_arn = "arn:aws:iam::aws:policy/CloudWatchAgentServerPolicy"
}

resource "aws_iam_role_policy" "secrets" {
  name = "${local.name_prefix}-read-secrets"
  role = aws_iam_role.vm.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat([{
      Effect = "Allow"
      Action = ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"]
      Resource = concat(
        [aws_secretsmanager_secret.db.arn],
        aws_secretsmanager_secret.asm_cluster_key[*].arn,
        aws_secretsmanager_secret.session_keys[*].arn,
        [aws_secretsmanager_secret.admin_initial_password.arn],
      )
      }], var.enable_customer_managed_key ? [{
      Effect    = "Allow"
      Action    = ["kms:Decrypt"]
      Resource  = aws_kms_key.main[0].arn
      Condition = { StringEquals = { "kms:ViaService" = "secretsmanager.${data.aws_region.current.name}.amazonaws.com" } }
    }] : [])
  })
}

resource "aws_iam_instance_profile" "vm" {
  name = "${local.name_prefix}-vm-profile"
  role = aws_iam_role.vm.name
  tags = local.common_tags
}

# ----- DB credentials -----

resource "random_password" "db" {
  length           = 32
  special          = true
  override_special = "!@#$%^&*()-_=+"
}

resource "aws_secretsmanager_secret" "db" {
  name                    = "${local.name_prefix}-db-credentials"
  kms_key_id              = var.enable_customer_managed_key ? aws_kms_key.main[0].arn : null
  recovery_window_in_days = 7
  tags                    = local.common_tags
}

resource "aws_secretsmanager_secret_version" "db" {
  secret_id = aws_secretsmanager_secret.db.id
  secret_string = jsonencode({
    username   = "hailbytes"
    password   = random_password.db.result
    host       = aws_db_instance.primary.address
    port       = aws_db_instance.primary.port
    dbname     = aws_db_instance.primary.db_name
    read_hosts = aws_db_instance.replica[*].address
  })
}

# ASM cluster key: one random value every ASM node in this deployment reads,
# from which the image derives the keys that must be identical across nodes
# sharing one database -- ASM_ENCRYPTION_KEY (Fernet, for the credentials
# EncryptedCharField stores), the Django SECRET_KEY (session and token
# signing), and Hatchet's shared secrets. Per-node random keys made each node
# unable to read what the other wrote (hailbytes-asm#1734).
#
# ASM only. SAT gets its shared keys from the session-keys secret, and its
# payload is left byte-identical so no SAT deployment sees a diff. Stable
# across applies: regenerating it would orphan every encrypted credential.
resource "random_id" "asm_cluster_key" {
  count       = var.product == "asm" ? 1 : 0
  byte_length = 64
}

resource "aws_secretsmanager_secret" "asm_cluster_key" {
  count                   = var.product == "asm" ? 1 : 0
  name                    = "${local.name_prefix}-asm-cluster-key"
  description             = "HailBytes ASM shared cluster key: the image derives its encryption, signing and Hatchet keys from it (hailbytes-asm#1734)"
  kms_key_id              = var.enable_customer_managed_key ? aws_kms_key.main[0].arn : null
  recovery_window_in_days = 7
  tags                    = local.common_tags
}

resource "aws_secretsmanager_secret_version" "asm_cluster_key" {
  count         = var.product == "asm" ? 1 : 0
  secret_id     = aws_secretsmanager_secret.asm_cluster_key[0].id
  secret_string = random_id.asm_cluster_key[0].hex
}

# Shared initial admin password. Without it each scale-set instance would mint
# its own, and which one works would depend on which instance created the
# account.
resource "random_password" "admin_initial" {
  length  = 24
  special = false # safe in an env file and a shell
}

resource "aws_secretsmanager_secret" "admin_initial_password" {
  name                    = "${local.name_prefix}-admin-initial-password"
  description             = "HailBytes ${upper(var.product)} shared initial admin password"
  kms_key_id              = var.enable_customer_managed_key ? aws_kms_key.main[0].arn : null
  recovery_window_in_days = 7
  tags                    = local.common_tags
}

resource "aws_secretsmanager_secret_version" "admin_initial_password" {
  secret_id     = aws_secretsmanager_secret.admin_initial_password.id
  secret_string = random_password.admin_initial.result
}

# SAT session keys, shared by every instance (hailbytes-sat#907). The image
# signs and encrypts session cookies with them and derives the key that
# encrypts stored credentials from them. Without it each instance minted its
# own: a login did not carry across instances, and an SMTP password saved
# through one could not be decrypted by another.
resource "random_id" "session_hash_key" {
  count       = var.product == "sat" ? 1 : 0
  byte_length = 64
}

resource "random_id" "session_enc_key" {
  count       = var.product == "sat" ? 1 : 0
  byte_length = 32
}

resource "aws_secretsmanager_secret" "session_keys" {
  count                   = var.product == "sat" ? 1 : 0
  name                    = "${local.name_prefix}-session-keys"
  description             = "HailBytes SAT shared session HMAC and encryption keys (hailbytes-sat#907)"
  kms_key_id              = var.enable_customer_managed_key ? aws_kms_key.main[0].arn : null
  recovery_window_in_days = 7
  tags                    = local.common_tags
}

resource "aws_secretsmanager_secret_version" "session_keys" {
  count     = var.product == "sat" ? 1 : 0
  secret_id = aws_secretsmanager_secret.session_keys[0].id
  # "hash:enc" - the image splits on the colon.
  secret_string = "${random_id.session_hash_key[0].hex}:${random_id.session_enc_key[0].hex}"
}

# ASM deployments already have these at index 0.
moved {
  from = random_password.admin_initial[0]
  to   = random_password.admin_initial
}

moved {
  from = aws_secretsmanager_secret.admin_initial_password[0]
  to   = aws_secretsmanager_secret.admin_initial_password
}

moved {
  from = aws_secretsmanager_secret_version.admin_initial_password[0]
  to   = aws_secretsmanager_secret_version.admin_initial_password
}

# ----- RDS primary + read replicas -----

resource "aws_db_subnet_group" "main" {
  name       = "${local.name_prefix}-db-subnets"
  subnet_ids = var.private_subnet_ids
  tags       = local.common_tags
}

resource "aws_db_parameter_group" "main" {
  name   = "${local.name_prefix}-pg16"
  family = "postgres16"
  tags   = local.common_tags

  parameter {
    name  = "rds.force_ssl"
    value = "1"
  }

  # Log queries slower than 1s for triage.
  parameter {
    name  = "log_min_duration_statement"
    value = "1000"
  }
}

# Names the final RDS snapshot. Random and stored in state, so the name is stable
# between plans and different after a rebuild; timestamp() is neither.
resource "random_id" "db_final_snapshot" {
  byte_length = 4
}

resource "aws_db_instance" "primary" {
  identifier     = "${local.name_prefix}-db"
  engine         = "postgres"
  engine_version = var.db_engine_version
  instance_class = var.db_instance_class

  allocated_storage     = var.db_allocated_storage_gb
  max_allocated_storage = var.db_max_allocated_storage_gb
  storage_type          = "gp3"
  storage_encrypted     = true
  kms_key_id            = var.enable_customer_managed_key ? aws_kms_key.main[0].arn : null

  db_name              = "hailbytes"
  username             = "hailbytes"
  password             = random_password.db.result
  port                 = 5432
  parameter_group_name = aws_db_parameter_group.main.name
  db_subnet_group_name = aws_db_subnet_group.main.name

  vpc_security_group_ids = [aws_security_group.db.id]

  multi_az                = true
  backup_retention_period = var.db_backup_retention_days
  backup_window           = "03:00-04:00"
  maintenance_window      = "sun:04:00-sun:05:00"

  deletion_protection                   = var.db_deletion_protection
  skip_final_snapshot                   = var.db_skip_final_snapshot
  final_snapshot_identifier             = "${local.name_prefix}-final-${random_id.db_final_snapshot.hex}"
  copy_tags_to_snapshot                 = var.rds_copy_tags_to_snapshot
  iam_database_authentication_enabled   = var.rds_iam_authentication_enabled
  performance_insights_enabled          = var.rds_performance_insights_enabled
  performance_insights_kms_key_id       = var.rds_performance_insights_enabled && var.enable_customer_managed_key ? aws_kms_key.main[0].arn : null
  performance_insights_retention_period = var.rds_performance_insights_enabled ? var.rds_performance_insights_retention_days : null
  monitoring_interval                   = var.rds_enhanced_monitoring_interval
  monitoring_role_arn                   = var.rds_enhanced_monitoring_interval > 0 ? aws_iam_role.rds_monitoring[0].arn : null
  enabled_cloudwatch_logs_exports       = var.rds_enabled_cloudwatch_log_types
  auto_minor_version_upgrade            = true

  tags = local.common_tags

  lifecycle {
    ignore_changes = [password]
  }
}

resource "aws_db_instance" "replica" {
  count = var.db_read_replica_count

  identifier             = "${local.name_prefix}-db-replica-${count.index + 1}"
  replicate_source_db    = aws_db_instance.primary.identifier
  instance_class         = var.db_instance_class
  vpc_security_group_ids = [aws_security_group.db.id]
  storage_encrypted      = true
  kms_key_id             = var.enable_customer_managed_key ? aws_kms_key.main[0].arn : null

  performance_insights_enabled    = var.rds_performance_insights_enabled
  performance_insights_kms_key_id = var.rds_performance_insights_enabled && var.enable_customer_managed_key ? aws_kms_key.main[0].arn : null
  auto_minor_version_upgrade      = true
  skip_final_snapshot             = true

  tags = local.common_tags
}

# ----- ALB -----

moved {
  from = aws_s3_bucket.alb_logs
  to   = aws_s3_bucket.alb_logs[0]
}

moved {
  from = aws_s3_bucket_versioning.alb_logs
  to   = aws_s3_bucket_versioning.alb_logs[0]
}

moved {
  from = aws_s3_bucket_public_access_block.alb_logs
  to   = aws_s3_bucket_public_access_block.alb_logs[0]
}

moved {
  from = aws_s3_bucket_server_side_encryption_configuration.alb_logs
  to   = aws_s3_bucket_server_side_encryption_configuration.alb_logs[0]
}

moved {
  from = aws_s3_bucket_lifecycle_configuration.alb_logs
  to   = aws_s3_bucket_lifecycle_configuration.alb_logs[0]
}

moved {
  from = aws_s3_bucket_policy.alb_logs
  to   = aws_s3_bucket_policy.alb_logs[0]
}

resource "aws_s3_bucket" "alb_logs" {
  count = var.enable_alb_access_logging ? 1 : 0

  bucket_prefix = "${local.name_prefix}-alb-logs-"
  force_destroy = false
  tags          = local.common_tags
}

resource "aws_s3_bucket_versioning" "alb_logs" {
  count = var.enable_alb_access_logging ? 1 : 0

  bucket = aws_s3_bucket.alb_logs[0].id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_public_access_block" "alb_logs" {
  count = var.enable_alb_access_logging ? 1 : 0

  bucket                  = aws_s3_bucket.alb_logs[0].id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# ALB access-log buckets are documented by AWS as supporting only SSE-S3
# (AES256); attempting SSE-KMS silently drops log delivery. See
# https://docs.aws.amazon.com/elasticloadbalancing/latest/application/enable-access-logging.html#access-logging-bucket-permissions
#tfsec:ignore:aws-s3-encryption-customer-key
resource "aws_s3_bucket_server_side_encryption_configuration" "alb_logs" {
  count = var.enable_alb_access_logging ? 1 : 0

  bucket = aws_s3_bucket.alb_logs[0].id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "alb_logs" {
  count = var.enable_alb_access_logging ? 1 : 0

  bucket = aws_s3_bucket.alb_logs[0].id

  rule {
    id     = "abort-incomplete-multipart"
    status = "Enabled"
    filter {}
    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }

  rule {
    id     = "expire"
    status = "Enabled"
    filter {}

    expiration {
      days = coalesce(var.alb_access_log_retention_days, var.access_log_retention_days)
    }
  }
}

data "aws_elb_service_account" "main" {}

resource "aws_s3_bucket_policy" "alb_logs" {
  count = var.enable_alb_access_logging ? 1 : 0

  bucket = aws_s3_bucket.alb_logs[0].id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { AWS = data.aws_elb_service_account.main.arn }
      Action    = "s3:PutObject"
      Resource  = "${aws_s3_bucket.alb_logs[0].arn}/*"
    }]
  })
}

resource "aws_lb" "main" {
  # Note for anyone reading a checkov report on this ALB: CKV2_AWS_20 ("ALB
  # redirects HTTP to HTTPS") is waived in .checkov.yaml. On SAT :80 carries the
  # landing pages rather than a redirect, and on ASM the redirect IS present --
  # checkov just cannot resolve the `count` that makes the two :80 listeners
  # mutually exclusive, so it flags this ALB either way.
  name = "${local.name_prefix}-alb"
  # The HailBytes SAT / ASM console is customer-facing by design; the ALB sits
  # in public subnets behind a security group that only allows ingress from
  # var.allowed_cidrs. Customers who want a fully private deployment can front
  # the module with their own internal ALB or API Gateway.
  internal           = false #tfsec:ignore:aws-elb-alb-not-public
  load_balancer_type = "application"
  security_groups    = [aws_security_group.alb.id]
  subnets            = var.public_subnet_ids

  drop_invalid_header_fields = true
  enable_http2               = true
  enable_deletion_protection = var.enable_alb_deletion_protection

  dynamic "access_logs" {
    for_each = var.enable_alb_access_logging ? [1] : []

    content {
      bucket  = aws_s3_bucket.alb_logs[0].id
      enabled = true
    }
  }

  tags = local.common_tags
}

resource "aws_lb_target_group" "main" {
  name        = "${local.name_prefix}-tg"
  port        = local.admin_port
  protocol    = "HTTPS"
  vpc_id      = var.vpc_id
  target_type = "instance"

  health_check {
    protocol            = "HTTPS"
    path                = local.health_check_path
    port                = tostring(local.admin_port)
    matcher             = "200"
    healthy_threshold   = 2
    unhealthy_threshold = 3
    timeout             = 5
    interval            = 15
  }

  deregistration_delay = 60
  tags                 = local.common_tags
}

resource "aws_lb_listener" "https" {
  load_balancer_arn = aws_lb.main.arn
  port              = 443
  protocol          = "HTTPS"
  ssl_policy        = var.alb_min_tls_version
  certificate_arn   = var.acm_certificate_arn

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.main.arn
  }
}

# ASM only. On SAT, :80 carries the landing pages instead -- see
# local.enable_http_redirect and aws_lb_listener.phish below.
resource "aws_lb_listener" "http_redirect" {
  count = local.enable_http_redirect ? 1 : 0

  load_balancer_arn = aws_lb.main.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type = "redirect"
    redirect {
      port        = "443"
      protocol    = "HTTPS"
      status_code = "HTTP_301"
    }
  }
}

# ----- SAT phishing/landing frontend -----
#
# The surface the product exists to deliver: landing pages plus the click and
# open tracking behind them. An autoscale fleet that only fronts the admin port
# is not serving the product (the same argument as ha-hot-hot/azure).
#
# Plaintext HTTP, deliberately. The phish server binds :80 with `use_tls` false
# and the links in a campaign are `http://` URLs on the customer's own phishing
# domain, for which this module holds no certificate.
#
# The health check is the load-bearing decision here. ha-hot-hot/azure uses a
# Tcp probe because no path on the phish server is guaranteed to answer 200 on
# a fresh deployment; an ALB is `load_balancer_type = "application"` and cannot
# do TCP checks, so the equivalent is a permissive matcher on "/" rather than a
# guessed path with matcher = "200":
#
#   - "/" falls through hailbytes-sat/controllers/phish.go's catch-all
#     `/{path:.*}` to PhishHandler, which calls http.NotFound for a request
#     carrying no campaign RID -- so 404 is the correct, healthy response on a
#     fresh deployment.
#   - A landing page with a configured RedirectURL answers 302.
#   - A live campaign URL answers 200.
#
# All three mean the phish server is up and routing; only 5xx or a refused
# connection mean it is broken. Narrowing this reproduces the empty-pool /
# permanent-503 failure that hardcoding 443 on the admin target group caused,
# and it would bite harder here: the ASG runs health_check_type = "ELB", so an
# unhealthy phish target gets the whole instance terminated and replaced.
#
# (/robots.txt does answer 200 unconditionally, but it is a recent route in the
# product and this module deploys whichever marketplace image version the
# caller pinned. Tying the check to it would drain the pool on an older image.)
resource "aws_lb_target_group" "phish" {
  count = var.product == "sat" ? 1 : 0

  name        = "${local.name_prefix}-phish"
  port        = local.phish_port
  protocol    = "HTTP"
  vpc_id      = var.vpc_id
  target_type = "instance"

  health_check {
    protocol            = "HTTP"
    path                = "/"
    port                = tostring(local.phish_port)
    matcher             = "200-499"
    healthy_threshold   = 2
    unhealthy_threshold = 3
    timeout             = 5
    interval            = 15
  }

  deregistration_delay = 60
  tags                 = local.common_tags
}

# Plain HTTP is the point on this listener -- see the block comment above for
# why, and .checkov.yaml for the matching Checkov waivers (CKV_AWS_2 /
# CKV_AWS_103). This inline ignore stays inline: unlike checkov, trivy
# suppresses the finding outright rather than emitting it into its SARIF, so it
# creates no code-scanning alert.
#trivy:ignore:AVD-AWS-0054
resource "aws_lb_listener" "phish" {
  count = var.product == "sat" ? 1 : 0

  load_balancer_arn = aws_lb.main.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.phish[0].arn
  }
}

# ----- Launch template + ASG -----

resource "aws_launch_template" "main" {
  name_prefix   = "${local.name_prefix}-lt-"
  image_id      = data.aws_ami.hailbytes.id
  instance_type = var.instance_type

  vpc_security_group_ids = [aws_security_group.vm.id]

  iam_instance_profile {
    name = aws_iam_instance_profile.vm.name
  }

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  monitoring {
    enabled = true
  }

  block_device_mappings {
    device_name = "/dev/xvda"
    ebs {
      volume_type           = "gp3"
      volume_size           = 100
      encrypted             = true
      kms_key_id            = var.enable_customer_managed_key ? aws_kms_key.main[0].arn : null
      delete_on_termination = true
    }
  }

  user_data = base64encode(jsonencode({
    hailbytes = merge({
      mode             = "scale-out"
      db_secret_arn    = aws_secretsmanager_secret.db.arn
      db_secret_region = data.aws_region.current.id
      product          = var.product
      redis_host       = local.effective_redis_host
      redis_port       = local.effective_redis_port
      redis_tls        = local.provision_managed_redis ? true : var.redis_endpoint_override_tls
      # Shared-DB coordinates. bootstrap.sh's write_ha_env_file refuses to write
      # /etc/hailbytes-sat/env unless db_fqdn, db_user and db_name are present.
      db_fqdn    = aws_db_instance.primary.address
      db_port    = aws_db_instance.primary.port
      db_user    = aws_db_instance.primary.username
      db_name    = aws_db_instance.primary.db_name
      db_sslmode = "require"
      # Every instance reads the same one.
      admin_password_secret_arn = aws_secretsmanager_secret.admin_initial_password.arn
      },
      # ASM only, so SAT's payload -- and therefore every SAT instance -- is unchanged.
      var.product == "asm" ? {
        asm_cluster_key_secret_arn = aws_secretsmanager_secret.asm_cluster_key[0].arn
      } : {},
      var.product == "sat" ? {
        session_keys_secret_arn = aws_secretsmanager_secret.session_keys[0].arn
      } : {},
      # SAT only, and only when set, so the payload of a deployment that does
      # not ask is unchanged. Comma-joined; bootstrap writes it verbatim to
      # HAILBYTES_SAT_ADMIN_TRUSTED_PROXIES.
      var.product == "sat" && length(var.admin_trusted_proxies) > 0 ? {
        admin_trusted_proxies = join(",", var.admin_trusted_proxies)
      } : {},
    )
  }))

  tag_specifications {
    resource_type = "instance"
    tags          = local.common_tags
  }

  # An instance refresh starts as soon as this changes. The instances it boots
  # must already be allowed to read the secrets named in user_data, or they
  # fall back to keys of their own.
  depends_on = [
    aws_iam_role_policy.secrets,
    aws_secretsmanager_secret_version.admin_initial_password,
    aws_secretsmanager_secret_version.session_keys,
  ]

  lifecycle {
    create_before_destroy = true
    ignore_changes        = [image_id]
  }
}

resource "aws_autoscaling_group" "main" {
  name                = "${local.name_prefix}-asg"
  min_size            = var.asg_min_size
  max_size            = var.asg_max_size
  desired_capacity    = var.asg_desired_capacity
  vpc_zone_identifier = var.private_subnet_ids
  target_group_arns = concat(
    [aws_lb_target_group.main.arn],
    aws_lb_target_group.phish[*].arn,
  )
  health_check_type         = "ELB"
  health_check_grace_period = 300

  launch_template {
    id      = aws_launch_template.main.id
    version = "$Latest"
  }

  # Rolling-refresh policy. min_healthy_percentage=50 lets one instance drain at a
  # time on a 2-instance ASG and keeps half capacity on larger ASGs; auto_rollback
  # triggers when CloudWatch alarms fire (see aws_cloudwatch_metric_alarm.refresh_*
  # below); skip_matching makes a re-apply with the same AMI a no-op.
  instance_refresh {
    strategy = "Rolling"
    preferences {
      min_healthy_percentage = var.instance_refresh_min_healthy_percentage
      instance_warmup        = var.instance_refresh_instance_warmup_seconds
      auto_rollback          = true
      skip_matching          = true
      alarm_specification {
        alarms = [
          aws_cloudwatch_metric_alarm.refresh_5xx.alarm_name,
          aws_cloudwatch_metric_alarm.refresh_unhealthy.alarm_name,
        ]
      }
    }
    triggers = ["launch_template"]
  }

  dynamic "tag" {
    for_each = local.common_tags
    content {
      key                 = tag.key
      value               = tag.value
      propagate_at_launch = true
    }
  }

  # The scaling policies own the running count after creation. Without this, every
  # apply put it back to asg_desired_capacity and terminated scaled-out
  # instances while they were serving traffic.
  lifecycle {
    create_before_destroy = true
    ignore_changes        = [desired_capacity]
  }
}

resource "aws_autoscaling_policy" "cpu" {
  name                   = "${local.name_prefix}-cpu-tt"
  autoscaling_group_name = aws_autoscaling_group.main.name
  policy_type            = "TargetTrackingScaling"

  target_tracking_configuration {
    predefined_metric_specification {
      predefined_metric_type = "ASGAverageCPUUtilization"
    }
    target_value = var.target_cpu_utilization
  }
}

resource "aws_autoscaling_policy" "req_per_target" {
  name                   = "${local.name_prefix}-req-tt"
  autoscaling_group_name = aws_autoscaling_group.main.name
  policy_type            = "TargetTrackingScaling"

  target_tracking_configuration {
    predefined_metric_specification {
      predefined_metric_type = "ALBRequestCountPerTarget"
      resource_label         = "${aws_lb.main.arn_suffix}/${aws_lb_target_group.main.arn_suffix}"
    }
    target_value = var.target_request_count_per_target
  }
}

# ----- VPC Flow Logs -----

resource "aws_cloudwatch_log_group" "flow_logs" {
  count             = var.enable_flow_logs ? 1 : 0
  name              = "/aws/vpc-flow-logs/${local.name_prefix}"
  retention_in_days = var.flow_log_retention_days
  kms_key_id        = var.enable_customer_managed_key ? aws_kms_key.main[0].arn : null
  tags              = local.common_tags
}

resource "aws_iam_role" "flow_logs" {
  count = var.enable_flow_logs ? 1 : 0
  name  = "${local.name_prefix}-flow-logs"
  tags  = local.common_tags

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Action    = "sts:AssumeRole"
      Effect    = "Allow"
      Principal = { Service = "vpc-flow-logs.amazonaws.com" }
    }]
  })
}

# The flow-logs role's first statement is scoped to this module's single
# flow_logs log-group ARN. The second statement uses Resource = "*" only for
# logs:DescribeLogGroups, which the API itself requires — IAM rejects ARN
# scoping on that action. The role can still neither read nor write any other
# log group.
#tfsec:ignore:aws-iam-no-policy-wildcards
resource "aws_iam_role_policy" "flow_logs" {
  count = var.enable_flow_logs ? 1 : 0
  name  = "${local.name_prefix}-flow-logs"
  role  = aws_iam_role.flow_logs[0].id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat([
      {
        Effect = "Allow"
        Action = [
          "logs:CreateLogStream",
          "logs:PutLogEvents",
          "logs:DescribeLogStreams",
        ]
        Resource = [
          aws_cloudwatch_log_group.flow_logs[0].arn,
          "${aws_cloudwatch_log_group.flow_logs[0].arn}:*",
        ]
      },
      {
        Effect   = "Allow"
        Action   = ["logs:DescribeLogGroups"]
        Resource = "*"
      },
      ], var.enable_customer_managed_key ? [{
        Effect    = "Allow"
        Action    = ["kms:Encrypt", "kms:ReEncrypt*", "kms:Decrypt", "kms:GenerateDataKey*", "kms:Describe*"]
        Resource  = aws_kms_key.main[0].arn
        Condition = { StringEquals = { "kms:ViaService" = "logs.${data.aws_region.current.name}.amazonaws.com" } }
    }] : [])
  })
}

resource "aws_flow_log" "vpc" {
  count                = var.enable_flow_logs ? 1 : 0
  iam_role_arn         = aws_iam_role.flow_logs[0].arn
  log_destination      = aws_cloudwatch_log_group.flow_logs[0].arn
  log_destination_type = "cloud-watch-logs"
  traffic_type         = "ALL"
  vpc_id               = var.vpc_id
  tags                 = local.common_tags
}

# ----- SNS alerts -----

resource "aws_sns_topic" "alerts" {
  name              = "${local.name_prefix}-alerts"
  kms_master_key_id = var.enable_customer_managed_key ? aws_kms_key.main[0].id : "alias/aws/sns"
  tags              = local.common_tags
}

resource "aws_sns_topic_subscription" "email" {
  count = var.alert_email == null ? 0 : 1

  topic_arn = aws_sns_topic.alerts.arn
  protocol  = "email"
  endpoint  = var.alert_email
}

# ----- CloudWatch alarms -----

resource "aws_cloudwatch_metric_alarm" "unhealthy_targets" {
  alarm_name          = "${local.name_prefix}-unhealthy-targets"
  alarm_description   = "ALB target group has unhealthy targets"
  comparison_operator = "GreaterThanThreshold"
  evaluation_periods  = 2
  metric_name         = "UnHealthyHostCount"
  namespace           = "AWS/ApplicationELB"
  period              = 60
  statistic           = "Maximum"
  threshold           = 0
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alerts.arn]
  ok_actions          = [aws_sns_topic.alerts.arn]

  dimensions = {
    LoadBalancer = aws_lb.main.arn_suffix
    TargetGroup  = aws_lb_target_group.main.arn_suffix
  }

  tags = local.common_tags
}

resource "aws_cloudwatch_metric_alarm" "db_cpu" {
  alarm_name          = "${local.name_prefix}-db-cpu-high"
  comparison_operator = "GreaterThanThreshold"
  evaluation_periods  = 3
  metric_name         = "CPUUtilization"
  namespace           = "AWS/RDS"
  period              = 300
  statistic           = "Average"
  threshold           = 80
  alarm_actions       = [aws_sns_topic.alerts.arn]

  dimensions = {
    DBInstanceIdentifier = aws_db_instance.primary.id
  }

  tags = local.common_tags
}

resource "aws_cloudwatch_metric_alarm" "db_storage" {
  alarm_name          = "${local.name_prefix}-db-storage-low"
  comparison_operator = "LessThanThreshold"
  evaluation_periods  = 2
  metric_name         = "FreeStorageSpace"
  namespace           = "AWS/RDS"
  period              = 300
  statistic           = "Average"
  threshold           = 10 * 1024 * 1024 * 1024 # 10 GiB
  alarm_actions       = [aws_sns_topic.alerts.arn]

  dimensions = {
    DBInstanceIdentifier = aws_db_instance.primary.id
  }

  tags = local.common_tags
}

# ----- Rolling-refresh tripwire alarms -----
#
# These are referenced by the ASG instance_refresh alarm_specification. If either
# fires during a refresh, the ASG aborts the in-progress replacement and rolls
# back to the previous launch template. They live on the target group, not on
# the ASG, so the same alarms also serve as production health signals outside
# of refresh windows.

resource "aws_cloudwatch_metric_alarm" "refresh_5xx" {
  alarm_name          = "${local.name_prefix}-refresh-5xx-rate"
  alarm_description   = "Target group 5xx rate >1% over 2 minutes; rolls back in-progress ASG instance refresh."
  comparison_operator = "GreaterThanThreshold"
  evaluation_periods  = 2
  threshold           = var.refresh_rollback_5xx_threshold_pct
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alerts.arn]

  metric_query {
    id          = "rate"
    expression  = "100 * (m5xx + IF(b5xx, b5xx, 0)) / IF(req, req, 1)"
    label       = "5xx percent of total requests"
    return_data = true
  }

  metric_query {
    id = "req"
    metric {
      namespace   = "AWS/ApplicationELB"
      metric_name = "RequestCount"
      period      = 60
      stat        = "Sum"
      dimensions = {
        LoadBalancer = aws_lb.main.arn_suffix
        TargetGroup  = aws_lb_target_group.main.arn_suffix
      }
    }
  }

  metric_query {
    id = "m5xx"
    metric {
      namespace   = "AWS/ApplicationELB"
      metric_name = "HTTPCode_Target_5XX_Count"
      period      = 60
      stat        = "Sum"
      dimensions = {
        LoadBalancer = aws_lb.main.arn_suffix
        TargetGroup  = aws_lb_target_group.main.arn_suffix
      }
    }
  }

  metric_query {
    id = "b5xx"
    metric {
      namespace   = "AWS/ApplicationELB"
      metric_name = "HTTPCode_ELB_5XX_Count"
      period      = 60
      stat        = "Sum"
      dimensions = {
        LoadBalancer = aws_lb.main.arn_suffix
      }
    }
  }

  tags = local.common_tags
}

resource "aws_cloudwatch_metric_alarm" "refresh_unhealthy" {
  alarm_name          = "${local.name_prefix}-refresh-unhealthy-targets"
  alarm_description   = "Target group has unhealthy hosts for 3 minutes after a refresh starts; rolls back."
  comparison_operator = "GreaterThanThreshold"
  evaluation_periods  = 3
  metric_name         = "UnHealthyHostCount"
  namespace           = "AWS/ApplicationELB"
  period              = 60
  statistic           = "Maximum"
  threshold           = 0
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alerts.arn]

  dimensions = {
    LoadBalancer = aws_lb.main.arn_suffix
    TargetGroup  = aws_lb_target_group.main.arn_suffix
  }

  tags = local.common_tags
}

# ----- Optional WAF attachment -----
#
# Procurement-grade option: customers bring their own Web ACL (commonly a
# centrally-managed corporate ruleset). We do not bundle a Web ACL — the spec
# in docs/PATCHING_AND_MIGRATION.md is explicit that WAF is supported, not
# enforced.

resource "aws_wafv2_web_acl_association" "alb" {
  count        = var.waf_web_acl_arn == null ? 0 : 1
  resource_arn = aws_lb.main.arn
  web_acl_arn  = var.waf_web_acl_arn
}

# ----- Backup bucket (pre-patch snapshots, /api/instance/export bundles) -----
#
# Bucket layout:
#   s3://<bucket>/hailbytes-sat-<timestamp>.tar.gz
# Lifecycle: STANDARD -> STANDARD_IA at 30d -> DEEP_ARCHIVE at 90d.
# Versioning + object-lock (governance, customer-controlled retention) protect
# against accidental overwrite and ransomware-grade tampering.
# IAM is scoped tightly: the SAT instance profile may PutObject under the
# hailbytes-sat-*.tar.gz prefix only.

locals {
  create_backup_bucket    = var.create_backup_bucket
  effective_backup_bucket = local.create_backup_bucket ? aws_s3_bucket.backup[0].id : var.backup_bucket_name
  backup_object_prefix    = "hailbytes-${var.product}-"
}

resource "aws_s3_bucket" "backup" {
  count               = local.create_backup_bucket ? 1 : 0
  bucket              = coalesce(var.backup_bucket_name, "${local.name_prefix}-backups-${data.aws_caller_identity.current.account_id}")
  force_destroy       = false
  object_lock_enabled = true
  tags                = local.common_tags
}

resource "aws_s3_bucket_versioning" "backup" {
  count  = local.create_backup_bucket ? 1 : 0
  bucket = aws_s3_bucket.backup[0].id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_public_access_block" "backup" {
  count                   = local.create_backup_bucket ? 1 : 0
  bucket                  = aws_s3_bucket.backup[0].id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "backup" {
  count  = local.create_backup_bucket ? 1 : 0
  bucket = aws_s3_bucket.backup[0].id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = var.enable_customer_managed_key ? "aws:kms" : "AES256"
      kms_master_key_id = var.enable_customer_managed_key ? aws_kms_key.main[0].arn : null
    }
    bucket_key_enabled = var.enable_customer_managed_key
  }
}

resource "aws_s3_bucket_object_lock_configuration" "backup" {
  count  = local.create_backup_bucket ? 1 : 0
  bucket = aws_s3_bucket.backup[0].id

  rule {
    default_retention {
      mode = "GOVERNANCE"
      days = var.backup_object_lock_retention_days
    }
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "backup" {
  count  = local.create_backup_bucket ? 1 : 0
  bucket = aws_s3_bucket.backup[0].id

  rule {
    id     = "abort-incomplete-multipart"
    status = "Enabled"
    filter {}
    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }

  rule {
    id     = "tier-and-expire"
    status = "Enabled"
    filter {
      prefix = local.backup_object_prefix
    }

    transition {
      days          = 30
      storage_class = "STANDARD_IA"
    }

    transition {
      days          = 90
      storage_class = "DEEP_ARCHIVE"
    }

    # S3 rejects a noncurrent transition that is not earlier than the noncurrent
    # expiration. Drop any transition that retention has overtaken; the default
    # (365) renders the same two transitions as before.
    dynamic "noncurrent_version_transition" {
      for_each = [for t in [{ days = 30, class = "STANDARD_IA" }, { days = 90, class = "DEEP_ARCHIVE" }] : t if t.days < var.backup_noncurrent_version_expiration_days]
      content {
        noncurrent_days = noncurrent_version_transition.value.days
        storage_class   = noncurrent_version_transition.value.class
      }
    }

    noncurrent_version_expiration {
      noncurrent_days = var.backup_noncurrent_version_expiration_days
    }
  }
}

resource "aws_iam_role_policy" "backup_put" {
  # Decided from the inputs, not from effective_backup_bucket: that is the new
  # bucket's id, which is unknown until it exists, and an unknown count fails the
  # first plan of every deployment that uses the default create_backup_bucket.
  count = var.create_backup_bucket ? 1 : (var.backup_bucket_name == null ? 0 : 1)
  name  = "${local.name_prefix}-backup-put"
  role  = aws_iam_role.vm.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat([
      {
        Effect = "Allow"
        Action = [
          "s3:PutObject",
          "s3:PutObjectAcl",
          "s3:AbortMultipartUpload",
        ]
        Resource = "arn:aws:s3:::${local.effective_backup_bucket}/${local.backup_object_prefix}*.tar.gz"
      },
      {
        Effect   = "Allow"
        Action   = ["s3:ListBucket", "s3:GetBucketLocation"]
        Resource = "arn:aws:s3:::${local.effective_backup_bucket}"
      },
      ], var.enable_customer_managed_key ? [{
        Effect    = "Allow"
        Action    = ["kms:GenerateDataKey*", "kms:Decrypt"]
        Resource  = aws_kms_key.main[0].arn
        Condition = { StringEquals = { "kms:ViaService" = "s3.${data.aws_region.current.name}.amazonaws.com" } }
    }] : [])
  })
}

# The pre-patch Run Command below ends with `aws rds create-db-snapshot`, run by
# the instance with its own profile. Without this the last step fails with
# AccessDenied after the bundle is already uploaded.
resource "aws_iam_role_policy" "rds_snapshot" {
  name = "${local.name_prefix}-rds-snapshot"
  role = aws_iam_role.vm.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Action = ["rds:CreateDBSnapshot", "rds:AddTagsToResource"]
      Resource = [
        aws_db_instance.primary.arn,
        "arn:aws:rds:${data.aws_region.current.id}:${data.aws_caller_identity.current.account_id}:snapshot:*",
      ]
    }]
  })
}

# ----- SSM Run Command document: pre-patch backup -----
#
# Customer-initiated entry point that the AWS Console (Systems Manager ->
# Run Command -> select this document) wraps around the on-VM
# /opt/hailbytes/bin/ha-pre-patch-backup.sh script. The script reads the same
# Secrets Manager entries the instance already mounts (DB creds, encryption
# key), produces a bundle.json + db.sql + uploads/ tarball, and ships it to
# the backup bucket. It also takes a pre-refresh RDS snapshot so the runbook
# is one click.

resource "aws_ssm_document" "pre_patch_backup" {
  name            = "${local.name_prefix}-pre-patch-backup"
  document_type   = "Command"
  document_format = "YAML"
  target_type     = "/AWS::EC2::Instance"
  tags            = local.common_tags

  content = yamlencode({
    schemaVersion = "2.2"
    description   = "HailBytes SAT/ASM pre-patch backup. Bundles DB + uploads + manifest to the configured S3 bucket and triggers an RDS snapshot."
    parameters = {
      bucketName = {
        type        = "String"
        description = "S3 bucket name to receive the backup tarball. Defaults to the module-provisioned bucket."
        default     = local.effective_backup_bucket == null ? "" : local.effective_backup_bucket
      }
      rdsSnapshotIdentifier = {
        type        = "String"
        description = "Optional override for the RDS snapshot identifier. Defaults to a timestamped value."
        default     = ""
      }
    }
    mainSteps = [
      {
        action = "aws:runShellScript"
        name   = "prePatchBackup"
        inputs = {
          timeoutSeconds = "1800"
          runCommand = [
            "set -euo pipefail",
            "TS=$(date -u +%Y-%m-%dT%H-%M-%SZ)",
            "BUCKET='{{ bucketName }}'",
            "if [ -n \"$BUCKET\" ]; then export AWS_S3_BUCKET=\"$BUCKET\"; fi",
            "export AWS_S3_PREFIX=\"${local.backup_object_prefix}$${TS}\"",
            "export HAILBYTES_DB_SECRET_ARN='${aws_secretsmanager_secret.db.arn}'",
            "export AWS_DEFAULT_REGION='${data.aws_region.current.id}'",
            "if [ -x /opt/hailbytes/bin/ha-pre-patch-backup.sh ]; then sudo -E /opt/hailbytes/bin/ha-pre-patch-backup.sh; else echo 'ERROR: /opt/hailbytes/bin/ha-pre-patch-backup.sh not present on this AMI. Rebuild from main; the Packer provision.sh now installs the script.' >&2; exit 1; fi",
            "RDS_ID='{{ rdsSnapshotIdentifier }}'",
            "if [ -z \"$RDS_ID\" ]; then RDS_ID=\"${local.name_prefix}-pre-patch-$${TS}\"; fi",
            "aws rds create-db-snapshot --db-instance-identifier '${aws_db_instance.primary.id}' --db-snapshot-identifier \"$RDS_ID\" --tags Key=Module,Value=hailbytes-terraform-modules Key=Phase,Value=pre-patch",
          ]
        }
      }
    ]
  })
}

# ----- SSM Run Command document: post-patch verify -----

resource "aws_ssm_document" "post_patch_verify" {
  name            = "${local.name_prefix}-post-patch-verify"
  document_type   = "Command"
  document_format = "YAML"
  target_type     = "/AWS::EC2::Instance"
  tags            = local.common_tags

  content = yamlencode({
    schemaVersion = "2.2"
    description   = "HailBytes SAT/ASM post-patch verifier. Runs the five-probe on-VM verifier so the autoscaling instance_refresh can fail fast on a regression."
    parameters = {
      schemaVersionPath = {
        type        = "String"
        description = "Path to the schema-version endpoint."
        default     = var.schema_version_endpoint_path
      }
      minSchemaVersion = {
        type        = "String"
        description = "Optional integer floor that the running schema version must meet or exceed. Empty string skips the regression check."
        default     = ""
      }
    }
    mainSteps = [
      {
        action = "aws:runShellScript"
        name   = "postPatchVerify"
        inputs = {
          timeoutSeconds = "600"
          runCommand = [
            "set -euo pipefail",
            "export HAILBYTES_SCHEMA_VERSION_PATH='{{ schemaVersionPath }}'",
            "export HAILBYTES_MIN_SCHEMA_VERSION='{{ minSchemaVersion }}'",
            "if [ -x /opt/hailbytes/bin/ha-post-patch-verify.sh ]; then sudo -E /opt/hailbytes/bin/ha-post-patch-verify.sh; else echo 'ERROR: /opt/hailbytes/bin/ha-post-patch-verify.sh not present on this AMI.'; exit 1; fi",
          ]
        }
      }
    ]
  })
}

# ----- RDS enhanced monitoring IAM role (conditional) -----

resource "aws_iam_role" "rds_monitoring" {
  count = var.rds_enhanced_monitoring_interval > 0 ? 1 : 0
  name  = "${local.name_prefix}-rds-monitoring"
  tags  = local.common_tags

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Action    = "sts:AssumeRole"
      Effect    = "Allow"
      Principal = { Service = "monitoring.rds.amazonaws.com" }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "rds_monitoring" {
  count      = var.rds_enhanced_monitoring_interval > 0 ? 1 : 0
  role       = aws_iam_role.rds_monitoring[0].name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonRDSEnhancedMonitoringRole"
}
