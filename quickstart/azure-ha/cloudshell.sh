#!/usr/bin/env bash
# HailBytes SAT on Azure (HA tier) quickstart for Azure Cloud Shell.
#
# Paste into Cloud Shell (bash) at https://shell.azure.com and run:
#
#   curl -fsSL https://raw.githubusercontent.com/hailbytes/hailbytes-terraform-modules/main/quickstart/azure-ha/cloudshell.sh | bash
#
# Or clone the repo and run ./cloudshell.sh from this directory.
#
# Prerequisite: an active subscription to the HailBytes SAT listing on
# Azure Marketplace. The Terraform module accepts the image terms for
# you, but the marketplace offer itself must be purchasable from your
# subscription:
#   https://marketplace.microsoft.com/en-us/product/virtual-machines/lcmcon1687976613543.gophish-phishing-simulator
#
# Overridable environment variables:
#   HB_CUSTOMER        MSSPs: short client name, e.g. acme. Gives the client its
#                      own clone, resource names, tags and state key, so running
#                      this again for the next client cannot touch this one.
#   HB_RESOURCE_GROUP  (default rg-hailbytes-sat-prod, or rg-<customer>-sat-prod)
#   HB_LOCATION        (default northeurope)
#   HB_ALLOWED_CIDR    your own network's address, e.g. 203.0.113.10/32 (asked for
#                      if unset)
#   HB_SSH_KEY_FILE    (default ~/.ssh/id_ed25519.pub, generated if absent)

set -euo pipefail

REPO_URL="https://github.com/hailbytes/hailbytes-terraform-modules"
# Absolute, captured before the cd below: "$0" is relative when run as
# `bash quickstart/azure-ha/cloudshell.sh`, and a relative path breaks after cd.
SCRIPT_DIR="$(cd "$(dirname "$0")" 2>/dev/null && pwd || true)"
RG="${HB_RESOURCE_GROUP:-}"
CUSTOMER="${HB_CUSTOMER:-}"
if [[ -n "$CUSTOMER" && ! "$CUSTOMER" =~ ^[a-z][a-z0-9-]{1,15}$ ]]; then
  echo "HB_CUSTOMER must be 2-16 characters: lowercase letters, digits and hyphens, starting with a letter." >&2
  exit 2
fi
LOCATION="${HB_LOCATION:-northeurope}"

echo "==> Checking Azure CLI login"
az account show --query '{subscription:name, id:id}' -o table

echo "==> Checking Terraform (preinstalled in Cloud Shell)"
terraform version | head -1


SSH_KEY_FILE="${HB_SSH_KEY_FILE:-$HOME/.ssh/id_ed25519.pub}"
if [[ ! -f "$SSH_KEY_FILE" ]]; then
  echo "==> No SSH key at ${SSH_KEY_FILE}; generating one"
  ssh-keygen -t ed25519 -N "" -f "${SSH_KEY_FILE%.pub}"
fi
SSH_KEY="$(cat "$SSH_KEY_FILE")"

if [[ ! -f main.tf ]]; then
  # One clone per client: the working directory holds that client's tfvars,
  # backend.tf and .terraform, and sharing it would point the next client's
  # apply at this client's state.
  CLONE="$HOME/hailbytes-terraform-modules${CUSTOMER:+-$CUSTOMER}"
  if [[ ! -d "$CLONE" ]]; then
    echo "==> Cloning ${REPO_URL} into ${CLONE}"
    git clone --depth 1 "$REPO_URL" "$CLONE"
  fi
  cd "$CLONE/quickstart/azure-ha"
  SCRIPT_DIR="$PWD"
fi

if [[ -f terraform.tfvars ]]; then
  # A rerun. Replacing this file would drop the owner's edits, and a new region
  # or resource group in it would make Terraform rebuild the deployment.
  echo "==> Keeping the terraform.tfvars from the earlier run. Edit it to change settings."
  # The preflight below has to check the region this deployment is in.
  LOCATION="$(sed -n 's/^location *= *"\(.*\)".*/\1/p' terraform.tfvars)"
  LOCATION="${LOCATION:-northeurope}"
