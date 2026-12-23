#!/usr/bin/env bash
# HailBytes — turn a failed deployment into the next thing to DO.
#
#   ./quickstart/explain.sh <logfile>     explain a failed run
#   terraform apply 2>&1 | tee tf.log ; ./quickstart/explain.sh tf.log
#
# WHY THIS EXISTS
# A failed apply prints what the cloud said, which is often not what to do
# about it — and sometimes not even what went wrong. Two real examples from
# customer deployments:
#
#   * "SoftDeletedVaultDoesNotExist" on a Key Vault. Nothing to do with soft
#     delete. The provider's pre-create lookup is a subscription-scoped read
#     that an operator with resource-group-scoped access cannot perform.
#   * "Multi-Zone HA is not supported in this region" on Postgres. Azure
#     grants it per subscription and per region, only where the region has
#     capacity, and it takes a quota request, not a different config.
#
# Each of those cost a round trip with a customer to work out. A round trip
# costs a day, and most people who hit a wall never open one — they just stop.
# So every failure this project has seen is matched here, and each prints WHO
# can fix it, the exact command or portal page, and — where it needs someone
# with more access — a paragraph to forward as-is.
#
# It is read-only: no cloud credentials, no API calls, nothing changed. That
# also makes it safe to run against a log somebody emails you.

set -uo pipefail

C_YLW=$'\033[33m'; C_CYN=$'\033[36m'; C_GRN=$'\033[32m'
C_BLD=$'\033[1m'; C_OFF=$'\033[0m'
# Colour off when piped. This output gets pasted into email and ticket
# systems, where escape codes are noise that hides the instructions.
[ -t 1 ] || { C_YLW=""; C_CYN=""; C_GRN=""; C_BLD=""; C_OFF=""; }

LOG="${1:-}"
if [ -z "$LOG" ] || [ "$LOG" = "-h" ] || [ "$LOG" = "--help" ]; then
    sed -n '2,30p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
    [ -z "$LOG" ] && exit 2 || exit 0
fi
[ -r "$LOG" ] || { echo "cannot read: $LOG" >&2; exit 2; }

FOUND=0
hit()  { FOUND=$((FOUND+1)); printf '\n%s%s== %s ==%s\n' "$C_CYN" "$C_BLD" "$1" "$C_OFF"; }
does() { printf '%sWHAT HAPPENED%s   %s\n' "$C_BLD" "$C_OFF" "$*"; }
who()  { printf '%sWHO CAN FIX IT%s  %s\n' "$C_BLD" "$C_OFF" "$*"; }
do_()  { printf '%sDO THIS%s         %s\n' "$C_BLD" "$C_OFF" "$*"; }
cont() { printf '                %s\n' "$*"; }
cmd()  { printf '                %s%s%s\n' "$C_GRN" "$*" "$C_OFF"; }
fwd()  { printf '  | %s\n' "$*"; }
# Not `grep -iF`: that combination aborts in Git Bash on Windows, and every failure
# then read as one this script does not know.
lower() { tr '[:upper:]' '[:lower:]'; }
LOG_LC="$(lower < "$LOG")"
has()  { case "$LOG_LC" in *"$(printf '%s' "$1" | lower)"*) return 0 ;; esac; return 1; }

# Which cloud is this? Only used to avoid offering AWS advice on an Azure
# failure and vice versa.
CLOUD="unknown"
has "azurerm" || has "Microsoft." || has "az " && CLOUD="azure"
has "aws_" || has "arn:aws" && CLOUD="aws"

