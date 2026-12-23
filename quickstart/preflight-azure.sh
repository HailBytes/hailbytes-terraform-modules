#!/usr/bin/env bash
# HailBytes SAT / ASM — Azure subscription preflight.
#
# Run this ONCE per subscription, in Azure Cloud Shell, before the first
# terraform apply. It is idempotent: re-running it is harmless.
#
#   curl -fsSL https://raw.githubusercontent.com/hailbytes/hailbytes-terraform-modules/main/quickstart/preflight-azure.sh | bash -s -- ha
#
# Or, from a clone:
#
#   ./quickstart/preflight-azure.sh ha        # HA hot-hot tier (two VMs + Flexible Server)
#   ./quickstart/preflight-azure.sh single    # single-VM tier
#   ./quickstart/preflight-azure.sh autoscale --max-count 4   # scale set; quota sized for the ceiling
#   ./quickstart/preflight-azure.sh ha --product asm          # the ASM listing instead of SAT
#
# Add --location <region> (or set HB_LOCATION) to check the region you will
# actually deploy into. Three of the checks below are regional -- marketplace
# image availability, availability zones, and compute quota -- and getting a
# "no" on any of them during the deployment call is the expensive way to find
# out.
#
# WHY THIS EXISTS
# The Terraform modules set resource_provider_registrations = "none" on the
# azurerm provider on purpose. The provider's default sweeps ~70 providers on
# every apply, and registration is a SUBSCRIPTION-scoped write
# (*/register/action) that most delegated service principals and many
# least-privilege operator roles do not hold. With the sweep on, an apply fails
# closed with a wall of 403s before creating anything -- including for providers
# the stack never touches.
#
# Turning the sweep off makes the requirement explicit rather than implicit, and
# this script is the explicit step. Without it the first apply fails with
# "API version ... was not found for Microsoft.X", which points at the API
# version rather than at the cause.
#
# WHAT IT CHANGES
#   * Registers resource providers (subscription-scoped, one-time, additive).
#     Registering a provider does not create resources and is not billable.
#   * Accepts Azure Marketplace image terms for the chosen product's offer, but
#     ONLY with --accept-terms. Left off by default because accepting legal
#     terms on someone's subscription should be a deliberate act.
# It creates no resource groups, networks, VMs or databases.

set -uo pipefail

# Findings that will stop an apply, repeated at the end: each is one line in
# the middle of several screens of output. The exit code stays 0 for them.
PROBLEMS=()
problem() { PROBLEMS+=("$*"); }

TIER="${1:-ha}"
ACCEPT_TERMS=0
PRODUCT="${HB_PRODUCT:-sat}"
LOCATION="${HB_LOCATION:-northeurope}"
# Must match the size the tier will actually deploy, or the preflight checks a
# quota pool the apply will not draw from. HA: modules/ha-hot-hot/azure default.
# Autoscale: quickstart/azure-autoscale's default (the module's own is D4s_v5).
# Single: modules/single-vm/azure default, which is still Standard_D4s_v5 -- and
# so draws standardDSv5Family, the pool most often granted 0.
VM_SKU="${HB_VM_SIZE:-Standard_D2s_v3}"
if [ "$TIER" = "single" ] && [ -z "${HB_VM_SIZE:-}" ]; then
    VM_SKU="Standard_D4s_v5"
fi
# Autoscale only: the most instances the scale set may reach. Quota has to cover
# the ceiling, not the floor -- a scale-out that hits the limit fails silently
# in the scale set's activity log while the campaign it was for runs short.
# Default matches quickstart/azure-autoscale's vmss_max_count.
MAX_COUNT="${HB_MAX_COUNT:-4}"

