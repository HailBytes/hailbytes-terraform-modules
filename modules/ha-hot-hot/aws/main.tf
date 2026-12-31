locals {

  # Load-balancer health probe path, per product.
  #
  # This was hardcoded to "/health", which matches NO route in either product:
  # SAT serves /api/health (controllers/api/server.go) and ASM serves
  # /api/ready (api/views/instance.py). A probe against a 404 never marks a
  # backend healthy, so an HA deployment comes up with an empty pool and the
  # load balancer serves 503 to every request.
  #
  # Both endpoints are unauthenticated, cheap and DB-touching, and both return
  # a non-200 when the database is unreachable, so a node that cannot serve is
  # drained rather than left in rotation.
  health_check_path = var.health_check_path != null ? var.health_check_path : (
    var.product == "sat" ? "/api/health" : "/api/ready"
  )
  # ----- Application ports -----
  #
  # Derived from var.product rather than taken as a literal default so the
  # mapping lives in exactly one place across all tiers:
  #
  #   SAT  admin UI on 3333 (config.json `listen_url`), phishing/landing on 80.
  #   ASM  Django on :8000 behind a proxy container publishing 443, so its admin
  #        surface IS 443, and it has no phishing surface.
  #
  # The wrapper defaults were the bug: asm-*-ha inherited SAT's 3333, so the
  # load balancer probed and forwarded to a port nothing on an ASM node binds.
  # The pool never went healthy and the frontend served nothing, which reads as
  # an application fault rather than a configuration one.
  #
  # phish_port was the other half, and it was missing entirely on this tier --
  # not merely unwired, as on unlimited-scale, but undeclared. SAT serves the
  # phishing/landing surface in plaintext on :80 (config.json:
  # `phish_server.listen_url` 0.0.0.0:80, `use_tls` false), and that surface IS
  # the product: landing pages plus the click/open tracking behind them. An HA
  # pair that only fronts the admin port is not serving the product -- the same
  # argument the Azure twin of this module already makes.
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
  # Gating it here rather than erroring keeps the default (true) usable on both
  # products -- a validation error would fail plan for every SAT caller until
  # they edited their tfvars. Matches unlimited-scale/aws.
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
      Module      = "hailbytes-terraform-modules/ha-hot-hot/aws"
    },
    var.tags,
  )

  # Pick two private subnets for two VMs (one per AZ). For >2 subnets we take the first 2.
  vm_subnets = slice(var.private_subnet_ids, 0, 2)

  use_rds                       = var.db_mode == "rds"
  use_ec2_db                    = var.db_mode == "ec2"
  use_external_db               = var.db_mode == "external"
  create_backup_bucket          = var.create_backup_bucket
  effective_backup_bucket       = local.create_backup_bucket ? aws_s3_bucket.backup[0].id : var.backup_bucket_name
  backup_object_prefix          = "hailbytes-${var.product}-"
  create_alb_access_logs_bucket = var.enable_alb_access_logging

  db_host = local.use_external_db ? var.external_db_host : coalesce(one(aws_db_instance.main[*].address), one(aws_instance.db_ec2[*].private_ip))
  db_port = local.use_external_db ? var.external_db_port : (local.use_rds ? coalesce(one(aws_db_instance.main[*].port), 5432) : 5432)
  db_arn  = local.use_external_db ? null : coalesce(one(aws_db_instance.main[*].arn), one(aws_instance.db_ec2[*].arn))

  # In external mode the customer owns the server, so the credentials are
  # theirs. They still land in the same Secrets Manager secret, in the same
  # JSON shape, so the marketplace AMI bootstraps identically across modes.
  db_username = local.use_external_db ? var.external_db_username : "hailbytes"
  db_dbname   = local.use_external_db ? var.external_db_name : "hailbytes"
  db_password = local.use_external_db ? var.external_db_password : random_password.db.result

  # Redis is required for HA: both app instances must share session state and
  # the worker-lock heartbeat through the same Redis. The module provisions
  # ElastiCache by default; customers with an existing Redis can supply an
  # endpoint via var.redis_endpoint_override and set enable_managed_redis = false.
  provision_managed_redis = var.enable_managed_redis && var.redis_endpoint_override == null
  effective_redis_host    = local.provision_managed_redis ? one(aws_elasticache_replication_group.main[*].primary_endpoint_address) : var.redis_endpoint_override
  effective_redis_port    = local.provision_managed_redis ? 6379 : var.redis_endpoint_override_port
}

data "aws_caller_identity" "current" {}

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

resource "aws_kms_key" "main" {
  count                   = var.enable_customer_managed_key ? 1 : 0
  description             = "KMS key for ${local.name_prefix} (EBS, RDS, Secrets)"
  deletion_window_in_days = 30
  enable_key_rotation     = true
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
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
    ]
  })
  tags = local.common_tags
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
# aws_vpc_security_group_ingress_rule.phish in single-vm/aws and
# azurerm_network_security_rule.lb_phish_in in this module's Azure twin.
resource "aws_vpc_security_group_ingress_rule" "alb_phish" {
  for_each = var.product == "sat" ? toset(local.phish_cidrs) : toset([])

  security_group_id = aws_security_group.alb.id
  cidr_ipv4         = each.value
  from_port         = 80
  to_port           = 80
  ip_protocol       = "tcp"
  description       = "Phishing/landing surface (80) from ${each.value}"
}

resource "aws_vpc_security_group_egress_rule" "alb_out" {
  security_group_id            = aws_security_group.alb.id
  referenced_security_group_id = aws_security_group.vm.id
  from_port                    = local.admin_port
  to_port                      = local.admin_port
  ip_protocol                  = "tcp"
  description                  = "ALB to VM admin port"
}

