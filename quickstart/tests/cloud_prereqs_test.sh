#!/usr/bin/env bash
#
# Unit + mocked-CLI tests for the cloud-account-prerequisites logic:
#   - quickstart/deploy.sh's azure_providers_for_tier / aws_service_linked_roles_for_tier
#     / check_cloud_prerequisites (sourced as a library, like deploy_test.sh does)
#   - quickstart/preflight-aws.sh, run as a real subprocess against mocked
#     `az` / `aws` so its actual output and exit codes are exercised, not
#     just its source text
#   - the standalone preflight-azure.sh / preflight-aws.sh provider and
#     service-linked-role lists staying byte-for-byte in sync with
#     deploy.sh's copies. This is the class of bug that let
#     docs/DEPLOY_FROM_GALLERY.md drift out of date with the real provider
#     list (hailbytes-sat#912 added Microsoft.Cache; that doc did not, until
#     it was caught by inspection rather than by a test) -- these assertions
#     are how that stops being a manual-inspection problem.
#
# Neither Azure nor AWS credentials are used or required: `az` and `aws` are
# shell functions defined below and exported (`export -f`), so any
# subprocess this script starts -- including preflight-aws.sh run as
# `bash preflight-aws.sh ...` -- calls the mock instead of a real CLI.
#
# Run: bash quickstart/tests/cloud_prereqs_test.sh

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "${HERE}/../.." && pwd)"

pass=0; fail=0
check() {  # check <description> <actual> <expected>
  if [ "$2" = "$3" ]; then
    printf '  ok   %s\n' "$1"; pass=$((pass+1))
  else
    printf '  FAIL %s\n       expected %q\n       got      %q\n' "$1" "$3" "$2"; fail=$((fail+1))
  fi
}
# run <description> <expected_exit> <scenario> <fn-or-cmd...>
# Runs the given command in a subshell (so a `die`/`exit` inside it cannot
# kill this test runner, even though deploy.sh's `set -e` is inherited once
# sourced) with MOCK_SCENARIO exported for the mock az/aws to read.
run() {
  local desc="$1" expected="$2" scenario="$3" rc=0
  shift 3
  ( export MOCK_SCENARIO="$scenario"; "$@" ) >/tmp/cpt_out.$$ 2>&1 || rc=$?
  if [ "$rc" -eq "$expected" ]; then
    printf '  ok   %s (exit %s)\n' "$desc" "$rc"; pass=$((pass+1))
  else
    printf '  FAIL %s: expected exit %s, got %s\n' "$desc" "$expected" "$rc"
    sed 's/^/       /' /tmp/cpt_out.$$
    fail=$((fail+1))
  fi
  rm -f /tmp/cpt_out.$$
}

