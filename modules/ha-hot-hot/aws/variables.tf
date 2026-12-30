# ----- Required -----

variable "product" {
  description = "HailBytes product to deploy. Must match an active AWS Marketplace subscription on this account."
  type        = string
  validation {
    condition     = contains(["asm", "sat"], var.product)
    error_message = "product must be one of: asm, sat."
  }
}

variable "vpc_id" {
  description = "VPC to deploy into."
  type        = string
}

variable "public_subnet_ids" {
  description = "At least two public subnet IDs in different AZs for the ALB."
  type        = list(string)
  validation {
    condition     = length(var.public_subnet_ids) >= 2
    error_message = "At least two subnets in different AZs are required for HA."
  }
}

variable "private_subnet_ids" {
  description = "At least two private subnet IDs in different AZs. One VM and one DB subnet per AZ."
  type        = list(string)
  validation {
    condition     = length(var.private_subnet_ids) >= 2
    error_message = "At least two private subnets in different AZs are required for HA."
  }
}

variable "allowed_cidrs" {
  description = "CIDR blocks permitted to reach the ALB's admin listener on port 443 (and port 80 on ASM, when enable_http_redirect is true). On SAT, port 80 is the phishing/landing frontend and is governed by phish_allowed_cidrs instead."
  type        = list(string)
  validation {
    condition     = alltrue([for c in var.allowed_cidrs : can(cidrhost(c, 0))])
    error_message = "Every allowed_cidrs entry must be a CIDR block, with a slash and a prefix length. For one address add /32: \"203.0.113.10/32\", not \"203.0.113.10\". For a range: \"10.0.0.0/8\". Find your address with: curl -4 ifconfig.me"
  }
}

variable "phish_allowed_cidrs" {
  description = "CIDRs permitted to reach the phishing/landing surface on the ALB's port 80 (SAT only; ASM has no such surface). Leave null to inherit allowed_cidrs, which is the historical behaviour and keeps existing deployments planning clean. Set it whenever the simulation targets are not inside the admin allow-list -- with one shared list, locking the console to an office range also locks every target out of the landing pages, and the campaign sends and then records no interactions. \"0.0.0.0/0\" is the usual value for a live simulation."
  type        = list(string)
  default     = null

  validation {
    condition     = alltrue([for c in coalesce(var.phish_allowed_cidrs, []) : can(cidrhost(c, 0))])
    error_message = "All phish_allowed_cidrs entries must be valid CIDR blocks (e.g. \"0.0.0.0/0\")."
  }
}

variable "acm_certificate_arn" {
  description = "ARN of an ACM certificate in the same region for the ALB HTTPS listener."
  type        = string
}

# ----- Optional -----

variable "environment" {
  type    = string
  default = "prod"
}

variable "name_prefix" {
  type    = string
  default = null
}

variable "instance_type" {
  description = "EC2 instance type for the HailBytes application node(s). Any family at .large or larger is accepted; the default is a general-compute shape. THE ALLOWLIST WAS REMOVED ON PURPOSE. It permitted only the m6i family, a 2021 generation, so m7i and m8i (newer, cheaper per vCPU), the m6a/m7a AMD lines, the Graviton m6g/m7g lines and every compute- or memory-optimised shape were refused despite being available and often a better fit. A hand-maintained list of instance types goes stale faster than anyone updates it. QUOTA IS THE THING TO CHECK, NOT THE NAME: on-demand vCPU quota is per-family-group and per-region, so quickstart/preflight-aws.sh reports it for whatever type is set. Burstable t-family instances throttle once CPU credits are spent, which suits pilots rather than sustained campaign sending. Size from measured load -- see hailbytes-sat/docs/VM_SCALING.md."
  type        = string
  default     = "m6i.2xlarge"

  validation {
    # Shape, not membership. AWS does not put the vCPU count in the name, so
    # the gate is on the size suffix: .large is the smallest shape that is 2
    # vCPU across the general-purpose, compute- and memory-optimised families,
    # and .nano/.micro/.small/.medium are all below it. .metal is allowed
    # through as an explicit choice.
    condition     = can(regex("^[a-z0-9-]+\\.(large|[0-9]*xlarge|metal)$", var.instance_type))
    error_message = "instance_type must be an EC2 type of the form <family>.<size> at .large or larger -- for example m6i.2xlarge, m7i.xlarge, c6a.4xlarge, r6i.large, or a .metal shape. The .nano, .micro, .small and .medium sizes are refused: the application node runs the web tier, the worker and the phishing server together, and those shapes cannot carry them. Any family is allowed -- what is NOT checked here is whether the account has vCPU quota for it. Run quickstart/preflight-aws.sh, or aws service-quotas get-service-quota --service-code ec2 --quota-code L-1216C47A."
  }
}