resource "aws_vpc_security_group_egress_rule" "alb_out_phish" {
  count = var.product == "sat" ? 1 : 0

  security_group_id            = aws_security_group.alb.id
  referenced_security_group_id = aws_security_group.vm.id
  from_port                    = local.phish_port
  to_port                      = local.phish_port
  ip_protocol                  = "tcp"
  description                  = "ALB to VM phishing/landing port"
}

resource "aws_security_group" "vm" {
  name        = "${local.name_prefix}-vm-sg"
  description = "VM ingress from ALB"
  vpc_id      = var.vpc_id
  tags        = local.common_tags
}

resource "aws_vpc_security_group_ingress_rule" "vm_from_alb" {
  security_group_id            = aws_security_group.vm.id
  referenced_security_group_id = aws_security_group.alb.id
  from_port                    = local.admin_port
  to_port                      = local.admin_port
  ip_protocol                  = "tcp"
  description                  = "HTTPS from ALB on the admin port"
}

resource "aws_vpc_security_group_ingress_rule" "vm_from_alb_phish" {
  count = var.product == "sat" ? 1 : 0

  security_group_id            = aws_security_group.vm.id
  referenced_security_group_id = aws_security_group.alb.id
  from_port                    = local.phish_port
  to_port                      = local.phish_port
  ip_protocol                  = "tcp"
  description                  = "Phishing/landing (plaintext) from ALB on the phish port"
}

resource "aws_vpc_security_group_egress_rule" "vm_out" {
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
  description                  = "Postgres from VMs"
}

resource "aws_security_group" "redis" {
  count       = local.provision_managed_redis ? 1 : 0
  name        = "${local.name_prefix}-redis-sg"
  description = "ElastiCache Redis ingress from VMs"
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
  description                  = "Redis from VMs"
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
  count      = var.enable_management_access ? 1 : 0
  role       = aws_iam_role.vm.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

# Read access to this deployment's secrets, and only this deployment's: the
# resource list is three explicit ARNs, not a wildcard.
resource "aws_iam_role_policy" "secrets" {
  name = "${local.name_prefix}-read-deployment-secrets"
  role = aws_iam_role.vm.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat([{
      Effect = "Allow"
      Action = ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"]
      Resource = concat([
        aws_secretsmanager_secret.db.arn,
        aws_secretsmanager_secret.session_keys.arn,
        aws_secretsmanager_secret.admin_initial_password.arn,
      ], aws_secretsmanager_secret.asm_cluster_key[*].arn)
      }], var.enable_customer_managed_key ? [{
      Effect    = "Allow"
      Action    = ["kms:Decrypt"]
      Resource  = aws_kms_key.main[0].arn
      Condition = { StringEquals = { "kms:ViaService" = "secretsmanager.${data.aws_region.current.name}.amazonaws.com" } }
    }] : [])
  })
}

# The pre-patch Run Command takes the RDS snapshot from this instance, so the
# instance role needs to create one, and only of this deployment's database.
resource "aws_iam_role_policy" "pre_patch_snapshot" {
  count = local.use_rds ? 1 : 0
  name  = "${local.name_prefix}-pre-patch-rds-snapshot"
  role  = aws_iam_role.vm.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Action = ["rds:CreateDBSnapshot", "rds:AddTagsToResource"]
      Resource = [
        aws_db_instance.main[0].arn,
        "arn:aws:rds:${data.aws_region.current.name}:${data.aws_caller_identity.current.account_id}:snapshot:*",
      ]
    }]
  })
}

resource "aws_iam_instance_profile" "vm" {
  name = "${local.name_prefix}-vm-profile"
  role = aws_iam_role.vm.name
  tags = local.common_tags
}

# ----- DB credentials -----

resource "random_password" "db" {
  lifecycle {
    precondition {
      condition     = var.db_mode != "external" || (var.external_db_host != null && var.external_db_password != null)
      error_message = "db_mode = \"external\" requires both external_db_host and external_db_password."
    }
    precondition {
      condition     = var.db_mode == "external" || (var.external_db_host == null && var.external_db_password == null)
      error_message = "external_db_host / external_db_password are only used when db_mode = \"external\"; unset them or switch db_mode."
    }
  }

  length           = 32
  special          = true
  override_special = "!@#$%^&*()-_=+[]{}"
}

resource "aws_secretsmanager_secret" "db" {
  name                    = "${local.name_prefix}-db-credentials"
  description             = "HailBytes ${var.product} Postgres master credentials"
  kms_key_id              = var.enable_customer_managed_key ? aws_kms_key.main[0].arn : null
  recovery_window_in_days = 7
  tags                    = local.common_tags
}

resource "aws_secretsmanager_secret_version" "db" {
  secret_id = aws_secretsmanager_secret.db.id
  secret_string = jsonencode({
    username = local.db_username
    password = local.db_password
    host     = local.db_host
    port     = local.db_port
    dbname   = local.db_dbname
    mode     = var.db_mode
    sslmode  = local.use_external_db ? var.external_db_sslmode : "require"
  })
}

# ----- Shared per-deployment secrets (hailbytes-sat#907, #908) -----
#
# These are the AWS half of what the Azure module already had. Without them an
# AWS hot-hot pair is not a working pair:
#
#   Session keys — securecookie derives hash/encryption keys PER PROCESS, so two
#   nodes with generated keys mint mutually unreadable cookies. A cookie from
#   node A is not stale on node B, it is UNDECRYPTABLE, which makes every hop
#   an unrecoverable logout. Sticky sessions cannot paper over it: source-IP
#   affinity pins a whole office behind one NAT to a single node, so the second
#   node is never exercised until the first one dies. Sharing the keys is
#   sufficient on its own — the payload is a handful of scalars and travels
#   inside the cookie — so Redis stays an optimisation, not a requirement.
#
#   Initial admin password — bootstrap derives one per VM and models.Setup
#   re-seeds it on EVERY boot while the change-required flag is set. On one
#   instance that is a feature: reboot and recover a lost password. On a pair it
#   means each node writes a DIFFERENT password to the shared database and
#   whichever booted last decides which one works, with a reboot re-deciding it.
#   Handing both nodes the same value makes that re-seed converge instead of
#   fight, and leaves the single-VM recovery property untouched.
#
# Kept out of the db-credentials secret deliberately: that one holds the
# RDS-style JSON blob the image parses for .password, and these are raw strings
# read by a different code path.

