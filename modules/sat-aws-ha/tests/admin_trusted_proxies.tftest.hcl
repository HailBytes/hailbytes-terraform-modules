# The wrapper's admin_trusted_proxies rejects an entry that is not an IP address
# or CIDR range, at plan time. Pass-through to the tier's boot payload is not
# asserted here: a root test cannot address a child module's resources, and the
# tier tests cover the payload.

mock_provider "aws" {
  # Several resources validate that referenced values are well-formed ARNs. The
  # mock provider fills computed strings with short random tokens, so give the
  # types whose ARNs flow into validated arguments a valid-looking ARN.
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
}

mock_provider "random" {}

variables {
  vpc_id              = "vpc-00000000000000001"
  public_subnet_ids   = ["subnet-00000000000000001", "subnet-00000000000000002"]
  private_subnet_ids  = ["subnet-00000000000000003", "subnet-00000000000000004"]
  allowed_cidrs       = ["10.0.0.0/8"]
  acm_certificate_arn = "arn:aws:acm:us-east-1:123456789012:certificate/00000000-0000-0000-0000-000000000000"

  create_backup_bucket = false
  backup_bucket_name   = "hailbytes-test-backups"
}

run "rejects_entry_that_is_not_ip_or_cidr" {
  command = plan

  variables {
    admin_trusted_proxies = ["10.0.1.0/24", "not-an-address"]
  }

  expect_failures = [var.admin_trusted_proxies]
}
