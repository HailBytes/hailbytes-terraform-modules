#!/usr/bin/env bash
#
# HailBytes guided deployment — AWS and Azure Cloud Shell.
#
#   Azure:  bash <(curl -fsSL https://raw.githubusercontent.com/HailBytes/hailbytes-terraform-modules/main/quickstart/deploy.sh)
#   AWS:    same command; the script detects which Cloud Shell it is in.
#
# What it does, in order:
#   1. Detects the cloud and checks the tools it needs are present.
#   2. Checks whether you have an active Marketplace subscription for the
#      product, and links the listing if you don't.
#   3. Asks how you want to deploy — product, tier, region, database backend —
#      warning explicitly before any answer that changes the bill materially.
#   4. Writes a root module (the network and the product), shows you the plan,
#      and applies only after you type the confirmation.
#
# Interrupted, or the apply failed? Run it again. It finds the configuration it
# wrote last time and carries on with it instead of asking everything again.
#
# It never applies anything without showing you a plan first, and it never
# picks a billing-relevant option for you silently.
#
# This script is MPL-2.0 like the rest of the repo. The VM images it deploys
# are commercial software billed through AWS or Azure Marketplace.

set -euo pipefail

REPO_GIT="github.com/HailBytes/hailbytes-terraform-modules"
WORKDIR="${HAILBYTES_WORKDIR:-$HOME/hailbytes-deploy}"

# Marketplace listings, so we can send someone straight to the subscribe page.
AZURE_PUBLISHER="lcmcon1687976613543"
declare -A AZURE_OFFER=( [sat]="gophish-phishing-simulator" [asm]="hardened_ubuntu_with_rengine" )
declare -A AZURE_LISTING=(
  [sat]="https://marketplace.microsoft.com/en-us/product/virtual-machines/lcmcon1687976613543.gophish-phishing-simulator"
  [asm]="https://marketplace.microsoft.com/en-us/product/virtual-machines/lcmcon1687976613543.hardened_ubuntu_with_rengine"
)
declare -A AWS_PRODUCT_CODE=( [sat]="d19hjbz3gakqdlonlf8twdmll" [asm]="1n57wg1f6735e30vj5fn420bp" )
declare -A AWS_LISTING=(
  [sat]="https://aws.amazon.com/marketplace/pp/prodview-yyk6iton3ghu4"
  [asm]="https://aws.amazon.com/marketplace/pp/prodview-66d5bswmbtfhs"
)

# The per-vCPU Marketplace meter. Used only to show the operator what their
# choices cost; billing itself is the cloud's, not ours.
RAW_BASE="https://raw.githubusercontent.com/hailbytes/hailbytes-terraform-modules/main"

# This script is normally run as `bash <(curl ...)`, so BASH_SOURCE is a pipe
# and there are no sibling files to call. resolve_helper echoes a runnable path
# for one of them: the local copy when the repo was cloned, otherwise a fetched
# temporary. Returns non-zero if neither is available, so a caller can degrade
# rather than die.
resolve_helper() {  # resolve_helper <name.sh> -> echoes a path
  local name="$1" here tmp
  here="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd || true)"
  if [ -n "$here" ] && [ -f "${here}/${name}" ]; then
    printf '%s\n' "${here}/${name}"
    return 0
  fi
  tmp="$(mktemp -t "hb-${name%.sh}.XXXXXX")" || return 1
  if curl -fsSL "${RAW_BASE}/quickstart/${name}" -o "$tmp" 2>/dev/null && [ -s "$tmp" ]; then
    chmod +x "$tmp"
    printf '%s\n' "$tmp"
    return 0
  fi
  rm -f "$tmp"
  return 1
}
METER_PER_VCPU_HOUR="0.24"

# ---------------------------------------------------------------------------
# Output helpers
# ---------------------------------------------------------------------------
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  B=$'\033[1m'; DIM=$'\033[2m'; R=$'\033[0m'
  RED=$'\033[31m'; GRN=$'\033[32m'; YLW=$'\033[33m'; CYN=$'\033[36m'
else
  B=''; DIM=''; R=''; RED=''; GRN=''; YLW=''; CYN=''
fi

say()  { printf '%s\n' "$*"; }
head2() { printf '\n%s%s%s\n' "$B" "$*" "$R"; }
ok()   { printf '%s✓%s %s\n' "$GRN" "$R" "$*"; }
warn() { printf '%s!%s %s\n' "$YLW" "$R" "$*"; }
die()  { printf '%s✗ %s%s\n' "$RED" "$*" "$R" >&2; exit 1; }
note() { printf '%s%s%s\n' "$DIM" "$*" "$R"; }

# A cost warning that the operator has to acknowledge. Everything that can
# multiply a bill goes through this, because "may increase usage costs" in a
# price list is not the same as seeing the number before you agree to it.
cost_warning() {
  local headline="$1"; shift
  printf '\n%s┌─ COST IMPACT ─────────────────────────────────────────────%s\n' "$YLW" "$R"
  printf '%s│%s %s\n' "$YLW" "$R" "$headline"
  local line
  for line in "$@"; do printf '%s│%s   %s\n' "$YLW" "$R" "$line"; done
  printf '%s└───────────────────────────────────────────────────────────%s\n' "$YLW" "$R"
}

ask() {  # ask <prompt> <default> -> echoes answer
  local prompt="$1" default="${2:-}" reply
  if [ -n "$default" ]; then
    read -r -p "$(printf '%s%s%s [%s]: ' "$CYN" "$prompt" "$R" "$default")" reply || true
    printf '%s' "${reply:-$default}"
  else
    read -r -p "$(printf '%s%s%s: ' "$CYN" "$prompt" "$R")" reply || true
    printf '%s' "$reply"
  fi
}

confirm() {  # confirm <prompt> ; default no
  local reply
  read -r -p "$(printf '%s%s%s [y/N]: ' "$CYN" "$1" "$R")" reply || true
  [[ "${reply,,}" == y* ]]
}