# Parse the flags after the tier. --location and --vm-size take values, so a
# plain `for arg in "$@"` cannot read them.
shift $(( $# > 0 ? 1 : 0 ))
while [ $# -gt 0 ]; do
    case "$1" in
        --accept-terms) ACCEPT_TERMS=1 ;;
        --location)
            [ $# -ge 2 ] || { echo "--location needs a region, e.g. --location northeurope" >&2; exit 2; }
            LOCATION="$2"
            shift
            ;;
        --location=*) LOCATION="${1#--location=}" ;;
        --vm-size)
            [ $# -ge 2 ] || { echo "--vm-size needs a size, e.g. --vm-size Standard_D2s_v5" >&2; exit 2; }
            VM_SKU="$2"
            shift
            ;;
        --vm-size=*) VM_SKU="${1#--vm-size=}" ;;
        --max-count)
            [ $# -ge 2 ] || { echo "--max-count needs a number, e.g. --max-count 4" >&2; exit 2; }
            MAX_COUNT="$2"
            shift
            ;;
        --max-count=*) MAX_COUNT="${1#--max-count=}" ;;
        --product)
            [ $# -ge 2 ] || { echo "--product needs sat or asm" >&2; exit 2; }
            PRODUCT="$2"
            shift
            ;;
        --product=*) PRODUCT="${1#--product=}" ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac
    shift
done

case "$TIER" in
    ha|single|autoscale) ;;
    *)
        echo "usage: $0 {ha|single|autoscale} [--product sat|asm] [--accept-terms] [--location REGION] [--vm-size SIZE] [--max-count N]" >&2
        exit 2
        ;;
esac
case "$MAX_COUNT" in
    ''|*[!0-9]*|0) echo "--max-count must be a whole number of 1 or more: ${MAX_COUNT}" >&2; exit 2 ;;
esac

# Marketplace plan for the chosen product. Keep in sync with
# modules/ha-hot-hot/azure/main.tf local.marketplace_plans.
PUBLISHER="lcmcon1687976613543"
case "$PRODUCT" in
    sat) OFFER="gophish-phishing-simulator";   PRODUCT_NAME="SAT" ;;
    asm) OFFER="hardened_ubuntu_with_rengine"; PRODUCT_NAME="ASM" ;;
    *)   echo "--product must be sat or asm: ${PRODUCT}" >&2; exit 2 ;;
esac
SKU="standard-v2"

# vCPUs per application node, and the quota pool the size draws from. Both are
# DERIVED from the SKU name rather than looked up in a table.
#
# They were tables, keyed to the enumerated vm_size allowlist in
# modules/*/variables.tf. That allowlist has been replaced by a shape check
# (any Standard_* size with 2+ vCPU), which made both tables wrong rather than
# merely incomplete:
#
#   - the vCPU table `exit 2`ed on any size outside the old nine rungs, so a
#     perfectly valid Standard_E8ds_v5 could not be pre-flighted at all
#   - the family map sent everything that was not B-series to
#     standardDSv5Family, so an E-series or F-series size was checked against a
#     pool it does not draw from, and could be reported as having room when its
#     own pool sat at zero
#
# The vCPU count is the first run of digits after the family letters, which
# holds across every current family: D4s_v5 -> 4, B4ms -> 4, E8ds_v5 -> 8,
# D16as_v5 -> 16, F2s_v2 -> 2, DC2s_v3 -> 2.
#
# Caveat, in the safe direction: a constrained-core SKU such as
# Standard_E8-2s_v5 reads as 8 when only 2 vCPU are licensed, so this
# over-estimates the quota needed. Over-asking is recoverable; under-asking
# fails the apply.
# The Standard_ prefix is required, not merely stripped. Without this check a
# lowercase or prefix-less name ("d4s_v5") derived a plausible family and vCPU
# count and sailed through preflight, only to be refused by the module's own
# regex at plan -- so preflight passed and the deploy still failed, which is
# the exact failure mode preflight exists to prevent.
case "$VM_SKU" in
    Standard_*) : ;;
    *)
        echo "--vm-size must be a full Azure SKU name beginning 'Standard_': ${VM_SKU}" >&2
        echo "Expected Standard_<family><vCPUs>[suffix][_vN], e.g. Standard_D4s_v5." >&2
        exit 2
        ;;