# ---------------------------------------------------------------------------
# Mock az / aws. Behavior selected by MOCK_SCENARIO:
#   happy       - everything already registered/exists
#   partial     - one thing missing, rest already present
#   all_missing - everything missing, all creations/registrations succeed
#   fail_create - one creation/registration genuinely fails (AccessDenied)
# Exported so preflight-aws.sh, run as a separate `bash` subprocess below,
# calls these instead of a real CLI.
# ---------------------------------------------------------------------------
az() {
  local scenario="${MOCK_SCENARIO:-happy}"
  local want_q=0
  case "$1 $2" in
    "provider show")
      local ns=""
      shift 2
      while [ $# -gt 0 ]; do [ "$1" = "--namespace" ] && ns="$2"; shift; done
      case "$scenario" in
        partial) [ "$ns" = "Microsoft.Cache" ] && echo "NotRegistered" || echo "Registered" ;;
        all_missing|fail_create) echo "NotRegistered" ;;
        *) echo "Registered" ;;
      esac
      ;;
    "provider register")
      local ns=""
      shift 2
      while [ $# -gt 0 ]; do [ "$1" = "--namespace" ] && ns="$2"; shift; done
      if [ "$scenario" = fail_create ] && [ "$ns" = "Microsoft.Cache" ]; then
        echo "AuthorizationFailed" >&2; return 1
      fi
      return 0
      ;;
    "account show")
      echo '{"name":"Mock Subscription","id":"00000000-0000-0000-0000-000000000000"}'
      ;;
    # The regional checks. `no_image` and `no_quota` model the two ways a
    # deployment call goes wrong AFTER everything subscription-scoped is green:
    # the offer is not enabled for the region, and the region has no room.
    "vm image")
      case "$2 $3" in
        "image terms")
          case "$4" in
            show)   [ "$scenario" = "terms_missing" ] && echo "false" || echo "true" ;;
            accept) return 0 ;;
          esac
          ;;
        "image list")
          [ "$scenario" = "no_image" ] && return 0
          local q=""
          for a in "$@"; do [ "$want_q" = 1 ] && { q="$a"; want_q=0; }; [ "$a" = "--query" ] && want_q=1; done
          case "$q" in
            *"=='Active'"*)  echo "1.2362.83" ;;
            *"!='Active'"*)  printf '1.1652.53\t2026-11-24T00:00:00+00:00\n1.2217.73\t2026-12-24T00:00:00+00:00\n' ;;
          esac
          ;;
      esac
      ;;
    "vm list-skus")
      [ "$scenario" = "no_zones" ] && { printf '1\n3\n'; return 0; }
      printf '1\n2\n3\n'
      ;;
    "vm list-usage")
      # This mock previously emitted the two numbers LAST, so that the script's
      # `awk '{print $NF}'` found them. Real `az vm list-usage -o tsv` carries a
      # multi-word name.localizedValue ("Standard DSv5 Family vCPUs"), which
      # shifts every whitespace-split field -- so the parser never worked in
      # production while this suite reported it green. A mock shaped to satisfy
      # the parser tests nothing.
      #
      # The script now selects by name with --query, so answer the query it
      # actually sends. Anything else gets a realistic full-table row, which is
      # what a positional parser would have to survive.
      _q=""
      for _a in "$@"; do
        case "$_a" in
          *currentValue*)   _q=current ;;
          *".limit"*)       _q=limit ;;
          *"[].name.value"*) _q=names ;;
        esac
      done
      # The family slugs this region offers. A real region answers with dozens;
      # this is a representative subset, long enough to be a plausible COMPLETE
      # answer (the script treats a short list as a failed read, which is the
      # whole point of the branch). MOCK_FAMILIES=short truncates it on purpose.
      _fams="standardBSFamily
standardDSv3Family
standardDSv5Family
standardDSv2Family
standardDADSv5Family
standardDASv5Family
standardEDSv5Family_NOT
standardFSv2Family
standardLSv3Family
standardMSFamily
standardNCASv3_T4Family
standardNVSv3Family
standardHBrsv2Family
standardDPLSv5Family"
      [ "${MOCK_FAMILIES:-}" = "short" ] && _fams="standardBSFamily
standardDSv5Family"
      [ "${MOCK_FAMILIES:-}" = "empty" ] && _fams=""
      if [ "$_q" = "names" ]; then printf '%s\n' "$_fams"; return 0; fi
      # Answer about the family the script ASKED for, not a hardcoded one. The
      # mock used to reply "standardDSv5Family" whatever the query, so it agreed
      # with the script even when the script asked for a pool that does not
      # exist -- and it would have kept agreeing after the default moved off
      # Dsv5, testing nothing.
      _fam="$(printf '%s' "$*" | sed -n "s/.*name\.value=='\([A-Za-z0-9]*\)'.*/\1/p" | head -1)"
      [ -z "$_fam" ] && _fam="standardDSv5Family"
      # A region does NOT list every family, and az answers an unknown one with
      # nothing at all. Stocking only the families this lab actually has makes
      # that case reachable: without it the mock answered for any family ever
      # asked about, so preflight could be reporting room in a pool that is not
      # offered here and the suite would call it a pass.
      case "$_fam" in
        standardDSv3Family|standardDSv5Family|standardBSFamily) : ;;
        *) return 0 ;;
      esac
      # Reconstruct the multi-word localizedValue az really sends, e.g.
      # standardDSv3Family -> "Standard DSv3 Family vCPUs".
      _label="Standard $(printf '%s' "${_fam#standard}" | sed 's/Family$//') Family vCPUs"
      if [ "$scenario" = "no_quota" ]; then _cur=10; _lim=12; else _cur=0; _lim=100; fi
      case "$_q" in
        current) echo "$_cur" ;;
        limit)   echo "$_lim" ;;
        # Real column order, multi-word field included.
        *)       printf 'Count\t%s\t%s\t%s\t%s\n' "$_cur" "$_lim" "$_label" "$_fam" ;;
      esac
      ;;
    *) echo "MOCK az: unhandled invocation: $*" >&2; return 1 ;;
  esac
}
aws() {
  local scenario="${MOCK_SCENARIO:-happy}"
  case "$1 $2" in
    "sts get-caller-identity")
      echo '{"Account":"123456789012","Arn":"arn:aws:iam::123456789012:user/mocktest"}'
      ;;
    "iam list-roles")
      local prefix=""
      shift 2
      while [ $# -gt 0 ]; do [ "$1" = "--path-prefix" ] && prefix="$2"; shift; done
      case "$scenario" in
        partial)
          case "$prefix" in *rds.amazonaws.com*) echo "AWSServiceRoleForRDS" ;; *) echo "None" ;; esac
          ;;
        all_missing|fail_create) echo "None" ;;
        *) echo "AWSServiceRoleForRDS" ;;
      esac
      ;;
    "iam create-service-linked-role")
      local svc=""
      shift 2
      while [ $# -gt 0 ]; do [ "$1" = "--aws-service-name" ] && svc="$2"; shift; done
      if [ "$scenario" = fail_create ] && [ "$svc" = "elasticache.amazonaws.com" ]; then
        echo "An error occurred (AccessDenied) when calling CreateServiceLinkedRole" >&2
        return 1
      fi
      return 0
      ;;
    "ec2 describe-images") echo "None" ;;
    "ec2 describe-addresses") [ "$scenario" = eips_full ] && echo 4 || echo 1 ;;
    "ec2 describe-vpcs") echo 2 ;;
    "service-quotas get-service-quota")
      case "$*" in
        *L-0263D0A3*|*L-F678F1CE*) echo "5.0" ;;
        *) echo "64.0" ;;
      esac
      ;;
    *) echo "MOCK aws: unhandled invocation: $*" >&2; return 1 ;;
  esac
}
export -f az aws