resource "random_id" "session_hash_key" {
  byte_length = 32
}

resource "random_id" "session_enc_key" {
  byte_length = 32 # AES-256
}

resource "random_password" "admin_initial" {
  length  = 24
  special = false # keeps the value safe in an EnvironmentFile and a shell DSN
}

resource "aws_secretsmanager_secret" "session_keys" {
  name                    = "${local.name_prefix}-session-keys"
  description             = "HailBytes ${var.product} shared session HMAC and encryption keys (hailbytes-sat#907)"
  kms_key_id              = var.enable_customer_managed_key ? aws_kms_key.main[0].arn : null
  recovery_window_in_days = 7
  tags                    = local.common_tags
}

resource "aws_secretsmanager_secret_version" "session_keys" {
  secret_id = aws_secretsmanager_secret.session_keys.id
  # "hash:enc" — the image splits on the colon. Hex, so the colon is
  # unambiguous.
  secret_string = "${random_id.session_hash_key.hex}:${random_id.session_enc_key.hex}"
}

resource "aws_secretsmanager_secret" "admin_initial_password" {
  name                    = "${local.name_prefix}-admin-initial-password"
  description             = "HailBytes ${var.product} shared initial admin password (hailbytes-sat#908)"
  kms_key_id              = var.enable_customer_managed_key ? aws_kms_key.main[0].arn : null
  recovery_window_in_days = 7
  tags                    = local.common_tags
}

resource "aws_secretsmanager_secret_version" "admin_initial_password" {
  secret_id     = aws_secretsmanager_secret.admin_initial_password.id
  secret_string = random_password.admin_initial.result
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

# ----- DB: RDS Multi-AZ mode (default) -----
#
# RDS Multi-AZ is the default and recommended production database. Customers
# who must keep all data plane on EC2 (compliance, simplification, or a
# Bring-Your-Own-DBA preference) can flip var.db_mode = "ec2" and the module
# provisions a self-managed Postgres on a third EC2 instead. See
# docs/PATCHING_AND_MIGRATION.md for the trade-offs.

resource "aws_db_subnet_group" "main" {
  count      = local.use_rds ? 1 : 0
  name       = "${local.name_prefix}-db-subnets"
  subnet_ids = var.private_subnet_ids
  tags       = local.common_tags
}

resource "aws_db_parameter_group" "main" {
  count  = local.use_rds ? 1 : 0
  name   = "${local.name_prefix}-pg16"
  family = "postgres16"
  tags   = local.common_tags

  parameter {
    name  = "rds.force_ssl"
    value = "1"
  }

  # Log queries slower than 1s for triage; rotates through CloudWatch.
  parameter {
    name  = "log_min_duration_statement"
    value = "1000"
  }
}

# Names the final RDS snapshot. Random and stored in state, so the name is stable
# between plans and different after a rebuild; timestamp() is neither.
resource "random_id" "db_final_snapshot" {
  count       = local.use_rds ? 1 : 0
  byte_length = 4
}

resource "aws_db_instance" "main" {
  count          = local.use_rds ? 1 : 0
  identifier     = "${local.name_prefix}-db"
  engine         = "postgres"
  engine_version = var.db_engine_version
  instance_class = var.db_instance_class

  allocated_storage     = var.db_allocated_storage_gb
  max_allocated_storage = var.db_max_allocated_storage_gb
  storage_type          = "gp3"
  storage_encrypted     = true
  kms_key_id            = var.enable_customer_managed_key ? aws_kms_key.main[0].arn : null

  db_name                = "hailbytes"
  username               = "hailbytes"
  password               = random_password.db.result
  port                   = 5432
  parameter_group_name   = aws_db_parameter_group.main[0].name
  db_subnet_group_name   = aws_db_subnet_group.main[0].name
  vpc_security_group_ids = [aws_security_group.db.id]

  multi_az                = true
  backup_retention_period = coalesce(var.db_backup_retention_days, var.rds_backup_retention_period)
  backup_window           = "03:00-04:00"
  maintenance_window      = "sun:04:00-sun:05:00"

  deletion_protection       = var.db_deletion_protection
  skip_final_snapshot       = var.db_skip_final_snapshot
  final_snapshot_identifier = "${local.name_prefix}-final-${random_id.db_final_snapshot[0].hex}"
  copy_tags_to_snapshot     = var.rds_copy_tags_to_snapshot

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

# ----- DB: self-managed Postgres on EC2 mode (var.db_mode = "ec2") -----
#
# Provisions a third EC2 with stock Ubuntu 24.04 and apt-installs PostgreSQL 16
# via cloud-init. Storage lives on an encrypted gp3 data volume; password is
# the same random_password the RDS path uses, so the secret format is
# identical and the marketplace VM bootstraps with no branching. There are no
# HailBytes binaries on this VM — it is pure infrastructure.

data "aws_ami" "ubuntu" {
  count       = local.use_ec2_db ? 1 : 0
  most_recent = true
  owners      = ["099720109477"] # Canonical

  filter {
    name   = "name"
    values = ["ubuntu/images/hvm-ssd-gp3/ubuntu-noble-24.04-amd64-server-*"]
  }

  filter {
    name   = "architecture"
    values = ["x86_64"]
  }

  filter {
    name   = "virtualization-type"
    values = ["hvm"]
  }
}

resource "aws_iam_role_policy" "db_ec2_backup" {
  count = local.use_ec2_db ? 1 : 0
  name  = "${local.name_prefix}-db-ec2-backup"
  role  = aws_iam_role.db_ec2[0].id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat([
      {
        Effect   = "Allow"
        Action   = ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"]
        Resource = aws_secretsmanager_secret.db.arn
      },
      {
        Effect = "Allow"
        Action = ["ec2:CreateSnapshot"]
        Resource = [
          aws_ebs_volume.db_data[0].arn,
          "arn:aws:ec2:${data.aws_region.current.name}:${data.aws_caller_identity.current.account_id}:snapshot/*",
        ]
      },
      {
        Effect   = "Allow"
        Action   = ["ec2:CreateTags"]
        Resource = "arn:aws:ec2:${data.aws_region.current.name}:${data.aws_caller_identity.current.account_id}:snapshot/*"
        Condition = {
          StringEquals = { "ec2:CreateAction" = "CreateSnapshot" }
        }
      },
      {
        # Describe* actions do not support resource-level permissions.
        Effect   = "Allow"
        Action   = ["ec2:DescribeVolumes", "ec2:DescribeSnapshots"]
        Resource = "*"
      },
      ], var.enable_customer_managed_key ? [{
        Effect    = "Allow"
        Action    = ["kms:Decrypt"]
        Resource  = aws_kms_key.main[0].arn
        Condition = { StringEquals = { "kms:ViaService" = "secretsmanager.${data.aws_region.current.name}.amazonaws.com" } }
    }] : [])
  })
}