esac
sku_body="${VM_SKU#Standard_}"
sku_head="$(printf '%s' "$sku_body" | sed -n 's/^\([A-Za-z]*\)[0-9].*/\1/p')"
VM_SKU_VCPUS="$(printf '%s' "$sku_body" | sed -n 's/^[A-Za-z]*\([0-9]*\).*/\1/p')"
sku_tail="$(printf '%s' "$sku_body" | sed -n 's/^[A-Za-z]*[0-9]*\([a-z]*\).*/\1/p')"
sku_ver="$(printf '%s' "$sku_body"  | sed -n 's/.*_\(v[0-9]*\)$/\1/p')"

if [ -z "$sku_head" ] || [ -z "$VM_SKU_VCPUS" ]; then
    echo "cannot read a family and vCPU count from --vm-size: ${VM_SKU}" >&2
    echo "Expected Standard_<family><vCPUs>[suffix][_vN], e.g. Standard_D4s_v5." >&2
    exit 2
fi
if [ "$VM_SKU_VCPUS" -lt 2 ] 2>/dev/null; then
    echo "--vm-size ${VM_SKU} has ${VM_SKU_VCPUS} vCPU; the application node needs 2 or more." >&2
    echo "It runs the web tier, the worker and the phishing server together." >&2
    exit 2
fi

# The whole B-series shares one pool whatever the suffix (B2s, B2ms, B4ms), and
# it is a DIFFERENT pool from Dsv5 -- which routinely sits at a limit of 0 in a
# subscription that has never asked for it.
case "$VM_SKU" in
    Standard_B*)
        quota_key="standardBSFamily"
        quota_family="Standard BS Family"
        ;;
    *)
        # M-series: the family letter is already the 'M', so the memory suffix 'm'
        # in Standard_M64ms must not be repeated. M64ms draws standardMSFamily, and
        # composing it literally gave standardMMSFamily, which no region offers.
        if [ "$sku_head" = "M" ]; then sku_tail="${sku_tail#m}"; fi
        quota_key="standard$(printf '%s%s%s' \
            "$sku_head" \
            "$(printf '%s' "$sku_tail" | tr '[:lower:]' '[:upper:]')" \
            "$sku_ver")Family"
        quota_family="$quota_key"
        ;;
esac

# Providers each tier genuinely creates resources under.
#
# The HA tier adds DBforPostgreSQL (Flexible Server), KeyVault (the shared DB
# password and session keys) and Cache (Azure Cache for Redis) on top of the
# single-VM set.
#
# Microsoft.Cache is used by the autoscale tier by default, and by HA only with
# enable_managed_redis = true. Registering it is free and creates nothing, so HA
# registers it too rather than failing the day someone turns the cache on.
#
# Application Gateway lives under Microsoft.Network, so enabling it adds no
# namespace here.
COMMON_PROVIDERS=(
    Microsoft.Compute
    Microsoft.Network
    Microsoft.Storage
    Microsoft.ManagedIdentity
    Microsoft.MarketplaceOrdering
    Microsoft.Insights
    Microsoft.OperationalInsights
    Microsoft.KeyVault
)
HA_ONLY_PROVIDERS=(
    Microsoft.DBforPostgreSQL
    Microsoft.Cache
)

# Autoscale needs the same managed Postgres and Redis as HA.
if [ "$TIER" != "single" ]; then
    PROVIDERS=("${COMMON_PROVIDERS[@]}" "${HA_ONLY_PROVIDERS[@]}")
else
    PROVIDERS=("${COMMON_PROVIDERS[@]}")
fi

echo "=============================================================="
echo " HailBytes ${PRODUCT_NAME} — Azure preflight (${TIER} tier)"
echo "=============================================================="
echo

# ---------- 1. Who are we, and where ----------
if ! SUB_JSON="$(az account show -o json 2>/dev/null)"; then
    echo "ERROR: not logged in to Azure CLI. In Cloud Shell this should already" >&2
    echo "       be done; otherwise run 'az login' first." >&2
    exit 1
fi
SUB_NAME="$(printf '%s' "$SUB_JSON" | python3 -c 'import json,sys; print(json.load(sys.stdin)["name"])')"
SUB_ID="$(printf '%s' "$SUB_JSON" | python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])')"
USER_NAME="$(printf '%s' "$SUB_JSON" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("user",{}).get("name","(unknown)"))')"

