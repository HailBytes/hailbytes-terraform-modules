#!/usr/bin/env bash
#
# Unit tests for the pure logic in quickstart/deploy.sh.
#
# The wizard is interactive, so most of it can't be tested without a TTY and a
# Cloud Shell. These tests cover the parts that CAN go wrong silently and that
# a reader would never notice: cloud detection, the tier -> module-name mapping
# (a typo here sends a customer at a module that doesn't exist), and the fact
# that every billing-relevant branch actually emits a cost warning.
#
# Run: bash quickstart/tests/deploy_test.sh
#
# SC2034: variables set here (HAILBYTES_CLOUD, AZUREPS_HOST_ENVIRONMENT,
# PRODUCT, CLOUD, TIER, ...) are read by the functions sourced from deploy.sh,
# which shellcheck cannot follow across the `.` boundary.
# shellcheck disable=SC2034

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "${HERE}/../.." && pwd)"

# shellcheck source=/dev/null
HAILBYTES_WIZARD_LIB=1 . "${REPO}/quickstart/deploy.sh"

pass=0; fail=0
check() {  # check <description> <actual> <expected>
  if [ "$2" = "$3" ]; then
    printf '  ok   %s\n' "$1"; pass=$((pass+1))
  else
    printf '  FAIL %s\n       expected %q\n       got      %q\n' "$1" "$3" "$2"; fail=$((fail+1))
  fi
}
check_contains() {  # check_contains <description> <haystack> <needle>
  if [[ "$2" == *"$3"* ]]; then
    printf '  ok   %s\n' "$1"; pass=$((pass+1))
  else
    printf '  FAIL %s\n       %q not found in output\n' "$1" "$3"; fail=$((fail+1))
  fi
}

printf '\nCloud detection\n'
( HAILBYTES_CLOUD=azure; check "explicit override wins" "$(detect_cloud)" "azure" )
( HAILBYTES_CLOUD=aws;   check "explicit override wins (aws)" "$(detect_cloud)" "aws" )
(
  unset HAILBYTES_CLOUD AWS_EXECUTION_ENV AWS_REGION 2>/dev/null || true
  AZUREPS_HOST_ENVIRONMENT="cloud-shell/1.0"
  check "Azure Cloud Shell env var" "$(detect_cloud)" "azure"
)
(
  unset HAILBYTES_CLOUD AZUREPS_HOST_ENVIRONMENT ACC_CLOUD 2>/dev/null || true
  AWS_EXECUTION_ENV="CloudShell"
  check "AWS Cloud Shell env var" "$(detect_cloud)" "aws"
)

printf '\nModule path mapping — a typo here points customers at a nonexistent module\n'
for product in sat asm; do
  for cloud in aws azure; do
    for tier in single ha autoscale; do
      PRODUCT="$product" CLOUD="$cloud" TIER="$tier"
      got="$(module_path)"
      if [ -d "${REPO}/modules/${got}" ]; then
        printf '  ok   %s exists\n' "$got"; pass=$((pass+1))
      else
        printf '  FAIL %s does not exist in modules/\n' "$got"; fail=$((fail+1))
      fi
    done
  done
done

printf '\nMarketplace identifiers match the Terraform modules\n'
core_azure="${REPO}/modules/ha-hot-hot/azure/main.tf"
core_aws="${REPO}/modules/ha-hot-hot/aws/main.tf"
check_contains "Azure publisher matches the module" "$(cat "$core_azure")" "$AZURE_PUBLISHER"
for p in sat asm; do
  check_contains "Azure ${p} offer matches the module" "$(cat "$core_azure")" "${AZURE_OFFER[$p]}"
  check_contains "AWS ${p} product code matches the module" "$(cat "$core_aws")" "${AWS_PRODUCT_CODE[$p]}"
done

printf '\nPer-vCPU meter rate matches the cost documentation\n'
check_contains "meter rate appears in COST_SHAPES.md" "$(cat "${REPO}/COST_SHAPES.md")" "${METER_PER_VCPU_HOUR}/vCPU"