else
  if [[ -z "${HB_ALLOWED_CIDR:-}" ]]; then
    # Not looked up from here: this shell's own address belongs to Azure, and a
    # console that only accepts Azure's address cannot be opened by anyone.
    if ! { : < /dev/tty; } 2>/dev/null; then
      echo "Set HB_ALLOWED_CIDR to your own network's address, e.g. HB_ALLOWED_CIDR=203.0.113.10/32" >&2
      exit 2
    fi
    echo "==> Which address may open the admin console?"
    echo "    Open https://api.ipify.org in your BROWSER and copy what it shows."
    read -r -p "    Address: " HB_ALLOWED_CIDR < /dev/tty
  fi
  [[ "$HB_ALLOWED_CIDR" == */* ]] || HB_ALLOWED_CIDR="${HB_ALLOWED_CIDR}/32"
  if [[ ! "$HB_ALLOWED_CIDR" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/([1-9]|[12][0-9]|3[0-2])$ ]]; then
    echo "'${HB_ALLOWED_CIDR}' is not an IPv4 address or CIDR. Examples: 203.0.113.10/32 or 203.0.113.0/24." >&2
    exit 2
  fi
  echo "==> Writing terraform.tfvars"
  cat > terraform.tfvars <<EOF
location            = "${LOCATION}"
allowed_cidrs       = ["${HB_ALLOWED_CIDR}"]
ssh_public_key      = "${SSH_KEY}"
EOF
  if [[ -n "$RG" ]]; then echo "resource_group_name = \"${RG}\"" >> terraform.tfvars; fi
  if [[ -n "$CUSTOMER" ]]; then echo "customer            = \"${CUSTOMER}\"" >> terraform.tfvars; fi
fi

# Subscription prerequisites. The azurerm provider has its registration sweep
# turned off in main.tf on purpose, so the providers this stack needs must be
# registered explicitly -- otherwise the first apply fails with
# "API version ... was not found for Microsoft.X", which points at the API
# version rather than at the cause. Idempotent; safe to re-run.
PREFLIGHT="$SCRIPT_DIR/../preflight-azure.sh"
if [[ -x "$PREFLIGHT" ]]; then
  echo "==> Subscription preflight (resource providers, marketplace terms)"
  # With a customer set, main.tf does not accept the Marketplace terms (they are
  # per subscription, and a Terraform-owned agreement is cancelled for every
  # deployment when any one is destroyed), so accept them here, once.
  "$PREFLIGHT" ha --location "$LOCATION" ${CUSTOMER:+--accept-terms} || {
    echo "Preflight failed. Fix the reported items before applying -- an apply" >&2
    echo "against an unprepared subscription fails late and leaves partial state." >&2
    exit 1
  }
else
  echo "==> WARNING: preflight-azure.sh not found next to this script."
  echo "    Register the required providers manually before applying; see"
  echo "    SECURITY-DEFAULTS.md, \"Subscription prerequisites\"."
fi

# Remote state, before init rather than after. Cloud Shell's home directory
# does not survive an ephemeral session, and a deployment whose state went with
# the session has to be re-adopted a resource at a time
# (docs/AZURE_STATE_RECOVERY.md). Set HB_SKIP_REMOTE_STATE=1 to opt out.
BOOTSTRAP="$SCRIPT_DIR/../bootstrap-state-azure.sh"
if [[ -n "${HB_SKIP_REMOTE_STATE:-}" ]]; then
  echo "==> WARNING: skipping the remote state backend (HB_SKIP_REMOTE_STATE set)."
  echo "    State stays in this directory. Copy terraform.tfstate somewhere durable"
  echo "    before this session ends."
elif [[ -x "$BOOTSTRAP" ]]; then
  echo "==> Terraform state backend"
  "$BOOTSTRAP" --out . --location "$LOCATION" --key "hailbytes-sat-ha${CUSTOMER:+-$CUSTOMER}.tfstate" || {
    echo "State bootstrap failed. Re-run ../bootstrap-state-azure.sh, or set" >&2
    echo "HB_SKIP_REMOTE_STATE=1 to continue with local state at your own risk." >&2
    exit 1
  }
else
  echo "==> WARNING: bootstrap-state-azure.sh not found next to this script."
  echo "    State will stay in this directory and will NOT survive an ephemeral"
  echo "    Cloud Shell session. Copy terraform.tfstate somewhere durable."
fi

echo "==> terraform init"
terraform init -input=false

echo "==> terraform apply (review the plan, then confirm)"
# From the terminal, not from stdin: under `curl ... | bash` stdin is this
# script, so the approval prompt read the next line of it and cancelled.
if { : < /dev/tty; } 2>/dev/null; then terraform apply < /dev/tty; else terraform apply; fi

echo ""
echo "Done. Admin UI: https://$(terraform output -raw load_balancer_public_ip)/"
echo "Note: the default load balancer passes TLS through to the VMs'"
echo "self-signed certificates, so your browser will warn. For a trusted"
echo "certificate in production, see 'TLS termination' in"
echo "modules/ha-hot-hot/azure/README.md (enable_application_gateway)."
