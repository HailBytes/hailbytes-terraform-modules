# Reviewer tests for as-aws findings. Plan-only; mocked provider.

mock_provider "aws" {
  mock_resource "aws_iam_role" {
    defaults = { arn = "arn:aws:iam::123456789012:role/mock-role" }
  }
  mock_resource "aws_lb" {
    defaults = { arn = "arn:aws:elasticloadbalancing:us-east-1:123456789012:loadbalancer/app/mock/0000000000000000" }
  }
  mock_resource "aws_lb_target_group" {
    defaults = { arn = "arn:aws:elasticloadbalancing:us-east-1:123456789012:targetgroup/mock/0000000000000000" }
  }
  mock_resource "aws_sns_topic" {
    defaults = { arn = "arn:aws:sns:us-east-1:123456789012:mock-topic" }
  }
  mock_resource "aws_kms_key" {
    defaults = { arn = "arn:aws:kms:us-east-1:123456789012:key/00000000-0000-0000-0000-000000000000" }
  }
  mock_resource "aws_cloudwatch_log_group" {
    defaults = { arn = "arn:aws:logs:us-east-1:123456789012:log-group:mock:*" }
  }
  mock_resource "aws_launch_template" {
    defaults = { id = "lt-00000000000000000" }
  }
  mock_resource "aws_secretsmanager_secret" {
    defaults = { arn = "arn:aws:secretsmanager:us-east-1:123456789012:secret:mock-AbCdEf" }
  }
}

mock_provider "random" {}

variables {
  product             = "sat"
  vpc_id              = "vpc-00000000000000001"
  public_subnet_ids   = ["subnet-00000000000000001", "subnet-00000000000000002"]
  private_subnet_ids  = ["subnet-00000000000000003", "subnet-00000000000000004", "subnet-00000000000000005"]
  allowed_cidrs       = ["10.0.0.0/8"]
  acm_certificate_arn = "arn:aws:acm:us-east-1:123456789012:certificate/00000000-0000-0000-0000-000000000000"
}

# F1: with the default customer-managed key, the instance role must be able to
# use that key to read the DB secret it is encrypted with.
run "instance_role_can_use_cmk_for_secrets" {
  command = apply

  assert {
    condition     = length(regexall("kms:Decrypt", aws_iam_role_policy.secrets.policy)) > 0
    error_message = "Instance role secrets policy grants no kms:Decrypt, so GetSecretValue on the CMK-encrypted DB secret is AccessDenied."
  }
}

# F1b: the backup bucket is SSE-KMS with the same key, so PutObject needs the key too.
run "instance_role_can_use_cmk_for_backup_put" {
  command = apply

  variables {
    create_backup_bucket = true
  }

  assert {
    condition     = length(regexall("kms:GenerateDataKey", aws_iam_role_policy.backup_put[0].policy)) > 0
    error_message = "Instance role backup policy grants no kms:GenerateDataKey, so PutObject into the SSE-KMS backup bucket is AccessDenied."
  }
}

# F2: CloudWatch Logs can only attach the CMK to the flow-log group if the key
# policy names the logs service principal.
run "cmk_policy_lets_cloudwatch_logs_use_key" {
  command = apply

  assert {
    condition     = length(regexall("logs\\.[a-z0-9-]+\\.amazonaws\\.com", try(aws_kms_key.main[0].policy, ""))) > 0
    error_message = "KMS key policy has no statement for the CloudWatch Logs service principal, so the encrypted flow-log group cannot be created."
  }
}

# F3: the pre-patch Run Command runs `aws rds create-db-snapshot` with the
# instance profile, so the instance role needs rds:CreateDBSnapshot.
run "instance_role_can_snapshot_rds" {
  command = apply

  assert {
    condition     = length(regexall("rds:CreateDBSnapshot", aws_iam_role_policy.rds_snapshot.policy)) > 0
    error_message = "Instance role has no rds:CreateDBSnapshot, so the last step of the pre-patch backup document fails with AccessDenied."
  }
}
