# When set, admin_trusted_proxies reaches the SAT launch template boot payload as one
# comma-joined string, which bootstrap writes as HAILBYTES_SAT_ADMIN_TRUSTED_PROXIES.
# An invalid entry is refused at plan time. Its own file and state, for the
# same reason as admin_trusted_proxies_unset.tftest.hcl.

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

run "sat_set_key_present_joined" {
  command = apply

  variables {
    product               = "sat"
    admin_trusted_proxies = ["10.0.1.0/24", "10.0.2.5"]
  }

  assert {
    condition     = jsondecode(base64decode(aws_launch_template.main.user_data)).hailbytes.admin_trusted_proxies == "10.0.1.0/24,10.0.2.5"
    error_message = "admin_trusted_proxies must be carried as the comma-joined list."
  }
}

run "rejects_entry_that_is_not_ip_or_cidr" {
  command = plan

  variables {
    admin_trusted_proxies = ["10.0.1.0/24", "not-an-address"]
  }

  expect_failures = [var.admin_trusted_proxies]
}

run "rejects_octet_out_of_range" {
  command = plan

  variables {
    admin_trusted_proxies = ["10.0.0.256"]
  }

  expect_failures = [var.admin_trusted_proxies]
}
