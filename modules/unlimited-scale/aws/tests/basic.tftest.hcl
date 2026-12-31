# Minimal-input apply against a mocked AWS provider. Proves the autoscale tier
# instantiates with only its required variables and that the load-balancer,
# autoscaling-group, database and Redis outputs are all populated.
#
# As in the other AWS tiers, the backup bucket is supplied by name and
# create_backup_bucket is left false: the create=true branch derives a `count`
# from the bucket id, which the mock provider cannot make known at plan time.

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

run "minimal_inputs_apply" {
  command = apply

  assert {
    condition     = output.alb_dns_name != ""
    error_message = "alb_dns_name output must be non-empty"
  }

  assert {
    condition     = output.autoscaling_group_name != ""
    error_message = "autoscaling_group_name output must be non-empty"
  }

  assert {
    condition     = output.launch_template_id != ""
    error_message = "launch_template_id output must be non-empty"
  }

  assert {
    condition     = output.db_endpoint != ""
    error_message = "db_endpoint output must be non-empty"
  }

  assert {
    condition     = output.db_secret_arn != ""
    error_message = "db_secret_arn output must be non-empty"
  }

  assert {
    condition     = output.ami_id != ""
    error_message = "ami_id output must be non-empty (marketplace AMI lookup must resolve)"
  }

  assert {
    condition     = output.redis_endpoint != ""
    error_message = "redis_endpoint output must be non-empty when managed Redis is enabled (the default)"
  }
}

# ASM nodes sharing one database need the same encryption and signing keys, so
# the module mints one cluster key and hands every node its location
# (hailbytes-asm#1734). SAT must see none of it: its payload staying
# byte-identical is what keeps existing SAT deployments diff-free.
run "asm_gets_a_cluster_key" {
  command = apply

  assert {
    condition     = length(aws_secretsmanager_secret.asm_cluster_key) == 1
    error_message = "an ASM deployment must create the cluster-key secret"
  }

  assert {
    condition     = contains(keys(jsondecode(base64decode(aws_launch_template.main.user_data)).hailbytes), "asm_cluster_key_secret_arn")
    error_message = "the ASM payload must carry asm_cluster_key_secret_arn"
  }

  assert {
    condition     = contains(keys(jsondecode(base64decode(aws_launch_template.main.user_data)).hailbytes), "admin_password_secret_arn")
    error_message = "the ASM payload must carry admin_password_secret_arn"
  }

  assert {
    condition     = length(aws_secretsmanager_secret.session_keys) == 0
    error_message = "session keys are SAT only; ASM derives its keys from the cluster key"
  }
}

run "sat_payload_carries_the_shared_secrets" {
  command = apply

  variables {
    product = "sat"
  }

  assert {
    condition     = length(aws_secretsmanager_secret.asm_cluster_key) == 0
    error_message = "a SAT deployment must not create the ASM cluster-key secret"
  }

  assert {
    condition     = !contains(keys(jsondecode(base64decode(aws_launch_template.main.user_data)).hailbytes), "asm_cluster_key_secret_arn")
    error_message = "asm_cluster_key_secret_arn is ASM-only"
  }

  assert {
    condition     = contains(keys(jsondecode(base64decode(aws_launch_template.main.user_data)).hailbytes), "admin_password_secret_arn")
    error_message = "the SAT payload must carry admin_password_secret_arn, or each instance seeds its own password"
  }

  assert {
    condition     = contains(keys(jsondecode(base64decode(aws_launch_template.main.user_data)).hailbytes), "session_keys_secret_arn")
    error_message = "the SAT payload must carry session_keys_secret_arn, or instances cannot read each other's sessions and stored credentials"
  }
}

# Runs after the applies above, which created the group at the default count.
# The autoscaler owns the running count once the group exists. A later apply that
# writes the starting count back scales a busy fleet in. The mock cannot scale
# out by itself, so this changes the starting count instead: the same write.
run "a_later_apply_leaves_the_running_count_alone" {
  command = apply

  variables {
    asg_desired_capacity = 4
  }

  assert {
    condition     = aws_autoscaling_group.main.desired_capacity == 2
    error_message = "a second apply reset the running instance count"
  }
}

# Lifting deletion protection is the documented first step of a teardown. It used
# to switch the final snapshot off as well, so following the instructions deleted
# the only copy of the data.
run "lifting_deletion_protection_keeps_the_final_snapshot" {
  command = apply

  variables {
    db_deletion_protection = false
  }

  assert {
    condition     = !aws_db_instance.primary.skip_final_snapshot
    error_message = "a destroy must leave a final snapshot unless db_skip_final_snapshot is set"
  }

  assert {
    condition     = can(regex("^[a-z][a-z0-9-]*-final-.+$", aws_db_instance.primary.final_snapshot_identifier))
    error_message = "final_snapshot_identifier must be set and stable: without it RDS refuses the destroy"
  }
}