echo "Subscription : ${SUB_NAME}"
echo "  id         : ${SUB_ID}"
echo "  signed in  : ${USER_NAME}"
echo
echo "If that is not the subscription you intend to deploy into, stop now and run:"
echo "  az account set --subscription '<name-or-id>'"
echo

# The region checked here and the one Terraform deploys to are set separately.
if [ -f terraform.tfvars ]; then
    tfvars_region="$(tr -d '\r' < terraform.tfvars | sed -n 's/^[[:space:]]*location[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' | tail -1)"
    if [ -n "$tfvars_region" ] && [ "$tfvars_region" != "$LOCATION" ]; then
        problem "This checked $LOCATION, but terraform.tfvars deploys to ${tfvars_region}. To check that one: pass --location ${tfvars_region}, then run this again."
    fi
fi

# ---------- 2. Resource providers ----------
echo "--------------------------------------------------------------"
echo " Resource providers"
echo "--------------------------------------------------------------"

to_register=()
unreadable=()

for ns in "${PROVIDERS[@]}"; do
    state="$(az provider show --namespace "$ns" --query registrationState -o tsv 2>/dev/null || true)"
    if [ -z "$state" ]; then
        printf '  %-34s %s\n' "$ns" "unreadable"
        unreadable+=("$ns")
        continue
    fi
    printf '  %-34s %s\n' "$ns" "$state"
    [ "$state" = "Registered" ] || to_register+=("$ns")
done
echo