# ===========================================================================
# Permissions. First, because it is the single largest category, and because
# the cloud's own message contains everything needed to make the request.
# ===========================================================================
if has "does not have authorization to perform action" || has "AuthorizationFailed" \
   || has "UnauthorizedOperation" || has "is not authorized to perform"; then
    hit "Permissions: an action was refused"
    does "The cloud refused a specific action at a specific scope. Both are in"
    cont "the message, so this does not need guessing — and the block below is"
    cont "a complete request, not a starting point for a conversation."
    printf '\n'

    # Azure: ...perform action 'X' over scope 'Y'...
    ACTIONS="$(grep -oiE "perform action '[^']+'" "$LOG" | sed "s/.*'\(.*\)'/\1/" | sort -u)"
    SCOPES="$(grep -oiE "over scope '[^']+'" "$LOG" | sed "s/.*'\(.*\)'/\1/" | sort -u)"
    # AWS: ...is not authorized to perform: ec2:RunInstances on resource: ...
    [ -z "${ACTIONS//[[:space:]]/}" ] && \
        ACTIONS="$(grep -oiE "not authorized to perform:? ?[a-z0-9-]+:[A-Za-z]+" "$LOG" \
                    | grep -oiE "[a-z0-9-]+:[A-Za-z]+$" | sort -u)"
    [ -z "${SCOPES//[[:space:]]/}" ] && \
        SCOPES="$(grep -oiE "on resource:? ?arn:aws:[^ \"']+" "$LOG" \
                    | grep -oiE "arn:aws:[^ \"']+" | sort -u)"

    if [ -n "${ACTIONS//[[:space:]]/}" ]; then
        printf '%sREFUSED ACTIONS%s\n' "$C_BLD" "$C_OFF"
        printf '%s\n' "$ACTIONS" | sed 's/^/                /'
    fi
    if [ -n "${SCOPES//[[:space:]]/}" ]; then
        printf '%sAT SCOPE%s\n' "$C_BLD" "$C_OFF"
        printf '%s\n' "$SCOPES" | sed 's/^/                /'
    fi
    printf '\n'
    who "Whoever administers this subscription or account. Often not you."
    do_ "Forward everything between the bars:"
    printf '\n'
    fwd "Hello,"
    fwd ""
    fwd "A deployment I am running was refused. It needs permission for the"
    fwd "following action(s):"
    [ -n "${ACTIONS//[[:space:]]/}" ] && printf '%s\n' "$ACTIONS" | sed 's/^/  |     /'
    fwd ""
    fwd "at this scope (or anything above it):"
    [ -n "${SCOPES//[[:space:]]/}" ] && printf '%s\n' "$SCOPES" | sed 's/^/  |     /'
    fwd ""
    if [ "$CLOUD" = "azure" ]; then
        fwd "Two things that commonly cause confusion here:"
        fwd ""
        fwd "1. Owner granted on a RESOURCE or RESOURCE GROUP is not the same"
        fwd "   as Owner on the SUBSCRIPTION. Several actions this deployment"
        fwd "   performs are subscription-scoped and fail with resource-scoped"
        fwd "   Owner, even though the portal shows the role as Owner."
        fwd ""
        fwd "2. If the grant is time-boxed through PIM, it has to stay ACTIVE"
        fwd "   for the whole run, which takes roughly twenty minutes."
    fi
    fwd ""
    fwd "Thank you."
    printf '\n'
    if has "roleAssignments/write"; then
        cont "This one is role-assignment creation. The deployment grants each VM"
        cont "read access to its own secrets, which is itself a role assignment,"
        cont "so it needs USER ACCESS ADMINISTRATOR or Owner at the scope above."
        cont "Contributor can never do it, however broadly it is scoped."
    fi
    if has "CreateServiceLinkedRole"; then
        cont "This one is a service-linked role. It is a one-time, per-account,"
        cont "non-billable action that AWS itself performs — it does not grant"
        cont "anyone standing access:"
        cmd "./quickstart/preflight-aws.sh ha        # names the missing ones"
    fi
fi

# ===========================================================================
# Azure Key Vault: the error that names the wrong thing
# ===========================================================================
if has "SoftDeletedVaultDoesNotExist"; then
    hit "Key Vault: SoftDeletedVaultDoesNotExist"
    does "This names soft delete and is usually not about soft delete."
    cont "Before creating a vault the provider checks whether a soft-deleted"
    cont "one already holds the name. That check is a SUBSCRIPTION-scoped read:"
    cont "    Microsoft.KeyVault/locations/<region>/deletedVaults/<name>/read"
    cont "Access scoped to a resource group cannot perform it, and the provider"
    cont "then asks Azure to RECOVER a vault that never existed."
    printf '\n'
    who "You, in one line. No admin needed."
    do_ "Add this to the azurerm provider block in your root configuration:"
    cmd 'provider "azurerm" {'
    cmd '  features {'
    cmd '    key_vault {'
    cmd '      recover_soft_deleted_key_vaults = false'
    cmd '    }'
    cmd '  }'
    cmd '}'
    cont "The quickstart configurations in this repository already set it."
    printf '\n'
    cont "If it is already set and this still happens, a soft-deleted vault"
    cont "really does hold the name. Check, then choose another:"
    cmd "az keyvault list-deleted --query \"[].name\" -o tsv"
fi