printf '\nCost warnings render and are visually unmissable\n'
out="$(NO_COLOR=1 cost_warning "Headline here" "detail one" "detail two")"
check_contains "warning carries the COST IMPACT banner" "$out" "COST IMPACT"
check_contains "warning includes the headline" "$out" "Headline here"
check_contains "warning includes each detail line" "$out" "detail two"

printf '\nEvery billing-relevant branch emits a cost warning\n'
src="$(cat "${REPO}/quickstart/deploy.sh")"
for fn in pick_tier pick_db_mode pick_scale_knobs pick_frontend; do
  body="$(awk "/^${fn}\\(\\) \\{/,/^\\}/" <<<"$src")"
  if [[ "$body" == *"cost_warning"* ]]; then
    printf '  ok   %s warns about cost\n' "$fn"; pass=$((pass+1))
  else
    printf '  FAIL %s changes the bill but emits no cost_warning\n' "$fn"; fail=$((fail+1))
  fi
done

printf '\nThe apply gate cannot be satisfied by a stray keypress\n'
apply_body="$(awk '/^run_plan_and_apply\(\) \{/,/^\}/' <<<"$src")"
check_contains "apply requires the literal word APPLY" "$apply_body" 'reply" != "APPLY"'
check_contains "a plan is always produced before apply" "$apply_body" "terraform plan"
check_contains "apply consumes the saved plan, not a fresh one" "$apply_body" "apply -input=false hailbytes.tfplan"

printf '\nExternal-DB password handling\n'
# NB: extract by next-function boundary, not by the first ^} — write_config
# contains a heredoc whose Terraform content has lines starting with "}".
wc_body="$(sed -n '/^write_config() {/,/^run_plan_and_apply() {/p' <<<"$src")"
check_contains "password file is chmod 600" "$wc_body" "chmod 600"
check_contains "password file is gitignored" "$wc_body" "gitignore"
# main.tf must never carry the password itself — only a pointer to the
# gitignored file. Assert on the main.tf heredoc specifically.
maintf_heredoc="$(sed -n "/cat > \"\${WORKDIR}\/main.tf\"/,/^EOF$/p" <<<"$src")"
if [[ "$maintf_heredoc" != *'EXT_DB_PASS'* ]]; then
  printf '  ok   password never interpolated into main.tf\n'; pass=$((pass+1))
else
  printf '  FAIL password is interpolated into main.tf\n'; fail=$((fail+1))
fi
check_contains "main.tf points at the secrets file instead" "$src" "comes from secrets.auto.tfvars"

printf '\nKey Vault naming avoids the 30-day purge-protection trap\n'
# The vault name is what bites a PoC operator: purge protection plus a 30-day
# soft-delete window means a same-named rebuild inside 30 days simply fails.
kv_body="$(sed -n '/^pick_key_vault_name() {/,/^pick_state_backend() {/p' <<<"$src")"
check_contains "the wizard explains why the name matters" "$kv_body" "purge protection"
check_contains "it offers a unique name for PoCs" "$kv_body" "KEY_VAULT_NAME="
check_contains "it warns that changing it later replaces the vault" "$kv_body" "REPLACES the vault"

# Only the tiers that create a Key Vault should ask, and only on Azure.
# NB: no subshells here — pass/fail counters incremented in a subshell are lost.
# ${VAR-unset} (no colon) so a variable deliberately set to "" reads as "",
# which is the state "asked, declined, use the module's derived name".
CLOUD=aws TIER=ha PRODUCT=sat
pick_key_vault_name >/dev/null 2>&1
check "AWS is never asked about a Key Vault" "${KEY_VAULT_NAME-unset}" ""

CLOUD=azure TIER=single PRODUCT=sat
pick_key_vault_name >/dev/null 2>&1
check "single-vm has no Key Vault to name" "${KEY_VAULT_NAME-unset}" ""

# Declining the PoC prompt must leave the module's derived name alone.
CLOUD=azure TIER=ha PRODUCT=sat
pick_key_vault_name >/dev/null 2>&1 </dev/null
check "declining leaves the derived name in place" "${KEY_VAULT_NAME-unset}" ""