variable "data_volume_size_gb" {
  type    = number
  default = 200
  validation {
    condition     = var.data_volume_size_gb >= 1
    error_message = "data_volume_size_gb must be at least 1 GiB."
  }
}

variable "key_name" {
  type    = string
  default = null
}

variable "db_instance_class" {
  type    = string
  default = "db.t3.medium"
}

# ----- Shared session store (ElastiCache for Redis) -----

variable "enable_managed_redis" {
  description = "Provision an ElastiCache Multi-AZ replication group. NOT required for HA -- this module mints a shared session-keys secret that both nodes read, which makes the stateless cookie store work across them (hailbytes-sat#907), and the worker lock is a DB-backed table rather than a Redis heartbeat. So this is a performance option. Defaults false, matching ha-hot-hot/azure: leaving it on was 20-40 minutes of a ~45 minute apply and the only reason a default apply needed ElastiCache permissions. Set redis_endpoint_override to use a cache you already run."
  type        = bool
  default     = false
}

variable "redis_node_type" {
  description = "ElastiCache node type. cache.t4g.small is the procurement-friendly default; raise for higher session-throughput deployments."
  type        = string
  default     = "cache.t4g.small"
}

variable "redis_engine_version" {
  description = "ElastiCache Redis engine version."
  type        = string
  default     = "7.1"
}

variable "redis_snapshot_retention_days" {
  description = "Days ElastiCache retains daily snapshots. Sessions are recoverable from Postgres re-login, so this defaults to 0; raise if you want a Redis PITR window."
  type        = number
  default     = 0
  validation {
    condition     = var.redis_snapshot_retention_days >= 0 && var.redis_snapshot_retention_days <= 35
    error_message = "redis_snapshot_retention_days must be between 0 and 35. Use 0 to disable snapshots."
  }
}

variable "redis_endpoint_override" {
  description = "Host of a customer-managed Redis endpoint (e.g. existing ElastiCache, MemoryDB, or self-managed Redis Sentinel). When non-null, the module skips its own ElastiCache replication group and wires the VMs at this host instead. Pair with enable_managed_redis = false."
  type        = string
  default     = null
}

variable "redis_endpoint_override_port" {
  description = "Port on the customer-managed Redis endpoint. Ignored unless redis_endpoint_override is set."
  type        = number
  default     = 6379
  validation {
    condition     = var.redis_endpoint_override_port >= 1 && var.redis_endpoint_override_port <= 65535
    error_message = "redis_endpoint_override_port must be between 1 and 65535."
  }
}

variable "redis_endpoint_override_tls" {
  description = "Whether the customer-managed Redis endpoint requires in-transit TLS. Ignored unless redis_endpoint_override is set."
  type        = bool
  default     = true
}

variable "db_allocated_storage_gb" {
  type    = number
  default = 100
  validation {
    condition     = var.db_allocated_storage_gb >= 20
    error_message = "db_allocated_storage_gb must be at least 20 GiB (RDS minimum for gp3 storage)."
  }
}

variable "db_max_allocated_storage_gb" {
  description = "Storage autoscaling cap."
  type        = number
  default     = 500
}

variable "db_engine_version" {
  description = "Postgres engine version. Pin in production."
  type        = string
  default     = "16.4"
}

variable "db_backup_retention_days" {
  description = "Deprecated alias for rds_backup_retention_period. When set (non-null), this value wins over rds_backup_retention_period. Leave null and use rds_backup_retention_period instead. Kept for backward compatibility with pre-patching-safety configs."
  type        = number
  default     = null
}

variable "db_deletion_protection" {
  description = "Governs db_mode = \"rds\" only: sets the RDS instance's deletion_protection, disables skip_final_snapshot, and takes a final snapshot on destroy. Has no effect when db_mode = \"ec2\" — that path's data volume (aws_ebs_volume.db_data) always has prevent_destroy = true regardless of this variable, since EBS has no snapshot-on-destroy equivalent to fall back on."
  type        = bool
  default     = true
}

variable "db_skip_final_snapshot" {
  description = "Delete the RDS database WITHOUT taking a final snapshot. Default false, so a destroy or a replacement leaves a snapshot named <name_prefix>-final-<id>. Snapshots are billed per GB-month until you delete them. Set true only for throwaway environments, in its own apply before the destroy."
  type        = bool
  default     = false
}