# ===========================================================================
# Marketplace: terms / programmatic deployment / subscription
# ===========================================================================
if has "MarketplacePurchaseEligibilityFailed" || has "you must accept the terms" \
   || has "PurchaseNotAllowed" || has "must agree to the legal terms" \
   || has "OptInRequired" || has "not subscribed to this product"; then
    hit "Marketplace: the image is not enabled for programmatic deployment"
    does "These modules deploy a paid Marketplace image. Neither cloud will let"
    cont "a script deploy one until the offer has been accepted for the"
    cont "subscription or account. It is a one-time setting."
    printf '\n'
    who "Anyone who can accept Marketplace terms. Frequently not the deployer."
    if [ "$CLOUD" = "aws" ]; then
        do_ "Subscribe to the listing, then re-run:"
        cmd "SAT: https://aws.amazon.com/marketplace/pp/prodview-yyk6iton3ghu4"
        cmd "ASM: https://aws.amazon.com/marketplace/pp/prodview-66d5bswmbtfhs"
        cont "Accepting terms creates nothing and starts no charges on its own."
    else
        do_ "In the Azure portal, once per subscription:"
        cont "  1. Find the HailBytes offering in Marketplace."
        cont "  2. Under Create, click"
        cont "     'Want to deploy programmatically? Get started'."
        cont "  3. Set your subscription to Enable."
        cont "  4. Save."
        printf '\n'
        cont "If that page says 'You don't have permissions to configure"
        cont "programmatic deployments using these subscriptions', it is as far"
        cont "as you can go yourself — forward the block below."
        printf '\n'
        do_ "Or from the CLI, if you hold the rights:"
        cmd "az vm image terms accept --publisher lcmcon1687976613543 \\"
        cmd "  --offer gophish-phishing-simulator --plan standard-v2"
        printf '\n'
        fwd "Hello,"
        fwd ""
        fwd "Please enable programmatic deployment for our subscription on the"
        fwd "HailBytes Marketplace offering. Portal path: Marketplace -> the"
        fwd "offering -> 'Want to deploy programmatically? Get started' -> set"
        fwd "our subscription to Enable -> Save."
        fwd ""
        fwd "It is a one-time setting and creates no resources by itself."
        fwd ""
        fwd "Thank you."
    fi
fi

# ===========================================================================
# Compute quota
# ===========================================================================
if has "exceeding approved" || has "QuotaExceeded" || has "OperationNotAllowed" \
   || has "VcpuLimitExceeded" || has "InstanceLimitExceeded"; then
    hit "Compute quota"
    FAM="$(grep -oiE "approved [A-Za-z0-9]+ Cores quota" "$LOG" | awk '{print $2}' | sort -u | head -1)"
    LIM="$(grep -oiE "Current Limit: [0-9]+" "$LOG" | grep -oE '[0-9]+' | head -1)"
    does "This subscription or account has no room for the instance size"
    cont "requested${FAM:+ (family ${FAM})}."
    [ "${LIM:-x}" = "0" ] && \
        cont "Current Limit is 0 — the quota was never granted here at all, so it is not something that frees up on its own."
    printf '\n'
    who "You, by picking a family with room — or an admin, for an increase."
    if [ "$CLOUD" = "aws" ]; then
        do_ "Check what this account can run, then lower the instance type or"
        cont "request an increase in Service Quotas:"
        cmd "aws service-quotas list-service-quotas --service-code ec2 \\"
        cmd "  --query \"Quotas[?contains(QuotaName,'On-Demand')].[QuotaName,Value]\" --output text"
    else
        do_ "See what this subscription can actually run today:"
        cmd "az vm list-usage --location <region> \\"
        cmd "  --query \"[?contains(name.value,'Family')].[name.value,currentValue,limit]\" \\"
        cmd "  -o tsv | awk -F'\\t' '\$2+0<\$3+0'"
        cont "Then set vm_size to a size in a family that has room."
        printf '\n'
        cont "Note that every Dsv5 size — D2s_v5 through D64s_v5 — draws ONE"
        cont "pool, standardDSv5Family. If that pool is 0, no Dsv5 size works,"
        cont "whatever its vCPU count. Azure commonly grants it 0 in a"
        cont "subscription that has never asked for it, which is why the module"
        cont "default is a B-series size."
    fi
fi

