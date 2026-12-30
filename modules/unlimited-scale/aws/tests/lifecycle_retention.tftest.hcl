# Backup lifecycle must never pair a noncurrent transition with a noncurrent
# expiration that is not later than it: S3 rejects that at apply time. Mocked
# providers, applied in-memory so the rendered rules are concrete.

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
  mock_resource "aws_s3_bucket" {
    defaults = { arn = "arn:aws:s3:::hailbytes-mock-bucket" }
  }
}

mock_provider "random" {}

variables {
  product             = "asm"
  vpc_id              = "vpc-00000000000000001"
  public_subnet_ids   = ["subnet-00000000000000001", "subnet-00000000000000002"]
  private_subnet_ids  = ["subnet-00000000000000003", "subnet-00000000000000004", "subnet-00000000000000005"]
  allowed_cidrs       = ["10.0.0.0/8"]
  acm_certificate_arn = "arn:aws:acm:us-east-1:123456789012:certificate/00000000-0000-0000-0000-000000000000"

  create_backup_bucket = true
}

run "default_retention_keeps_both_noncurrent_transitions" {
  command = apply

  assert {
    condition     = length([for r in aws_s3_bucket_lifecycle_configuration.backup[0].rule : r if r.id == "tier-and-expire"][0].noncurrent_version_transition) == 2
    error_message = "At the default 365-day noncurrent expiration both noncurrent transitions must render unchanged."
  }
}

run "noncurrent_30_drops_both_transitions" {
  command = apply

  variables {
    backup_noncurrent_version_expiration_days = 30
  }

  assert {
    condition     = length([for r in aws_s3_bucket_lifecycle_configuration.backup[0].rule : r if r.id == "tier-and-expire"][0].noncurrent_version_transition) == 0
    error_message = "With noncurrent expiration 30 neither noncurrent transition is earlier than it; both must be dropped."
  }
}

run "noncurrent_60_keeps_only_ia_transition" {
  command = apply

  variables {
    backup_noncurrent_version_expiration_days = 60
  }

  assert {
    condition     = toset([for t in [for r in aws_s3_bucket_lifecycle_configuration.backup[0].rule : r if r.id == "tier-and-expire"][0].noncurrent_version_transition : t.noncurrent_days]) == toset([30])
    error_message = "With noncurrent expiration 60 only the 30d IA noncurrent transition is earlier than the expiration."
  }
}