variable "enable_customer_managed_key" {
  type    = bool
  default = false
}

variable "enable_flow_logs" {
  description = "Enable VPC Flow Logs for the provided VPC, sending ALL traffic to a CloudWatch log group named /aws/vpc-flow-logs/<name_prefix>. Matches the default stated in SECURITY-DEFAULTS.md."
  type        = bool
  default     = true
}

variable "flow_log_retention_days" {
  description = "Days the VPC Flow Logs CloudWatch log group retains events. Must be a CloudWatch Logs retention value; 0 means never expire. Ignored when enable_flow_logs is false."
  type        = number
  default     = 30

  validation {
    condition     = contains([0, 1, 3, 5, 7, 14, 30, 60, 90, 120, 150, 180, 365, 400, 545, 731, 1096, 1827, 2192, 2557, 2922, 3288, 3653], var.flow_log_retention_days)
    error_message = "flow_log_retention_days must be one of the CloudWatch Logs retention values: 0, 1, 3, 5, 7, 14, 30, 60, 90, 120, 150, 180, 365, 400, 545, 731, 1096, 1827, 2192, 2557, 2922, 3288, 3653."
  }
}

variable "alb_idle_timeout_seconds" {
  type    = number
  default = 120
  validation {
    condition     = var.alb_idle_timeout_seconds >= 1 && var.alb_idle_timeout_seconds <= 4000
    error_message = "alb_idle_timeout_seconds must be between 1 and 4000 (ALB maximum)."
  }
}

variable "enable_alb_deletion_protection" {
  description = "Enable deletion protection on the ALB. Default true; production deployments should keep this on. Set to false in dev/test sandboxes where you want `terraform destroy` to succeed without manual cleanup."
  type        = bool
  default     = true
}

variable "enable_alb_access_logging" {
  description = "Provision an S3 bucket for ALB access logs and enable the listener access_logs block. Adds ~$1-5/mo storage cost depending on traffic; recommended for production deployments where the access log is part of the audit trail."
  type        = bool
  default     = false
}

variable "alb_access_log_retention_days" {
  description = "Days to retain ALB access log objects before lifecycle expiration. Default 365 (one calendar year) — long enough for most compliance lookback windows."
  type        = number
  default     = 365
  validation {
    condition     = var.alb_access_log_retention_days >= 1
    error_message = "alb_access_log_retention_days must be at least 1."
  }
}

variable "alb_min_tls_version" {
  description = "Minimum TLS version on the ALB HTTPS listener."
  type        = string
  default     = "ELBSecurityPolicy-TLS13-1-2-2021-06"
}

variable "enable_management_access" {
  description = "Attach SSM Session Manager policy to instance role."
  type        = bool
  default     = true
}

variable "marketplace_product_code" {
  description = "Optional AWS Marketplace product code for stricter AMI lookup. See module README for the lookup command."
  type        = string
  default     = null
}

variable "enable_http_redirect" {
  description = "Add an HTTP:80 listener on the ALB that 301-redirects to HTTPS. Convenient when operators hit the bare hostname. ASM only, and ignored on SAT: there, port 80 is the phishing/landing frontend, and redirecting a target who clicked a phishing link to the admin console would break the simulation."
  type        = bool
  default     = true
}

# ----- Patching and migration safety -----

variable "db_mode" {
  description = "Database backend. 'rds' (default) provisions a Multi-AZ RDS instance — recommended for production. 'ec2' provisions a third EC2 with self-managed Postgres 16 for customers that must keep data plane on EC2. Matches HAILBYTES_DB_MODE used by the Cloud Shell deploy scripts."
  type        = string
  default     = "rds"
  validation {
    condition     = contains(["rds", "ec2", "external"], var.db_mode)
    error_message = "db_mode must be one of: rds, ec2, external."
  }
}

variable "db_ec2_instance_type" {
  description = "EC2 instance type for the self-managed Postgres VM when db_mode = ec2."
  type        = string
  default     = "m6i.large"
}

variable "db_ec2_data_volume_size_gb" {
  description = "Size of the encrypted gp3 volume backing /var/lib/postgresql on the self-managed Postgres VM."
  type        = number
  default     = 200
  validation {
    condition     = var.db_ec2_data_volume_size_gb >= 1
    error_message = "db_ec2_data_volume_size_gb must be at least 1 GiB."
  }
}