# Accepting produces a name Azure will accept: <=24 chars, starts with a letter,
# alphanumeric only. A name Azure rejects fails at apply, not at plan.
CLOUD=azure TIER=ha PRODUCT=sat
pick_key_vault_name >/dev/null 2>&1 <<<"y"
if [[ "${KEY_VAULT_NAME}" =~ ^[a-zA-Z][a-zA-Z0-9]{2,23}$ ]]; then
  printf '  ok   generated vault name is valid for Azure (%s)\n' "$KEY_VAULT_NAME"; pass=$((pass+1))
else
  printf '  FAIL generated vault name %q is not a valid Azure Key Vault name\n' "${KEY_VAULT_NAME:-}"; fail=$((fail+1))
fi
# It must also satisfy the module's own validation regex, which additionally
# caps at 24 and allows hyphens; a name the wizard emits that the module rejects
# would fail at plan with a confusing error.
if [ "${#KEY_VAULT_NAME}" -le 24 ]; then
  printf '  ok   generated name is within the 24-char Key Vault limit\n'; pass=$((pass+1))
else
  printf '  FAIL generated name is %d chars, over the 24-char limit\n' "${#KEY_VAULT_NAME}"; fail=$((fail+1))
fi

printf '\nThe retiring cache is disclosed before it is deployed\n'
redis_body="$(sed -n '/^warn_about_redis_retirement() {/,/^# ---/p' <<<"$src")"
check_contains "retirement is stated" "$redis_body" "being retired"
check_contains "the Basic/Standard/Premium date is given" "$redis_body" "2028-09-30"
check_contains "the Enterprise date is given" "$redis_body" "2027-03-31"
# The costly mistake this prevents: buying Premium for zone redundancy on a
# service whose successor includes it for less.
check_contains "it steers away from the Premium upsell" "$redis_body" "NOT buy the"

check_contains "a new autoscale configuration creates no cache" "$src" \
  'SETTINGS+=("enable_managed_redis = false")'

printf '\nBoth new steps are actually wired into the wizard flow\n'
main_body="$(sed -n '/^main() {/,/^}/p' <<<"$src")"
check_contains "pick_key_vault_name runs" "$main_body" "pick_key_vault_name"
# Sizing was previously never asked, so every deployment silently took the
# module default -- which on Azure is now a BURSTABLE size chosen for
# deployability rather than capacity. An organisation sizing for real campaign
# load has to be given the choice, and told what burstable means.
check_contains "pick_node_size runs"       "$main_body" "pick_node_size"
size_body="$(sed -n '/^pick_node_size() {/,/^}/p' <<<"$src")"
check_contains "sizing offers the pilot rung"          "$size_body" "Pilot - 2 vCPU"
check_contains "sizing offers the purchasable rung"    "$size_body" "Organisational - 8 vCPU"
check_contains "sizing warns that B-series is burstable" "$size_body" "BURSTABLE"
check_contains "sizing links the pricing page"         "$size_body" "hailbytes.com/pricing"
check_contains "sizing costs by node COUNT, not per node" "$size_body" "metered vCPUs"
check_contains "sizing reaches the generated config"   "$src" "vm_size = \\\"\${NODE_SIZE}"
check_contains "sizing reaches the AWS config too"     "$src" "instance_type = \\\"\${NODE_SIZE}"
# Every size the wizard offers must be one the module ACCEPTS, or the plan
# refuses a choice the wizard just made. That used to be a grep for the size in
# an enumerated allowlist; the allowlist is gone, replaced by a shape check
# (any Standard_* size with 2+ vCPU), so this applies the same rule the module
# applies instead of grepping for a list that no longer exists.
#
# Keeping the check matters more than how it is spelled: the failure it guards
# against is a wizard that offers something terraform then rejects, which reads
# to the operator as the tool contradicting itself.
#
# The size list is READ OUT OF deploy.sh rather than typed here. It used to be a
# literal, and the moment the ladder changed the loop went on checking sizes the
# wizard no longer offers -- passing while testing nothing, which is worse than
# failing.
offered="$(sed -n '/^  if \[ "$CLOUD" = azure \]; then$/,/^    esac$/p' "${REPO}/quickstart/deploy.sh" \
           | sed -n 's/.*NODE_SIZE="\(Standard_[A-Za-z0-9_]*\)".*/\1/p')"