choose() {  # choose <prompt> <opt1> <opt2> ... -> echoes chosen option
  local prompt="$1"; shift
  local opts=("$@") i reply
  printf '\n%s%s%s\n' "$B" "$prompt" "$R" >&2
  for i in "${!opts[@]}"; do printf '  %s%d)%s %s\n' "$CYN" $((i+1)) "$R" "${opts[$i]%%|*}" >&2; done
  while true; do
    # No input left means nobody is there to answer; asking again never ends.
    read -r -p "$(printf 'Choice [1-%d]: ' "${#opts[@]}")" reply >&2 || die "No answer to read. Run this in an interactive shell: bash <(curl -fsSL URL), not curl URL | bash."
    if [[ "$reply" =~ ^[0-9]+$ ]] && (( reply >= 1 && reply <= ${#opts[@]} )); then
      printf '%s' "${opts[$((reply-1))]}"
      return
    fi
    printf 'Enter a number between 1 and %d.\n' "${#opts[@]}" >&2
  done
}

# ---------------------------------------------------------------------------
# 1. Detect the cloud and check prerequisites
# ---------------------------------------------------------------------------
detect_cloud() {
  if [ -n "${HAILBYTES_CLOUD:-}" ]; then printf '%s' "$HAILBYTES_CLOUD"; return; fi
  if [ -n "${AZUREPS_HOST_ENVIRONMENT:-}" ] || [ -n "${ACC_CLOUD:-}" ]; then printf 'azure'; return; fi
  if [ -n "${AWS_EXECUTION_ENV:-}" ] || [ -n "${AWS_REGION:-}" ] || [ -d /aws/mde ]; then printf 'aws'; return; fi
  if command -v az >/dev/null 2>&1 && ! command -v aws >/dev/null 2>&1; then printf 'azure'; return; fi
  if command -v aws >/dev/null 2>&1 && ! command -v az >/dev/null 2>&1; then printf 'aws'; return; fi
  printf 'unknown'
}

# AWS CloudShell ships no Terraform (Azure Cloud Shell does). Same version and
# place as docs/AWS_MSSP_RUNBOOK.md, Step 1: ~/bin persists between sessions.
TERRAFORM_VERSION="1.13.3"

install_terraform() {
  local base="https://releases.hashicorp.com/terraform/${TERRAFORM_VERSION}"
  local zip="terraform_${TERRAFORM_VERSION}_linux_amd64.zip" tmp rc=0
  tmp="$(mktemp -d)" || return 1
  { curl -fsSL -o "${tmp}/${zip}" "${base}/${zip}" \
      && curl -fsSL -o "${tmp}/sums" "${base}/terraform_${TERRAFORM_VERSION}_SHA256SUMS" \
      && (cd "$tmp" && grep " ${zip}\$" sums | sha256sum -c --status -) \
      && mkdir -p "${HOME}/bin" \
      && unzip -oq "${tmp}/${zip}" terraform -d "${HOME}/bin"; } || rc=1
  rm -f "${tmp}/${zip}" "${tmp}/sums"
  rmdir "$tmp" 2>/dev/null || true
  return "$rc"
}

check_prereqs() {
  local cloud="$1" missing=()
  PATH="${PATH}:${HOME}/bin"   # where an earlier run installed it
  if [ "$cloud" = aws ] && [ "$(uname -m)" = x86_64 ] && ! command -v terraform >/dev/null 2>&1; then
    warn "Terraform is not installed. AWS CloudShell does not include it."
    if confirm "Download Terraform ${TERRAFORM_VERSION} from releases.hashicorp.com into ~/bin?"; then
      install_terraform || die "Could not install Terraform. See docs/AWS_MSSP_RUNBOOK.md, Step 1."
      note 'To run terraform yourself in this shell afterwards: export PATH="$PATH:$HOME/bin"'
    fi
  fi
  command -v terraform >/dev/null 2>&1 || missing+=("terraform")
  command -v git >/dev/null 2>&1        || missing+=("git")
  if [ "$cloud" = azure ]; then
    command -v az >/dev/null 2>&1 || missing+=("az")
  else
    command -v aws >/dev/null 2>&1 || missing+=("aws")
  fi
  if [ "${#missing[@]}" -gt 0 ]; then
    die "Missing required tools: ${missing[*]}
   Azure Cloud Shell ships all of these. AWS CloudShell ships all but
   Terraform: docs/AWS_MSSP_RUNBOOK.md, Step 1. Elsewhere, install them and
   re-run."
  fi
  ok "terraform $(terraform version -json 2>/dev/null | grep -o '\"terraform_version\":\"[^\"]*' | cut -d'\"' -f4 || echo present)"

  if [ "$cloud" = azure ]; then
    az account show >/dev/null 2>&1 || die "Not signed in to Azure. Run: az login"
    AZ_SUB_ID="$(az account show --query id -o tsv)"
    AZ_SUB_NAME="$(az account show --query name -o tsv)"
    ok "Azure subscription: ${AZ_SUB_NAME} (${AZ_SUB_ID})"
  else
    aws sts get-caller-identity >/dev/null 2>&1 || die "No usable AWS credentials. Run: aws configure"
    AWS_ACCOUNT="$(aws sts get-caller-identity --query Account --output text)"
    ok "AWS account: ${AWS_ACCOUNT}"
  fi
}

# ---------------------------------------------------------------------------
# 2. Marketplace subscription check
# ---------------------------------------------------------------------------
# Neither cloud exposes a clean "am I subscribed?" API to a normal caller, so
# we do the best available proxy: on Azure, try to read the image version (an
# unsubscribed offer returns nothing); on AWS, try to resolve the AMI by
# product code. Either way, an inconclusive answer prints the listing link and
# asks rather than blocking.
check_marketplace_subscription() {
  local cloud="$1" product="$2" region="$3"

  head2 "Marketplace subscription"
  if [ "$cloud" = azure ]; then
    local offer="${AZURE_OFFER[$product]}" found=""
    note "Checking for a published image version of ${AZURE_PUBLISHER}/${offer} in ${region}…"
    # Newest version that is not scheduled for deprecation. This used to take
    # element 0 of an unsorted list, which is usually the OLDEST version, and
    # then pin it into main.tf.
    found="$(az vm image list --publisher "$AZURE_PUBLISHER" --offer "$offer" --sku standard-v2 \
               --location "$region" --all \
               --query "[?imageDeprecationStatus.imageState=='Active'].version" -o tsv 2>/dev/null \
             | tr -d '\r' | sort -V | tail -1 || true)"
    if [ -n "$found" ] && [ "$found" != "None" ]; then
      ok "Image visible in ${region} (latest: ${found})"
      MARKETPLACE_LATEST="$found"
      return 0
    fi
    warn "Could not see a published image for this offer in ${region}."
    say ""
    say "That usually means one of two things:"
    say "  • the subscription has not accepted the Marketplace terms yet, or"
    say "  • the offer is not available in ${region}."
    say ""
    say "  Subscribe here: ${B}${AZURE_LISTING[$product]}${R}"
    say ""
    note "The module accepts terms for you on apply (accept_marketplace_terms = true),"
    note "which needs your account to be allowed to accept legal terms. If apply fails"
    note "with a terms error, accept them once from the listing page above and re-run."
  else
    local code="${AWS_PRODUCT_CODE[$product]}" ami=""
    note "Checking for an AMI with product code ${code} in ${region}…"
    ami="$(aws ec2 describe-images --owners aws-marketplace --region "$region" \
             --filters "Name=product-code,Values=${code}" \
             --query 'reverse(sort_by(Images,&CreationDate))[0].ImageId' \
             --output text 2>/dev/null || true)"
    if [ -n "$ami" ] && [ "$ami" != "None" ]; then
      ok "AMI visible in ${region}: ${ami}"
      MARKETPLACE_LATEST="$ami"
      return 0
    fi
    warn "Could not resolve an AMI for this product code in ${region}."
    say ""
    say "  Subscribe here: ${B}${AWS_LISTING[$product]}${R}"
    say ""
    note "AWS requires an accepted subscription before the AMI becomes visible to"
    note "your account. Subscribe, wait a minute, then re-run this script."
  fi

  if ! confirm "Continue anyway?"; then
    die "Stopped. Subscribe to the listing above, then re-run."
  fi
}

# ---------------------------------------------------------------------------
# 3. Cloud account prerequisites (resource providers / service-linked roles)
# ---------------------------------------------------------------------------
# Both clouds gate a class of first-time resource creation behind an
# account-level activation step that a least-privilege deploying identity may
# not be allowed to perform -- and it fails LATE, mid-apply, after some
# resources already exist, with an error that names an API version rather
# than the real cause.
#
# Azure: resource providers. The modules set resource_provider_registrations
# = "none" (see SECURITY-DEFAULTS.md), so nothing is registered automatically.
# AWS has no equivalent concept, but RDS, ElastiCache and Elastic Load
# Balancing each depend on a one-time, account-level service-linked role that
# AWS normally creates for you silently on first use -- PROVIDED the calling
# identity holds iam:CreateServiceLinkedRole, which a narrowly-scoped deploy
# role may not.
#
# KEEP IN SYNC WITH quickstart/preflight-azure.sh's COMMON_PROVIDERS /
# HA_ONLY_PROVIDERS and quickstart/preflight-aws.sh's SLR list --
# quickstart/tests/deploy_test.sh asserts the Azure list matches.
azure_providers_for_tier() {  # azure_providers_for_tier <tier> -> one per line
  printf '%s\n' Microsoft.Compute Microsoft.Network Microsoft.Storage \
    Microsoft.ManagedIdentity Microsoft.MarketplaceOrdering \
    Microsoft.Insights Microsoft.OperationalInsights Microsoft.KeyVault
  [ "$1" = single ] && return 0
  printf '%s\n' Microsoft.DBforPostgreSQL Microsoft.Cache
}

# AWS analogue of the list above: the service principal each required
# service-linked role is created under, one per line. Empty for the
# single-VM tier -- it creates no RDS/ElastiCache/ELB, and the DLM execution
# role it does create is an ordinary IAM role the module creates itself, not
# a service-linked role, so DLM needs no entry here.
aws_service_linked_roles_for_tier() {  # aws_service_linked_roles_for_tier <tier>
  [ "$1" = single ] && return 0
  printf '%s\n' rds.amazonaws.com elasticache.amazonaws.com elasticloadbalancing.amazonaws.com
  [ "$1" = autoscale ] && printf '%s\n' autoscaling.amazonaws.com
  return 0
}

aws_slr_exists() {  # aws_slr_exists <service-principal>
  local svc="$1" found
  found="$(aws iam list-roles --path-prefix "/aws-service-role/${svc}/" \
             --query 'Roles[0].RoleName' --output text 2>/dev/null || true)"
  [ -n "$found" ] && [ "$found" != "None" ]
}

check_cloud_prerequisites() {
  local cloud="$1" tier="$2"
  head2 "Cloud account prerequisites"

  if [ "$cloud" = azure ]; then
    local ns state to_register=() unreadable=()
    while IFS= read -r ns; do
      state="$(az provider show --namespace "$ns" --query registrationState -o tsv 2>/dev/null || true)"
      if [ -z "$state" ]; then
        unreadable+=("$ns"); continue
      fi
      [ "$state" = Registered ] || to_register+=("$ns")
    done < <(azure_providers_for_tier "$tier")

    if [ "${#unreadable[@]}" -gt 0 ]; then
      warn "Could not read registration state for: ${unreadable[*]}."
      note "That read is itself subscription-scoped, so a narrow role may lack it."
      note "If apply later fails with 'API version ... was not found for Microsoft.X', X is the cause."
    fi

    if [ "${#to_register[@]}" -eq 0 ]; then
      ok "All required resource providers are registered."
      return 0
    fi

    warn "Not yet registered: ${to_register[*]}"
    note "Registering a provider creates no resources and is not billable."
    if ! confirm "Register ${#to_register[@]} provider(s) now?"; then
      note "Skipping -- quickstart/preflight-azure.sh ${tier} does the same check standalone."
      note "Unregistered providers surface later as an apply failure, not a plan failure."
      return 0
    fi
    local ns2 failed=()
    for ns2 in "${to_register[@]}"; do
      if az provider register --namespace "$ns2" --wait >/dev/null 2>&1; then
        ok "registered ${ns2}"
      else
        failed+=("$ns2")
      fi
    done
    if [ "${#failed[@]}" -gt 0 ]; then
      die "Could not register: ${failed[*]}
   This needs */register/action at SUBSCRIPTION scope, which Contributor on a
   resource group does not include. Ask an Owner to run:
$(for ns2 in "${failed[@]}"; do printf '     az provider register --namespace %s --wait\n' "$ns2"; done)"
    fi
  else
    local svc missing=() failed=() out rc
    while IFS= read -r svc; do
      [ -z "$svc" ] && continue
      aws_slr_exists "$svc" || missing+=("$svc")
    done < <(aws_service_linked_roles_for_tier "$tier")

    if [ "${#missing[@]}" -eq 0 ]; then
      ok "All required service-linked roles already exist."
      return 0
    fi

    warn "Service-linked role not yet created for: ${missing[*]}"
    note "Creating a service-linked role creates no billable resource."
    if ! confirm "Create ${#missing[@]} service-linked role(s) now?"; then
      note "Skipping -- quickstart/preflight-aws.sh ${tier} does the same check standalone."
      note "A missing role surfaces later as an apply failure, not a plan failure."
      return 0
    fi
    for svc in "${missing[@]}"; do
      rc=0   # set -e would stop the wizard here, before it could say why
      out="$(aws iam create-service-linked-role --aws-service-name "$svc" 2>&1)" || rc=$?
      if [ "$rc" -eq 0 ] || aws_slr_exists "$svc"; then
        ok "service-linked role ready for ${svc}"
      else
        warn "${out}"
        failed+=("$svc")
      fi
    done
    if [ "${#failed[@]}" -gt 0 ]; then
      die "Could not create service-linked role(s) for: ${failed[*]}
   This needs iam:CreateServiceLinkedRole, which many least-privilege deploy
   roles do not include. Ask someone with IAM admin rights to run:
$(for svc in "${failed[@]}"; do printf '     aws iam create-service-linked-role --aws-service-name %s\n' "$svc"; done)"
    fi
  fi
}

# ---------------------------------------------------------------------------
# 4. Deployment questions
# ---------------------------------------------------------------------------
pick_product() {
  local c
  c="$(choose "Which product are you deploying?" \
    "HailBytes SAT — phishing simulation and security awareness training|sat" \
    "HailBytes ASM — attack surface management|asm")"
  PRODUCT="${c##*|}"
}

# The HA, database and replica figures in the cost warnings are Azure prices
# (AZURE_COST_SHAPES.md). AWS prices by instance class (COST_SHAPES.md), so an
# AWS deployment is pointed there instead of being shown Azure numbers.
db_price_line() {
  if [ "$CLOUD" = azure ]; then
    printf '%s' 'At the HA default that is about $321/month.'
  else
    printf '%s' 'Price it from its instance class in COST_SHAPES.md.'
  fi
}

replica_price_line() {
  if [ "$CLOUD" = azure ]; then
    local yearly
    yearly="$(awk "BEGIN{printf \"%.0f\", ${REPLICAS}*3858}")"
    printf '%s' "\$321/month each at the autoscale default size, so roughly \$${yearly}/year for ${REPLICAS}."
  else
    printf '%s' 'Price each one from its instance class in COST_SHAPES.md.'
  fi
}

pick_tier() {
  local c
  c="$(choose "Which deployment shape?" \
    "Single VM — one instance, local database. Dev, PoC, small org.|single" \
    "HA hot-hot — two instances across zones, managed database, shared cache.|ha" \
    "Unlimited scale — autoscaling instance group, managed database + read replicas.|autoscale")"
  TIER="${c##*|}"

  case "$TIER" in
    ha)
      if [ "$CLOUD" = azure ]; then
        cost_warning "HA is roughly 2.8x the all-in cost of a single VM." \
          "It is not 2x: HA adds a zone-redundant database (billed at 2x compute" \
          "AND 2x storage for the standby), a shared cache, and a load balancer." \
          "" \
          "At 2-vCPU instances in North Europe that is about \$1,432/month all-in" \
          "against \$514 for a single VM. See AZURE_COST_SHAPES.md for the" \
          "line-by-line breakdown and the levers that reduce it."
      else
        cost_warning "HA is roughly 2.8x the all-in cost of a single VM." \
          "It is not 2x: HA adds a zone-redundant database (billed at 2x compute" \
          "AND 2x storage for the standby), a shared cache, and a load balancer." \
          "" \
          "At 2-vCPU instances that is about \$1,215/month all-in against \$435 for" \
          "a single VM, at the list prices in COST_SHAPES.md. That file has the" \
          "line-by-line breakdown and the levers that reduce it."
      fi
      confirm "Understood — continue with HA?" || exit 0
      ;;
    autoscale)
      cost_warning "Autoscale is the most expensive shape, and its ceiling is set by you." \
        "The instance group defaults to a minimum of 3 instances, and every" \
        "instance meters at \$${METER_PER_VCPU_HOUR}/vCPU-hour on top of cloud costs." \
        "" \
        "The database also defaults to a zone-redundant primary PLUS 2 read" \
        "replicas. On a 3-instance deployment that is usually over-provisioned:" \
        "each replica is a full server, and dropping from 2 to 0 saves about" \
        "\$7,700/year with no change to the capacity you bought." \
        "" \
        "You will be asked for min/max instance counts and replica count next."
      confirm "Understood — continue with autoscale?" || exit 0
      ;;
  esac
}

pick_region() {
  local default_region
  if [ "$CLOUD" = azure ]; then default_region="northeurope"; else default_region="${AWS_REGION:-eu-west-1}"; fi
  REGION="$(ask "Region" "$default_region")"
  [ -n "$REGION" ] || die "A region is required."
}

pick_db_mode() {
  # The autoscale modules have no db_mode: the managed database is the only one.
  if [ "$TIER" = autoscale ]; then
    DB_MODE=""
    note "Autoscale always uses the managed, zone-redundant database. No decision needed."
    cost_warning "The managed database is usually the largest single line in the bill." \
      "Zone-redundant HA bills 2x compute and 2x storage, because the standby" \
      "is a full server. Storage can grow but never shrink."
    return
  fi

  # Only HA and autoscale have a database decision; single-vm uses the
  # database inside the image.
  if [ "$TIER" = single ]; then
    DB_MODE=""
    note "Single-VM uses the PostgreSQL instance inside the image. No database decision needed."
    return
  fi

  local managed_label vm_label
  if [ "$CLOUD" = azure ]; then
    managed_label="flexible_server"; vm_label="vm"
  else
    managed_label="rds"; vm_label="ec2"
  fi

  local c
  c="$(choose "How should the database be provisioned?" \
    "Managed, zone-redundant — recommended. Automated backups, point-in-time restore, automatic failover.|${managed_label}" \
    "Self-managed on a dedicated VM — you run PostgreSQL. No automated backups, no PITR, no failover.|${vm_label}" \
    "External — connect to a PostgreSQL server you already operate. We provision no database.|external")"
  DB_MODE="${c##*|}"

  case "$DB_MODE" in
    "$managed_label")
      cost_warning "The managed database is usually the largest single line in the bill." \
        "Zone-redundant HA bills 2x compute and 2x storage, because the standby" \
        "is a full server. $(db_price_line)" \
        "" \
        "Two things that are NOT savings, so you are not surprised later:" \
        "  • SameZone HA costs the same as ZoneRedundant — it trades SLA for" \
        "    latency, not price." \
        "  • Storage can grow but never shrink. Over-provisioning on day one is" \
        "    permanent for the life of the server." \
        "" \
        "Reserved capacity cuts database compute 40% (1yr) or 60% (3yr) and is" \
        "the single biggest lever. Ask your account team before you commit."
      ;;
    "$vm_label")
      cost_warning "A self-managed database VM is cheaper infrastructure AND a lower total." \
        "The database VM boots plain Canonical Ubuntu with apt-installed" \
        "PostgreSQL, not the HailBytes Marketplace image, so it does NOT carry" \
        "the per-vCPU meter. Only nodes running the Marketplace image meter." \
        "" \
        "You also give up automated backups, point-in-time restore, and" \
        "zone-redundant failover. Choose this for compliance or BYO-DBA reasons," \
        "not to save money."
      confirm "Understood — you will operate this database yourself?" || exit 0
      ;;
    external)
      cost_warning "External mode removes the database from your cloud bill entirely." \
        "Worth \$3,500-39,000/year depending on size — the largest single saving" \
        "available, and it costs HailBytes nothing, so we are happy to support it." \
        "" \
        "In exchange, availability, backups, point-in-time restore and patching" \
        "for the database become YOURS. The pre-patch routine will not snapshot a" \
        "server we do not own." \
        "" \
        "Do not choose this for a mission-critical HA deployment unless your" \
        "PostgreSQL is genuinely highly available."
      confirm "Understood — you will operate the database yourself?" || exit 0
      EXT_DB_HOST="$(ask "PostgreSQL host (resolvable from the workload subnet)")"
      [ -n "$EXT_DB_HOST" ] || die "External mode needs a host."
      EXT_DB_PORT="$(ask "PostgreSQL port" "5432")"
      { [[ "$EXT_DB_PORT" =~ ^[0-9]{1,5}$ ]] && (( 10#$EXT_DB_PORT >= 1 && 10#$EXT_DB_PORT <= 65535 )); } \
        || die "The PostgreSQL port must be a number from 1 to 65535, not '${EXT_DB_PORT}'."
      EXT_DB_NAME="$(ask "Database name (must already exist)" "hailbytes")"
      EXT_DB_USER="$(ask "Role to connect as (needs DDL rights — the app runs migrations)" "hailbytes")"
      read -r -s -p "$(printf '%sPassword for %s%s: ' "$CYN" "$EXT_DB_USER" "$R")" EXT_DB_PASS; echo
      [ -n "$EXT_DB_PASS" ] || die "External mode needs a password."
      ;;
  esac
}


explain_or_tell() {   # <logfile>
  local log="$1" e
  for e in ./explain.sh ./quickstart/explain.sh "${WORKDIR}/explain.sh"; do
    [ -x "$e" ] && { "$e" "$log" || true; return 0; }
  done
  warn "The apply failed. This says what to do about it, in one step:"
  note "  curl -fsSL ${RAW_BASE}/quickstart/explain.sh -o explain.sh"
  note "  bash explain.sh ${log}"
  note ""
  note "It is read-only -- no cloud credentials, no API calls, nothing changed."
  note "Most of these failures are a one-line change or a permission to request,"
  note "and it prints the exact text to forward to whoever administers the"
  note "subscription."
  return 0
}


# The wizard never asked about sizing, so every deployment silently took the
# module default. That default is now the SMALLEST shape the stack runs on --
# 2 vCPU, Standard_D2s_v3 on Azure -- chosen for one property: it is the size a
# subscription that has never asked for quota is most likely to be able to
# deploy today. Dsv3 is granted a non-zero default on most subscriptions;
# Dsv5 commonly sits at 0, which is what failed an apply twelve minutes in.
#
# Starting small is a deliberate trade and it has a cost worth stating out
# loud: changing vm_size later REPLACES the VM. On a two-node pair that is a
# rolling replacement, not an outage, but it is not free either. So the choice
# belongs in front of people rather than in a variable default nobody reads.
#
# The 2 and 4 rungs are Dsv3 for the quota reason above. 8 and 16 stay on Dsv5:
# anyone sizing there is running real campaign volume and is requesting quota
# regardless, and 8 vCPU is the published purchasable rung.
#
# Rungs are real Azure and AWS sizes; the module validates by shape (any
# Standard_* with 2+ vCPU), so anything offered here is accepted at plan time.
pick_node_size() {
  NODE_SIZE=""
  local answer vcpu
  answer="$(choose "How many vCPUs per application node?" \
    "Pilot - 2 vCPU. THE DEFAULT. Evaluation, demos and small rosters|2" \
    "Departmental - 4 vCPU. Steady multi-team use|4" \
    "Organisational - 8 vCPU. The published purchasable rung|8" \
    "Larger - 16 vCPU|16")"
  vcpu="${answer##*|}"

  if [ "$CLOUD" = azure ]; then
    case "$vcpu" in
      2)  NODE_SIZE="Standard_D2s_v3"  ;;
      4)  NODE_SIZE="Standard_D4s_v3"  ;;
      8)  NODE_SIZE="Standard_D8s_v5"  ;;
      16) NODE_SIZE="Standard_D16s_v5" ;;
    esac
  else
    case "$vcpu" in
      2)  NODE_SIZE="m6i.large"    ;;
      4)  NODE_SIZE="m6i.xlarge"   ;;
      8)  NODE_SIZE="m6i.2xlarge"  ;;
      16) NODE_SIZE="m6i.4xlarge"  ;;
    esac
  fi
  ok "Each application node will be ${NODE_SIZE} (${vcpu} vCPU)."

  # Say the migration cost before the choice is made, not after. Azure replaces
  # the VM on a vm_size change, so "start small and grow" is not free -- on the
  # HA pair it is a rolling replacement, on a single VM it is downtime.
  note "Changing this later REPLACES the VM. On the HA pair that is a rolling"
  note "replacement one node at a time; on a single VM it is downtime. Pick the"
  note "size you expect to run at, not the smallest one that starts."
  case "$vcpu" in
    2) note "2 vCPU is the smallest shape this stack runs on: the web tier, the"
       note "worker and the phishing server share it. Right for evaluation and"
       note "demos, and for the quota a fresh subscription actually has."
       ;;
  esac

  # Burstable has to be said out loud. It banks CPU credits while idle and
  # throttles to a fraction of a core once they are spent, which stays
  # invisible until a campaign is actually sending.
  case "$NODE_SIZE" in
    Standard_B*)
      warn "This is a BURSTABLE size: it banks CPU credits while idle and"
      warn "throttles to a fraction of a core once they are spent."
      note "Fine for evaluation and steady low load. For sustained campaign"
      note "sending choose 8 vCPU or more, which are not burstable."
      note "B-series is no longer the default: Standard_D2s_v3 gets the same"
      note "deploys-first-time property from the Dsv3 quota pool without being"
      note "burstable. B-series stays selectable for anyone who wants it."
      ;;
  esac

  # The bill is the per-node size TIMES the node count, which is the part
  # people get wrong.
  local nodes=1
  [ "$TIER" = ha ] && nodes=2
  [ "$TIER" = autoscale ] && nodes="${MIN_COUNT:-2}"
  local total=$(( vcpu * nodes ))
  cost_warning "The HailBytes software meters per vCPU-hour, across every node." \
    "${nodes} node(s) x ${vcpu} vCPU = ${total} metered vCPUs, roughly" \
    "\$$(awk "BEGIN{printf \"%.0f\", ${total}*730*${METER_PER_VCPU_HOUR}}")/month for the software alone," \
    "before any cloud infrastructure charges." \
    "" \
    "Sizing guidance and what each tier expects:" \
    "  https://hailbytes.com/pricing"
  confirm "Keep ${NODE_SIZE}?" || pick_node_size
}

