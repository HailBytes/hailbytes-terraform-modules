mock_provider "aws" {
  mock_resource "aws_iam_role" {
    defaults = { arn = "arn:aws:iam::123456789012:role/mock-role" }
  }
  mock_resource "aws_cloudwatch_log_group" {
    defaults = { arn = "arn:aws:logs:us-east-1:123456789012:log-group:/aws/vpc-flow-logs/mock:*" }
  }
  mock_resource "aws_kms_key" {
    defaults = { arn = "arn:aws:kms:us-east-1:123456789012:key/00000000-0000-0000-0000-000000000000" }
  }
}

variables {
  product              = "sat"
  vpc_id               = "vpc-00000000000000001"
  subnet_id            = "subnet-00000000000000001"
  allowed_cidrs        = ["10.0.0.0/8"]
  create_backup_bucket = false
  backup_bucket_name   = "hailbytes-test-backups"
}

# F1: the instance role must be allowed to snapshot the data volume, which the
# pre-patch SSM document does with `aws ec2 create-snapshot`.
run "instance_role_can_snapshot_data_volume" {
  command = apply
  assert {
    condition     = strcontains(aws_iam_role_policy.snapshot.policy, "ec2:CreateSnapshot")
    error_message = "instance role has no ec2:CreateSnapshot; pre-patch snapshot step is AccessDenied"
  }
}

# F2: a customer-managed key used by CloudWatch Logs must let the logs service use it.
run "flow_log_kms_key_policy_allows_logs_service" {
  command = apply
  variables {
    enable_customer_managed_key = true
    enable_flow_logs            = true
  }
  assert {
    condition     = strcontains(aws_kms_key.ebs[0].policy, "GenerateDataKey") && strcontains(aws_kms_key.ebs[0].policy, "\"Service\":\"logs.")
    error_message = "KMS key used by the flow-log log group has no logs service grant in its key policy"
  }
}

# F3: the pre-patch SSM document must not report success when the backup script is missing.
run "pre_patch_doc_does_not_silently_skip_backup" {
  command = apply
  assert {
    condition     = !strcontains(aws_ssm_document.pre_patch_backup.content, "skipping local bundle")
    error_message = "pre-patch document exits 0 with no backup bundle when the on-AMI script is absent"
  }
}