if [ -z "$offered" ]; then
  printf '  FAIL could not read the Azure size ladder out of deploy.sh\n'; fail=$((fail+1))
fi
for sz in $offered; do
  body="${sz#Standard_}"
  head="$(printf '%s' "$body" | sed -n 's/^\([A-Za-z]*\)[0-9].*/\1/p')"
  vcpu="$(printf '%s' "$body" | sed -n 's/^[A-Za-z]*\([0-9]*\).*/\1/p')"
  if [ -n "$head" ] && [ -n "$vcpu" ] && [ "$vcpu" -ge 2 ] 2>/dev/null; then
    printf '  ok   offered size %s satisfies the module vm_size rule\n' "$sz"
    pass=$((pass+1))
  else
    printf '  FAIL offered size %s would be refused by the module\n' "$sz"
    fail=$((fail+1))
  fi
done
# The Pilot rung and the module default must be the SAME size. The wizard
# labels that rung "THE DEFAULT"; if the module disagrees, a plain
# `terraform apply` silently gets a different shape than the wizard promised,
# and the preflight checks the wrong quota pool on the way there.
mod_default="$(sed -n '/^variable "vm_size"/,/^}/p' "${REPO}/modules/ha-hot-hot/azure/variables.tf" \
               | sed -n 's/^  default     = "\(.*\)"$/\1/p' | head -1)"
wiz_default="$(printf '%s\n' $offered | head -1)"
pre_default="$(sed -n 's/^VM_SKU="${HB_VM_SIZE:-\(.*\)}"$/\1/p' "${REPO}/quickstart/preflight-azure.sh" | head -1)"
if [ -n "$mod_default" ] && [ "$mod_default" = "$wiz_default" ] && [ "$mod_default" = "$pre_default" ]; then
  printf '  ok   wizard, module and preflight agree the default is %s\n' "$mod_default"
  pass=$((pass+1))
else
  printf '  FAIL default disagrees: module=%s wizard=%s preflight=%s\n' \
    "${mod_default:-<unread>}" "${wiz_default:-<unread>}" "${pre_default:-<unread>}"
  fail=$((fail+1))
fi

# And the module must no longer carry an enumerated list, or the two designs
# fight: the wizard would offer a valid size that a stale list rejects.
if grep -q 'contains(\[' "${REPO}/modules/ha-hot-hot/azure/variables.tf" \
     && sed -n '/^variable "vm_size"/,/^}/p' "${REPO}/modules/ha-hot-hot/azure/variables.tf" | grep -q 'contains(\['; then
  printf '  FAIL vm_size still uses an enumerated allowlist\n'; fail=$((fail+1))
else
  printf '  ok   vm_size validates by shape, not by a hand-written list\n'; pass=$((pass+1))
fi
# The IPv6 trap: an address from a dual-stack curl with /32 allows nobody.
check_contains "admin CIDR lookup forces IPv4" "$src" "curl -4 -fsS"
check_contains "warn_about_redis_retirement runs" "$main_body" "warn_about_redis_retirement"
check_contains "key_vault_name reaches the generated config" "$src" "key_vault_name = "

printf '\nTerraform state survives the session that created it\n'
# The wizard used to run `terraform init` with no backend, leaving state in
# $HOME. An ephemeral Azure Cloud Shell session discards that directory, and
# the deployment then runs with nothing describing it -- recoverable only by
# importing every resource by hand (docs/AZURE_STATE_RECOVERY.md).
sb_body="$(sed -n '/^pick_state_backend() {/,/^# The cache this deploys/p' <<<"$src")"
check_contains "the wizard offers a remote backend"   "$sb_body" "Store Terraform state remotely"
check_contains "and says why the local default bites" "$sb_body" "ephemeral session discards it"
check_contains "declining still gets a backup instruction" "$sb_body" "terraform.tfstate"
check_contains "the wizard asks before the apply"     "$main_body" "pick_state_backend"