resource "aws_iam_role" "db_ec2" {
  count = local.use_ec2_db ? 1 : 0
  name  = "${local.name_prefix}-db-ec2-role"
  tags  = local.common_tags

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Action    = "sts:AssumeRole"
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "db_ec2_ssm" {
  count      = local.use_ec2_db ? 1 : 0
  role       = aws_iam_role.db_ec2[0].name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_instance_profile" "db_ec2" {
  count = local.use_ec2_db ? 1 : 0
  name  = "${local.name_prefix}-db-ec2-profile"
  role  = aws_iam_role.db_ec2[0].name
  tags  = local.common_tags
}

resource "aws_ebs_volume" "db_data" {
  count             = local.use_ec2_db ? 1 : 0
  availability_zone = data.aws_subnet.db[0].availability_zone
  size              = var.db_ec2_data_volume_size_gb
  type              = "gp3"
  iops              = 3000
  throughput        = 250
  encrypted         = true
  kms_key_id        = var.enable_customer_managed_key ? aws_kms_key.main[0].arn : null
  tags              = merge(local.common_tags, { Name = "${local.name_prefix}-db-data" })

  lifecycle {
    # Always-on: prevent_destroy cannot reference var.db_deletion_protection
    # (Terraform requires a literal here). This is the only destroy guard for
    # db_mode = "ec2" — there is no RDS-style final-snapshot escape hatch for
    # a raw EBS volume, so it does not follow the variable's off setting.
    prevent_destroy = true
  }
}

data "aws_subnet" "db" {
  count = local.use_ec2_db ? 1 : 0
  id    = var.private_subnet_ids[0]
}

resource "aws_instance" "db_ec2" {
  count = local.use_ec2_db ? 1 : 0

  ami                    = data.aws_ami.ubuntu[0].id
  instance_type          = var.db_ec2_instance_type
  subnet_id              = var.private_subnet_ids[0]
  vpc_security_group_ids = [aws_security_group.db.id]
  iam_instance_profile   = aws_iam_instance_profile.db_ec2[0].name
  ebs_optimized          = true
  monitoring             = true

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  root_block_device {
    volume_type           = "gp3"
    volume_size           = 30
    encrypted             = true
    kms_key_id            = var.enable_customer_managed_key ? aws_kms_key.main[0].arn : null
    delete_on_termination = true
  }

  # cloud-init: install Postgres 16, format the attached EBS volume as XFS,
  # mount at /var/lib/postgresql/16/main, initdb, configure TLS + scram-sha-256
  # auth scoped to the DB subnet's CIDR, and seed the hailbytes user/database
  # from the password in Secrets Manager. The marketplace SAT/ASM image needs
  # no special handling — it sees the same Secrets Manager secret shape as in
  # RDS mode.
  user_data_replace_on_change = false
  user_data                   = <<-EOF
    #cloud-config
    package_update: true
    packages:
      - postgresql-16
      - postgresql-contrib-16
      - xfsprogs
      - python3
      - awscli
      - jq
    write_files:
      - path: /usr/local/sbin/hailbytes-init-postgres.sh
        permissions: '0700'
        owner: root:root
        content: |
          #!/bin/bash
          set -euo pipefail
          REGION=${data.aws_region.current.id}
          SECRET_ARN=${aws_secretsmanager_secret.db.arn}
          DB_CIDR=${data.aws_subnet.db[0].cidr_block}

          # Resolve the attached data volume: the one whole disk with no partitions
          # and no child devices. The root disk carries partitions, and lsblk -p
          # already prints /dev/... paths.
          for _ in $(seq 1 60); do
            DEV=""
            for d in $(lsblk -dnrpo NAME,TYPE | awk '$2=="disk" {print $1}'); do
              if [ "$(lsblk -nrpo NAME "$d" | wc -l)" -eq 1 ]; then DEV=$d; break; fi
            done
            if [ -n "$DEV" ]; then break; fi
            sleep 2
          done
          : "$${DEV:?data volume did not attach within 120 seconds}"
          if ! blkid "$DEV" >/dev/null 2>&1; then
            mkfs.xfs "$DEV"
          fi
          mkdir -p /var/lib/postgresql/16/main
          UUID=$(blkid -s UUID -o value "$DEV")
          grep -q "$UUID" /etc/fstab || echo "UUID=$UUID /var/lib/postgresql/16/main xfs defaults,nofail 0 2" >> /etc/fstab
          mountpoint -q /var/lib/postgresql/16/main || mount /var/lib/postgresql/16/main
          chown -R postgres:postgres /var/lib/postgresql

          systemctl stop postgresql || true
          if [ ! -s /var/lib/postgresql/16/main/PG_VERSION ]; then
            sudo -u postgres /usr/lib/postgresql/16/bin/initdb -D /var/lib/postgresql/16/main
          fi
          CONF=/etc/postgresql/16/main/postgresql.conf
          HBA=/etc/postgresql/16/main/pg_hba.conf
          grep -q "^listen_addresses" "$CONF" || echo "listen_addresses = '*'" >> "$CONF"
          grep -q "^ssl = on"          "$CONF" || echo "ssl = on"             >> "$CONF"
          grep -q "^password_encryption" "$CONF" || echo "password_encryption = scram-sha-256" >> "$CONF"
          grep -q "host hailbytes hailbytes $DB_CIDR scram-sha-256" "$HBA" \
            || echo "host hailbytes hailbytes $DB_CIDR scram-sha-256" >> "$HBA"
          systemctl enable postgresql
          systemctl start postgresql

          PW=$(aws --region "$REGION" secretsmanager get-secret-value --secret-id "$SECRET_ARN" \
                | jq -r '.SecretString | fromjson | .password')
          sudo -u postgres psql -tAc "SELECT 1 FROM pg_roles WHERE rolname='hailbytes'" | grep -q 1 \
            || sudo -u postgres psql -c "CREATE USER hailbytes WITH PASSWORD '$PW';"
          sudo -u postgres psql -c "ALTER USER hailbytes WITH PASSWORD '$PW';"
          sudo -u postgres psql -tAc "SELECT 1 FROM pg_database WHERE datname='hailbytes'" | grep -q 1 \
            || sudo -u postgres psql -c "CREATE DATABASE hailbytes OWNER hailbytes;"
    runcmd:
      - /usr/local/sbin/hailbytes-init-postgres.sh
  EOF

  tags = merge(local.common_tags, { Name = "${local.name_prefix}-db" })

  lifecycle {
    ignore_changes = [ami, user_data]
  }
}

resource "aws_volume_attachment" "db_data" {
  count       = local.use_ec2_db ? 1 : 0
  device_name = "/dev/sdh"
  volume_id   = aws_ebs_volume.db_data[0].id
  instance_id = aws_instance.db_ec2[0].id
}

# ----- Shared session store: ElastiCache for Redis (Multi-AZ) -----
#
# OPTIONAL. This comment used to say a shared Redis endpoint was required or
# every cross-instance login and worker-lock claim would break, and it
# contradicted the comment on user_data further down this same file, which
# correctly records that the requirement went away.
#
# Neither half of the old claim holds:
#
#   Sessions      the payload is a handful of scalars, so it travels inside the
#                 cookie. What breaks a cross-node login is each node deriving
#                 its OWN cookie keys, and this module now mints one
#                 session_keys secret that both nodes read
#                 (aws_secretsmanager_secret.session_keys, hailbytes-sat#907).
#                 Sharing the keys is sufficient on its own.
#   Worker locks  a DB-backed `worker_locks` table in the app, not a Redis
#                 heartbeat (hailbytes-sat migration 20260218000001).
#
# enable_managed_redis therefore defaults FALSE, matching ha-hot-hot/azure. It
# stays available as a performance option, and redis_endpoint_override still
# points at a customer-owned cache.
#
# Do not read a Multi-AZ replication group as free: it was 20-40 minutes of a
# ~45 minute apply, and it is the only reason a default apply needed
# ElastiCache permissions at all.

resource "aws_elasticache_subnet_group" "main" {
  count      = local.provision_managed_redis ? 1 : 0
  name       = "${local.name_prefix}-redis-subnets"
  subnet_ids = local.vm_subnets
  tags       = local.common_tags
}

resource "aws_elasticache_replication_group" "main" {
  count                      = local.provision_managed_redis ? 1 : 0
  replication_group_id       = "${local.name_prefix}-redis"
  description                = "HailBytes ${var.product} session store + worker lock"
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

# ----- VMs (one per AZ, active/active) -----

resource "aws_instance" "vm" {
  count = length(local.vm_subnets)

  ami                    = data.aws_ami.hailbytes.id
  instance_type          = var.instance_type
  subnet_id              = local.vm_subnets[count.index]
  vpc_security_group_ids = [aws_security_group.vm.id]
  iam_instance_profile   = aws_iam_instance_profile.vm.name
  key_name               = var.key_name
  ebs_optimized          = true
  monitoring             = true

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  root_block_device {
    volume_type           = "gp3"
    volume_size           = 100
    encrypted             = true
    kms_key_id            = var.enable_customer_managed_key ? aws_kms_key.main[0].arn : null
    delete_on_termination = true
  }

  ebs_block_device {
    device_name = "/dev/sdh"
    volume_type = "gp3"
    volume_size = var.data_volume_size_gb
    encrypted   = true
    kms_key_id  = var.enable_customer_managed_key ? aws_kms_key.main[0].arn : null
  }

  # What the image is SUPPOSED to read on first boot to wire itself to the
  # shared DB. As of this commit the published marketplace image does not read
  # it -- see hailbytes-sat#906 -- so a VM booted from it ignores every field
  # below and comes up on its own local Postgres. That is a split-brain pair,
  # not an HA pair. Do not read this block as evidence the wiring works.
  #
  # Values are not sensitive (they reference the secret ARN, not the password).
  #
  # Redis is NOT required for HA. Shared session hash/encryption keys alone make
  # the default cookie store work across nodes (hailbytes-sat#907); Redis is an
  # optimisation.
  #
  # This was true of the Azure module and false here until the session_keys and
  # admin_initial_password secrets above were added: nothing created them and
  # nothing passed them, so the claim described a design rather than this code.
  # The image side was missing too -- its secret reader was Key-Vault-only, so
  # an ARN would not have been resolved even if passed.
  user_data = base64encode(jsonencode({
    hailbytes = merge({
      mode          = "ha"
      db_mode       = var.db_mode
      db_secret_arn = aws_secretsmanager_secret.db.arn
      # The image resolves *_secret_arn through Secrets Manager and
      # *_secret_name through Key Vault, so these are the AWS spelling of what
      # the Azure module passes as names. Still ARNs, not values.
      session_keys_secret_arn   = aws_secretsmanager_secret.session_keys.arn
      admin_password_secret_arn = aws_secretsmanager_secret.admin_initial_password.arn
      db_secret_region          = data.aws_region.current.id
      product                   = var.product
      cluster_member_idx        = count.index
      redis_host                = local.effective_redis_host
      redis_port                = local.effective_redis_port
      redis_tls                 = local.provision_managed_redis ? true : var.redis_endpoint_override_tls
      # Shared-DB coordinates. bootstrap.sh's write_ha_env_file refuses to write
      # /etc/hailbytes-sat/env unless db_fqdn, db_user and db_name are present.
      db_fqdn    = local.db_host
      db_port    = local.db_port
      db_user    = local.db_username
      db_name    = local.db_dbname
      db_sslmode = local.use_external_db ? var.external_db_sslmode : "require"
      },
      # ASM only, so SAT's payload -- and therefore every SAT instance -- is unchanged.
      var.product == "asm" ? {
        asm_cluster_key_secret_arn = aws_secretsmanager_secret.asm_cluster_key[0].arn
      } : {},
      # SAT only, and only when set, so the payload of a deployment that does
      # not ask is unchanged. Comma-joined; bootstrap writes it verbatim to
      # HAILBYTES_SAT_ADMIN_TRUSTED_PROXIES.
      var.product == "sat" && length(var.admin_trusted_proxies) > 0 ? {
        admin_trusted_proxies = join(",", var.admin_trusted_proxies)
      } : {},
    )
  }))

  tags = merge(local.common_tags, {
    Name                       = "${local.name_prefix}-vm-${count.index + 1}"
    "hailbytes-${var.product}" = "true"
  })

  lifecycle {
    ignore_changes = [ami, user_data]
  }

  depends_on = [aws_db_instance.main, aws_instance.db_ec2, aws_elasticache_replication_group.main]
}

data "aws_region" "current" {}

# ----- ALB -----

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
  idle_timeout       = var.alb_idle_timeout_seconds

  drop_invalid_header_fields = true
  enable_http2               = true
  enable_deletion_protection = var.enable_alb_deletion_protection

  dynamic "access_logs" {
    for_each = local.create_alb_access_logs_bucket ? [1] : []
    content {
      bucket  = aws_s3_bucket.alb_logs[0].id
      prefix  = "alb"
      enabled = true
    }
  }

  tags = local.common_tags
}

resource "aws_lb_target_group" "main" {
  name = "${local.name_prefix}-tg"

  # admin_port, not 443. The app listens on 3333 (config.json
  # admin_server.listen_url = 0.0.0.0:3333; bootstrap.sh ADMIN_PORT="3333") and
  # nothing binds 443 on the instance, so a target group and health check aimed
  # at 443 could never mark a target healthy: the group stayed empty and the ALB
  # returned 503 to every request. The Azure twin was corrected in #86; this is
  # the AWS half.
  #
  # PUBLIC ports are unchanged -- the listener and the ALB's own ingress stay on
  # 443/80. Only the ALB-to-instance hop moves. That hop is set in two places:
  # here, and on aws_lb_target_group_attachment.vm below, whose `port` overrides
  # this one. Both have to name admin_port or the correction is cosmetic.
  port        = local.admin_port
  protocol    = "HTTPS"
  vpc_id      = var.vpc_id
  target_type = "instance"

  health_check {
    enabled             = true
    protocol            = "HTTPS"
    path                = local.health_check_path
    port                = tostring(local.admin_port)
    matcher             = "200"
    healthy_threshold   = 2
    unhealthy_threshold = 3
    timeout             = 5
    interval            = 15
  }

  stickiness {
    type            = "lb_cookie"
    cookie_duration = 3600
    enabled         = true
  }

  tags = local.common_tags
}

# port = local.admin_port, not a literal 443, and this is not cosmetic.
#
# An attachment's `port` OVERRIDES the target group's own `port` -- it is "the
# port on which targets receive traffic". So while aws_lb_target_group.main
# above was corrected to admin_port and its health check probes admin_port, the
# literal 443 here kept sending REAL traffic to instance port 443. On SAT
# nothing binds 443 (config.json admin_server.listen_url = 0.0.0.0:3333), so
# the probe on 3333 succeeded, the target reported healthy, the pool looked
# green -- and every request through the 443 listener failed against a closed
# port. That is worse than the empty pool the admin_port fix cured, because a
# green target group reads as an application fault rather than a network one.
#
# ASM was unaffected only by coincidence: its admin_port derives to 443, so the
# literal happened to agree.
#
# This tier was the only one carrying the literal. unlimited-scale/aws
# registers instances through the ASG's target_group_arns, which inherits the
# target group's port, and single-vm/aws has no load balancer at all.
resource "aws_lb_target_group_attachment" "vm" {
  count = length(aws_instance.vm)

  target_group_arn = aws_lb_target_group.main.arn
  target_id        = aws_instance.vm[count.index].id
  port             = local.admin_port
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
# open tracking behind them. This tier had none of it -- no target group, no
# port-80 forwarding rule, no security-group rule, and no phish_port variable to
# set -- so a SAT HA deployment sent its campaign and every target that clicked
# reached nothing. No open and no click was recorded, so the failure was silent
# on the operator's side.
#
# Plaintext HTTP, deliberately. The phish server binds :80 with `use_tls` false
# and the links in a campaign are `http://` URLs on the customer's own phishing
# domain, for which this module holds no certificate.
#
# The health check is the load-bearing decision. This module's Azure twin probes
# phish_port over Tcp because landing pages are campaign-specific and no path on
# the phish server is guaranteed to answer 200 on a fresh deployment. An ALB is
# `load_balancer_type = "application"` and cannot do TCP checks, so the
# equivalent is a permissive matcher on "/" rather than a guessed path with
# matcher = "200":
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
# permanent-503 failure that hardcoding 443 on the admin target group caused.
#
# No stickiness block, unlike the admin target group: a landing-page request
# carries its own RID and is stateless, so pinning a target buys nothing and
# skews the load across a two-node pair.
resource "aws_lb_target_group" "phish" {
  count = var.product == "sat" ? 1 : 0

  name        = "${local.name_prefix}-phish"
  port        = local.phish_port
  protocol    = "HTTP"
  vpc_id      = var.vpc_id
  target_type = "instance"

  health_check {
    enabled             = true
    protocol            = "HTTP"
    path                = "/"
    port                = tostring(local.phish_port)
    matcher             = "200-499"
    healthy_threshold   = 2
    unhealthy_threshold = 3
    timeout             = 5
    interval            = 15
  }

  tags = local.common_tags
}

resource "aws_lb_target_group_attachment" "vm_phish" {
  count = var.product == "sat" ? length(aws_instance.vm) : 0

  target_group_arn = aws_lb_target_group.phish[0].arn
  target_id        = aws_instance.vm[count.index].id
  port             = local.phish_port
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

# ----- Optional WAF attachment -----

resource "aws_wafv2_web_acl_association" "alb" {
  count        = var.waf_web_acl_arn == null ? 0 : 1
  resource_arn = aws_lb.main.arn
  web_acl_arn  = var.waf_web_acl_arn
}

# ----- SNS topic for patching alerts -----

resource "aws_sns_topic" "alerts" {
  name = "${local.name_prefix}-alerts"
  # CMK is opt-in via var.enable_customer_managed_key. tfsec's static analysis
  # evaluates the false branch ("alias/aws/sns") of the ternary; customers who
  # set enable_customer_managed_key = true get the module-owned CMK.
  kms_master_key_id = var.enable_customer_managed_key ? aws_kms_key.main[0].id : "alias/aws/sns" #tfsec:ignore:aws-sns-topic-encryption-use-cmk
  tags              = local.common_tags
}

resource "aws_sns_topic_subscription" "email" {
  count = var.alert_email == null ? 0 : 1

  topic_arn = aws_sns_topic.alerts.arn
  protocol  = "email"
  endpoint  = var.alert_email
}

# ----- CloudWatch alarms (runbook tripwires) -----
#
# These mirror the autoscale module's refresh alarms so the same procurement
# runbook applies: a customer-initiated taint-and-apply on a single VM at a
# time keeps capacity at 50% via Terraform create_before_destroy lifecycle,
# and these alarms detect collateral damage. ASG Instance Refresh is not
# available on this tier (2x standalone EC2, not an ASG); see
# docs/PATCHING_AND_MIGRATION.md for the runbook.

resource "aws_cloudwatch_metric_alarm" "alb_5xx_rate" {
  alarm_name          = "${local.name_prefix}-alb-5xx-rate"
  alarm_description   = "Target group 5xx rate > ${var.refresh_rollback_5xx_threshold_pct}% over 2 minutes."
  comparison_operator = "GreaterThanThreshold"
  evaluation_periods  = 2
  threshold           = var.refresh_rollback_5xx_threshold_pct
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alerts.arn]
  ok_actions          = [aws_sns_topic.alerts.arn]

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

resource "aws_cloudwatch_metric_alarm" "unhealthy_targets" {
  alarm_name          = "${local.name_prefix}-unhealthy-targets"
  alarm_description   = "Target group has unhealthy hosts for 3 minutes; expected to fire only during a rolling patch."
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

# ----- Backup S3 bucket -----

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

# ----- SSM Run Command document: pre-patch backup -----

resource "aws_ssm_document" "pre_patch_backup" {
  name            = "${local.name_prefix}-pre-patch-backup"
  document_type   = "Command"
  document_format = "YAML"
  target_type     = "/AWS::EC2::Instance"
  tags            = local.common_tags

  content = yamlencode({
    schemaVersion = "2.2"
    description   = "HailBytes SAT/ASM pre-patch backup. Bundles DB + uploads + manifest to the configured S3 bucket and triggers an RDS snapshot (RDS mode) or EBS snapshot (EC2 mode)."
    parameters = {
      bucketName = {
        type        = "String"
        description = "S3 bucket name. Defaults to the module-provisioned bucket."
        default     = local.effective_backup_bucket == null ? "" : local.effective_backup_bucket
      }
      snapshotIdentifier = {
        type        = "String"
        description = "Optional override for the DB snapshot identifier; defaults to a timestamped value."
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
            "export AWS_DEFAULT_REGION='${data.aws_region.current.id}'",
            # ha-pre-patch-backup.sh needs libpq coordinates and a password, or it
            # exits 1 before pg_dump runs (#83). Resolve them from the same
            # Secrets Manager secret the app reads, matching the Azure document.
            "DB_SECRET=$(aws secretsmanager get-secret-value --secret-id '${aws_secretsmanager_secret.db.arn}' --query SecretString --output text)",
            "export HAILBYTES_SAT_DB_HOST=\"$(echo \"$DB_SECRET\" | jq -r .host)\"",
            "export HAILBYTES_SAT_DB_PORT=\"$(echo \"$DB_SECRET\" | jq -r .port)\"",
            "export HAILBYTES_SAT_DB_USER=\"$(echo \"$DB_SECRET\" | jq -r .username)\"",
            "export HAILBYTES_SAT_DB_NAME=\"$(echo \"$DB_SECRET\" | jq -r .dbname)\"",
            "export PGSSLMODE=\"$(echo \"$DB_SECRET\" | jq -r .sslmode)\"",
            "export PGPASSWORD=\"$(echo \"$DB_SECRET\" | jq -r .password)\"",
            "unset DB_SECRET",
            "for v in HAILBYTES_SAT_DB_HOST HAILBYTES_SAT_DB_USER HAILBYTES_SAT_DB_NAME PGPASSWORD; do if [ -z \"$${!v}\" ] || [ \"$${!v}\" = null ]; then echo \"ERROR: $v could not be read from the DB secret; check the instance role can read it.\" >&2; exit 1; fi; done",
            "if [ -x /opt/hailbytes/bin/ha-pre-patch-backup.sh ]; then sudo -E /opt/hailbytes/bin/ha-pre-patch-backup.sh; else echo 'ERROR: /opt/hailbytes/bin/ha-pre-patch-backup.sh not present on this AMI. Rebuild from main; the Packer provision.sh now installs the script.' >&2; exit 1; fi",
            "SNAP_ID='{{ snapshotIdentifier }}'",
            "if [ -z \"$SNAP_ID\" ]; then SNAP_ID=\"${local.name_prefix}-pre-patch-$${TS}\"; fi",
            "if [ '${var.db_mode}' = 'external' ]; then echo 'NOTE: db_mode=external - the database is customer-managed, so no server-side snapshot is taken. Ensure your own backup or PITR covers the patch window.'; elif [ '${var.db_mode}' = 'rds' ]; then aws rds create-db-snapshot --db-instance-identifier '${try(aws_db_instance.main[0].id, "")}' --db-snapshot-identifier \"$SNAP_ID\" --tags Key=Module,Value=hailbytes-terraform-modules Key=Phase,Value=pre-patch; else VOL='${try(aws_ebs_volume.db_data[0].id, "")}'; if [ -n \"$VOL\" ]; then aws ec2 create-snapshot --volume-id \"$VOL\" --description \"hailbytes-${var.product} pre-patch $${TS}\" --tag-specifications \"ResourceType=snapshot,Tags=[{Key=Module,Value=hailbytes-terraform-modules},{Key=Phase,Value=pre-patch},{Key=Name,Value=$$SNAP_ID}]\"; fi; fi",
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
    description   = "HailBytes SAT/ASM post-patch verification. Runs the five-probe verifier shipped with the AMI: /api/ready, schema-version regression, encryption-key fingerprint, worker-lock health, sample SMTP/credential decrypt."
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
            # The verifier takes the admin host as a positional argument and
            # exits 1 on its usage check without one. Running on-box, that is
            # localhost.
            "if [ -x /opt/hailbytes/bin/ha-post-patch-verify.sh ]; then sudo -E /opt/hailbytes/bin/ha-post-patch-verify.sh 127.0.0.1 ${local.admin_port}; else echo 'ERROR: /opt/hailbytes/bin/ha-post-patch-verify.sh not present on this AMI.'; exit 1; fi",
          ]
        }
      }
    ]
  })
}

# ----- ALB access logs (optional) -----
#
# CKV_AWS_91 wants every ALB to have access logging enabled. We make it
# opt-in (default off) since it adds a second S3 bucket and a small
# log-volume cost; production deployments should turn it on.

data "aws_elb_service_account" "main" {
  count = local.create_alb_access_logs_bucket ? 1 : 0
}

resource "aws_s3_bucket" "alb_logs" {
  count         = local.create_alb_access_logs_bucket ? 1 : 0
  bucket        = "${local.name_prefix}-alb-logs-${data.aws_caller_identity.current.account_id}"
  force_destroy = false
  tags          = local.common_tags
}

resource "aws_s3_bucket_versioning" "alb_logs" {
  count  = local.create_alb_access_logs_bucket ? 1 : 0
  bucket = aws_s3_bucket.alb_logs[0].id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_public_access_block" "alb_logs" {
  count                   = local.create_alb_access_logs_bucket ? 1 : 0
  bucket                  = aws_s3_bucket.alb_logs[0].id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "alb_logs" {
  count  = local.create_alb_access_logs_bucket ? 1 : 0
  bucket = aws_s3_bucket.alb_logs[0].id
  rule {
    apply_server_side_encryption_by_default {
      # ELB access logs support only SSE-S3 (AES256); SSE-KMS is refused.
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "alb_logs" {
  count  = local.create_alb_access_logs_bucket ? 1 : 0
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
    id     = "expire-and-archive"
    status = "Enabled"
    filter {
      prefix = "alb/"
    }
    # S3 rejects a transition that is not earlier than the expiration. Drop the
    # IA transition once retention has overtaken it; the default (365) renders as before.
    dynamic "transition" {
      for_each = var.alb_access_log_retention_days > 30 ? [1] : []
      content {
        days          = 30
        storage_class = "STANDARD_IA"
      }
    }
    expiration {
      days = var.alb_access_log_retention_days
    }
  }
}

resource "aws_s3_bucket_policy" "alb_logs" {
  count  = local.create_alb_access_logs_bucket ? 1 : 0
  bucket = aws_s3_bucket.alb_logs[0].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { AWS = data.aws_elb_service_account.main[0].arn }
      Action    = "s3:PutObject"
      Resource  = "${aws_s3_bucket.alb_logs[0].arn}/*"
    }]
  })
}

# ----- RDS enhanced monitoring IAM role (conditional) -----
#
# Only provisioned when var.rds_enhanced_monitoring_interval > 0.
# CKV_AWS_118 wants this on production deployments; we keep it
# opt-in because it adds ~$15/mo in CloudWatch ingestion at the
# default 60-second interval.

resource "aws_iam_role" "rds_monitoring" {
  count = local.use_rds && var.rds_enhanced_monitoring_interval > 0 ? 1 : 0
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
  count      = local.use_rds && var.rds_enhanced_monitoring_interval > 0 ? 1 : 0
  role       = aws_iam_role.rds_monitoring[0].name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonRDSEnhancedMonitoringRole"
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
