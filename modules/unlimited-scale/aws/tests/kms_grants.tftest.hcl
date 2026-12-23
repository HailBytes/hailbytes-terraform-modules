# Customer-managed KMS grants (unlimited-scale; the CMK is ON by default here).
# Key policy: root admin, CloudWatch Logs, CloudWatch alarms, and the Auto Scaling
# service-linked role that launches the encrypted launch template. Plus the VM
# role's secret reads, backup upload and flow-log role.

mock_provider "aws" {
  mock_data "aws_caller_identity" {
    defaults = { account_id = "123456789012" }
  }
  mock_data "aws_region" {
    defaults = { name = "us-east-1", id = "us-east-1" }
  }

  mock_resource "aws_launch_template" {
    defaults = { id = "lt-00000000000000000" }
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
  private_subnet_ids  = ["subnet-00000000000000003", "subnet-00000000000000004", "subnet-00000000000000005"]
  allowed_cidrs       = ["10.0.0.0/8"]
  acm_certificate_arn = "arn:aws:acm:us-east-1:123456789012:certificate/00000000-0000-0000-0000-000000000000"

  create_backup_bucket = false
  backup_bucket_name   = "existing-backup-bucket"
}

run "cmk_policy_and_grants_default_on" {
  command = apply

  # The Auto Scaling role exists in this run, so the grant to it is expected.
  override_data {
    target = data.aws_iam_roles.autoscaling_slr[0]
    values = {
      arns  = ["arn:aws:iam::123456789012:role/aws-service-role/autoscaling.amazonaws.com/AWSServiceRoleForAutoScaling"]
      names = ["AWSServiceRoleForAutoScaling"]
    }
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
    target = aws_secretsmanager_secret.asm_cluster_key[0]
    values = { arn = "arn:aws:secretsmanager:us-east-1:123456789012:secret:ck-AbCdEf" }
  }
  override_resource {
    target = aws_secretsmanager_secret.admin_initial_password[0]
    values = { arn = "arn:aws:secretsmanager:us-east-1:123456789012:secret:pw-AbCdEf" }
  }

  assert {
    condition     = contains([for s in jsondecode(aws_kms_key.main[0].policy).Statement : s.Sid], "EnableRootAccountAdministration")
    error_message = "The CMK policy must keep the root-account administration statement."
  }

  assert {
    condition     = length(regexall("AWSServiceRoleForAutoScaling", aws_kms_key.main[0].policy)) > 0 && length(regexall("kms:GrantIsForAWSResource", aws_kms_key.main[0].policy)) > 0
    error_message = "The encrypted launch template needs the Auto Scaling service-linked role in the key policy (use, and CreateGrant for AWS resources)."
  }

  assert {
    condition     = length(regexall("cloudwatch\\.amazonaws\\.com", aws_kms_key.main[0].policy)) > 0 && length(regexall("logs\\.us-east-1\\.amazonaws\\.com", aws_kms_key.main[0].policy)) > 0
    error_message = "CloudWatch alarms and CloudWatch Logs need key-policy statements."
  }

  assert {
    condition     = length(regexall("kms:Decrypt", aws_iam_role_policy.secrets.policy)) > 0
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

# A fresh account has no Auto Scaling service-linked role yet. The key policy
# must still be valid (KMS requires named principals to exist), so the grant is
# left out and the rest of the policy is unchanged.
run "asg_role_absent_key_policy_still_valid" {
  command = apply

  override_data {
    target = data.aws_iam_roles.autoscaling_slr[0]
    values = {
      arns  = []
      names = []
    }
  }

  override_resource {
    target = aws_cloudwatch_log_group.flow_logs[0]
    values = { arn = "arn:aws:logs:us-east-1:123456789012:log-group:/aws/vpc-flow-logs/mock:*" }
  }

  assert {
    condition     = contains([for s in jsondecode(aws_kms_key.main[0].policy).Statement : s.Sid], "EnableRootAccountAdministration")
    error_message = "The root-account statement must stay when the Auto Scaling role is absent."
  }

  assert {
    condition     = length(regexall("AWSServiceRoleForAutoScaling", aws_kms_key.main[0].policy)) == 0
    error_message = "No principal that does not exist may appear in the key policy."
  }
}

# Once the role exists, its ARN (exact, not a wildcard) gets both statements.
run "asg_role_present_principal_is_exact_arn" {
  command = apply

  override_data {
    target = data.aws_iam_roles.autoscaling_slr[0]
    values = {
      arns  = ["arn:aws:iam::123456789012:role/aws-service-role/autoscaling.amazonaws.com/AWSServiceRoleForAutoScaling"]
      names = ["AWSServiceRoleForAutoScaling"]
    }
  }

  override_resource {
    target = aws_cloudwatch_log_group.flow_logs[0]
    values = { arn = "arn:aws:logs:us-east-1:123456789012:log-group:/aws/vpc-flow-logs/mock:*" }
  }

  assert {
    condition     = jsondecode(aws_kms_key.main[0].policy).Statement[3].Principal.AWS == "arn:aws:iam::123456789012:role/aws-service-role/autoscaling.amazonaws.com/AWSServiceRoleForAutoScaling"
    error_message = "The Auto Scaling grant must name the exact role ARN."
  }

  assert {
    condition     = jsondecode(aws_kms_key.main[0].policy).Statement[4].Condition.Bool["kms:GrantIsForAWSResource"] == true
    error_message = "CreateGrant must be limited to AWS resources (kms:GrantIsForAWSResource)."
  }
}