# ---------------------------------------------------------------------------
# deploy.sh, sourced as a library (same technique as deploy_test.sh)
# ---------------------------------------------------------------------------
# shellcheck disable=SC2034
HAILBYTES_WIZARD_LIB=1 . "${REPO}/quickstart/deploy.sh"
confirm() { return 0; }  # user always says yes, so the register/create branch runs
export -f confirm

printf '\nPure tier -> requirement mapping\n'
check "azure single needs 8 providers"    "$(azure_providers_for_tier single | wc -l | tr -d ' ')" "8"
check "azure ha adds 2 (Postgres, Cache)" "$(azure_providers_for_tier ha | wc -l | tr -d ' ')" "10"
check "azure autoscale same as ha"        "$(azure_providers_for_tier autoscale | sort | md5sum)" "$(azure_providers_for_tier ha | sort | md5sum)"
check "aws single needs no SLRs"          "$(aws_service_linked_roles_for_tier single | grep -c .)" "0"
check "aws ha needs 3 SLRs"               "$(aws_service_linked_roles_for_tier ha | wc -l | tr -d ' ')" "3"
check "aws autoscale needs 4 SLRs"        "$(aws_service_linked_roles_for_tier autoscale | wc -l | tr -d ' ')" "4"

printf '\ncheck_cloud_prerequisites is wired into main() after pick_tier\n'
main_body="$(awk '/^main\(\) \{/,/^}/' "${REPO}/quickstart/deploy.sh")"
if [[ "$main_body" == *"pick_tier"*"check_cloud_prerequisites"* ]]; then
  printf '  ok   check_cloud_prerequisites runs, and after pick_tier\n'; pass=$((pass+1))
else
  printf '  FAIL check_cloud_prerequisites missing from main(), or runs before pick_tier is known\n'; fail=$((fail+1))
fi

printf '\ncheck_cloud_prerequisites: Azure, mocked az\n'
run "single, everything registered"        0 happy       check_cloud_prerequisites azure single
run "ha, mixed -> registers the rest"      0 partial     check_cloud_prerequisites azure ha
run "ha, all missing -> registers all"     0 all_missing check_cloud_prerequisites azure ha
run "ha, one cannot be registered -> dies" 1 fail_create check_cloud_prerequisites azure ha
run "autoscale, all missing"               0 all_missing check_cloud_prerequisites azure autoscale

printf '\ncheck_cloud_prerequisites: AWS, mocked aws\n'
run "single, needs nothing"             0 all_missing check_cloud_prerequisites aws single
run "ha, mixed -> creates the rest"     0 partial     check_cloud_prerequisites aws ha
run "ha, all missing -> creates all"    0 all_missing check_cloud_prerequisites aws ha
run "ha, one cannot be created -> dies" 1 fail_create check_cloud_prerequisites aws ha
run "autoscale, one cannot be created"  1 fail_create check_cloud_prerequisites aws autoscale

