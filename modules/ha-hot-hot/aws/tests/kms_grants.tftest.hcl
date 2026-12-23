# Customer-managed KMS grants (ha-hot-hot): key policy (root admin, CloudWatch
# Logs, CloudWatch alarms -> alerts topic), the VM role's secret reads, the
# backup upload, the flow-log role, and the ALB access-log bucket (ELB supports
# only SSE-S3). Plan-only; computed ARNs are overridden to known values.

mock_provider "aws" {
  mock_data "aws_caller_identity" {
    defaults = { account_id = "123456789012" }
  }
  mock_data "aws_region" {
    defaults = { name = "us-east-1", id = "us-east-1" }
  }

  mock_resource "aws_iam_role" {
    defaults = { arn = "arn:aws:iam::123456789012:role/mock-role" }
  }
  mock_resource "aws_sns_topic" {
    defaults = { arn = "arn:aws:sns:us-east-1:123456789012:mock-topic" }
  }
  mock_resource "aws_lb" {
    defaults = { arn = "arn:aws:elasticloadbalancing:us-east-1:123456789012:loadbalancer/app/mock/0000000000000000" }
  }
  mock_resource "aws_lb_target_group" {
    defaults = { arn = "arn:aws:elasticloadbalancing:us-east-1:123456789012:targetgroup/mock/0000000000000000" }
  }
}

variables {
  product             = "asm"
  vpc_id              = "vpc-00000000000000001"
  public_subnet_ids   = ["subnet-00000000000000001", "subnet-00000000000000002"]
  private_subnet_ids  = ["subnet-00000000000000003", "subnet-00000000000000004"]
  allowed_cidrs       = ["10.0.0.0/8"]
  acm_certificate_arn = "arn:aws:acm:us-east-1:123456789012:certificate/00000000-0000-0000-0000-000000000000"

  create_backup_bucket = false
  backup_bucket_name   = "existing-backup-bucket"
}

run "cmk_policy_and_grants" {
  command = apply

  # Only what the assertions read. Terraform 1.9 cannot apply the VMs here: the
  # key ARN is unknown inside their ebs_block_device set until apply.
  plan_options {
    target = [
      aws_iam_role_policy.backup_put,
      aws_iam_role_policy.flow_logs,
      aws_iam_role_policy.secrets,
      aws_kms_key.main,
    ]
  }

  variables {
    enable_customer_managed_key = true
  }

  override_resource {
    target = aws_kms_key.main[0]
    values = {
      arn    = "arn:aws:kms:us-east-1:123456789012:key/00000000-0000-0000-0000-000000000000"
      key_id = "00000000-0000-0000-0000-000000000000"
    }
  }
  override_resource {
    target = aws_cloudwatch_log_group.flow_logs[0]
    values = { arn = "arn:aws:logs:us-east-1:123456789012:log-group:/aws/vpc-flow-logs/mock:*" }
  }
  override_resource {
    target = aws_secretsmanager_secret.db
    values = { arn = "arn:aws:secretsmanager:us-east-1:123456789012:secret:db-AbCdEf" }
  }
  override_resource {
    target = aws_secretsmanager_secret.session_keys
    values = { arn = "arn:aws:secretsmanager:us-east-1:123456789012:secret:sk-AbCdEf" }
  }
  override_resource {
    target = aws_secretsmanager_secret.admin_initial_password
    values = { arn = "arn:aws:secretsmanager:us-east-1:123456789012:secret:pw-AbCdEf" }
  }
  override_resource {
    target = aws_secretsmanager_secret.asm_cluster_key[0]
    values = { arn = "arn:aws:secretsmanager:us-east-1:123456789012:secret:ck-AbCdEf" }
  }

  assert {
    condition     = contains([for s in jsondecode(aws_kms_key.main[0].policy).Statement : s.Sid], "EnableRootAccountAdministration")
    error_message = "The CMK policy must keep the root-account administration statement."
  }

  assert {
    condition     = length(regexall("cloudwatch\\.amazonaws\\.com", aws_kms_key.main[0].policy)) > 0
    error_message = "CloudWatch alarms publish to the encrypted alerts topic; cloudwatch.amazonaws.com needs a key-policy statement."
  }

  assert {
    condition     = length(regexall("logs\\.us-east-1\\.amazonaws\\.com", aws_kms_key.main[0].policy)) > 0
    error_message = "CloudWatch Logs (logs.<region>.amazonaws.com) needs a key-policy statement for the flow-log group."
  }

  assert {
    condition     = length(regexall("kms:Decrypt", aws_iam_role_policy.secrets.policy)) > 0 && length(regexall("secretsmanager\\.us-east-1\\.amazonaws\\.com", aws_iam_role_policy.secrets.policy)) > 0
    error_message = "The VM role reads CMK-encrypted secrets at boot; it needs kms:Decrypt (ViaService secretsmanager)."
  }

  assert {
    condition     = length(regexall("kms:GenerateDataKey", aws_iam_role_policy.backup_put[0].policy)) > 0
    error_message = "S3 PutObject to an SSE-KMS backup bucket needs kms:GenerateDataKey* on the CMK."
  }

  assert {
    condition     = length(regexall("kms:GenerateDataKey", aws_iam_role_policy.flow_logs[0].policy)) > 0
    error_message = "The flow-log role writes to a CMK-encrypted log group and needs kms:GenerateDataKey* (ViaService logs)."
  }
}

run "cmk_off_adds_no_grants" {
  command = apply

  override_resource {
    target = aws_secretsmanager_secret.db
    values = { arn = "arn:aws:secretsmanager:us-east-1:123456789012:secret:db-AbCdEf" }
  }
  override_resource {
    target = aws_secretsmanager_secret.session_keys
    values = { arn = "arn:aws:secretsmanager:us-east-1:123456789012:secret:sk-AbCdEf" }
  }
  override_resource {
    target = aws_secretsmanager_secret.admin_initial_password
    values = { arn = "arn:aws:secretsmanager:us-east-1:123456789012:secret:pw-AbCdEf" }
  }
  override_resource {
    target = aws_secretsmanager_secret.asm_cluster_key[0]
    values = { arn = "arn:aws:secretsmanager:us-east-1:123456789012:secret:ck-AbCdEf" }
  }

  assert {
    condition     = length(aws_kms_key.main) == 0 && length(regexall("kms:", aws_iam_role_policy.secrets.policy)) == 0
    error_message = "With the CMK off there must be no CMK and no kms actions in the secrets policy."
  }
}

run "alb_access_logs_bucket_is_sse_s3_even_with_cmk" {
  command = apply

  variables {
    enable_customer_managed_key = true
    enable_alb_access_logging   = true
  }

  override_resource {
    target = aws_kms_key.main[0]
    values = {
      arn    = "arn:aws:kms:us-east-1:123456789012:key/00000000-0000-0000-0000-000000000000"
      key_id = "00000000-0000-0000-0000-000000000000"
    }
  }

  assert {
    condition     = length(aws_s3_bucket_server_side_encryption_configuration.alb_logs[0].rule) == 1 && alltrue([for r in aws_s3_bucket_server_side_encryption_configuration.alb_logs[0].rule : r.apply_server_side_encryption_by_default[0].sse_algorithm == "AES256"])
    error_message = "ELB access logs only work with SSE-S3; the ALB log bucket must not use aws:kms."
  }
}