# Order matters: the backend has to exist before init, or the first state write
# lands locally and has to be migrated afterwards.
check_contains "bootstrap runs from write_config, before init" "$wc_body" "bootstrap-state-azure.sh"
check_contains "and a failure is survivable, not fatal"        "$wc_body" "Continue with local state?"

# .gitignore used to be written ONLY in the external-db branch, so every other
# deployment got a directory with state and .terraform and no .gitignore at all.
gitignore_line="$(grep -n "printf 'secrets.auto.tfvars" <<<"$src" | head -1)"
if [[ -n "$gitignore_line" ]] && [[ "$wc_body" == *"Unconditional:"* ]]; then
  printf '  ok   .gitignore is written for every deployment, not just external-db\n'; pass=$((pass+1))
else
  printf '  FAIL .gitignore is still conditional on the database mode\n'; fail=$((fail+1))
fi

printf '\nThe state bootstrap script itself\n'
BOOTSTRAP="${REPO}/quickstart/bootstrap-state-azure.sh"
if [[ -x "$BOOTSTRAP" ]]; then
  printf '  ok   bootstrap-state-azure.sh is executable\n'; pass=$((pass+1))
else
  printf '  FAIL bootstrap-state-azure.sh is missing or not executable\n'; fail=$((fail+1))
fi
# --print-only creates nothing, so this needs no Azure and no credentials.
bt="$("$BOOTSTRAP" --print-only --account hbtfstatetest --key demo.tfstate 2>&1)"
check_contains "it emits an azurerm backend block" "$bt" 'backend "azurerm"'
check_contains "with the account it was given"     "$bt" 'storage_account_name = "hbtfstatetest"'
check_contains "and the state key it was given"    "$bt" 'key                  = "demo.tfstate"'
# Shared keys are disabled on the account it creates, so Entra auth is not
# optional -- a backend block without it fails init with a 403 that names the
# container rather than the cause.
check_contains "and Entra auth, since shared keys are off" "$bt" "use_azuread_auth = true"
bs="$(cat "$BOOTSTRAP")"
check_contains "the account disables shared keys"  "$bs" "--allow-shared-key-access false"
check_contains "and blocks public blob access"     "$bs" "--allow-blob-public-access false"
check_contains "versioning is enabled for rollback" "$bs" "--enable-versioning true"
check_contains "the state group gets a delete lock" "$bs" "CanNotDelete"
# An Owner of the subscription is NOT a data-plane reader on a storage account.
check_contains "the running identity is granted the data role" "$bs" "Storage Blob Data Contributor"
check_contains "and propagation delay is retried, not failed" "$bs" "propagate"

printf '\nThe generated configuration is complete, for every product, cloud and tier\n'
# The wizard wrote a module block without its required network inputs, with
# arguments the autoscale modules do not have, and with no provider or region.
# Every path through it ended in a failed plan. These check the generated
# arguments against the module they are for. A few small files stay in the
# system temp directory afterwards.
GEN="$(mktemp -d)"
printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA t@t\n' > "${GEN}/key.pub"
export HAILBYTES_MODULE_SOURCE="$REPO"
REGION=eu-west-1 ALLOWED_CIDR="203.0.113.10/32" PHISH_OPEN=true RESOURCE_GROUP=rg-test RG_EXISTS=false
ADMIN_USER=hbadmin SSH_KEY_FILE="${GEN}/key.pub" MIN_COUNT=2 MAX_COUNT=4 REPLICAS=1 APPGW=false
MARKETPLACE_LATEST="" KEY_VAULT_NAME="" STATE_BACKEND=false
EXT_DB_HOST=db.example.com EXT_DB_PORT=5432 EXT_DB_NAME=hailbytes EXT_DB_USER=hailbytes
EXT_DB_PASS='p"a\s${s}%{x}'