printf '\ncheck_cloud_prerequisites: declining leaves the wizard running rather than blocking\n'
(
  confirm() { return 1; }
  run "azure ha, user declines -> continues anyway" 0 all_missing check_cloud_prerequisites azure ha
  run "aws ha, user declines -> continues anyway"   0 all_missing check_cloud_prerequisites aws ha
)

printf '\npreflight-aws.sh, run as a real subprocess against the mock\n'
run "rejects an unknown tier"         2 happy       bash "${REPO}/quickstart/preflight-aws.sh" bogus
run "single tier needs no SLRs"       0 happy       bash "${REPO}/quickstart/preflight-aws.sh" single
run "ha tier, all missing -> creates" 0 all_missing bash "${REPO}/quickstart/preflight-aws.sh" ha
run "ha tier, one cannot be created"  1 fail_create bash "${REPO}/quickstart/preflight-aws.sh" ha
run "rejects an unknown aws flag"     2 happy       bash "${REPO}/quickstart/preflight-aws.sh" ha --nope
run "rejects aws --max-count 0"      2 happy       bash "${REPO}/quickstart/preflight-aws.sh" autoscale --max-count 0

# Elastic IPs: an HA deployment needs two (a NAT gateway per AZ). The mock's
# eips_full scenario has 4 of 5 used, which must be flagged; happy has 1 of 5.
out="$( export MOCK_SCENARIO=eips_full; bash "${REPO}/quickstart/preflight-aws.sh" ha 2>&1 )"
check "aws: flags too few Elastic IPs for an HA deployment" \
  "$(grep -c 'NOT ENOUGH. Request an increase in Service Quotas' <<<"$out")" "1"
out="$( export MOCK_SCENARIO=happy; bash "${REPO}/quickstart/preflight-aws.sh" ha 2>&1 )"
check "aws: reports Elastic IP headroom when there is room" \
  "$(grep -c 'Elastic IPs: 1 used of 5 -- this deployment needs 2.' <<<"$out")" "1"
check "aws: says a visible AMI does not prove the subscription" \
  "$(grep -c 'does NOT' <<<"$out")" "1"
out="$( export MOCK_SCENARIO=happy; bash "${REPO}/quickstart/preflight-aws.sh" autoscale --max-count 6 --instance-type m6i.xlarge 2>&1 )"
check "aws autoscale: vCPU need is max-count x the type's vCPUs" \
  "$(grep -c 'so it needs 24 vCPUs' <<<"$out")" "1"
check "aws autoscale: needs three Elastic IPs, one per zone" \
  "$(grep -c 'Elastic IPs: 1 used of 5 -- this deployment needs 3.' <<<"$out")" "1"
out="$( export MOCK_SCENARIO=happy; bash "${REPO}/quickstart/preflight-aws.sh" single 2>&1 )"
check "aws single: needs no Elastic IPs (no NAT gateway in the quickstart)" \
  "$(grep -c 'Elastic IPs: 1 used of 5 -- this deployment needs 0.' <<<"$out")" "1"

# The findings are spread over several screens, so the last lines have to carry
# them. They used to say "Preflight complete" over a NOT ENOUGH.
summary() { sed -n '/NOT READY\|Preflight complete/,$p'; }
out="$( export MOCK_SCENARIO=eips_full; bash "${REPO}/quickstart/preflight-aws.sh" ha 2>&1 | summary )"
check "aws: the closing lines repeat a shortage" "$(grep -c '\* Elastic IPs: 4 used of 5' <<<"$out")" "1"
check "aws: and never call that complete" "$(grep -c 'Preflight complete' <<<"$out")" "0"
out="$( export MOCK_SCENARIO=no_quota; bash "${REPO}/quickstart/preflight-azure.sh" ha 2>&1 | summary )"
check "azure: the closing lines repeat a shortage" "$(grep -c '\* vCPU quota for Standard_D2s_v3 in .*: 2 available' <<<"$out")" "1"
out="$( export MOCK_SCENARIO=happy; bash "${REPO}/quickstart/preflight-azure.sh" ha 2>&1 | summary )"
check "azure: a clean run says so" "$(grep -c 'No problems found' <<<"$out")" "1"

