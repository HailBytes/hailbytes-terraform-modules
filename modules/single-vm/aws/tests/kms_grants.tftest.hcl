# Customer-managed KMS grants (single-vm). The key policy must keep root
# administration and name the CloudWatch Logs principal; the backup uploader and
# the flow-log role must get the kms actions S3 and CloudWatch Logs need.
# Mocked apply; computed ARNs are overridden to known values (CI runs Terraform 1.9).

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
  product              = "asm"
  vpc_id               = "vpc-00000000000000001"
  subnet_id            = "subnet-00000000000000001"
  allowed_cidrs        = ["10.0.0.0/8"]
  create_backup_bucket = false
  backup_bucket_name   = "existing-backup-bucket"
}

run "cmk_key_policy_keeps_root_and_grants_logs" {
  command = apply

  variables {
    enable_customer_managed_key = true
  }

  override_resource {
    target = aws_kms_key.ebs[0]
    values = {
      arn    = "arn:aws:kms:us-east-1:123456789012:key/00000000-0000-0000-0000-000000000000"
      key_id = "00000000-0000-0000-0000-000000000000"
    }
  }

  override_resource {
    target = aws_cloudwatch_log_group.flow_logs[0]
    values = { arn = "arn:aws:logs:us-east-1:123456789012:log-group:/aws/vpc-flow-logs/mock:*" }
  }

  assert {
    condition     = contains([for s in jsondecode(aws_kms_key.ebs[0].policy).Statement : s.Sid], "EnableRootAccountAdministration")
    error_message = "The CMK policy must keep the root-account administration statement."
  }

  assert {
    condition     = jsondecode(aws_kms_key.ebs[0].policy).Statement[0].Principal.AWS == "arn:aws:iam::123456789012:root"
    error_message = "The first CMK policy statement must name the account root as principal."
  }

  assert {
    condition     = length(regexall("logs\\.us-east-1\\.amazonaws\\.com", aws_kms_key.ebs[0].policy)) > 0
    error_message = "CloudWatch Logs (logs.<region>.amazonaws.com) needs a key-policy statement for the flow-log group."
  }
}

run "cmk_disabled_adds_no_kms_grants" {
  command = apply

  override_resource {
    target = aws_cloudwatch_log_group.flow_logs[0]
    values = { arn = "arn:aws:logs:us-east-1:123456789012:log-group:/aws/vpc-flow-logs/mock:*" }
  }

  assert {
    condition     = length(aws_kms_key.ebs) == 0
    error_message = "No CMK (and so no CMK policy) may exist when enable_customer_managed_key is false."
  }

  assert {
    condition     = length(regexall("kms:", aws_iam_role_policy.backup_put[0].policy)) == 0 && length(regexall("kms:", aws_iam_role_policy.flow_logs[0].policy)) == 0
    error_message = "backup_put and flow_logs must not mention kms actions when the CMK is off."
  }
}

run "cmk_enabled_grants_flow_log_role_kms_for_logs" {
  command = apply

  variables {
    enable_customer_managed_key = true
  }

  override_resource {
    target = aws_kms_key.ebs[0]
    values = {
      arn    = "arn:aws:kms:us-east-1:123456789012:key/00000000-0000-0000-0000-000000000000"
      key_id = "00000000-0000-0000-0000-000000000000"
    }
  }

  override_resource {
    target = aws_cloudwatch_log_group.flow_logs[0]
    values = { arn = "arn:aws:logs:us-east-1:123456789012:log-group:/aws/vpc-flow-logs/mock:*" }
  }

  assert {
    condition     = length(regexall("kms:GenerateDataKey", aws_iam_role_policy.flow_logs[0].policy)) > 0
    error_message = "The flow-log role writes to a CMK-encrypted log group and needs kms:GenerateDataKey* (ViaService logs)."
  }
}

run "cmk_enabled_grants_backup_upload_kms" {
  command = apply

  variables {
    enable_customer_managed_key = true
  }

  override_resource {
    target = aws_kms_key.ebs[0]
    values = {
      arn    = "arn:aws:kms:us-east-1:123456789012:key/00000000-0000-0000-0000-000000000000"
      key_id = "00000000-0000-0000-0000-000000000000"
    }
  }

  assert {
    condition     = length(regexall("kms:GenerateDataKey", aws_iam_role_policy.backup_put[0].policy)) > 0
    error_message = "S3 PutObject to an SSE-KMS bucket needs kms:GenerateDataKey* on the CMK."
  }
}