wizard_config() {  # wizard_config <product> <cloud> <tier> <db_mode> -> writes $WORKDIR/main.tf
  PRODUCT="$1" CLOUD="$2" TIER="$3" DB_MODE="$4"
  NODE_SIZE=m6i.large; [ "$CLOUD" = azure ] && NODE_SIZE=Standard_D2s_v3
  WORKDIR="${GEN}/$1-$2-$3${4:+-$4}"
  build_settings
  write_config >/dev/null 2>&1
}
required_vars() {  # variables of a module that have no default
  tr -d '\r' < "$1" | awk '/^variable "/{split($0,a,"\""); v=a[2]; d=0} /^  default[ ]*=/{d=1} /^}/{if(v!=""&&!d)print v; v=""}'
}
for product in sat asm; do for cloud in aws azure; do for shape in single: ha: ha:external autoscale:; do
  tier="${shape%%:*}" db="${shape#*:}"
  wizard_config "$product" "$cloud" "$tier" "$db"
  label="${product}-${cloud}-${tier}${db:+ (${db} database)}"
  vars="${REPO}/modules/$(module_path)/variables.tf"
  given="$(printf '%s\n' "${SETTINGS[@]}" | grep -v '^#' | sed 's/ *=.*//' | sort)"
  known="$(sed -n 's/^variable "\([^"]*\)".*/\1/p' "$vars" | sort)"
  check "${label}: every argument exists in the module" "$(comm -23 <(echo "$given") <(echo "$known") | xargs)" ""
  check "${label}: every required argument is set" "$(comm -13 <(echo "$given") <(required_vars "$vars" | sort) | xargs)" ""
  check_contains "${label}: the chosen size is used" "$given" "$([ "$cloud" = azure ] && echo vm_size || echo instance_type)"
  check_contains "${label}: the chosen region is used" "$(cat "${WORKDIR}/main.tf")" '"eu-west-1"'
  check_contains "${label}: the console output exists in the module" \
    "$(cat "${REPO}/modules/$(module_path)/outputs.tf")" "output \"$(endpoint_output)\""
  if [ "$cloud-$tier" = aws-autoscale ]; then
    check_contains "${label}: the network has the three zones the module requires" "$(cat "${WORKDIR}/main.tf")" "az_count"
  fi
  # Optional, because CI's job for this suite has no providers to install.
  if [ -n "${HB_TEST_TERRAFORM:-}" ]; then
    tf_rc=0
    ( cd "$WORKDIR" && terraform init -backend=false -input=false && terraform validate -no-color ) > "${GEN}/tf.log" 2>&1 || tf_rc=$?
    check "${label}: terraform validate accepts it" "$tf_rc" "0"
    grep -A8 Error "${GEN}/tf.log"
  fi
done; done; done

# The password reaches the module through a declared variable, escaped.
wizard_config sat aws ha external
check_contains "the external password is declared as a variable" "$(cat "${WORKDIR}/main.tf")" 'variable "external_db_password"'
check_contains "a password with quotes and a template marker survives as written" \
  "$(cat "${WORKDIR}/secrets.auto.tfvars")" 'external_db_password = "p\"a\\s$${s}%%{x}"'
RG_EXISTS=true; wizard_config sat azure ha ""
check "an existing resource group is read, not created" "$(grep -c '^resource "azurerm_resource_group"' "${WORKDIR}/main.tf")" "0"
RG_EXISTS=false
unset HAILBYTES_MODULE_SOURCE
MODULE_REF=0123456789012345678901234567890123456789
check_contains "the module source is pinned to a commit" "$(module_source sat-aws-ha)" "//modules/sat-aws-ha?ref=0123456789"

printf '\nAdmin address handling\n'
check "a bare address gets /32"       "$(normalize_cidr 203.0.113.10)" "203.0.113.10/32"
check "a range is kept"               "$(normalize_cidr ' 203.0.113.0/24 ')" "203.0.113.0/24"
for bad in "" 203.0.113 300.1.1.1 2001:db8::1 10.0.0.0/8/32 0.0.0.0/0 10.0.0.0/33; do
  check "'${bad}' is refused" "$(normalize_cidr "$bad" || echo refused)" "refused"
done
PRODUCT=asm
check "in a Cloud Shell its own address is not offered as yours" \
  "$( (curl() { echo 198.51.100.1; }; ACC_CLOUD=x; pick_admin_cidr) </dev/null 2>&1 | grep -c '198.51.100.1')" "0"

printf '\nA failed run explains itself, and a rerun carries on\n'
# set -e used to end the script at the failed pipeline, before the explanation.
out="$(
  set -euo pipefail
  WORKDIR="${GEN}/failing"; mkdir -p "$WORKDIR"; PRODUCT=sat TIER=ha
  terraform() { case "$1" in apply) echo "Error: boom"; return 1 ;; *) return 0 ;; esac; }
  explain_or_tell() { echo "EXPLAINED $1"; }
  run_plan_and_apply <<<"APPLY" 2>&1
)" || true
check_contains "a failed apply is explained" "$out" "EXPLAINED apply.log"
check_contains "and says that running again continues" "$out" "continues from where it stopped"
out="$(
  set -euo pipefail
  WORKDIR="${GEN}/failing"; PRODUCT=sat TIER=ha
  terraform() { [ "$1" != plan ]; }
  explain_or_tell() { echo "EXPLAINED $1"; }
  run_plan_and_apply </dev/null 2>&1
)" || true
check_contains "a failed plan is explained too" "$out" "EXPLAINED plan.log"