# AWS_REGION / --location and terraform.tfvars are set separately.
TFV="$(mktemp -d)"; printf 'region = "sa-east-1"\r\nlocation = "brazilsouth"\r\n' > "${TFV}/terraform.tfvars"
out="$( cd "$TFV" && export MOCK_SCENARIO=happy AWS_REGION=us-east-1; bash "${REPO}/quickstart/preflight-aws.sh" single 2>&1 | summary )"
check "aws: a different region in terraform.tfvars is flagged" "$(grep -c 'terraform.tfvars deploys to sa-east-1' <<<"$out")" "1"
out="$( cd "$TFV" && export MOCK_SCENARIO=happy; bash "${REPO}/quickstart/preflight-azure.sh" single --location northeurope 2>&1 | summary )"
check "azure: a different location in terraform.tfvars is flagged" "$(grep -c 'terraform.tfvars deploys to brazilsouth' <<<"$out")" "1"

printf '\ncloudshell.sh, piped into bash as its header says\n'
# Under `curl | bash` stdin is the script, so terraform's approval prompt read
# the script's next line and cancelled every apply. No terminal exists here, so
# these check the source for the redirect and the behaviour for the address.
for q in azure-ha azure-single; do
  cs="$(cat "${REPO}/quickstart/${q}/cloudshell.sh")"
  check "${q}: the approval is read from the terminal" "$(grep -c 'terraform apply < /dev/tty' <<<"$cs")" "1"
  check "${q}: the shell's own address is never used" "$(grep -c 'curl .*ipify' <<<"$cs" || true)" "0"
  RUN="$(mktemp -d)"; touch "${RUN}/main.tf"; echo 'ssh-ed25519 AAAA t' > "${RUN}/key.pub"
  ( cd "$RUN" && export HB_SSH_KEY_FILE="${RUN}/key.pub" HB_ALLOWED_CIDR=203.0.113.10
    terraform() { return 0; }; export -f terraform
    bash < "${REPO}/quickstart/${q}/cloudshell.sh" ) >/dev/null 2>&1 || true
  check "${q}: a bare address gets /32" "$(grep -c '"203.0.113.10/32"' "${RUN}/terraform.tfvars")" "1"
  echo '# my edit' >> "${RUN}/terraform.tfvars"
  ( cd "$RUN" && export HB_SSH_KEY_FILE="${RUN}/key.pub" HB_ALLOWED_CIDR=198.51.100.9
    terraform() { return 0; }; export -f terraform
    bash < "${REPO}/quickstart/${q}/cloudshell.sh" ) >/dev/null 2>&1 || true
  check "${q}: a second run keeps terraform.tfvars" "$(grep -c '# my edit' "${RUN}/terraform.tfvars")" "1"
done

printf '\npreflight-azure.sh, run as a real subprocess against the mock\n'
run "rejects an unknown tier"            2 happy   bash "${REPO}/quickstart/preflight-azure.sh" bogus
run "rejects --location with no value"   2 happy   bash "${REPO}/quickstart/preflight-azure.sh" ha --location
run "rejects an unknown flag"            2 happy   bash "${REPO}/quickstart/preflight-azure.sh" ha --nope
run "ha tier, everything green"          0 happy   bash "${REPO}/quickstart/preflight-azure.sh" ha --location northeurope
run "single tier, everything green"      0 happy   bash "${REPO}/quickstart/preflight-azure.sh" single
run "autoscale tier, everything green"   0 happy   bash "${REPO}/quickstart/preflight-azure.sh" autoscale --location northeurope
run "rejects --max-count 0"              2 happy   bash "${REPO}/quickstart/preflight-azure.sh" autoscale --max-count 0
run "rejects --max-count with no value"  2 happy   bash "${REPO}/quickstart/preflight-azure.sh" autoscale --max-count
run "asm product, everything green"     0 happy   bash "${REPO}/quickstart/preflight-azure.sh" ha --product asm
run "rejects an unknown --product"       2 happy   bash "${REPO}/quickstart/preflight-azure.sh" ha --product bogus
run "reports rather than fails: no image"    0 no_image bash "${REPO}/quickstart/preflight-azure.sh" ha
run "reports rather than fails: no zone 2"   0 no_zones bash "${REPO}/quickstart/preflight-azure.sh" ha
run "reports rather than fails: short quota" 0 no_quota bash "${REPO}/quickstart/preflight-azure.sh" ha
run "provider registration failure still exits 1" 1 fail_create bash "${REPO}/quickstart/preflight-azure.sh" ha
run "rejects --vm-size with no value"     2 happy bash "${REPO}/quickstart/preflight-azure.sh" ha --vm-size
# What preflight refuses now that vm_size is validated by shape rather than by
# membership of an enumerated list. Standard_D24s_v5 used to be refused here
# for being off the ladder; it is well formed, so it is accepted now and fails
# later at the VM create with an explicit Azure error naming the size. That
# trade is deliberate -- the list also refused Standard_B4ms while it was the
# only family with quota, and every family released after it was written.
run "rejects a single-vCPU --vm-size"     2 happy bash "${REPO}/quickstart/preflight-azure.sh" ha --vm-size Standard_B1s
run "rejects a malformed --vm-size"       2 happy bash "${REPO}/quickstart/preflight-azure.sh" ha --vm-size d4s_v5
# The point of widening: a memory-optimised size the old list refused outright.
run "accepts a family the old list refused" 0 happy bash "${REPO}/quickstart/preflight-azure.sh" ha --vm-size Standard_E8ds_v5
run "accepts the 2-vCPU pilot rung"       0 happy bash "${REPO}/quickstart/preflight-azure.sh" ha --vm-size Standard_D2s_v5