if [ ${#unreadable[@]} -gt 0 ]; then
    echo "WARNING: could not read registration state for: ${unreadable[*]}"
    echo "         Reading it is itself a subscription-scoped read, so a narrow"
    echo "         role may lack it. Continuing; if apply later fails with"
    echo "         'API version ... was not found for Microsoft.X', X is the"
    echo "         unregistered one."
    echo
fi

if [ ${#to_register[@]} -eq 0 ]; then
    echo "All required providers are already registered. Nothing to do."
else
    echo "Registering ${#to_register[@]} provider(s). This is a one-time,"
    echo "subscription-scoped, non-billable change and can take a few minutes."
    echo
    failed=()
    for ns in "${to_register[@]}"; do
        printf '  registering %-30s ' "$ns"
        if az provider register --namespace "$ns" --wait >/dev/null 2>&1; then
            echo "done"
        else
            echo "FAILED"
            failed+=("$ns")
        fi
    done
    echo
    if [ ${#failed[@]} -gt 0 ]; then
        echo "ERROR: could not register: ${failed[*]}" >&2
        echo "" >&2
        echo "This is almost always a permissions problem, not a typo." >&2
        echo "Registering a provider needs */register/action at SUBSCRIPTION" >&2
        echo "scope, which Contributor on a resource group does not include." >&2
        echo "Ask someone with Owner or Contributor at subscription scope to run:" >&2
        echo "" >&2
        for ns in "${failed[@]}"; do
            echo "  az provider register --namespace ${ns} --wait" >&2
        done
        exit 1
    fi
fi
echo

# ---------- 3. Marketplace image terms ----------
echo "--------------------------------------------------------------"
echo " Marketplace image terms"
echo "--------------------------------------------------------------"
echo "Offer: ${PUBLISHER}:${OFFER}:${SKU}"

terms_state="$(az vm image terms show --publisher "$PUBLISHER" --offer "$OFFER" --plan "$SKU" \
                 --query accepted -o tsv 2>/dev/null || true)"

if [ "$terms_state" = "true" ]; then
    echo "  terms already accepted"
elif [ "$ACCEPT_TERMS" = "1" ]; then
    # Also taken when the read came back empty: --accept-terms must not be
    # skipped just because the state could not be read.
    echo "  terms state: ${terms_state:-could not be read}; accepting now (--accept-terms was passed)"
    if az vm image terms accept --publisher "$PUBLISHER" --offer "$OFFER" --plan "$SKU" >/dev/null 2>&1; then
        echo "  accepted"
    else
        echo "  FAILED to accept terms. A subscription Owner may need to do this." >&2
        problem "The Marketplace terms are not accepted, and this identity could not accept them. Ask a subscription Owner to run this script with --accept-terms."
    fi
elif [ -z "$terms_state" ]; then
    echo "  could not read terms state."
    echo "  Most often this means the subscription has no entitlement to the"
    echo "  offer yet. Subscribe to the listing first:"
    echo "    https://marketplace.microsoft.com/en-us/product/virtual-machines/${PUBLISHER}.${OFFER}"
else
    echo "  terms NOT accepted."
    echo "  The Terraform module can accept them during apply"
    echo "  (accept_marketplace_terms), or re-run this script with"
    echo "  --accept-terms to do it now as an explicit, auditable step."
fi
echo

# ---------- 4. Marketplace image availability in the target region ----------
#
# Accepted terms and an available image are different things. Terms are
# subscription-scoped; availability is regional, and an offer enabled for one
# region is not thereby enabled for another. Getting this wrong surfaces as a
# terraform apply that fails on the VM -- after the vnet, the Key Vault and the
# database already exist.
echo "--------------------------------------------------------------"
echo " Marketplace image in ${LOCATION}"
echo "--------------------------------------------------------------"

active="$(az vm image list --publisher "$PUBLISHER" --offer "$OFFER" --sku "$SKU" \
            --all -l "$LOCATION" \
            --query "[?imageDeprecationStatus.imageState=='Active'].version" -o tsv 2>/dev/null || true)"
deprecating="$(az vm image list --publisher "$PUBLISHER" --offer "$OFFER" --sku "$SKU" \
            --all -l "$LOCATION" \
            --query "[?imageDeprecationStatus.imageState!='Active'].[version,imageDeprecationStatus.scheduledDeprecationTime]" \
            -o tsv 2>/dev/null || true)"

if [ -z "$active" ] && [ -z "$deprecating" ]; then
    echo "  NO image visible for ${PUBLISHER}:${OFFER}:${SKU} in ${LOCATION}."
    echo
    echo "  Most likely one of:"
    echo "    * the subscription has not subscribed to the offer yet, or"
    echo "    * the offer is not enabled for ${LOCATION} in Partner Center, or"
    echo "    * ${LOCATION} is not a valid region name."
    echo
    echo "  Subscribe: https://marketplace.microsoft.com/en-us/product/virtual-machines/${PUBLISHER}.${OFFER}"
    echo "  A deployment into this region fails at the VM until this reads Active."
    problem "No ${PRODUCT_NAME} image in ${LOCATION}. Subscribe to the listing, or use a region that has it."
elif [ -z "$active" ]; then
    echo "  Images are visible but NONE is Active -- every published version"
    echo "  carries a deprecation date. Check Partner Center before deploying."
else
    echo "  Active version(s): $(printf '%s' "$active" | tr '\n' ' ')"
    echo "  marketplace_image_version defaults to \"latest\", which resolves to"
    echo "  this. Pin it explicitly for a reproducible deployment."
fi

if [ -n "$deprecating" ]; then
    echo
    echo "  Scheduled for deprecation -- do not pin these:"
    printf '%s\n' "$deprecating" | awk -F'\t' '{printf "    %-14s deprecates %s\n", $1, $2}'
fi
echo

# ---------- 5. Availability zones ----------
#
# The HA tier pins its two VMs to zones 1 and 2 (ha-hot-hot/azure vm_zones) and
# runs a ZoneRedundant Flexible Server. The autoscale tier spreads its scale set
# across zones 1, 2 and 3 (unlimited-scale/azure). Neither is optional, and not
# every Azure region has zones -- in one that does not, apply fails on the
# first VM.
case "$TIER" in
    ha)        needed_zones="1 2" ;;
    autoscale) needed_zones="1 2 3" ;;
    *)         needed_zones="" ;;
esac
if [ -n "$needed_zones" ]; then
    echo "--------------------------------------------------------------"
    echo " Availability zones in ${LOCATION}"
    echo "--------------------------------------------------------------"
    zones="$(az vm list-skus -l "$LOCATION" --resource-type virtualMachines \
               --query "[?name=='${VM_SKU}'].locationInfo[0].zones | [0]" -o tsv 2>/dev/null || true)"
    if [ -z "$zones" ]; then
        echo "  Could not read zone support for ${VM_SKU} in ${LOCATION}."
        echo "  Either the SKU is not offered there, the region name is wrong, or"
        echo "  the identity lacks subscription read. The ${TIER} tier REQUIRES zones"
        echo "  ${needed_zones}; verify before deploying:"
        echo "    az vm list-skus -l ${LOCATION} --resource-type virtualMachines --query \"[?name=='${VM_SKU}']\" -o json"
    else
        echo "  ${VM_SKU} is offered in zones: $(printf '%s' "$zones" | tr '\n\t' '  ')"
        for z in $needed_zones; do
            if ! printf '%s' "$zones" | grep -qw "$z"; then
                echo "  WARNING: zone ${z} is not available for ${VM_SKU} here."
                echo "  The ${TIER} tier pins zones ${needed_zones} and will fail to apply."
                problem "Zone ${z} is not available for ${VM_SKU} in ${LOCATION}. Use another --vm-size or region."
            fi
        done
    fi
    echo
fi

# ---------- 6. Compute quota ----------
echo "--------------------------------------------------------------"
echo " Compute quota in ${LOCATION}"
echo "--------------------------------------------------------------"
case "$TIER" in
    ha)        node_count=2 ;;
    autoscale) node_count="$MAX_COUNT" ;;
    *)         node_count=1 ;;
