# Lifecycle rules must never pair a transition with an expiration that is not
# later than it: S3 rejects that at apply time. Plan-only against mocked
# providers. Asserts the rendered rules for the defaults (unchanged) and for
# retention values at or below the transition day counts (transition dropped).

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
  mock_resource "aws_cloudwatch_log_group" {
    defaults = {
      arn = "arn:aws:logs:us-east-1:123456789012:log-group:/aws/vpc-flow-logs/mock:*"
    }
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
  private_subnet_ids  = ["subnet-00000000000000003", "subnet-00000000000000004"]
  allowed_cidrs       = ["10.0.0.0/8"]
  acm_certificate_arn = "arn:aws:acm:us-east-1:123456789012:certificate/00000000-0000-0000-0000-000000000000"

  create_backup_bucket      = true
  enable_alb_access_logging = true
}

run "default_retention_keeps_every_transition" {
  command = apply

  assert {
    condition     = length([for r in aws_s3_bucket_lifecycle_configuration.alb_logs[0].rule : r if r.id == "expire-and-archive"][0].transition) == 1
    error_message = "ALB log rule must keep its 30-day IA transition at the default 365-day retention."
  }

  assert {
    condition     = [for r in aws_s3_bucket_lifecycle_configuration.backup[0].rule : r if r.id == "tier-and-expire"][0].noncurrent_version_expiration[0].noncurrent_days == 365
    error_message = "Backup noncurrent expiration must still render 365 by default."
  }

  assert {
    condition     = length([for r in aws_s3_bucket_lifecycle_configuration.backup[0].rule : r if r.id == "tier-and-expire"][0].noncurrent_version_transition) == 2
    error_message = "At the default 365-day noncurrent expiration both noncurrent transitions (30d IA, 90d Deep Archive) must render."
  }
}

run "alb_retention_30_drops_ia_transition" {
  command = apply

  variables {
    alb_access_log_retention_days = 30
  }

  assert {
    condition     = length([for r in aws_s3_bucket_lifecycle_configuration.alb_logs[0].rule : r if r.id == "expire-and-archive"][0].transition) == 0
    error_message = "With retention 30 the 30-day IA transition is not earlier than the expiration and must be dropped."
  }

  assert {
    condition     = [for r in aws_s3_bucket_lifecycle_configuration.alb_logs[0].rule : r if r.id == "expire-and-archive"][0].expiration[0].days == 30
    error_message = "The expiration itself must still render 30 days."
  }
}

run "alb_retention_31_keeps_ia_transition" {
  command = apply

  variables {
    alb_access_log_retention_days = 31
  }

  assert {
    condition     = length([for r in aws_s3_bucket_lifecycle_configuration.alb_logs[0].rule : r if r.id == "expire-and-archive"][0].transition) == 1
    error_message = "Retention 31 is later than the 30-day transition, so the transition must still render."
  }
}

run "backup_noncurrent_30_drops_both_transitions" {
  command = apply

  variables {
    backup_noncurrent_version_expiration_days = 30
  }

  assert {
    condition     = length([for r in aws_s3_bucket_lifecycle_configuration.backup[0].rule : r if r.id == "tier-and-expire"][0].noncurrent_version_transition) == 0
    error_message = "With noncurrent expiration 30 neither the 30d nor the 90d noncurrent transition is earlier than it; both must be dropped."
  }
}

run "backup_noncurrent_60_keeps_only_ia_transition" {
  command = apply

  variables {
    backup_noncurrent_version_expiration_days = 60
  }

  assert {
    condition     = toset([for t in [for r in aws_s3_bucket_lifecycle_configuration.backup[0].rule : r if r.id == "tier-and-expire"][0].noncurrent_version_transition : t.noncurrent_days]) == toset([30])
    error_message = "With noncurrent expiration 60 only the 30d IA noncurrent transition is earlier than the expiration."
  }
}