pick_scale_knobs() {
  [ "$TIER" = autoscale ] || return 0
  MIN_COUNT="$(ask "Minimum instances" "2")"
  [[ "$MIN_COUNT" =~ ^[1-9][0-9]*$ ]] || die "The minimum must be a whole number of 1 or more, not '${MIN_COUNT}'."
  MAX_COUNT="$(ask "Maximum instances the autoscaler may reach" "$MIN_COUNT")"
  [[ "$MAX_COUNT" =~ ^[1-9][0-9]*$ ]] && [ "$MAX_COUNT" -ge "$MIN_COUNT" ] \
    || die "The maximum must be a whole number, at least the minimum (${MIN_COUNT}), not '${MAX_COUNT}'."
  if [ "$MAX_COUNT" -gt "$MIN_COUNT" ] 2>/dev/null; then
    # vCPUs per node at the module default, which now differs by cloud: AWS is
    # still the 8-vCore training floor (m6i.2xlarge), Azure defaults to
    # Standard_B4ms (4 vCPU) because the Dsv5 quota pool is commonly 0 in a
    # fresh subscription. Quoting 8 for Azure would overstate the bill by
    # double, which is the wrong direction for a cost warning to be wrong in.
    local per_node=8
    [ "$CLOUD" = azure ] && per_node=4
    local extra=$(( (MAX_COUNT - MIN_COUNT) * per_node ))
    cost_warning "Autoscaling is enabled: max ${MAX_COUNT} instances." \
      "Scaling out meters every extra instance. At ${per_node} vCPU per instance that is" \
      "up to ${extra} additional metered vCPUs, roughly" \
      "\$$(awk "BEGIN{printf \"%.0f\", ${extra}*730*${METER_PER_VCPU_HOUR}}")/month on top of your baseline if it" \
      "sits at maximum." \
      "" \
      "Set max = min if you want a fixed-capacity deployment with no scaling" \
      "surprises. You can raise it later."
    confirm "Keep max at ${MAX_COUNT}?" || MAX_COUNT="$MIN_COUNT"
  fi

  if [ "${DB_MODE:-}" != external ]; then
    REPLICAS="$(ask "Database read replicas (0-5; the module default is 2)" "0")"
    [[ "$REPLICAS" =~ ^[0-5]$ ]] || die "Read replicas must be a whole number from 0 to 5, not '${REPLICAS}'."
    if [ "${REPLICAS:-0}" -gt 0 ] 2>/dev/null; then
      cost_warning "${REPLICAS} read replica(s) requested." \
        "Each replica is a full database server plus its own storage." \
        "$(replica_price_line)" \
        "" \
        "A 3-instance deployment rarely needs read replicas at all. They only" \
        "help if the application is configured to route reads to them."
      confirm "Keep ${REPLICAS} replica(s)?" || REPLICAS=0
    fi
  fi
}