# The regional checks earn their place only if they say something specific
# enough to act on before the call, so assert the text, not just the exit code.
azure_out() { ( export MOCK_SCENARIO="$1"; bash "${REPO}/quickstart/preflight-azure.sh" ha --location northeurope 2>&1 ); }

out="$(azure_out happy)"
check "names the Active image version" \
  "$(grep -c '1\.2362\.83' <<<"$out" | head -1)" "1"
check "warns about the deprecating versions" \
  "$(grep -c 'deprecates 2026-12-24' <<<"$out")" "1"
check "reports quota as sufficient" \
  "$(grep -c 'Sufficient for the default sizing' <<<"$out")" "1"

out="$(azure_out no_image)"
check "an unavailable image says the region is the problem" \
  "$(grep -c 'NO image visible' <<<"$out")" "1"

out="$(azure_out no_zones)"
check "a missing zone names the zone and the consequence" \
  "$(grep -c 'zone 2 is not available' <<<"$out")" "1"

# --product picks the listing, and the offer it checks must be the one the
# modules deploy -- read from the module rather than typed here, so the two
# cannot drift apart silently.
for p in sat asm; do
  mod_offer="$(sed -n "/^    ${p} = {/,/^    }/p" "${REPO}/modules/ha-hot-hot/azure/main.tf" \
    | sed -n 's/^ *offer *= *"\(.*\)"$/\1/p' | head -1)"
  out="$( export MOCK_SCENARIO=happy; bash "${REPO}/quickstart/preflight-azure.sh" ha --product "$p" 2>&1 )"
  check "--product ${p} checks the module's offer (${mod_offer:-unread})" \
    "$(grep -c "Offer: lcmcon1687976613543:${mod_offer}:standard-v2" <<<"$out")" "1"
done

# Autoscale: the scale set spans zones 1-3, and quota is sized for the ceiling.
# The mock's no_zones scenario offers 1 and 3, so zone 2 is the one to flag.
out="$( export MOCK_SCENARIO=no_zones; bash "${REPO}/quickstart/preflight-azure.sh" autoscale 2>&1 )"
check "autoscale: a missing zone is flagged against the 1 2 3 spread" \
  "$(grep -c 'pins zones 1 2 3' <<<"$out")" "1"
# Single: checks the pool the single-VM module's OWN default draws from. It used
# to share HA's default, so it reported room in DSv3 for an apply that would draw
# DSv5. Derived from the module, like the HA check above.
single_default_size="$(sed -n '/^variable "vm_size"/,/^}/p' \
  "${REPO}/modules/single-vm/azure/variables.tf" \
  | sed -n 's/^  default     = "\(.*\)"$/\1/p' | head -1)"
out="$( export MOCK_SCENARIO=happy; bash "${REPO}/quickstart/preflight-azure.sh" single 2>&1 )"
check "single: preflights the single-VM module's default size (${single_default_size})" \
  "$(grep -c "at ${single_default_size}" <<<"$out")" "1"
out="$( export MOCK_SCENARIO=happy; bash "${REPO}/quickstart/preflight-azure.sh" autoscale --max-count 6 --vm-size Standard_D2s_v3 2>&1 )"
check "autoscale: quota is sized for --max-count, not the floor" \
  "$(grep -c 'builds 6 application VM(s)' <<<"$out")" "1"
check "autoscale: registers the database and cache providers too" \
  "$(grep -c 'Microsoft.Cache' <<<"$out")" "1"