variable "rds_backup_retention_period" {
  description = "Days RDS retains automated daily backups. 7 satisfies the procurement-grade baseline; raise for longer point-in-time-restore windows."
  type        = number
  default     = 7
  validation {
    condition     = var.rds_backup_retention_period >= 0 && var.rds_backup_retention_period <= 35
    error_message = "rds_backup_retention_period must be between 0 and 35 (RDS maximum). Use 0 to disable automated backups."
  }
}

variable "rds_copy_tags_to_snapshot" {
  description = "Propagate tags from the RDS instance to automated and on-demand snapshots."
  type        = bool
  default     = true
}

variable "create_backup_bucket" {
  description = "Provision an S3 bucket (versioning + object-lock governance + lifecycle to IA at 30d and Deep Archive at 90d) for pre-patch /api/instance/export bundles. The SAT instance profile gets least-privilege PutObject on hailbytes-*.tar.gz."
  type        = bool
  default     = true
}

variable "backup_bucket_name" {
  description = "Name of an existing S3 bucket to use for pre-patch backups. If null and create_backup_bucket is true, the module names one '<name_prefix>-backups-<account_id>'. If non-null and create_backup_bucket is false, the module only attaches the IAM PutObject policy."
  type        = string
  default     = null
}

variable "backup_object_lock_retention_days" {
  description = "Object Lock (governance mode) retention period for backup objects."
  type        = number
  default     = 30
  validation {
    condition     = var.backup_object_lock_retention_days >= 1
    error_message = "backup_object_lock_retention_days must be at least 1."
  }
}

variable "backup_noncurrent_version_expiration_days" {
  description = "Expire noncurrent versions of backup objects after this many days."
  type        = number
  default     = 365
  validation {
    condition     = var.backup_noncurrent_version_expiration_days >= 1
    error_message = "backup_noncurrent_version_expiration_days must be at least 1."
  }
}

variable "refresh_rollback_5xx_threshold_pct" {
  description = "Target-group 5xx rate (percent) that trips the patching alarm. Default 1% over 2 evaluation periods of 1 minute."
  type        = number
  default     = 1
  validation {
    condition     = var.refresh_rollback_5xx_threshold_pct >= 0 && var.refresh_rollback_5xx_threshold_pct <= 100
    error_message = "refresh_rollback_5xx_threshold_pct must be between 0 and 100."
  }
}

variable "waf_web_acl_arn" {
  description = "Optional ARN of an existing WAFv2 web ACL to associate with the ALB. Defaults to null (not attached). HailBytes does not bundle a managed ruleset."
  type        = string
  default     = null
}

variable "alert_email" {
  description = "Email subscribed to the patching alarm SNS topic. Pass null to skip."
  type        = string
  default     = null
}

variable "schema_version_endpoint_path" {
  description = "Path on the SAT/ASM API that returns the running schema version."
  type        = string
  default     = "/api/instance/schema-version"
}


# ----- RDS production-hardening (opt-in) -----

variable "rds_enhanced_monitoring_interval" {
  description = "RDS enhanced monitoring sample interval in seconds (0, 1, 5, 10, 15, 30, 60). 0 disables enhanced monitoring. Default 0; production deployments typically set 60. CKV_AWS_118."
  type        = number
  default     = 0
  validation {
    condition     = contains([0, 1, 5, 10, 15, 30, 60], var.rds_enhanced_monitoring_interval)
    error_message = "rds_enhanced_monitoring_interval must be one of: 0, 1, 5, 10, 15, 30, 60."
  }
}

variable "rds_enabled_cloudwatch_log_types" {
  description = "RDS log types to export to CloudWatch. Empty list = no log exports (cost-saving default). Production should set to [\"postgresql\", \"upgrade\"]. CKV_AWS_129."
  type        = list(string)
  default     = []
}

variable "rds_iam_authentication_enabled" {
  description = "Enable IAM database authentication on the RDS instance. Adds app-side complexity (psql connections must mint IAM tokens) but eliminates long-lived passwords. CKV_AWS_161."
  type        = bool
  default     = false
}

variable "rds_performance_insights_enabled" {
  description = "Enable RDS Performance Insights. Adds ~$0/instance for 7-day retention (free tier); KMS-encrypted automatically when enable_customer_managed_key is also set. CKV_AWS_354."
  type        = bool
  default     = false
}

variable "rds_performance_insights_retention_days" {
  description = "Performance Insights data retention. 7 = free tier (default); 731 = long-term retention (paid)."
  type        = number
  default     = 7
  validation {
    condition     = contains([7, 731], var.rds_performance_insights_retention_days)
    error_message = "rds_performance_insights_retention_days must be either 7 (free tier) or 731 (long-term retention)."
  }
}