# ===========================================================================
# Leftovers from an earlier attempt
# ===========================================================================
if { has "needs to be imported into the State" || has "already exists"; } \
   && { has "azurerm_marketplace_agreement" || has "Microsoft.MarketplaceOrdering/agreements"; }; then
    # Not debris. Marketplace terms are accepted once per SUBSCRIPTION, and the
    # provider refuses to create the agreement when they already are -- so the
    # second deployment into a subscription (a second MSSP client, or anyone who
    # ran preflight --accept-terms first) fails here. The generic advice below
    # would send them to delete a resource group, which fixes nothing.
    hit "Marketplace terms are already accepted on this subscription"
    does "Terms are per subscription, not per deployment. Another deployment"
    cont "(or an earlier preflight --accept-terms) already accepted them, and"
    cont "Terraform will not create what already exists. Nothing is broken."
    printf '\n'
    who "You. Nothing here needs an admin."
    do_ "Stop this deployment managing the terms. In terraform.tfvars:"
    cmd "accept_marketplace_terms = false"
    cont "then re-run the apply. Do NOT import the agreement instead: whichever"
    cont "deployment owns it CANCELS the terms for the whole subscription when it"
    cont "is destroyed, which breaks image swaps and scale-out for every other"
    cont "deployment there. See docs/AZURE_MSSP_RUNBOOK.md, Step 9."
elif has "needs to be imported into the State" || has "already exists"; then
    hit "A resource already exists from an earlier attempt"
    does "An earlier run created this and did not finish, so Terraform has no"
    cont "record of it — and the cloud will not create it twice. This is"
    cont "leftover debris, not a permissions problem."
    printf '\n'
    who "You. Nothing here needs an admin."
    if [ "$CLOUD" = "azure" ]; then
        do_ "See what is left, including the child resources that"
        cont "'az resource list' does not show:"
        cmd "./quickstart/sweep-azure.sh list --prefix <your-prefix>"
        cmd "./quickstart/sweep-azure.sh show <resource-group>"
        printf '\n'
        do_ "For leftovers from a failed attempt, deleting is almost always"
        cont "right — importing adopts a half-built resource nobody inspected:"
        cmd "./quickstart/sweep-azure.sh delete <resource-group>"
        printf '\n'
        cont "Deploying into a NEW resource group name also works and is"
        cont "quicker, but the old resources KEEP BILLING until somebody"
        cont "removes them, and each attempt leaves another group behind."
    else
        do_ "Either import the resource, or remove it and re-run. For debris"
        cont "from a failed attempt, removing is usually right."
    fi
fi

# ===========================================================================
# Azure Postgres: zone-redundant HA entitlement
# ===========================================================================
if has "MultiAzHaIsOfferRestricted"; then
    hit "Database: zone-redundant HA is not enabled on this subscription"
    does "The message says 'not supported in this region'. That is misleading:"
    cont "Azure grants it per subscription AND per region, and only where the"
    cont "region has capacity for it. No plan can see either in advance."
    printf '\n'
    who "You, by turning it off — or an admin, by filing a quota request."
    do_ "To get a working deployment now:"
    cmd 'db_high_availability_mode = "Disabled"'
    cont "The application VMs stay hot-hot across zones either way. What this"
    cont "gives up is the DATABASE standby: losing a zone becomes a restore"
    cont "rather than an automatic failover."
    printf '\n'
    do_ "To keep database HA instead, forward this (full guide:"
    cont "docs/AZURE_POSTGRES_ZONE_REDUNDANT_HA.md):"
    printf '\n'
    fwd "Hello,"
    fwd ""
    fwd "Please raise an Azure support request to enable zone-redundant high"
    fwd "availability for Azure Database for PostgreSQL Flexible Server on"
    fwd "our subscription."
    fwd ""
    fwd "Azure returns MultiAzHaIsOfferRestricted with the message \"Multi-Zone"
    fwd "HA is not supported in this region\". File it as a quota request"
    fwd "(Service and subscription limits) for our subscription and region. If"
    fwd "Microsoft says the region is capacity-restricted, ask to keep the"
    fwd "request open until fulfilled, and which regions have capacity now."
    fwd ""
    fwd "Thank you."
fi