out="$(azure_out no_quota)"
# Both figures below are DERIVED from the module default rather than typed.
# They were literals -- "needs 8", "standardDSv5Family" -- and every time the
# default moved they had to be hand-edited, which is a check that tests the
# edit rather than the behaviour. What actually has to hold is that preflight
# asks about the pool the default size draws from, and asks for the vCPUs two
# of that size need.
azure_default_size="$(sed -n '/^variable "vm_size"/,/^}/p' \
  "${REPO}/modules/ha-hot-hot/azure/variables.tf" \
  | sed -n 's/^  default     = "\(.*\)"$/\1/p' | head -1)"
if [ -z "$azure_default_size" ]; then
  printf '  FAIL could not read the Azure module default vm_size\n'; fail=$((fail+1))
fi
_body="${azure_default_size#Standard_}"
_head="$(printf '%s' "$_body" | sed -n 's/^\([A-Za-z]*\)[0-9].*/\1/p')"
_vcpu="$(printf '%s' "$_body" | sed -n 's/^[A-Za-z]*\([0-9]*\).*/\1/p')"
_tail="$(printf '%s' "$_body" | sed -n 's/^[A-Za-z]*[0-9]*\([a-z]*\).*/\1/p')"
_ver="$(printf '%s' "$_body"  | sed -n 's/.*_\(v[0-9]*\)$/\1/p')"
case "$azure_default_size" in
  Standard_B*) _fam_expected="standardBSFamily" ;;
  *) _fam_expected="standard${_head}$(printf '%s' "$_tail" | tr '[:lower:]' '[:upper:]')${_ver}Family" ;;
esac
# Two application VMs at the default size. The mock's no_quota scenario offers
# 2 available (10 used of 12), which is short for any size on the ladder.
_needed=$(( _vcpu * 2 ))
check "short quota says how much is needed and how much there is" \
  "$(grep -c "NOT ENOUGH. This deployment needs ${_needed} and can get 2" <<<"$out")" "1"
# The quota pool has to follow the FAMILY of the size being deployed, because
# each pool is granted separately -- reading the wrong one reports room that
# does not exist.
check "the default reads its own family's quota pool (${_fam_expected})" \
  "$(grep -c "$_fam_expected" <<<"$out")" "2"

# The quota figure has to follow the size being deployed. Pinned at the 8-vCore
# default, a 2 x Standard_D2s_v5 pilot was told it needed 16 vCPUs instead of 4
# and sent to request an increase it did not need -- exactly the kind of
# false alarm this script exists to prevent.
sized_out() { ( export MOCK_SCENARIO="${1}"; bash "${REPO}/quickstart/preflight-azure.sh" ha --location northeurope --vm-size "${2}" 2>&1 ); }

out="$(sized_out happy Standard_D2s_v5)"
check "2-vCPU pair asks for 4 vCPUs, not the default 16" \
  "$(grep -c 'it needs 4 vCPUs' <<<"$out")" "1"
check "2-vCPU pair names the size in the quota sentence" \
  "$(grep -c 'application VM(s) at Standard_D2s_v5' <<<"$out")" "1"

# An empty quota answer has THREE causes with three different fixes, and the
# script used to assert one of them ("needs subscription read") without
# checking. A run against northeurope once reported that Azure "does not list
# standardBSFamily" while an identical run found it -- there was no way to tell
# a permission problem from a family the region does not offer from a read that
# came back short. A spurious "cannot check quota" in front of a customer costs
# more trust than the check earns, so each cause now has to name itself.
#
# None of these may ever read as sufficient: an empty answer that fell through
# to "Sufficient" would greenlight a deployment into a pool with no grant.

# (a) The family is genuinely not offered here, and the list proves it.
out="$(sized_out happy Standard_E8ds_v5)"
check "an unoffered family says so, and does not blame permissions" \
  "$(grep -c 'is not offered in northeurope' <<<"$out")" "1"
check "  ...and does not claim the read failed" \
  "$(grep -c 'Could not read quota' <<<"$out")" "0"
check "  ...and is NOT reported as sufficient" \
  "$(grep -c 'Sufficient for the default sizing' <<<"$out")" "0"

# (b) The list came back short. Concluding "not offered here" from a partial
#     answer is exactly the flake; it has to read as a failed read.
short_out() { ( export MOCK_SCENARIO=happy MOCK_FAMILIES=short
                bash "${REPO}/quickstart/preflight-azure.sh" ha --location northeurope \
                     --vm-size Standard_E8ds_v5 2>&1 ); }
out="$(short_out)"
check "a truncated usage list reads as a failed read" \
  "$(grep -c 'too few to be a' <<<"$out")" "1"
check "  ...and does not claim the family is unoffered" \
  "$(grep -c 'is not offered in' <<<"$out")" "0"
