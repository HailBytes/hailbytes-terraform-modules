# The autoscale tier takes the same ALB access-log inputs as the HA tier, with
# its own historical defaults: logging on, 90 days.

mock_provider "aws" {
  # Several resources validate that referenced values are well-formed ARNs; the
  # mock provider fills computed strings with short random tokens.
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
}

mock_provider "random" {}

variables {
  product             = "asm"
  vpc_id              = "vpc-00000000000000001"
  public_subnet_ids   = ["subnet-00000000000000001", "subnet-00000000000000002"]
  private_subnet_ids  = ["subnet-00000000000000003", "subnet-00000000000000004", "subnet-00000000000000005"]
  allowed_cidrs       = ["10.0.0.0/8"]
  acm_certificate_arn = "arn:aws:acm:us-east-1:123456789012:certificate/00000000-0000-0000-0000-000000000000"

  create_backup_bucket = false
  backup_bucket_name   = "hailbytes-test-backups"
}

run "logging_is_on_with_ninety_days_by_default" {
  command = plan

  assert {
    condition     = length(aws_s3_bucket.alb_logs) == 1 && length(aws_lb.main.access_logs) == 1
    error_message = "ALB access logging must stay on by default, or an upgrade destroys the log bucket of every existing deployment."
  }

  assert {
    condition     = one([for r in aws_s3_bucket_lifecycle_configuration.alb_logs[0].rule : r.expiration[0].days if r.id == "expire"]) == 90
    error_message = "The default ALB log retention changed."
  }
}

run "the_ha_tier_retention_name_wins" {
  command = plan

  variables {
    access_log_retention_days     = 30
    alb_access_log_retention_days = 400
  }

  assert {
    condition     = one([for r in aws_s3_bucket_lifecycle_configuration.alb_logs[0].rule : r.expiration[0].days if r.id == "expire"]) == 400
    error_message = "alb_access_log_retention_days was not applied."
  }
}

run "logging_can_be_turned_off" {
  command = plan

  variables {
    enable_alb_access_logging = false
  }

  assert {
    condition     = length(aws_s3_bucket.alb_logs) == 0 && length(aws_lb.main.access_logs) == 0
    error_message = "enable_alb_access_logging = false still creates the bucket or enables logging."
  }
}
