# Issue #68: the admin_console_not_internet_open check (the 0.0.0.0/0 warning).
# Plan-only against mocked providers, so no credentials are needed. Runs
# 0.0.0.0/0 and a private CIDR, and asserts that 0.0.0.0/0 still produces its
# ingress rule (no lockout) while only the wide-open run trips the check.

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

# Issue #68. 0.0.0.0/0 in allowed_cidrs must (a) still be applied, so an
# existing wide-open deployment is not locked out on its next apply, and (b)
# raise the admin_console_not_internet_open warning. Only the 0.0.0.0/0 run
# expects that check to fail; the narrow run fails if the warning fires.

run "wide_open_is_applied_and_warns" {
  command = plan

  variables {
    allowed_cidrs = ["0.0.0.0/0"]
  }

  expect_failures = [
    check.admin_console_not_internet_open,
  ]

  assert {
    condition     = aws_vpc_security_group_ingress_rule.alb_https["0.0.0.0/0"].cidr_ipv4 == "0.0.0.0/0"
    error_message = "0.0.0.0/0 must still produce an ingress rule: the check warns, it must not drop the entry."
  }
}

run "narrow_cidr_does_not_warn" {
  command = plan

  variables {
    allowed_cidrs = ["10.0.0.0/8"]
  }

  assert {
    condition     = aws_vpc_security_group_ingress_rule.alb_https["10.0.0.0/8"].cidr_ipv4 == "10.0.0.0/8"
    error_message = "A private CIDR must produce its ingress rule."
  }
}