mkdir -p "${GEN}/rerun"; echo 'source = "x//modules/asm-aws-ha"' > "${GEN}/rerun/main.tf"
out="$(
  set -euo pipefail
  WORKDIR="${GEN}/rerun" HAILBYTES_CLOUD=aws
  check_prereqs() { :; }
  run_plan_and_apply() { echo "RESUMED ${PRODUCT}"; }
  main <<<"y" 2>&1
)" || true
check_contains "a second run carries on with the first one's config" "$out" "RESUMED asm"
check_contains "and does not rewrite it" "$(cat "${GEN}/rerun/main.tf")" 'x//modules/asm-aws-ha'
check "no answer ends the wizard instead of looping" \
  "$( (choose "Pick" "a|a" "b|b") </dev/null >/dev/null 2>&1; echo "$?")" "1"
check_contains "the newest Active image is pinned, not element 0" "$src" "sort -V | tail -1"

printf '\nTerraform install for AWS CloudShell\n'
tfdir="${GEN}/tfinstall"; mkdir -p "$tfdir"
tfzip="terraform_${TERRAFORM_VERSION}_linux_amd64.zip"
printf '#!/bin/sh\necho fake-terraform\n' > "${tfdir}/terraform"; chmod +x "${tfdir}/terraform"
(cd "$tfdir" && zip -q "$tfzip" terraform && sha256sum "$tfzip" > good.sums)
echo "0000000000000000000000000000000000000000000000000000000000000000  ${tfzip}" > "${tfdir}/bad.sums"
: > "${tfdir}/empty.sums"
fake_download() {  # fake_download <sums file> ; prints "<rc> <installed?>"
  local sums="$1"
  (
    HOME="${tfdir}/home-${sums}"; mkdir -p "$HOME"
    curl() {  # curl -fsSL -o <dest> <url>
      case "$4" in
        *SHA256SUMS) cp "${tfdir}/${sums}" "$3" ;;
        *) cp "${tfdir}/${tfzip}" "$3" ;;
      esac
    }
    install_terraform >/dev/null 2>&1; rc=$?
    [ -x "${HOME}/bin/terraform" ] && echo "$rc installed" || echo "$rc absent"
  )
}
check "a download matching its checksum is installed" "$(fake_download good.sums)" "0 installed"
check "a download failing its checksum is not installed" "$(fake_download bad.sums)" "1 absent"
check "a checksum list without the file installs nothing" "$(fake_download empty.sums)" "1 absent"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