pick_frontend() {
  [ "$TIER" = single ] && return 0
  [ "$CLOUD" = azure ] || return 0

  say ""
  note "By default the load balancer passes TCP 443 straight through to the VMs,"
  note "which present a self-signed certificate — browsers will warn on every visit."
  if confirm "Front the deployment with an Application Gateway (real TLS + optional WAF)?"; then
    APPGW=true
    cost_warning "Application Gateway is an additional fixed monthly cost." \
      "Standard_v2 is about \$187/month; with a WAF policy attached, WAF_v2 is" \
      "about \$336/month. That is 10-18x the Standard Load Balancer it sits in" \
      "front of, and the load balancer stays in the topology." \
      "" \
      "If you already run Azure Front Door or your own reverse proxy with a" \
      "valid certificate, point that at the deployment instead and answer no."
    confirm "Continue with Application Gateway?" || APPGW=false
    if [ "$APPGW" = true ]; then
      note "The gateway needs a PFX bundle and its own /24 subnet, which this wizard"
      note "cannot create for you. The first apply therefore comes up on the load"
      note "balancer. The gateway settings are in main.tf, commented out: fill them"
      note "in and run terraform apply again."
    fi
  else
    APPGW=false
  fi
}

warn_about_egress() {
  [ "$CLOUD" = azure ] || return 0
  say ""
  note "A NAT Gateway is created for outbound traffic — without one the VMs cannot"
  note "reach anything, including SMTP and OS updates. It costs about \$33/month plus"
  note "\$0.045/GB processed. That per-GB charge applies to traffic bound for Azure's"
  note "own services too, so the module adds service endpoints where it can."
}