# ===========================================================================
# Resource provider registration (Azure)
# ===========================================================================
if has "MissingSubscriptionRegistration" || has "was not found for Microsoft." \
   || has "SubscriptionNotRegistered"; then
    hit "A resource provider is not registered on this subscription"
    NS="$(grep -oiE "Microsoft\.[A-Za-z]+" "$LOG" | sort -u | tr '\n' ' ')"
    does "Registration is one-time, subscription-scoped and non-billable. The"
    cont "modules deliberately do not register providers themselves: the"
    cont "provider's default sweeps ~70 namespaces on every apply, which fails"
    cont "closed with a wall of 403s for most least-privilege roles."
    [ -n "${NS// /}" ] && cont "Namespaces mentioned in this log: ${NS% }"
    printf '\n'
    who "Anyone with */register/action on the subscription. Often not you."
    do_ "If you hold the rights, this names and fixes the missing ones:"
    cmd "./quickstart/preflight-azure.sh ha"
    printf '\n'
    fwd "Hello,"
    fwd ""
    fwd "Please register these resource providers on our subscription:"
    fwd "Microsoft.Compute, Microsoft.Network, Microsoft.KeyVault,"
    fwd "Microsoft.DBforPostgreSQL, Microsoft.OperationalInsights,"
    fwd "Microsoft.Storage, Microsoft.Cache."
    fwd ""
    fwd "Registration creates no resources and is not billable:"
    fwd "az provider register --namespace <name>"
    fwd ""
    fwd "Thank you."
fi

# ===========================================================================
# Globally-unique names
# ===========================================================================
if has "AccountNameInvalid" || has "StorageAccountAlreadyTaken" \
   || has "is already in use" || has "NameNotAvailable" \
   || has "BucketAlreadyExists"; then
    hit "A globally-unique name is taken"
    does "Storage account, Key Vault, database server and S3 bucket names are"
    cont "unique across the whole cloud, not just your account. Something has"
    cont "this one already — most often your own earlier attempt."
    printf '\n'
    who "You. Change the name prefix and re-run."
    do_ "In the quickstarts, set or change customer (or environment) in"
    cont "terraform.tfvars, which changes every generated name, then re-run"
    cont "the apply. Nothing checks these names in advance, so a clash only"
    cont "shows here."
fi

# ===========================================================================
# Key Vault service endpoint / VNet conflicts (module-version issues)
# ===========================================================================
if has "SubnetsHaveNoServiceEndpointsConfigured" \
   || has "ConflictingPublicNetworkAccessAndVirtualNetworkConfiguration"; then
    hit "A module-version issue"
    does "Both of these were fixed in the modules in September 2026. Seeing"
    cont "one means the version in use predates the fix."
    printf '\n'
    who "You, by updating the module reference."
    do_ "Check the version or ref you are pinned to:"
    cmd "grep -rn 'source\\|ref=' *.tf | grep hailbytes"
    cont "Then move to the current release and re-run. Do not work around"
    cont "these by hand — the fixes are in the module for a reason."
fi

# ===========================================================================
# A VM extension / Run Command failed
#
# This is the 2026-09-07 smoke failure, and the most misleading class in this
# file: the apply goes red at resource 55 of 59, so it reads like a deployment
# fault, when the deployment is finished and a POST-deployment script is what
# failed. That distinction decides whether you tear down or not, so it is
# stated before anything else.
# ===========================================================================
if has "VMExtensionProvisioningError" || has "RunCommandHandlerLinux" \
   || has "failed to execute command"; then
    hit "A script on the VM failed, after the VM itself was built"
    does "The infrastructure was created. What failed is a script Azure ran ON"
    cont "a VM afterwards, so almost nothing here needs rebuilding."
    printf '\n'

    # exit 127 from a shell is specifically "command not found", so name the
    # missing binary outright rather than leaving it buried in escaped JSON.
    MISSING="$(grep -oE '[a-zA-Z0-9_.-]+: command not found' "$LOG" \
                 | sed 's/: command not found//' | sort -u | tr '\n' ' ')"
    RCNAME="$(grep -oE 'Run Command Name: "[^"]+"' "$LOG" \
                | sed 's/.*"\(.*\)"/\1/' | sort -u | tr '\n' ' ')"
    [ -n "${RCNAME// /}" ] && cont "Run Command: ${RCNAME% }"
    if [ -n "${MISSING// /}" ]; then
        printf '%sNOT ON THE IMAGE%s  %s\n' "$C_BLD" "$C_OFF" "${MISSING% }"
    fi
    printf '\n'

    case " $MISSING " in
        *" az "*)
            who "Us, not you. Nothing you configured caused this."
            do_ "Read the script output above the error first. If it says"
            cont "'bundle written', THE BACKUP SUCCEEDED. The script then called"
            cont "the Azure CLI for an extra server-side snapshot, and the"
            cont "HailBytes image does not ship one, so it exited 127 with the"
            cont "real work already done. On a fresh deployment there was"
            cont "nothing to snapshot yet either."
            printf '\n'
            do_ "Confirm the deployment is up, which it very likely is:"
            cmd "terraform output admin_url"
            cont "Open that URL. If the console loads, you are deployed. Do NOT"
            cont "tear down and start over on account of this error."
            printf '\n'
            cont "Fixed in the modules on 2026-09-07: the backup now reports the"
            cont "snapshot step as skipped, and prints the command to run"
            cont "yourself, instead of failing the apply. If your bundle is"
            cont "older than that, ask for the current one."
            ;;
        *)
            who "You can tell which in one step, below."
            do_ "See whether the deployment itself finished:"
            cmd "terraform output admin_url"
            cont "If that prints a URL and the console opens, the infrastructure"
            cont "is up and only the on-VM script failed. Re-running the apply"
            cont "retries the script and nothing else."
            printf '\n'
            do_ "Azure nests the script's own output inside the error as escaped"
            cont "JSON, which is why it is unreadable. Pull it out with:"
            cmd "grep -o '\"output[^,]*' $LOG | head -1"
            ;;
    esac
    printf '\n'
    cont "Azure's troubleshooting page for this extension:"
    cmd "https://aka.ms/RunCommandManagedLinux"