check "  ...and is NOT reported as sufficient" \
  "$(grep -c 'Sufficient for the default sizing' <<<"$out")" "0"

# (c) Nothing came back at all. That is the one case where "permissions" is the
#     right thing to say.
empty_out() { ( export MOCK_SCENARIO=happy MOCK_FAMILIES=empty
                bash "${REPO}/quickstart/preflight-azure.sh" ha --location northeurope \
                     --vm-size Standard_E8ds_v5 2>&1 ); }
out="$(empty_out)"
check "an empty usage list points at permissions" \
  "$(grep -c 'permissions or connectivity problem' <<<"$out")" "1"
check "  ...and is NOT reported as sufficient" \
  "$(grep -c 'Sufficient for the default sizing' <<<"$out")" "0"

# The by-hand hint must name the family actually being checked. It was
# hardcoded to "grep -i DSv5", which sends the reader to the wrong pool for
# every size that is not Dsv5 -- including the current default.
# The dot stands in for the quote character: nesting single quotes inside the
# escaped double quotes of a check argument is more trouble than it is worth.
check "the by-hand command greps for the family being checked" \
  "$(grep -c 'grep -i .standardEDSv5Family.' <<<"$out")" "1"
check "  ...and no longer hardcodes DSv5" \
  "$(grep -c 'grep -i DSv5' <<<"$out")" "0"


out="$(sized_out happy Standard_D16s_v5)"
check "16-vCPU pair asks for 32 vCPUs" \
  "$(grep -c 'it needs 32 vCPUs' <<<"$out")" "1"

out="$(sized_out happy Standard_B2s)"
# Assert on the READING line, not on a bare mention of the family. The old
# assertion counted every occurrence and expected exactly 1 -- which passed only
# because the quota parse was broken and the reading line never printed at all.
# It went to 2 the moment the parse was fixed, so the assertion was pinning the
# bug. These two check the thing that matters: the right pool is read, and the
# wrong one is not.
check "B-series actually reads the BS quota pool" \
  "$(grep -cE 'Standard BS Family: [0-9]+ used of [0-9]+' <<<"$out")" "1"
check "B-series does not read the DSv5 pool" \
  "$(grep -cE 'Standard DSv5 Family: [0-9]+ used of' <<<"$out")" "0"

printf '\npreflight-aws.sh fails cleanly with no credentials\n'
(
  unset -f aws
  aws() { return 255; }  # simulates "not logged in" (no usable identity)
  export -f aws
  run "no AWS credentials -> exit 1, not a crash" 1 happy bash "${REPO}/quickstart/preflight-aws.sh" single
)

printf '\nStandalone-script provider/SLR lists stay in sync with deploy.sh\n'
# Azure: extract preflight-azure.sh's two arrays and compare, as a set, to
# deploy.sh's azure_providers_for_tier(ha) (the union of both arrays there).
preflight_azure_src="$(cat "${REPO}/quickstart/preflight-azure.sh")"
common="$(awk '/^COMMON_PROVIDERS=\(/,/^\)/' <<<"$preflight_azure_src" | grep -oE 'Microsoft\.[A-Za-z]+')"
ha_only="$(awk '/^HA_ONLY_PROVIDERS=\(/,/^\)/' <<<"$preflight_azure_src" | grep -oE 'Microsoft\.[A-Za-z]+')"
preflight_azure_ha_sorted="$(printf '%s\n%s\n' "$common" "$ha_only" | sort)"
deploy_azure_ha_sorted="$(azure_providers_for_tier ha | sort)"
check "preflight-azure.sh ha list == deploy.sh's" "$preflight_azure_ha_sorted" "$deploy_azure_ha_sorted"

# AWS: preflight-aws.sh names each service-linked-role principal exactly
# once, only inside its COMMON_ROLES/HA_ONLY_ROLES/AUTOSCALE_ONLY_ROLES
# declarations (confirmed by inspection: `grep -c amazonaws.com` == 4, one
# per role, nowhere else in the file) -- so a flat grep of the whole file is
# an exact, order-independent stand-in for "every role across all three
# arrays" without needing to parse array boundaries.
preflight_aws_autoscale_sorted="$(grep -oE '[a-z]+\.amazonaws\.com' "${REPO}/quickstart/preflight-aws.sh" | sort)"
deploy_aws_autoscale_sorted="$(aws_service_linked_roles_for_tier autoscale | sort)"
check "preflight-aws.sh autoscale list == deploy.sh's" "$preflight_aws_autoscale_sorted" "$deploy_aws_autoscale_sorted"

printf '\n%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