# The Key Vault trap. Azure Key Vault names are globally unique, and this module
# creates the vault with purge protection and a 30-day soft-delete window
# (a disk encryption set requires purge protection, so it cannot be turned off).
# Destroy a deployment and re-create it under the same name inside 30 days and
# the apply fails, with no force-purge available — you wait, or you rename.
#
# The people running this wizard are exactly the people who will destroy and
# redeploy a PoC next week, so ask up front rather than let them find out.
pick_key_vault_name() {
  KEY_VAULT_NAME=""
  [ "$CLOUD" = azure ] || return 0
  [ "$TIER" = ha ] || [ "$TIER" = autoscale ] || return 0

  say ""
  head2 "Key Vault naming"
  warn "Azure Key Vault names are global, and this deployment's vault is created with"
  warn "purge protection and a 30-day soft-delete window that cannot be waived."
  note "If you destroy this deployment and re-create it under the same name within"
  note "30 days, the apply FAILS and cannot be forced. A unique name per attempt"
  note "avoids that entirely and costs nothing."

  if confirm "Is this a trial or PoC you might tear down and re-create?"; then
    # Date-stamped, since a wizard run is what identifies an attempt. 24-char
    # limit, alphanumerics only.
    local suffix
    suffix="$(date -u +%m%d%H%M)"
    KEY_VAULT_NAME="$(printf 'hb%s%s' "$PRODUCT" "$suffix" | cut -c1-24)"
    ok "Vault will be named ${KEY_VAULT_NAME} — unique to this run."
    note "Keep this value if you re-run terraform against the same deployment;"
    note "changing it later REPLACES the vault holding your database password."
  else
    note "Using the module's derived name. If you later need to rebuild from"
    note "scratch, set key_vault_name to something new in main.tf first."
  fi
}

# Where Terraform keeps its state. Asked, not assumed, because the answer
# creates billable resources in the customer's subscription -- but the default
# is yes, and the wording says why.
#
# This exists because the wizard's own default was the failure: init with no
# backend leaves state in $HOME, and an ephemeral Cloud Shell session discards
# it. The deployment then runs with nothing describing it, and re-adopting it
# means importing every resource by hand (docs/AZURE_STATE_RECOVERY.md).
pick_state_backend() {
  STATE_BACKEND=false

  if [ "$CLOUD" = aws ]; then
    say ""
    head2 "Terraform state"
    warn "Terraform records what it built in a state file. Without it, a later run"
    warn "cannot change or destroy this deployment -- it proposes to build a second one."
    note "Kept locally, that file lives in ${WORKDIR}. AWS CloudShell deletes a home"
    note "directory that has not been used for 120 days."
    if confirm "Store Terraform state remotely in an encrypted S3 bucket? (recommended)"; then
      STATE_BACKEND=true
      ok "The state bucket will be created before the first apply."
    else
      warn "State will stay in ${WORKDIR}. Keep a copy of ${WORKDIR}/terraform.tfstate."
    fi
    return 0
  fi

  say ""
  head2 "Terraform state"
  warn "Terraform records what it built in a state file. Without it, a later run"
  warn "cannot change or destroy this deployment -- it proposes to build a second one."
  note "Kept locally, that file lives in ${WORKDIR}. In Azure Cloud Shell that"
  note "directory only survives if your session has a storage account mounted;"
  note "an ephemeral session discards it when the session ends."
  note ""
  note "A remote backend puts the state in Azure Blob Storage instead: it survives"
  note "the session, it locks so two applies cannot collide, and versioning gives"
  note "you a rollback. Storage costs a few cents a month."

  if confirm "Store Terraform state remotely in Azure Blob Storage? (recommended)"; then
    STATE_BACKEND=true
    STATE_RG="$(ask "Resource group for the state account" "tfstate-rg")"
    ok "State will be created in ${STATE_RG} before the first apply."
  else
    warn "State will stay in ${WORKDIR}. Back it up before you close this session:"
    note "  cp ${WORKDIR}/terraform.tfstate ~/clouddrive/   # or off this machine entirely"
  fi
}