fi

# ===========================================================================
# AWS teardown and rebuild
#
# The AWS modules protect data by default -- RDS and load-balancer deletion
# protection, an Object-Locked backup bucket, a seven-day Secrets Manager
# recovery window -- so terraform destroy and a same-name rebuild each stop
# with an error that is correct but not self-explanatory.
# ===========================================================================
if has "Cannot delete protected DB Instance" \
   || has "deletion protection is enabled"; then
    hit "Deletion protection is on, which is what stopped the destroy"
    does "The database or load balancer is protected on purpose, and the"
    cont "destroy stopped partway. Nothing is broken; nothing was lost."
    printf '\n'
    who "You."
    do_ "Turn protection off in its own apply, then destroy again:"
    cmd "terraform apply -var deletion_protection=false"
    cont "That also turns off the database's final snapshot, so take the"
    cont "export first if you have not: docs/AWS_MSSP_RUNBOOK.md, Step 10."
fi

if has "BucketNotEmpty"; then
    hit "A bucket still holds objects, so it cannot be deleted"
    does "The backup bucket (Object Lock) and the access-log bucket are not"
    cont "force-destroyed, by design. Every object version has to go first."
    printf '\n'
    who "You. Deleting from the backup bucket needs s3:BypassGovernanceRetention."
    do_ "Empty it, then re-run the destroy:"
    cmd "./quickstart/empty-bucket-aws.sh <bucket name from the error>"
fi

if has "already scheduled for deletion"; then
    hit "A secret with this name is still in its recovery window"
    does "Destroying a deployment schedules its secrets for deletion after"
    cont "seven days. Re-creating the same names inside that window fails."
    printf '\n'
    who "You."
    do_ "Delete the old secrets now (it cannot be undone), then re-apply:"
    cmd "aws secretsmanager delete-secret --force-delete-without-recovery --secret-id <name from the error>"
    cont "Or deploy under a different environment name instead."
fi

if has "AddressLimitExceeded" || has "VpcLimitExceeded"; then
    hit "The region is out of Elastic IPs or VPCs"
    does "Each quickstart builds its own VPC, and HA and autoscale use two"
    cont "Elastic IPs for NAT. The default limit is five of each per region."
    printf '\n'
    who "Whoever can request AWS service quota increases."
    do_ "Request an increase in Service Quotas, or deploy into another region."
    cont "Check the headroom first with:"
    cmd "./quickstart/preflight-aws.sh ha"
fi

# ===========================================================================
printf '\n'
if [ "$FOUND" -eq 0 ]; then
    printf '%sNo known failure signature in %s%s\n' "$C_YLW" "$LOG" "$C_OFF"
    printf 'The lines below mention an error. If you are stuck, these plus the\n'
    printf 'log file are what to send — an unrecognised failure is worth adding\n'
    printf 'to this tool, so please do open an issue with them.\n\n'
    grep -nE '^Error:|Status: "|error:|failed' "$LOG" 2>/dev/null | head -12 | sed 's/^/  /'
else
    printf '%s%d known issue(s) explained.%s\n' "$C_BLD" "$FOUND" "$C_OFF"
    printf 'Each is either a change you can make yourself or a block to forward.\n'
    printf 'If you forward one, no further detail is needed.\n'
fi
printf '\n'