esac
needed=$(( node_count * VM_SKU_VCPUS ))

# quota_key and quota_family were derived from the SKU name above.
echo "The ${TIER} tier builds ${node_count} application VM(s) at ${VM_SKU}"
echo "(${VM_SKU_VCPUS} vCPUs each), so it needs ${needed} vCPUs of"
echo "'${quota_family}' quota here."
if [ "$TIER" = "autoscale" ]; then
    echo "That is the scale-out ceiling (--max-count ${MAX_COUNT}), not the floor:"
    echo "the scale set cannot grow past whatever quota is left."
fi
if [ "$TIER" != "single" ]; then
    echo "The Flexible Server and the Redis cache draw their own quotas, separate"
    echo "from this one."
fi
echo

# Select the two numbers BY NAME, not by column position. `az ... -o tsv` is
# tab-separated, but name.localizedValue contains spaces ("Standard DSv5 Family
# vCPUs"), so awk's default whitespace splitting shifts every field: on a real
# response $NF landed on the family slug and $(NF-1) on the word "vCPUs". The
# numeric guard below then rejected them and this check reported "Could not read
# quota" on every run -- it had never actually verified a quota.
#
# The suite did not catch it because the mock emitted the numbers last, shaped
# to satisfy the parser rather than to match az. Its data now matches a real
# response, which is the only way this stays honest.
current="$(az vm list-usage --location "$LOCATION" \
             --query "[?name.value=='${quota_key}']|[0].currentValue" -o tsv 2>/dev/null)"
limit="$(az vm list-usage --location "$LOCATION" \
             --query "[?name.value=='${quota_key}']|[0].limit" -o tsv 2>/dev/null)"
# Never let a non-number reach the arithmetic: under `set -u` bash treats a
# bare word in $(( )) as a variable name and aborts the whole run.
case "${current}:${limit}" in
    *[!0-9:]*|:*|*:) current=""; limit="" ;;