# Azure Cache for Redis is a service Microsoft has dated. Say so at deploy time,
# not after the customer has built a three-year plan on it.
warn_about_redis_retirement() {
  [ "$CLOUD" = azure ] || return 0
  [ "$TIER" = autoscale ] || return 0   # HA has not created a cache by default since #98

  say ""
  head2 "One thing to know about the cache"
  warn "Azure Cache for Redis is being retired by Microsoft."
  note "Basic / Standard / Premium retire 2028-09-30; Enterprise 2027-03-31, and"
  note "Azure already refuses new caches to tenants that never had one."
  note ""
  note "The images do not use Redis, so this deployment is written with"
  note "enable_managed_redis = false and does not create one. If you turn it on, do"
  note "NOT buy the Premium tier for zone redundancy: the successor, Azure Managed"
  note "Redis, includes it for less."
  note "See AZURE_COST_SHAPES.md for the verified comparison."
}

# ---------------------------------------------------------------------------
# 5. Generate, plan, apply
# ---------------------------------------------------------------------------
module_path() {
  case "${TIER}" in
    single)    printf '%s-%s-single' "$PRODUCT" "$CLOUD" ;;
    ha)        printf '%s-%s-ha' "$PRODUCT" "$CLOUD" ;;
    autoscale) printf '%s-%s-autoscale' "$PRODUCT" "$CLOUD" ;;
  esac
}

# A value as an HCL string. Quotes, backslashes and ${ are all legal in a
# password and all break an unescaped one.
hcl_string() {  # hcl_string <value>
  local v="$1"
  v="${v//\\/\\\\}"
  v="${v//\"/\\\"}"
  v="${v//\$\{/\$\$\{}"
  v="${v//%\{/%%\{}"
  printf '"%s"' "$v"
}

