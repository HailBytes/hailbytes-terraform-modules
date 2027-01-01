# ----- Required -----

variable "product" {
  type = string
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
    error_message = "At least two public subnets are required."
  }
}

variable "private_subnet_ids" {
  description = "At least three private subnet IDs, one per AZ, for ASG instances, RDS, and ElastiCache."
  type        = list(string)
  validation {
    condition     = length(var.private_subnet_ids) >= 3
    error_message = "At least three private subnets (one per AZ) are required for unlimited-scale."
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

variable "alert_email" {
  description = "Email subscribed to the alarm SNS topic. Pass null to skip."
  type        = string
  default     = null
}

# ----- Shared session store (ElastiCache for Redis) -----

variable "enable_managed_redis" {
  description = "Provision an ElastiCache Multi-AZ replication group. Not needed for HA or scaling: every node reads the same secrets from the module, and the HailBytes images do not connect to Redis today, so a cache adds cost and deploy time and changes nothing. Defaults true only so that an upgrade does not destroy an existing cache; set false to skip it."
  type        = bool
  default     = true
}

variable "redis_node_type" {
  description = "ElastiCache node type. Scale up alongside ASG growth — cache.t4g.small handles 3-5 instances, cache.m6g.large handles 10-20+."
  type        = string
  default     = "cache.t4g.small"
}

variable "redis_engine_version" {
  description = "Redis engine version for the ElastiCache replication group."
  type        = string
  default     = "7.1"
}

variable "redis_snapshot_retention_days" {
  description = "Days ElastiCache retains automatic snapshots. 0 disables snapshots."
  type        = number
  default     = 0
}

variable "redis_endpoint_override" {
  description = "Host of an existing customer-managed Redis endpoint. Pair with enable_managed_redis = false."
  type        = string
  default     = null
}

variable "redis_endpoint_override_port" {
  description = "TCP port for the customer-managed Redis endpoint supplied via redis_endpoint_override."
  type        = number
  default     = 6379
}

variable "redis_endpoint_override_tls" {
  description = "Whether to connect to the customer-managed Redis endpoint over TLS."
  type        = bool
  default     = true
}

# ----- ASG sizing -----

variable "asg_min_size" {
  description = "Minimum number of instances the ASG maintains."
  type        = number
  default     = 2
  validation {
    condition     = var.asg_min_size >= 1
    error_message = "asg_min_size must be at least 1."
  }
}

variable "asg_max_size" {
  description = "Maximum number of instances the ASG can scale out to."
  type        = number
  default     = 20
  validation {
    condition     = var.asg_max_size >= 1
    error_message = "asg_max_size must be at least 1."
  }
}

variable "asg_desired_capacity" {
  description = "Starting instance count when the ASG is created. Must be between asg_min_size and asg_max_size. Changing it later has no effect, because the scaling policies own the running count: raise asg_min_size to keep more instances running."
  type        = number
  default     = 2
  validation {
    condition     = var.asg_desired_capacity >= 1
    error_message = "asg_desired_capacity must be at least 1."
  }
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

variable "enable_alb_deletion_protection" {
  description = "Enable deletion protection on the ALB. Default true; production deployments should keep this on. Set to false in dev/test sandboxes where `terraform destroy` should succeed without manual cleanup."
  type        = bool
  default     = true
}

variable "target_cpu_utilization" {
  description = "Target average CPU utilization (percent, 1-100) for the ASG target-tracking scale-out policy."
  type        = number
  default     = 60
  validation {
    condition     = var.target_cpu_utilization >= 1 && var.target_cpu_utilization <= 100
    error_message = "target_cpu_utilization must be between 1 and 100."
  }
}

variable "target_request_count_per_target" {
  description = "Target ALB request count per instance for the request-count scale-out policy."
  type        = number
  default     = 500
}

# ----- DB sizing -----

variable "db_instance_class" {
  description = "RDS instance class. db.r6g.large handles up to ~200 concurrent connections; scale to r6g.xlarge for larger deployments."
  type        = string
  default     = "db.r6g.large"
}

variable "db_allocated_storage_gb" {
  description = "Initial allocated storage for the RDS instance in GiB."
  type        = number
  default     = 200
  validation {
    condition     = var.db_allocated_storage_gb >= 20
    error_message = "db_allocated_storage_gb must be at least 20 GiB (RDS minimum for gp3 storage)."
  }
}

variable "db_max_allocated_storage_gb" {
  description = "Upper limit for RDS storage autoscaling in GiB. Must be >= db_allocated_storage_gb."
  type        = number
  default     = 2000
  validation {
    condition     = var.db_max_allocated_storage_gb >= 20
    error_message = "db_max_allocated_storage_gb must be at least 20 GiB."
  }
}

variable "db_engine_version" {
  description = "PostgreSQL engine version. The default names only the major version, so RDS picks its current minor: a pinned minor stops working for new deployments once AWS deprecates it (as it did 16.4)."
  type        = string
  default     = "16"
}

variable "db_backup_retention_days" {
  description = "Days RDS retains automated daily backups. 30 covers a typical monthly review cycle and aligns with the pre-patch on-demand snapshot lifecycle."
  type        = number
  default     = 30
  validation {
    condition     = var.db_backup_retention_days >= 0 && var.db_backup_retention_days <= 35
    error_message = "db_backup_retention_days must be between 0 and 35 (RDS maximum). Use 0 to disable automated backups."
  }
}

variable "db_read_replica_count" {
  description = "Number of RDS read replicas to create. Replicas reduce read load and provide manual failover targets."
  type        = number
  default     = 2
  validation {
    condition     = var.db_read_replica_count >= 0 && var.db_read_replica_count <= 5
    error_message = "db_read_replica_count must be between 0 and 5."
  }
}

variable "db_deletion_protection" {
  description = "Enable RDS deletion protection. Default true; set false only in dev/test sandboxes where terraform destroy should succeed."
  type        = bool
  default     = true
}

variable "db_skip_final_snapshot" {
  description = "Delete the RDS database WITHOUT taking a final snapshot. Default false, so a destroy or a replacement leaves a snapshot named <name_prefix>-final-<id>. Snapshots are billed per GB-month until you delete them. Set true only for throwaway environments, in its own apply before the destroy."
  type        = bool
  default     = false
}

# ----- Misc -----

variable "environment" {
  description = "Short environment label (e.g. prod, staging) appended to resource names and tags."
  type        = string
  default     = "prod"
}

variable "name_prefix" {
  description = "Optional prefix prepended to all resource names. Defaults to '<product>-unlimited-scale' when null."
  type        = string
  default     = null
}

variable "enable_customer_managed_key" {
  description = "Create a KMS customer-managed key for encrypting RDS, ElastiCache, and S3 backup objects. Disable only if your organization manages keys externally."
  type        = bool
  default     = true
}

variable "alb_min_tls_version" {
  description = "ELBSecurityPolicy name defining the minimum TLS version and cipher suite for the ALB HTTPS listener."
  type        = string
  default     = "ELBSecurityPolicy-TLS13-1-2-2021-06"
}

variable "enable_flow_logs" {
  description = "Publish VPC Flow Logs to CloudWatch. Recommended for production compliance."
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

variable "enable_alb_access_logging" {
  description = "Provision an S3 bucket for ALB access logs and enable them on the load balancer. On by default in this tier. Turning it off on a running deployment plans a destroy of the bucket, which S3 refuses while it still holds log objects."
  type        = bool
  default     = true
}

variable "alb_access_log_retention_days" {
  description = "Days before ALB access log objects expire from the S3 bucket. Null uses access_log_retention_days."
  type        = number
  default     = null
}

variable "access_log_retention_days" {
  description = "Older name for alb_access_log_retention_days, used when that is null. Days before ALB access log objects expire from the S3 bucket. Does not affect VPC Flow Logs, whose CloudWatch log group retention is set by flow_log_retention_days."
  type        = number
  default     = 90
}

variable "marketplace_product_code" {
  description = "Optional AWS Marketplace product code for stricter AMI lookup. See module README for the lookup command."
  type        = string
  default     = null
}

variable "enable_http_redirect" {
  description = "Add an HTTP:80 listener that 301-redirects to HTTPS. Convenient when operators hit the bare hostname. ASM only, and ignored on SAT: there, port 80 is the phishing/landing frontend, and redirecting a target who clicked a phishing link to the admin console would break the simulation."
  type        = bool
  default     = true
}

# ----- Patching and migration safety -----

variable "create_backup_bucket" {
  description = "Provision an S3 bucket (versioning + object-lock governance + lifecycle to IA at 30d and Deep Archive at 90d) for pre-patch /api/instance/export bundles. The SAT instance profile gets least-privilege PutObject on hailbytes-*.tar.gz."
  type        = bool
  default     = true
}

variable "backup_bucket_name" {
  description = "Name of an existing S3 bucket to use for pre-patch backups. If null and create_backup_bucket is true, the module names one '<name_prefix>-backups-<account_id>'. If non-null and create_backup_bucket is false, the module only attaches the IAM PutObject policy to the existing bucket."
  type        = string
  default     = null
}

variable "backup_object_lock_retention_days" {
  description = "Object Lock (governance mode) retention period for backup objects. 30 days satisfies the procurement-grade safety net while still allowing privileged operator override for compaction."
  type        = number
  default     = 30
}

variable "backup_noncurrent_version_expiration_days" {
  description = "Expire noncurrent versions of backup objects after this many days. 365 retains a year of pre-patch bundles for rollback."
  type        = number
  default     = 365
}

variable "instance_refresh_min_healthy_percentage" {
  description = "Minimum percentage of the ASG that must remain healthy during an instance refresh. 50 drains one instance at a time on a 2-instance ASG; tune higher for larger fleets that can tolerate parallel replacement."
  type        = number
  default     = 50
}

variable "instance_refresh_instance_warmup_seconds" {
  description = "Seconds the ASG considers a new instance 'warming up' before counting toward healthy_percentage. 120 is enough for the SAT marketplace AMI to pass the ALB /health probe; raise for slower boot images."
  type        = number
  default     = 120
}

variable "refresh_rollback_5xx_threshold_pct" {
  description = "Target-group 5xx rate (percent) above which the instance refresh auto-rollback alarm fires. Default 1% over 2 evaluation periods of 1 minute."
  type        = number
  default     = 1
}

variable "waf_web_acl_arn" {
  description = "Optional ARN of an existing WAFv2 web ACL to associate with the ALB. Defaults to null (not attached). HailBytes does not bundle a managed ruleset; most enterprises bring their own."
  type        = string
  default     = null
}

variable "rds_copy_tags_to_snapshot" {
  description = "Propagate tags from the RDS instance to automated and on-demand snapshots."
  type        = bool
  default     = true
}

variable "schema_version_endpoint_path" {
  description = "Path on the SAT/ASM API that returns the running schema version. Used by the schema_version_endpoint output that customer CI/CD curls in post-patch verification."
  type        = string
  default     = "/api/instance/schema-version"
}


# ----- RDS production-hardening (opt-in) -----

variable "rds_enhanced_monitoring_interval" {
  description = "RDS enhanced monitoring sample interval in seconds. 0 disables. Default 0; production typically 60. CKV_AWS_118."
  type        = number
  default     = 0
  validation {
    condition     = contains([0, 1, 5, 10, 15, 30, 60], var.rds_enhanced_monitoring_interval)
    error_message = "rds_enhanced_monitoring_interval must be one of: 0, 1, 5, 10, 15, 30, 60."
  }
}

variable "rds_enabled_cloudwatch_log_types" {
  description = "RDS log types to export to CloudWatch. Empty list = none (cost-saving default). Production should set [\"postgresql\", \"upgrade\"]. CKV_AWS_129."
  type        = list(string)
  default     = []
}

variable "rds_iam_authentication_enabled" {
  description = "Enable IAM database authentication on RDS. CKV_AWS_161."
  type        = bool
  default     = false
}

variable "rds_performance_insights_enabled" {
  description = "Enable RDS Performance Insights. CKV_AWS_354."
  type        = bool
  default     = false
}

variable "rds_performance_insights_retention_days" {
  description = "Performance Insights data retention. 7 = free tier (default); 731 = long-term."
  type        = number
  default     = 7
}

variable "tags" {
  description = "Additional tags merged on to every taggable resource."
  type        = map(string)
  default     = {}
}

variable "health_check_path" {
  description = "Override the load-balancer health probe path. Leave null to use the product default: /api/health for SAT, /api/ready for ASM. Both are unauthenticated and return non-200 when the database is unreachable."
  type        = string
  default     = null
}

variable "admin_port" {
  description = "Port the admin UI listens on inside each instance. Leave null to derive it from `product`: 3333 for SAT (the image's config.json `listen_url`), 443 for ASM (its proxy container publishes 443). The ALB listener stays on 443 regardless; this is the target-group port."
  type        = number
  default     = null
}

variable "phish_port" {
  description = "Port the phishing/tracking server listens on inside each instance. SAT only -- it is the landing-page and interaction-tracking surface, which is the product. The ALB fronts it on port 80 and forwards to this port; ignored when `product` is \"asm\", which has no phishing surface. Leave null for the image default of 80."
  type        = number
  default     = null
}

variable "admin_trusted_proxies" {
  description = "Addresses or CIDR ranges of the proxies in front of the SAT admin console. Sent in the boot payload as HAILBYTES_SAT_ADMIN_TRUSTED_PROXIES, so the console takes a client address from X-Forwarded-For only for a request whose TCP peer is in this list. That address is what IP allowlists on API tokens and SCIM are checked against. Ignored when product is \"asm\"; left out of the payload when empty. Admin traffic reaches the console through the Application Load Balancer, which runs in public_subnet_ids and appends the client address to X-Forwarded-For. The console therefore sees the ALB's own addresses as the peer, so list the CIDR ranges of public_subnet_ids. Leave empty if no API token or SCIM client uses an IP allowlist. The value is in the launch template, so setting or changing it creates a new template version and the instance refresh replaces every instance. Requires a SAT image release that reads HAILBYTES_SAT_ADMIN_TRUSTED_PROXIES; older images ignore it."
  type        = list(string)
  default     = []
  validation {
    condition     = alltrue([for p in var.admin_trusted_proxies : can(cidrhost(p, 0)) || can(cidrhost("${p}/${length(regexall(":", p)) > 0 ? 128 : 32}", 0))])
    error_message = "Every admin_trusted_proxies entry must be an IP address or a CIDR range, for example \"10.0.5.4\" or \"10.0.0.0/16\"."
  }
}