esac
if [ -z "$current" ] || [ -z "$limit" ]; then
    # An empty answer has three different causes with three different fixes, and
    # saying "needs subscription read" asserted one of them without checking.
    # A run against northeurope once reported that Azure "does not list
    # standardBSFamily" while an identical run found it -- there was no way to
    # tell a permission problem from a family this region does not offer from a
    # read that came back short, so the message was wrong at least some of the
    # time. A spurious "cannot check quota" in front of a customer costs more
    # trust than the check earns.
    #
    # One extra call settles it: list the family slugs and count them.
    quota_names="$(az vm list-usage --location "$LOCATION" \
                     --query "[].name.value" -o tsv 2>/dev/null)"
    quota_count="$(printf '%s\n' "$quota_names" | grep -c 'Family$' || true)"

    if [ -z "${quota_names//[[:space:]]/}" ]; then
        echo "  Could not read quota for ${LOCATION}: the usage list came back"
        echo "  empty. That is a permissions or connectivity problem, not a"
        echo "  quota of zero -- it needs Reader on the subscription."
        problem "Could not read the vCPU quota for ${quota_family} in ${LOCATION}. Check it by hand before deploying."
    elif [ "${quota_count:-0}" -lt 10 ]; then
        # Every real region answers with dozens of Family rows. Far fewer means
        # the response was partial, and concluding "this family is not offered
        # here" from a partial list is how the flaky message happened.
        echo "  Could not read quota for ${LOCATION}: the usage list came back"
        echo "  with only ${quota_count} families, which is too few to be a"
        echo "  complete answer. Treat this as a failed read, not a missing"
        echo "  family, and re-run before believing it."
        problem "Could not read the vCPU quota for ${quota_family} in ${LOCATION}. Check it by hand before deploying."
    elif ! printf '%s\n' "$quota_names" | grep -qxF "$quota_key"; then
        echo "  ${quota_family} is not offered in ${LOCATION}."
        echo "  ${quota_count} other families are. This is a real answer, not a"
        echo "  failed read: ${VM_SKU} cannot be deployed here at all, whatever"
        echo "  quota is granted. Pick a size from a family this region has."
        problem "${VM_SKU} cannot be deployed in ${LOCATION}. Use a size from another family."
    else
        echo "  ${quota_family} is listed in ${LOCATION}, but its numbers did not"
        echo "  parse. Treat this as unknown, not as sufficient."
        problem "Could not read the vCPU quota for ${quota_family} in ${LOCATION}. Check it by hand before deploying."
    fi
    echo "  Check it by hand:"
    echo "    az vm list-usage --location ${LOCATION} -o table | grep -i '${quota_family}'"
else
    available=$(( limit - current ))
    echo "  ${quota_family}: ${current} used of ${limit} — ${available} available."
    if [ "$available" -lt "$needed" ]; then
        echo
        echo "  NOT ENOUGH. This deployment needs ${needed} and can get ${available}."
        echo "  Request an increase in the portal (Subscription > Usage + quotas)"
        echo "  before the deployment call -- approval is not instant."
        problem "vCPU quota for ${VM_SKU} in ${LOCATION}: ${available} available, this tier needs ${needed}. Request an increase, or use a size from another family."
    else
        echo "  Sufficient for the default sizing."
    fi
fi
echo
echo "Smaller SKUs are supported. Since 2026-08-26 the product's sizing advisory"
echo "escalates on MEASURED load rather than on core count, so a deliberately"
echo "small instance is not told to upsize while it has headroom -- see"
echo "hailbytes-sat/docs/VM_SCALING.md. Which sizes you can BUY is a separate"
echo "question, set by the SKUs published on the marketplace listing."
echo

# ---------- 7. RBAC the deploying principal needs ----------
echo "--------------------------------------------------------------"
echo " Permissions the deploying identity needs"
echo "--------------------------------------------------------------"
echo "Beyond creating resources, the modules assign roles: each VM's managed"
echo "identity is granted 'Key Vault Secrets User' so it can read the database"
echo "password, and the deployer is granted 'Key Vault Secrets Officer' to"
echo "write it."
echo
echo "Creating role assignments needs Microsoft.Authorization/roleAssignments/write,"
echo "which Contributor does NOT include. The deploying identity therefore needs"
echo "Owner, or Contributor plus User Access Administrator, on the target"
echo "resource group or subscription."
echo
echo "This is the second most common first-apply failure after unregistered"
echo "providers, and it surfaces late -- after VMs already exist."
echo

echo "=============================================================="
if [ "${#PROBLEMS[@]}" -gt 0 ]; then
    echo " NOT READY: ${#PROBLEMS[@]} problem(s) to fix before terraform apply."
    for p in "${PROBLEMS[@]}"; do echo "   * ${p}"; done
else
    echo " Preflight complete for the ${TIER} tier in ${LOCATION}. No problems found."
fi
echo "=============================================================="