# Accepts what people type (a bare address) and refuses what cannot work.
normalize_cidr() {  # normalize_cidr <input> -> echoes a CIDR, or returns 1
  local v="${1//[[:space:]]/}" len o
  [[ "$v" == */* ]] || v="${v}/32"
  [[ "$v" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})/([0-9]{1,2})$ ]] || return 1
  len="${BASH_REMATCH[5]}"
  for o in "${BASH_REMATCH[@]:1:4}"; do (( 10#$o <= 255 )) || return 1; done
  (( 10#$len >= 1 && 10#$len <= 32 )) || return 1   # /0 is the whole internet
  printf '%s' "$v"
}

in_cloud_shell() {
  [ -n "${AZUREPS_HOST_ENVIRONMENT:-}" ] || [ -n "${ACC_CLOUD:-}" ] || [[ "${AWS_EXECUTION_ENV:-}" == *CloudShell* ]]
}

pick_admin_cidr() {
  local detected="" reply
  head2 "Who may open the admin console"
  if in_cloud_shell; then
    # A Cloud Shell's own address belongs to the cloud provider. Offering it as
    # "your IP" builds a console that nobody can open.
    note "This is the address of YOUR network, which this shell cannot see."
    note "Open https://api.ipify.org in your browser and copy what it shows."
  else
    # -4 is not optional. On a dual-stack connection curl returns the IPv6
    # address, and these firewall rules are IPv4.
    detected="$(curl -4 -fsS -m 5 https://api.ipify.org 2>/dev/null || true)"
    detected="$(normalize_cidr "$detected" 2>/dev/null || true)"
  fi
  while true; do
    reply="$(ask "Address or CIDR allowed to reach the admin UI" "$detected")"
    [ -n "$reply" ] || die "An address is required: without one nobody can open the console."
    if ALLOWED_CIDR="$(normalize_cidr "$reply")"; then break; fi
    warn "'${reply}' is not an IPv4 address or CIDR. Examples: 203.0.113.10 or 203.0.113.0/24."
  done
  ok "The admin UI will accept connections from ${ALLOWED_CIDR}."

  PHISH_OPEN=false
  if [ "$PRODUCT" = sat ]; then
    say ""
    note "SAT also serves phishing landing pages. Unless people outside"
    note "${ALLOWED_CIDR} can reach them, campaigns record no clicks."
    if confirm "Open the landing pages (not the admin UI) to the internet?"; then PHISH_OPEN=true; fi
  fi
}

pick_azure_access() {
  [ "$CLOUD" = azure ] || return 0
  RESOURCE_GROUP="$(ask "Resource group for this deployment" "rg-hailbytes-${PRODUCT}")"
  [[ "$RESOURCE_GROUP" =~ ^[A-Za-z0-9._\(\)-]{1,90}$ ]] && [[ "$RESOURCE_GROUP" != *. ]] \
    || die "'${RESOURCE_GROUP}' is not a valid resource group name: up to 90 letters, digits, . _ - ( ), not ending in a dot."
  RG_EXISTS=false
  if [ "$(az group exists --name "$RESOURCE_GROUP" 2>/dev/null | tr -d '\r' || true)" = true ]; then
    RG_EXISTS=true
    note "${RESOURCE_GROUP} exists already, so it is used as it is and never deleted by Terraform."
  fi
  ADMIN_USER="$(ask "Admin username" "hbadmin")"
  case "${ADMIN_USER,,}" in
    admin|administrator|root|user|guest|test|backup|console|sys)
      die "Azure refuses '${ADMIN_USER}' as a VM admin name. Use something like hbadmin." ;;
  esac
  local default_key="$HOME/.ssh/id_rsa.pub"
  [ -f "$HOME/.ssh/id_ed25519.pub" ] && default_key="$HOME/.ssh/id_ed25519.pub"
  SSH_KEY_FILE="$(ask "Path to your SSH public key" "$default_key")"
  SSH_KEY_FILE="${SSH_KEY_FILE/#\~/$HOME}"
  [ -f "$SSH_KEY_FILE" ] || die "No SSH public key at ${SSH_KEY_FILE}. Generate one with: ssh-keygen -t ed25519"
  ! grep -q 'PRIVATE KEY' "$SSH_KEY_FILE" || die "${SSH_KEY_FILE} is a PRIVATE key. Give the .pub file beside it."
}

# Where the generated config gets its modules. Pinned to a commit, because an
# unpinned source changes under the deployment on a later init.
module_source() {  # module_source <module dir>
  if [ -n "${HAILBYTES_MODULE_SOURCE:-}" ]; then   # tests: a local checkout
    printf '%s/modules/%s' "$HAILBYTES_MODULE_SOURCE" "$1"; return
  fi
  if [ -z "${MODULE_REF-}" ]; then
    MODULE_REF="$(git ls-remote "https://${REPO_GIT}" HEAD 2>/dev/null | cut -f1 || true)"
    [[ "$MODULE_REF" =~ ^[0-9a-f]{40}$ ]] || MODULE_REF=main
  fi
  printf '%s//modules/%s?ref=%s' "$REPO_GIT" "$1" "$MODULE_REF"
}

# The answers, as arguments of the product module. Every name here has to exist
# in that module and every required one has to be here: deploy_test.sh checks
# both, for all twelve modules.
build_settings() {
  SETTINGS=("environment = \"prod\"" "name_prefix = \"hailbytes-${PRODUCT}-prod\"")
  SETTINGS+=("allowed_cidrs = [\"${ALLOWED_CIDR}\"]")
  [ "${PHISH_OPEN:-false}" = true ] && SETTINGS+=("phish_allowed_cidrs = [\"0.0.0.0/0\"]")

  if [ "$CLOUD" = azure ]; then
    SETTINGS+=("resource_group_name = local.resource_group_name" "location = local.location")
    SETTINGS+=("admin_username = $(hcl_string "$ADMIN_USER")")
    SETTINGS+=("ssh_public_key = trimspace(file($(hcl_string "$SSH_KEY_FILE")))")
    SETTINGS+=("vm_size = \"${NODE_SIZE}\"")
    [ -n "${MARKETPLACE_LATEST:-}" ] && SETTINGS+=("marketplace_image_version = \"${MARKETPLACE_LATEST}\"")
    if [ "$TIER" = single ]; then
      SETTINGS+=("subnet_id = module.network.workload_subnet_id" "associate_public_ip = true")
    else
      SETTINGS+=("vm_subnet_id = module.network.workload_subnet_id")
      [ "$TIER" = ha ] && SETTINGS+=("lb_subnet_id = module.network.lb_subnet_id")
      SETTINGS+=("db_delegated_subnet_id = module.network.db_delegated_subnet_id")
      SETTINGS+=("private_dns_zone_id = module.network.private_dns_zone_id")
      if [ -n "${KEY_VAULT_NAME:-}" ]; then
        SETTINGS+=("key_vault_name = \"${KEY_VAULT_NAME}\"")
      else
        # The derived name is the same for every customer, and vault names are global.
        SETTINGS+=("key_vault_name_random_suffix = true")
      fi
    fi
    if [ "${APPGW:-false}" = true ]; then
      SETTINGS+=("# Application Gateway: fill these in, uncomment them and apply again."
        "# enable_application_gateway = true"
        "# appgw_subnet_id = \"/subscriptions/.../subnets/appgw\""
        "# appgw_tls_pfx_base64 = filebase64(\"console.pfx\")"
        "# appgw_tls_pfx_password = \"...\"")
    fi
  else
    SETTINGS+=("vpc_id = module.network.vpc_id" "instance_type = \"${NODE_SIZE}\"")
    if [ "$TIER" = single ]; then
      SETTINGS+=("subnet_id = module.network.public_subnet_ids[0]" "associate_public_ip = true")
    else
      SETTINGS+=("public_subnet_ids = module.network.public_subnet_ids")
      SETTINGS+=("private_subnet_ids = module.network.private_subnet_ids")
      SETTINGS+=("# The client's ACM certificate ARN goes here when there is a hostname.")
      SETTINGS+=("acm_certificate_arn = aws_acm_certificate.self_signed.arn")
    fi
  fi

  [ -n "${DB_MODE:-}" ] && SETTINGS+=("db_mode = \"${DB_MODE}\"")
  if [ "${DB_MODE:-}" = external ]; then
    SETTINGS+=("external_db_host = $(hcl_string "$EXT_DB_HOST")")
    SETTINGS+=("external_db_port = ${EXT_DB_PORT}")
    SETTINGS+=("external_db_name = $(hcl_string "$EXT_DB_NAME")")
    SETTINGS+=("external_db_username = $(hcl_string "$EXT_DB_USER")")
    SETTINGS+=("# external_db_password comes from secrets.auto.tfvars")
    SETTINGS+=("external_db_password = var.external_db_password")
  fi
  if [ "$TIER" = autoscale ]; then
    if [ "$CLOUD" = azure ]; then
      SETTINGS+=("vmss_min_count = ${MIN_COUNT}" "vmss_default_count = ${MIN_COUNT}" "vmss_max_count = ${MAX_COUNT}")
      SETTINGS+=("db_replica_count = ${REPLICAS:-0}")
      # Unused by the images, and refused to tenants that never had one. Only a
      # new configuration is written here: an existing one is resumed, not redone.
      SETTINGS+=("enable_managed_redis = false")
    else
      SETTINGS+=("asg_min_size = ${MIN_COUNT}" "asg_desired_capacity = ${MIN_COUNT}" "asg_max_size = ${MAX_COUNT}")
      SETTINGS+=("db_read_replica_count = ${REPLICAS:-0}")
    fi
  fi
}

# Everything around the product module: provider, network and, on AWS behind a
# load balancer, a first certificate. Same wiring as the quickstart/ roots.
foundation_tf() {
  if [ "$CLOUD" = azure ]; then
    cat <<EOF
terraform {
  required_version = ">= 1.5.0"
  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = ">= 4.0, < 5.0"
    }
  }
}

provider "azurerm" {
  # Providers are registered by the wizard, so a resource-group-scoped identity
  # can still plan.
  resource_provider_registrations = "none"
  features {
    key_vault {
      recover_soft_deleted_key_vaults = false
    }
  }
}

locals {
  location = "${REGION}"
EOF
    if [ "${RG_EXISTS:-false}" = true ]; then
      cat <<EOF
  resource_group_name = data.azurerm_resource_group.main.name
}

# Already existed, so Terraform reads it and never deletes it.
data "azurerm_resource_group" "main" {
  name = "${RESOURCE_GROUP}"
}
EOF
    else
      cat <<EOF
  resource_group_name = azurerm_resource_group.main.name
}

resource "azurerm_resource_group" "main" {
  name     = "${RESOURCE_GROUP}"
  location = "${REGION}"
}
EOF
    fi
    cat <<EOF

module "network" {
  source = "$(module_source network/azure)"

  name_prefix         = "hailbytes-${PRODUCT}-prod"
  resource_group_name = local.resource_group_name
  location            = local.location

  # The product module attaches its own NSG to the workload subnet.
  associate_subnet_nsgs = false
}
EOF
    return 0
  fi

  cat <<EOF
terraform {
  required_version = ">= 1.5.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 5.0, < 6.0"
    }
  }
}

provider "aws" {
  region = "${REGION}"
}

module "network" {
  source = "$(module_source network/aws)"

  name_prefix = "hailbytes-${PRODUCT}-prod"

  # The product module creates the flow log itself, under the same names.
  enable_flow_logs = false
EOF
  if [ "$TIER" = autoscale ]; then
    # The tier spans three Availability Zones; the network default is two.
    printf '  az_count = 3\n'
  fi
  if [ "$TIER" = single ]; then
    # One instance in a public subnet: nothing would use a NAT gateway.
    printf '  enable_nat_gateway = false\n}\n'
    return 0
  fi
  cat <<'EOF'
}

# A self-signed certificate, so the first deploy needs no domain and no DNS.
# Browsers warn until a real one replaces it.
resource "tls_private_key" "self_signed" {
  algorithm = "RSA"
  rsa_bits  = 2048
}

resource "tls_self_signed_cert" "self_signed" {
  private_key_pem = tls_private_key.self_signed.private_key_pem

  subject {
    common_name  = "hailbytes.invalid"
    organization = "HailBytes quickstart (self-signed)"
  }

  validity_period_hours = 8760
  early_renewal_hours   = 720
  allowed_uses          = ["key_encipherment", "digital_signature", "server_auth"]
}

resource "aws_acm_certificate" "self_signed" {
  private_key      = tls_private_key.self_signed.private_key_pem
  certificate_body = tls_self_signed_cert.self_signed.cert_pem

  lifecycle {
    create_before_destroy = true
  }
}
EOF
}

endpoint_output() {
  case "${CLOUD}-${TIER}" in
    azure-single) printf 'public_ip_address' ;;
    azure-*)      printf 'load_balancer_public_ip' ;;
    aws-single)   printf 'public_ip' ;;
    *)            printf 'alb_dns_name' ;;
  esac
}

write_config() {
  mkdir -p "$WORKDIR"
  local mod port=""; mod="$(module_path)"
  # SAT serves its admin UI on 3333, and the single-VM tier has no load balancer
  # to translate 443 to it.
  [ "$PRODUCT" = sat ] && [ "$TIER" = single ] && port=":3333"

  say ""
  head2 "Writing configuration to ${WORKDIR}"

  cat > "${WORKDIR}/main.tf" <<EOF
# Generated by quickstart/deploy.sh on $(date -u +%Y-%m-%dT%H:%M:%SZ).
# Review this before applying — it is yours to edit and keep in version control.

$(foundation_tf)

module "hailbytes" {
  source = "$(module_source "$mod")"

$(printf '  %s\n' "${SETTINGS[@]}")
}

output "console_url" {
  description = "Browse here once apply completes."
  value       = "https://\${module.hailbytes.$(endpoint_output)}${port}/"
}
EOF
  if [ "${DB_MODE:-}" = external ]; then
    cat >> "${WORKDIR}/main.tf" <<'EOF'

variable "external_db_password" {
  type      = string
  sensitive = true
}
EOF
  fi
  terraform fmt "${WORKDIR}/main.tf" >/dev/null 2>&1 || true

  # Unconditional: main.tf and backend.tf are meant to be committed, and the
  # things beside them are not. This used to be written only in the external-db
  # branch, so every other deployment got a directory with no .gitignore at all.
  printf 'secrets.auto.tfvars\n.terraform/\n*.tfstate*\n*.tfplan\n' > "${WORKDIR}/.gitignore"

  if [ "${DB_MODE:-}" = external ]; then
    cat > "${WORKDIR}/secrets.auto.tfvars" <<EOF
# Contains a database password. Do NOT commit this file.
external_db_password = $(hcl_string "$EXT_DB_PASS")
EOF
    chmod 600 "${WORKDIR}/secrets.auto.tfvars"
    warn "Database password written to ${WORKDIR}/secrets.auto.tfvars (mode 600, gitignored)."
  fi

  # Before init, so the first init already targets the backend rather than
  # migrating to it afterwards.
  if [ "${STATE_BACKEND:-false}" = true ]; then
    say ""
    head2 "Creating the Terraform state backend"
    local bootstrap
    local -a where=(--region "$REGION")
    [ "$CLOUD" = azure ] && where=(--resource-group "${STATE_RG:-tfstate-rg}" --location "$REGION")
    local helper="bootstrap-state-${CLOUD}.sh"   # bootstrap-state-azure.sh or bootstrap-state-aws.sh
    if bootstrap="$(resolve_helper "$helper")" && bash "$bootstrap" \
        --out "$WORKDIR" "${where[@]}" \
        --key "hailbytes-${PRODUCT}-${TIER}.tfstate"; then
      ok "Remote state configured."
    else
      warn "State backend bootstrap failed. The deployment can still proceed with"
      warn "local state, but back ${WORKDIR}/terraform.tfstate up before this"
      warn "session ends. Re-run quickstart/${helper} to retry."
      confirm "Continue with local state?" || exit 1
    fi
  fi

  ok "Wrote ${WORKDIR}/main.tf"
  say ""
  note "--- main.tf ---"
  sed 's/^/  /' "${WORKDIR}/main.tf"
}

run_plan_and_apply() {
  cd "$WORKDIR"
  head2 "terraform init"
  # No -upgrade: carrying on with an existing deployment must not also move it
  # to newer providers.
  terraform init -input=false

  head2 "terraform plan"
  # In both pipelines, || keeps set -e from ending the script at the failure,
  # before explain_or_tell can say what to do about it.
  local plan_rc=0
  terraform plan -input=false -out=hailbytes.tfplan 2>&1 | tee plan.log || plan_rc="${PIPESTATUS[0]}"
  if [ "$plan_rc" -ne 0 ]; then
    say ""
    explain_or_tell plan.log
    note "Nothing was created or changed. Your configuration is in ${WORKDIR}."
    exit 1
  fi

  say ""
  cost_warning "This is the last step before resources are created." \
    "Everything above is what will be built. The HailBytes software bills" \
    "through your cloud Marketplace at \$${METER_PER_VCPU_HOUR}/vCPU-hour, and cloud" \
    "infrastructure bills separately from your cloud provider." \
    "" \
    "Nothing has been created yet. Answering no costs you nothing."

  local reply
  read -r -p "$(printf '%sType APPLY to create these resources: %s' "$CYN" "$R")" reply || true
  if [ "$reply" != "APPLY" ]; then
    say ""
    ok "Nothing applied. Your configuration is in ${WORKDIR} — run 'terraform apply hailbytes.tfplan' there when you are ready."
    exit 0
  fi
  # tee, so a failure has a log to explain. PIPESTATUS[0] rather than $?:
  # with a pipe $? is tee's status, and tee essentially always succeeds.
  local apply_rc=0
  terraform apply -input=false hailbytes.tfplan 2>&1 | tee apply.log || apply_rc="${PIPESTATUS[0]}"
  if [ "$apply_rc" -ne 0 ]; then
    say ""
    # Most people who hit a wall here never contact us -- they stop. So a
    # failure has to end with what to do about it, not with what the cloud
    # said. Several of these errors name the wrong cause outright: a Key
    # Vault error that is really RBAC scope, a "not supported in this region"
    # that is really a per-subscription, per-region capacity grant.
    explain_or_tell apply.log
    note "Your configuration and log are in ${WORKDIR}."
    note "What was already built is recorded there and keeps billing. Fix the"
    note "cause and run this wizard again: it continues from where it stopped."
    note "To remove it instead: cd ${WORKDIR} && terraform destroy"
    exit 1
  fi

  head2 "Done"
  terraform output || true
  say ""
  note "Admin UI: the console_url above."
  note "  The certificate is self-signed unless you fronted this with a gateway,"
  note "  so expect a browser warning on the first visit."
  say ""
  note "Next steps:"
  if [ "$PRODUCT" = asm ]; then
    note "  • Read the initial admin password on the instance with:"
    note "      sudo grep DJANGO_SUPERUSER_PASSWORD /opt/hailbytes-asm/.env"
  else
    note "  • Read the initial admin password on the instance with:"
    note "      sudo cat /opt/hailbytes-sat/hailbytes-sat-initial-credentials.txt"
  fi
  note "  • Read docs/AZURE_PATCHING_AND_MIGRATION.md (or docs/PATCHING_AND_MIGRATION.md"
  note "    on AWS) before your first image update."
}

resume_deployment() {
  # The closing advice differs by product, and main.tf is what knows it.
  PRODUCT=sat; TIER=""
  grep -q 'modules/asm-' "${WORKDIR}/main.tf" && PRODUCT=asm
  run_plan_and_apply
}

# ---------------------------------------------------------------------------
# main
# ---------------------------------------------------------------------------
main() {
  say ""
  say "${B}HailBytes guided deployment${R}"
  note "Deploys HailBytes SAT or ASM into your own cloud account from the published"
  note "Marketplace image, using the open-source Terraform modules in ${REPO_GIT}."
  note "Nothing is created until you confirm a plan."

  CLOUD="$(detect_cloud)"
  if [ "$CLOUD" = unknown ]; then
    local c
    c="$(choose "Which cloud are you deploying to?" "Azure|azure" "AWS|aws")"
    CLOUD="${c##*|}"
  else
    say ""
    ok "Detected ${CLOUD} Cloud Shell"
  fi

  head2 "Prerequisites"
  check_prereqs "$CLOUD"

  # An earlier run left a configuration here. Writing a new one over it would
  # change or replace what that run built, so carry on with it.
  if [ -f "${WORKDIR}/main.tf" ]; then
    say ""
    warn "There is already a deployment configuration in ${WORKDIR}."
    if confirm "Carry on with that one?"; then
      resume_deployment
      return 0
    fi
    die "Left it alone. For a separate deployment, use another directory:
     HAILBYTES_WORKDIR=\$HOME/hailbytes-second bash deploy.sh
   Two deployments of one product in one account also need different names:
   change name_prefix in the new main.tf before you apply it."
  fi

  pick_product
  pick_tier
  check_cloud_prerequisites "$CLOUD" "$TIER"
  pick_region
  check_marketplace_subscription "$CLOUD" "$PRODUCT" "$REGION"
  pick_db_mode
  pick_scale_knobs
  pick_frontend
  pick_node_size
  pick_key_vault_name
  pick_state_backend
  warn_about_egress
  warn_about_redis_retirement

  pick_admin_cidr
  pick_azure_access

  build_settings
  write_config

  say ""
  if ! confirm "Run terraform init and plan now?"; then
    ok "Configuration written to ${WORKDIR}. Run terraform there when ready."
    exit 0
  fi
  run_plan_and_apply
}

# Sourceable for testing: `HAILBYTES_WIZARD_LIB=1 . deploy.sh` defines the
# functions without running the wizard, which is how quickstart/tests/ exercises
# the pure logic (cloud detection, module-path mapping, cost-warning rendering)
# in CI without a Cloud Shell.
if [ -z "${HAILBYTES_WIZARD_LIB:-}" ]; then
  main "$@"
fi