variable "tags" {
  type    = map(string)
  default = {}
}

variable "admin_port" {
  description = "Port the HailBytes admin server listens on. The load balancer's 443 frontend forwards here, the health probe targets it, and the post-patch verifier probes it over localhost. Leave null to derive it from `product`: 3333 for SAT, 443 for ASM."
  type        = number
  default     = null
}

variable "phish_port" {
  description = "Port the phishing/tracking server listens on inside each VM. SAT only -- it is the landing-page and interaction-tracking surface, which is the product. The ALB fronts it on port 80 and forwards to this port; ignored when `product` is \"asm\", which has no phishing surface. Leave null for the image default of 80."
  type        = number
  default     = null
}

# ----- Customer-managed Postgres (db_mode = "external") -----
#
# Mirrors the redis_endpoint_override escape hatch. A customer who already runs
# Postgres at scale can point the stack at it and pay AWS nothing for a
# database. The credentials land in the same Secrets Manager secret, in the
# same JSON shape the other two modes use, so the marketplace AMI bootstraps
# identically.

variable "external_db_host" {
  description = "Hostname or private IP of a customer-operated PostgreSQL server. Required when db_mode = \"external\", ignored otherwise. Must be resolvable and reachable from the private subnets."
  type        = string
  default     = null
}

variable "external_db_port" {
  description = "Port of the customer-operated PostgreSQL server."
  type        = number
  default     = 5432
  validation {
    condition     = var.external_db_port >= 1 && var.external_db_port <= 65535
    error_message = "external_db_port must be between 1 and 65535."
  }
}

variable "external_db_name" {
  description = "Database name on the customer-operated server. It must already exist; the module does not create it."
  type        = string
  default     = "hailbytes"
}

variable "external_db_username" {
  description = "Role the application connects as. It needs full DDL rights on external_db_name — the binary runs goose migrations at boot."
  type        = string
  default     = "hailbytes"
}

variable "external_db_password" {
  description = "Password for external_db_username. Required when db_mode = \"external\". Written to this module's Secrets Manager secret; supply it through a tfvars file or TF_VAR_ environment variable, never a literal in version control."
  type        = string
  default     = null
  sensitive   = true
}

variable "external_db_sslmode" {
  description = "libpq sslmode for the connection to the customer-operated server. 'require' is the minimum this module accepts; 'verify-full' is recommended when the server presents a certificate chained to a CA the instances trust."
  type        = string
  default     = "require"
  validation {
    condition     = contains(["require", "verify-ca", "verify-full"], var.external_db_sslmode)
    error_message = "external_db_sslmode must be one of: require, verify-ca, verify-full. Unencrypted modes (disable, allow, prefer) are not accepted."
  }
}

variable "health_check_path" {
  description = "Override the load-balancer health probe path. Leave null to use the product default: /api/health for SAT, /api/ready for ASM. Both are unauthenticated and return non-200 when the database is unreachable."
  type        = string
  default     = null
}

variable "admin_trusted_proxies" {
  description = "Addresses or CIDR ranges of the proxies in front of the SAT admin console. Sent in the boot payload as HAILBYTES_SAT_ADMIN_TRUSTED_PROXIES, so the console takes a client address from X-Forwarded-For only for a request whose TCP peer is in this list. That address is what IP allowlists on API tokens and SCIM are checked against. Ignored when product is \"asm\"; left out of the payload when empty. Admin traffic reaches the console through the Application Load Balancer, which runs in public_subnet_ids and appends the client address to X-Forwarded-For. The console therefore sees the ALB's own addresses as the peer, so list the CIDR ranges of public_subnet_ids. Leave empty if no API token or SCIM client uses an IP allowlist. The VMs ignore user_data changes (ignore_changes), so the value reaches an existing VM only when that VM is replaced. Requires a SAT image release that reads HAILBYTES_SAT_ADMIN_TRUSTED_PROXIES; older images ignore it."
  type        = list(string)
  default     = []
  validation {
    condition     = alltrue([for p in var.admin_trusted_proxies : can(cidrhost(p, 0)) || can(cidrhost("${p}/${length(regexall(":", p)) > 0 ? 128 : 32}", 0))])
    error_message = "Every admin_trusted_proxies entry must be an IP address or a CIDR range, for example \"10.0.5.4\" or \"10.0.0.0/16\"."
  }
}
