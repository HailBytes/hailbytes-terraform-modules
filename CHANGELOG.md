# Changelog

All notable changes to this project are documented here. Format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versioning follows [SemVer](https://semver.org/).

## [Unreleased]

### Changed

- **Documentation snippets now pin `f921324`, not `33b5fc1`**, so a new deployment copied from the docs gets the PostgreSQL and Redis fixes below.
- **All AWS HA and autoscale modules: `db_engine_version` now defaults to `16`, not `16.4`.** AWS lists 16.4 as deprecated, so a new deployment could not create its database. **Existing deployments:** the plan may show an in-place `engine_version` change on the database; it is not a replacement. If you set `db_engine_version` yourself, check that the minor version is still offered.

- **Documentation snippets now pin `33b5fc1`, not `1294d40`.** The old pin predated the data-loss, first-time setup, Azure naming and SAT autoscale shared-key fixes below, so a new deployment copied from the docs hit all of them. Existing deployments that move their pin should read the migration notes first.
### Added

- **`sat-aws-autoscale`, `asm-aws-autoscale`: `enable_alb_access_logging` (default `true`) and `alb_access_log_retention_days`** (default: `access_log_retention_days`), the same names the HA tier uses (#57). Nothing changes unless you set them; the existing bucket is moved in state, not replaced.

- **`sat-aws-ha`, `sat-azure-ha`, `sat-aws-autoscale`, `sat-azure-autoscale`: new `admin_trusted_proxies` (default `[]`), the addresses or CIDR ranges of the proxies in front of the SAT admin console.** The console takes a client address from `X-Forwarded-For` only for a request arriving from one of these, which is what IP allowlists on API tokens and SCIM are checked against. Unset, the boot payload is unchanged. On the HA tiers the value reaches an existing VM only when that VM is replaced; on the autoscale tiers setting or changing it rolls the instances. **Needs a SAT image release that reads `HAILBYTES_SAT_ADMIN_TRUSTED_PROXIES`.** The shared tier modules carry the variable too, and ignore it for ASM.

- **`ha-hot-hot/azure`, `sat-azure-ha`: `shared_backend_certificate` (default `false`). One backend TLS certificate for every app VM, from Key Vault, trusted by App Gateway.** Each VM used to make its own self-signed certificate at first boot (CN `hailbytes-sat-admin`, 365 days), and App Gateway v2 pins a self-signed backend by trusting the certificate itself, so `appgw_backend_root_cert_pem` could only ever trust the one VM it was read from. That meant three failures: the second VM was never trusted, a VM replaced by the rolling upgrade was untrusted until someone re-uploaded its certificate (a 502 on a customer deployment on 2026-10-13), and the trust lapses when the certificate expires a year after first boot.

  With it on, the module creates `azurerm_key_vault_certificate.backend` (`hailbytes-backend-tls`, CN = `appgw_backend_host_header`, default `hailbytes-sat-admin`, PEM, 5 years). Key Vault generates the key, so it never enters Terraform state. The deployer gets `Key Vault Certificates Officer` to create it, the certificate's name travels in the VM payload as `backend_cert_secret_name`, and the gateway trusts it as `backend-shared`. It does **not** auto-renew: a renewal re-keys in Key Vault while the gateway still trusts the old certificate and the VMs keep serving it until they restart. Expiry emails the vault's certificate contacts.

  **Needs a SAT image whose bootstrap reads `backend_cert_secret_name`.** An older image ignores it and keeps its own certificate, which the gateway then does not trust. **Switching on a running deployment:** keep `appgw_backend_root_cert_pem` set, because the gateway trusts both while the VMs roll, since custom_data is in `ignore_changes` and only a replaced VM gets the new payload. Then replace both VMs (`./go.sh upgrade` in the deployment bundles), then drop `appgw_backend_root_cert_pem`. With it on, `appgw_backend_protocol = "Https"` no longer needs `appgw_backend_root_cert_pem` at all. ASM images do not support it, so `asm-azure-ha` does not expose it.

### Fixed

- **Azure autoscale: new deployments no longer create an Azure Cache for Redis.** Microsoft refuses it to tenants that had none before April 2026 ([what's new](https://learn.microsoft.com/azure/azure-cache-for-redis/cache-whats-new)), so an apply there would fail, and the images do not use it. The quickstarts, the setup wizard and the copy-paste snippets now set `enable_managed_redis = false`. The module default is unchanged, so an existing deployment keeps its cache. **If you use the modules directly on such a tenant, set it yourself.**

- **`quickstart/azure-single` can open the SAT landing pages to targets.** It did not take `phish_allowed_cidrs`, so only the admin CIDRs could reach them and a live campaign recorded no clicks. The default (inherit `allowed_cidrs`) is unchanged.

- **`quickstart/deploy.sh` no longer stops AWS CloudShell users at the first step.** AWS CloudShell has no Terraform, so the script exited saying both Cloud Shells ship it. It now offers to download a checksum-verified Terraform into `~/bin`, as the AWS runbook does by hand.

- **SAT autoscale (`sat-aws-autoscale`, `sat-azure-autoscale`): instances now share session keys, the key that encrypts stored credentials, and the initial admin password.** Each instance made its own, so a login did not carry from one instance to another, an SMTP password or SSO client secret saved through one could not be decrypted by another or by its replacement, and which admin password worked depended on which instance booted last. The modules now create the two secrets the HA tiers already use and pass their names at boot. ASM is unchanged.

  **Upgrade impact (SAT autoscale only):** applying this rolls the instances. **Afterwards, re-enter the secrets saved in the console** (SMTP and IMAP passwords, SSO client secret, webhook and integration secrets) and have users re-enrol MFA, because what was encrypted under an instance's own key cannot be read with the shared one. Keep a local admin account without MFA, or be ready to reset MFA from the instance, before you apply.

- **`enable_managed_redis` / `redis_endpoint_override`: the descriptions no longer say a cache is needed.** The HailBytes images do not connect to Redis today. No default changes; set `enable_managed_redis = false` to stop paying for one.

- **Azure: an underscore or upper case in `name_prefix` / `environment` no longer fails the Key Vault, Key Vault key, Log Analytics workspace, PostgreSQL server, Redis or VM hostname names** (#135). The characters Azure refuses are replaced or lower-cased for those resources only. Names that already deploy are unchanged, so an existing deployment plans no rename.
- **Azure: an upper-case or underscored `name_prefix` / `environment` no longer produces an invalid backup or flow-log storage account name.** The derived name now keeps only lower-case letters and digits. Names that already deploy are unchanged.
- **AWS tiers: short retention settings no longer fail at apply.** The ALB log and backup lifecycle rules kept a fixed 30/90-day storage transition even when the retention variable was shorter, which S3 rejects. A transition is now left out when retention does not reach past it. Defaults and longer values render the same rules as before.

- **AWS HA and autoscale, and Azure autoscale: the boot payload now carries the database host, user and name** that the SAT image requires before it writes its database settings. Azure autoscale also carries `db_port` and `db_sslmode`, the same fields as the other tiers (#84).
- **Database VM first boot (AWS and Azure HA) failed** on `$$` escaping and on data-disk device resolution. On Azure the database VM now uses its own identity, granted `Key Vault Secrets User` before it boots.
- **AWS with a customer-managed key:** the key policy and instance roles now grant what CloudWatch Logs, alarms, Auto Scaling, Secrets Manager and backups need. The HA load balancer log bucket uses SSE-S3, the only option ELB supports.
- **Missing permissions:** pre-patch snapshots on AWS, and the Key Vault grant for the single-VM disk encryption set on Azure.
- **`quickstart/sweep-azure.sh` delete skipped its hostname guard** when the public IP list failed. Preflight, state bootstrap, the sender reputation check, the wizard, the Cloud Shell scripts and `explain.sh` now report failures and bad input.
- Also: the admin-port rule for a shared VM/load balancer subnet, a warning for admin access open to `0.0.0.0/0`, a `/20` minimum for `vpc_cidr`, the `alb_access_logs_bucket` output on the AWS HA modules, and runbook and patching-doc corrections.

  **Migration notes: what an existing deployment's plan shows.**

  - **AWS autoscale: the launch template changes, so an instance refresh replaces every app instance.** One IAM role policy is added.
  - **Azure autoscale: `custom_data` changes, so the scale set does a rolling upgrade.**
  - AWS single, and HA with an RDS database: one IAM role policy is added for snapshots. On single, the pre-patch SSM document updates in place. HA `user_data` is ignored after creation, so running VMs keep their old payload.
  - AWS with `enable_customer_managed_key = true` (the autoscale default): the key policy and role policies update in place, as does the HA load balancer log bucket's encryption. On an account that has never had an Auto Scaling group, a second `apply` is needed before instances can start. The identity running Terraform needs `iam:ListRoles`.
  - Azure HA with `db_mode = "vm"`: an identity and a role assignment are added, the database VM's identity is updated in place, and `azurerm_role_assignment.db_vm_kv_reader` is destroyed. A database VM that already failed first boot is not repaired, because `custom_data` is ignored.
  - Azure HA with a shared VM/load balancer subnet and a non-443 admin port: network security rules are added.
  - Azure single with a customer-managed key: one role assignment is added.
  - If you copied `ha-hot-hot/azure/examples/basic`, adding `vm_subnet_is_lb_subnet = true` removes the VM network security group and its association.
  - A `vpc_cidr` smaller than `/20` is now refused at plan.

- **AWS, every tier: the first `terraform plan` of a default deployment failed with `Invalid count argument`.** The grant that lets the instances write to the backup bucket took its `count` from the new bucket's id, which is unknown until the bucket exists. `create_backup_bucket` defaults to `true`, so this hit everyone who did not turn it off. The tests all did, with a comment that blamed the mock; the real provider fails the same way. The count now comes from the inputs. The resource keeps its address, so an existing deployment plans no change.
- **`quickstart/aws-sat-autoscale`, `quickstart/aws-asm-autoscale` could not plan at all.** They built two private subnets for a tier that requires three. They now set `az_count = 3`, and `preflight-aws.sh autoscale` counts three Elastic IPs.
- **`quickstart/azure-single`, `quickstart/azure-asm-single` could not plan at all.** They never asked for the public IP that their `console_url` is built from, so the plan stopped on a null value. They now set `associate_public_ip = true`, as their READMEs always said.
- **`unlimited-scale/azure`: the database create was refused.** `public_network_access_enabled` was left at the provider default of `true`, which Azure rejects for a server in a delegated subnet. Set to `false` on the primary and replicas, as `ha-hot-hot/azure` already does.
- **`single-vm/aws`: replacing the instance replaced the data volume too, with an empty one.** A new `key_name` or the documented `-replace` upgrade makes the instance's zone unknown until apply, and the volume takes its zone from there. The volume now keeps its zone and is re-attached. It also takes a final snapshot before it is ever deleted.
- **AWS HA and autoscale: turning off `db_deletion_protection` also turned off the final RDS snapshot.** That is the documented first step of a teardown, so following it deleted the last copy of the data. A destroy now always leaves `<prefix>-final-<id>`. New `db_skip_final_snapshot` (default `false`) is the way to decline it.
- **`ha-hot-hot/azure`: changing `enable_customer_managed_key` on a running deployment planned the deletion of the database.** Azure sets this only at creation. The plan now stops and says what to do.
- **`sat-aws-ha`, `asm-aws-ha`, `asm-azure-ha` refused `db_mode = "external"`**, which the module behind them accepts and the wizard offers.
- **Autoscale, both clouds: every apply reset the fleet to its starting size,** terminating scaled-out instances under load. The running count now belongs to the autoscaler. `asg_desired_capacity` / `vmss_default_count` apply at creation only; raise the minimum to keep more running.
- **`quickstart/deploy.sh` could not complete a deployment on either cloud.** Its `main.tf` had no provider, region, network or certificate; it passed `db_mode` and `db_replica_count` to modules without them; the external database password never reached the module; on AWS it ignored the size you chose, which on 2 vCPU means a software bill four times the one quoted. It now writes a complete configuration, checked in tests against all twelve modules. It also: continues an interrupted deployment when run again instead of overwriting it; explains a failed plan or apply, which `set -e` used to prevent; pins the module to a commit and the image to the newest active version (it pinned the first listed, usually the oldest); offers remote state on AWS; and accepts an address without `/32`.
- **The Cloud Shell scripts allowed Cloud Shell's own address, not yours,** so nobody could open the finished console. They now ask. `cloudshell.sh` also reads Terraform's approval from the terminal (under `curl | bash` it read the script's next line and cancelled), and keeps an existing `terraform.tfvars` on a rerun.
- **`preflight-aws.sh`, `preflight-azure.sh` ended with "Preflight complete" over a shortage reported screens earlier.** The last lines now list what to fix, including a `terraform.tfvars` region that differs from the one checked. Exit codes are unchanged. A B-series size is no longer reported as "not offered" when its numbers fail to parse.
- **An address without a prefix length in `allowed_cidrs`** is now refused with a message that says to add `/32`. `single-vm` warns when no address can open the console, including when `0.0.0.0/0` was dropped ([#68](https://github.com/HailBytes/hailbytes-terraform-modules/issues/68)).
- **Windows: `quickstart/explain.sh` recognised no failure in Git Bash.** Its `grep -iF` aborts there, so every error read as unknown.
- **Windows: `.gitattributes` keeps scripts and Terraform files on LF.** With CRLF, the first-boot and Run Command scripts inside the modules reached Linux with carriage returns.

  **Migration notes: what an existing deployment's plan shows.** Nothing is replaced. AWS HA and autoscale: 1 `random_id` to add and the database updated in place (snapshot settings only, kept in Terraform's state; no RDS change or restart). AWS single: the data volume updated in place (`final_snapshot`). A Windows checkout may also show its Run Commands updated in place once, for the line endings. The new snapshots are billed per GB-month until you delete them. In CI or sandboxes that destroy on every run, set `db_skip_final_snapshot = true`.

- **`quickstart/azure-ha` could not set up Entra ID sign-in or Entra SSH.** `admin_public_url` (the origin SSO callbacks are built from) and `enable_management_access` (the `AADSSHLoginForLinux` extension behind `az ssh vm`) existed on the module but not on the root, so a `terraform.tfvars` setting either was ignored with an undeclared-variable warning. The root now takes both, and `quickstart/azure-asm-ha` takes `enable_management_access`. Both default off, so an existing deployment plans no change.
- **`quickstart/deploy.sh` pointed at a credentials file that does not exist.** Its closing "Next steps" said the first-boot password was in `~/hailbytes-sat-initial-credentials.txt`, for either product. It now prints the real location per product: `/opt/hailbytes-sat/hailbytes-sat-initial-credentials.txt` for SAT, `DJANGO_SUPERUSER_PASSWORD` in `/opt/hailbytes-asm/.env` for ASM. These are the same paths the quickstart roots' `initial_credentials_command` reads.

- **`ha-hot-hot/azure` (`sat-azure-ha`, `asm-azure-ha`): a VM replaced by the rolling upgrade booted with no Key Vault access.** Each app VM used its own system-assigned identity, and its `Key Vault Secrets User` grant could only be created after the VM existed, because it needs the VM's principal id. `terraform apply -replace=...vm[N]` creates the VM with a NEW principal, so the replacement's first boot asked Key Vault for the database password with an identity that had no grant yet, and the grant made a moment later takes minutes to propagate. The image does not start the app without that password.

  The app VMs now share one user-assigned identity, `azurerm_user_assigned_identity.vm` (`<prefix>-vm-id`), granted `Key Vault Secrets User` and, when a backup account is configured, `Storage Blob Data Contributor`, before any VM is created. A replacement inherits the identity with its grants already in place. This is the shape the AWS module already had, with one instance profile for every node.

  **What an existing deployment's plan shows on upgrade:** 1 identity and 1-2 role assignments to add, the app VMs updated in place (identity only; the provider does not shut the VM down for it), and the per-VM `vm_kv_secrets_user` / `vm_backup_writer` grants destroyed. Nothing is replaced. A running VM does not read Key Vault again until it reboots, by which time the new grant is in place.

  **With `enable_management_access = true` the VMs keep their system-assigned identity, and its per-VM grants.** `AADSSHLoginForLinux` needs one, and IMDS hands out the system-assigned identity to a token request that names none, which is how every published image asks. Those deployments therefore still depend on the per-VM grant at first boot, so the race remains for them until the image requests the shared identity explicitly.

  `quickstart/sweep-azure.sh imports` maps the new identity and its grants to their addresses.

### Documentation

- **`docs/PATCHING_AND_MIGRATION.md` said a plain `terraform apply` installs a new AMI. It does not:** the image is in `ignore_changes`, so the apply reported "No changes" and the instance stayed unpatched. It now gives the `-replace` command per tier. The same command in `docs/AZURE_PATCHING_AND_MIGRATION.md` had an address that matches nothing when you use a product module, and Terraform ignores that silently.
- **The README's AWS cost table priced `t3.large`** as the default size. It now says which size it prices and that the modules default to 8 vCPU.
- **`quickstart/tests/plan_roots_test.sh`** plans all thirteen quickstart roots with mocked providers. Nothing planned them before.
- **The deploy videos are now committed:** the five Azure and four AWS SAT chapters, 2 to 5 minutes each and under 13 MB apiece, in [`docs/videos/rendered/`](docs/videos/rendered) with caption tracks and terminal recordings. [`docs/videos/README.md`](docs/videos/README.md) links each one.
- **Every `?ref=v1.0.0` module source is now a commit SHA.** No `v1.0.0` tag exists ([#48](https://github.com/HailBytes/hailbytes-terraform-modules/issues/48)), so a snippet copied from any README failed `terraform init` with "reference not found". The notes explaining that are replaced by one saying why the pin is a SHA. Cutting a tag remains open in #48.
- **The README no longer says each product module ships `examples/basic`.** Only the tier modules (`single-vm`, `ha-hot-hot`, `unlimited-scale`, per cloud) and `network` do. It now points at those and at the `quickstart/` roots.
- **`docs/AZURE_PROGRAMMATIC_DEPLOYMENT.md`**: what the portal's "programmatic deployment" switch is, the three ways to accept the image terms, and why one owner (outside Terraform) is the rule. Linked from the Azure MSSP runbook, Step 2.
- **Customer deploy videos: chapter scripts and reproducible recording sources** in [`docs/videos/`](docs/videos), with separate Azure and AWS cuts that never name each other's cloud.

- **Client identifiers removed from tests and examples.** A subscription ID, a customer resource-group name, an admin CIDR and a naming standard taken from a customer deployment are replaced with placeholders (`00000000-...`, `customer-net`, `203.0.113.0/24` from the documentation range, `examplephish`). Every assertion is unchanged in shape. The quickstart HA README also stops listing Redis and immutable backup storage as part of the default deployment; both have defaulted off since #98 and 336828d.

- **`MultiAzHaIsOfferRestricted` is not purely a subscription entitlement, and changing region can help.** The module, `explain.sh` and the quickstart README said the region always supports zone-redundant Postgres and only the subscription was missing a grant. Microsoft's answer to a North Europe request (September 2026) was that the region is capacity-restricted for new zone-redundant Flexible Server deployments. Azure grants it per subscription and per region, only where there is capacity. The `database_has_a_standby` check message, variable comments and the explainer's forwardable text now say that, and the forwarded request is filed as a quota request instead of arguing the premise.

  New [docs/AZURE_POSTGRES_ZONE_REDUNDANT_HA.md](docs/AZURE_POSTGRES_ZONE_REDUNDANT_HA.md): how to file the request, the reply to send when Microsoft offers to keep it open (keep it open until fulfilled, ask which regions have capacity, escalate through the account team), the data-residency question to settle before anyone proposes moving region, and adding the standby later in place.

- **`asm-azure-ha` / `sat-azure-ha`: `db_high_availability_mode` no longer describes `SameZone` as cheaper.** It bills the same as `ZoneRedundant`; the core module already said so.

### Security

- **The Application Gateway subnet now gets an NSG, bounded by `allowed_cidrs`. Without it, enabling the gateway put the admin console on the internet.** Found on a live customer deployment: they ran phase 2, and the console became reachable from outside their allow-list.

  Every input was doing its job; the composition was the hole. `allowed_cidrs` is enforced by NSGs on the **VM** and **load-balancer** subnets. The Application Gateway sits in its own subnet and nothing attached an NSG to it, so it answered 443 from anywhere. And because the gateway reaches the backends from its own subnet IPs — which the `AzureLoadBalancer` service tag does not cover — a caller wiring this up correctly has to put the gateway subnet **into** `allowed_cidrs`. So the full path was:

  ```
  internet -> gateway (nothing filtering it) -> a subnet IP that IS on the
  VM allow-list -> VM admin_port
  ```

  New `associate_appgw_subnet_nsg` (default `true`) creates the NSG, allows inbound 443 from each `allowed_cidrs` entry, and associates it with `appgw_subnet_id`. Also plumbed through `asm-azure-ha` and `sat-azure-ha`.

  **The GatewayManager rule is part of the fix, not a detail.** Attaching any NSG brings the default `DenyAllInBound` into play, and Application Gateway v2 requires inbound `GatewayManager` on TCP 65200-65535 or Azure cannot report backend health and the gateway goes `Unknown`. A bare deny-all would have broken the gateway it was protecting, so the module creates that rule itself rather than leaving it to the caller. `AzureLoadBalancer` inbound and outbound-to-internet are left to the NSG defaults, which Microsoft is explicit should not be overridden with a `Deny`. ([infrastructure configuration](https://learn.microsoft.com/en-us/azure/application-gateway/configuration-infrastructure))

  **BREAKING for any deployment already running the gateway.** That subnet had no NSG, so the gateway served the whole internet on 443 regardless of `allowed_cidrs`. After this, it serves `allowed_cidrs` only — which is the point, but it will cut off anyone outside that list on the next apply. Set `associate_appgw_subnet_nsg = false` if your landing zone owns that subnet's ingress; if you do, that NSG must carry the GatewayManager rule itself.

### Changed

- **`asm-azure-ha` stops overriding the core `vm_size` default; ASM HA now defaults to `Standard_D2s_v3` (2 vCPU), not `Standard_D4s_v5`.** The wrapper is the public API and forwards its own value, so while it carried a default of its own, **#104's quota fix never reached ASM HA callers at all** — they kept drawing `standardDSv5Family`, the pool Azure routinely grants a limit of `0` to a subscription that has never asked for it:

  ```
  409 OperationNotAllowed: exceeding approved standardDSv5Family Cores quota.
  Location: northeurope, Current Limit: 0
  ```

  The VMs are created after the network, load balancer, Key Vault and database, so that lands about twelve minutes into an apply and leaves a part-built stack to tear down; clearing it needs a support request.

  The override existed for a real reason — `hailbytes-asm/docs/HARDENING_GUIDE.md` set a 4 vCPU minimum, and the core's 2 vCPU would have shipped ASM under its own floor. ASM performance work has since brought that minimum down to 2 vCPU, which is what makes aligning correct here rather than merely tidy. **The HARDENING_GUIDE still documents 4 and needs updating to match.**

  Two consequences, both stated in `docs/SKU_DEPLOYMENT_MATRIX.md`:

  - **BREAKING for existing ASM HA deployments that do not pin `vm_size`.** Changing `vm_size` replaces the VM, so both nodes are replaced on the next apply after taking this ref, dropping from 4 vCPU to 2. Pin `vm_size = "Standard_D4s_v5"` to stay where you are, or set a size from measured load.
  - ASM HA metered vCores drop from 8 to 4, which matches no purchasable SKU — the smallest, `HB-ESS`, is 8. `sat-azure-ha` already had this gap; ASM now shares it rather than introducing it.

  This clears the last error from the wrapper-drift job, which had been failing on `main` since the check was tightened. It is now 0 errors.

### Added

- **`asm-azure-ha` / `sat-azure-ha`: new `admin_public_url`, the origin users reach the console on (e.g. `https://sat.example.com`).** Behind the Application Gateway, SAT built SSO callback URLs from the VM listen address, so Entra ID sign-in failed: `redirect_uri=https://0.0.0.0:3333/sso/callback/microsoft` got `AADSTS900971`, and rewriting it at the gateway only moved the failure to the token exchange (`AADSTS500112`). The value travels in `custom_data`, the SAT bootstrap writes it to `HAILBYTES_SAT_ADMIN_PUBLIC_URL` on every boot, and the binary builds its SSO and SAML callbacks from it. Needs a SAT image that reads that variable; older images ignore it.

  Defaults to `null`. `custom_data` is in `ignore_changes`, so setting it on a running deployment plans clean and replaces nothing: it reaches each VM on that VM's next `-replace`, which is the rolling procedure in [docs/AZURE_PATCHING_AND_MIGRATION.md](docs/AZURE_PATCHING_AND_MIGRATION.md).

- **ASM on the HA and autoscale tiers: a shared cluster key, so the nodes can form one deployment.** `ha-hot-hot` and `unlimited-scale`, on both clouds, now create a 64-byte `asm-cluster-key` secret when `product = "asm"` and pass its name (Azure) or ARN (AWS) in the node payload as `asm_cluster_key_secret_name` / `asm_cluster_key_secret_arn`. ASM images with cluster mode (HailBytes/hailbytes-asm#1734) derive their encryption key, Django secret and Hatchet cookie secrets from it, so every node agrees. The autoscale tier also gains the initial admin password secret the HA tier already had, plus `db_name` / `db_user` in the Azure payload. SAT payloads are unchanged; each module's tests assert that.

- **A complete quickstart root for every product, cloud and tier.** `quickstart/azure-asm-{single,ha,autoscale}` and `quickstart/aws-{sat,asm}-{single,ha,autoscale}` join the SAT-on-Azure roots. Every root builds its own network, takes the same optional `customer` input (per-client names and a `customer=<name>` tag on everything), and outputs `console_url` and `initial_credentials_command`, so first login is the same command everywhere.
  - **AWS roots** need only `allowed_cidrs`.
    - HA and autoscale generate a self-signed certificate and import it into ACM unless `acm_certificate_arn` is set, so a first deploy needs no domain.
    - `deletion_protection` (default `true`, as in the modules) is the one switch to lift before destroy.
    - A plan-time guard refuses name prefixes over 26 characters, the most a load-balancer name can take with the modules' suffixes.
    - The network module's flow log is turned off, because the workload module creates one under the same names.
    - The single-VM root skips NAT gateways, which saves two of the region's five default Elastic IPs.
  - **The autoscale roots** start at 2 vCPU instances, a ceiling of 4 and no read replicas, each stated in the README.

- **`docs/AWS_MSSP_RUNBOOK.md`**, the AWS twin of the Azure runbook: ten steps from an empty account to a live console and back with `terraform destroy`, for SAT and ASM. Teardown covers the export, lifting deletion protection, emptying the object-locked buckets, and what survives.
  - **It warns about the final snapshot.** Lifting deletion protection also turns off the final RDS snapshot, so the export is the only copy.
  - **It is labelled untested.** No customer has yet deployed through the AWS path. `docs/AZURE_MSSP_RUNBOOK.md` now covers ASM as well as SAT.

- **AWS helpers.**
  - **`bootstrap-state-aws.sh`** creates a versioned, encrypted, TLS-only S3 state bucket per account and region, one key per client, with S3-native locking.
  - **`empty-bucket-aws.sh`** empties the object-locked backup bucket and the access-log bucket so destroy can remove them. It refuses buckets without a `Product=hailbytes-*` tag and requires the name to be typed.
  - Tested in the new `quickstart/tests/aws_helpers_test.sh`, run in CI.

- **`preflight-azure.sh --product asm`** checks the ASM listing.

- **`preflight-aws.sh`** checks the actual shape you will deploy.
  - **`--instance-type` and `--max-count`.** The vCPU check now covers the instance type and count you will run.
  - **Elastic IP and VPC headroom.** It reports both: two EIPs per HA deployment against a default limit of five per region stops the third client in a region.

- **`explain.sh`** recognises RDS and load-balancer deletion protection, `BucketNotEmpty`, secrets still in their recovery window, and Elastic IP or VPC limits.

- **`docs/AZURE_MSSP_RUNBOOK.md`: one client, from an empty subscription to a live console and back to nothing with `terraform destroy`, in ten numbered steps, for all three Azure tiers.** It forks once, on whose subscription the deployment lands (the MSSP's, or the client's with a service principal the client owns), and is otherwise the same path for single VM, HA and autoscale. Teardown is a first-class step rather than a footnote: export first, lift delete locks in their own apply, read the destroy plan for `azurerm_marketplace_agreement`, then destroy, verify with `sweep-azure.sh`, and remove the client's state blob. It closes with what the first customer deployments hit and what now prevents each one.

- **`quickstart/azure-autoscale`: a complete root config for the autoscale tier,** matching `azure-single` and `azure-ha` (networking included, two required inputs). Three defaults differ from the module's, each for a reason stated in its README: `vm_size = "Standard_D2s_v3"` (the DSv3 pool, not the DSv5 one new subscriptions are often granted 0 of), `vmss_max_count = 4` (every instance meters) and `db_replica_count = 0` (each replica is a full server).

- **`customer` on the three Azure quickstart roots, and `HB_CUSTOMER` on both `cloudshell.sh` scripts: one deployment per client in the same subscription.** It prefixes every resource and the resource group with the client name, which matters because Postgres server and storage account names are globally unique and two clients on the default names collide. It also tags everything `customer=<name>`, so Cost Management can split the infrastructure bill by client. Null reproduces today's names exactly, so an existing deployment plans clean. The Cloud Shell scripts give each client its own clone and state key, where a second run previously reused the first client's directory. The HA root also forwards `key_vault_reader_principal_ids`. `azure-ha-byoip` gains an `accept_marketplace_terms` passthrough (default `true`, unchanged) for the same reason. Both HA roots also gain `enable_db_delete_lock` and `enable_public_ip_delete_lock` passthroughs (default `false`, as in the module). `azure-ha-byoip/README.md` already told readers to set the second one, which that root did not accept.

- **`preflight-azure.sh autoscale [--max-count N]`.** Same providers as HA, zones 1-3 checked, and quota sized for the scale-out ceiling rather than the floor.

- **`explain.sh` recognises Marketplace terms that are already accepted** and says to set `accept_marketplace_terms = false`, instead of falling through to the leftover-resources advice, which pointed at deleting a resource group.

- **Terraform state that survives the session that created it: `quickstart/bootstrap-state-azure.sh`.** The quickstart ran `terraform init` with no backend, so state landed in `$HOME`. In Azure Cloud Shell that directory only survives if the session has a storage account mounted — an ephemeral session discards it, and the deployment carries on running with nothing describing it. A customer hit exactly this between phase 1 and phase 2 of an App Gateway rollout, and could not proceed.

  The new script creates the state storage and writes the `backend.tf`, in one command, before the first apply. The account it creates is configured for that job specifically: blob versioning, so a bad state write can be rolled back; **shared keys disabled**, because the access key is a bearer credential for all of your infrastructure state, with `use_azuread_auth` and a `Storage Blob Data Contributor` grant to the running identity in its place — a subscription Owner is *not* a data-plane reader, and without the grant `init` fails with a 403 that names the container and not the cause; no public blob access; and a `CanNotDelete` lock on the state resource group. Role assignments are eventually consistent, so container creation retries rather than failing.

  `deploy.sh` now asks, defaulting to yes, and runs it before `init`; a bootstrap failure is survivable rather than fatal. `azure-ha/cloudshell.sh` runs it unless `HB_SKIP_REMOTE_STATE` is set. Both degrade to a loud warning and a backup instruction rather than silently reverting to the old behaviour.

- **`docs/AZURE_STATE_RECOVERY.md`: recovering a deployment whose state is gone.** Restoring service first and separately — a detached load-balancer public IP is one `az` command, and no Terraform decision should hold it up — then rebuild vs import, with rebuild as the default recommendation. It also states the three things that make the situation less dangerous than it reads: every generated secret is already in Key Vault, the database carries a `CanNotDelete` lock, and the VMs set `ignore_changes` on `source_image_reference` and `custom_data`.

  The Key Vault detail is the useful one. `hailbytes-db-password`, `hailbytes-session-keys` and `hailbytes-admin-initial-password` are the only surviving copies of what `random_password` / `random_id` generated, so importing those resources from the vault is what makes a recovery rotate nothing. The page is honest that the `random` provider's importers do not reconstruct every argument, so a replacement diff is still possible, and says what each rotation actually costs.

- **`key_vault_name_random_suffix` on the Azure HA and autoscale tiers, and their four product wrappers.** Appends a 6-character suffix, keyed on `resource_group_name` and `location`, to the derived Key Vault name.

  The derived name was `<name_prefix>kv` — unique per `name_prefix`, which is not the same as unique per deployment. Key Vault names are **globally unique**, the modules set `purge_protection_enabled = true` (the disk encryption set requires it), and a deleted vault reserves its name for **30 days** with no force-purge. So:

  - Two stacks sharing a `name_prefix` cannot coexist. On module defaults `name_prefix` falls back to `hailbytes-<product>-<environment>`, so every default `sat`/`prod` caller in the world asks Azure for `hailbytessatprodkv`.
  - Changing `resource_group_name` to get past a half-built stack — the obvious reaction to "resource group already exists" — plans a destroy of the old group, vault included, then a create of a vault with **the same name**, which fails on the name its own destroy just spent:

    ```
    400 SoftDeletedVaultDoesNotExist: A soft deleted vault with the given name
    does not exist.
    ```

    The message is about recovery, so it reads as soft delete or RBAC. It is neither. This is the 2026-09-09 customer failure, and `recover_soft_deleted_key_vaults = false` does not prevent it — that run had the flag set.

  The suffix carries `keepers` on the resource group and location rather than being a bare `random_string`: without them the value is drawn once and never redrawn, so a deployment that moves resource group would carry the old group's vault name into the new one — the exact reuse the suffix exists to prevent.

  **Opt-in, default `false`, and it has to stay that way.** Turning it on for a deployment that already has a vault renames one, and a renamed Key Vault is a destroyed one — taking the database password, the session keys and the disk encryption key with it, cascading into a replacement of the disk encryption set and every disk it encrypts, and then reserving the old name for 30 days so the module ref cannot simply be rolled back. New deployments should set it true; both Azure HA quickstart roots now do. An existing deployment should instead set `key_vault_name` to the name it already holds, which pins that name explicitly rather than leaving it an accident of `name_prefix`.

- **`enable_public_ip_delete_lock` on the Azure HA tier and its two product wrappers.** Places a `CanNotDelete` management lock on the public IPs the module creates — the load-balancer frontend, and the Application Gateway frontend when `enable_application_gateway = true`.

  Azure has **no undelete for a public IP**: a deleted address goes back to the pool and someone else can take it. A customer's reserved address was created inside the deployment's own resource group and went with it when a failed attempt was torn down; the A record had to be re-pointed at a newly reserved address, and the old one was gone for good.

  Same shape and same trade-off as `enable_db_delete_lock`, so the same default (`false`): the lock blocks deletion by anyone, `terraform destroy` included, which is what protects a production address and what makes a PoC teardown fail part-way. Never applied to a caller-supplied `public_ip_id` or `appgw_public_ip_id` — those are the caller's resources, in whatever resource group they reserved them in.

- **`quickstart/explain.sh`: turn a failed deployment into the next thing to do.** A failed apply prints what the cloud said, which is often not what to do about it — and sometimes not even what went wrong. Three real examples, all of which cost a customer round trip to diagnose:

  | The cloud says | The cause actually is |
  |---|---|
  | `SoftDeletedVaultDoesNotExist` on a Key Vault | RBAC scope. The provider's pre-create lookup is a subscription-scoped read that resource-group-scoped access cannot perform, and the refusal puts it on the recover path for a vault that never existed |
  | `Multi-Zone HA is not supported in this region` | A per-subscription offer entitlement. The region does support it; changing region does not help |
  | `exceeding approved standardDSv5Family Cores quota` | Every Dsv5 rung draws that one pool, so no Dsv5 size works regardless of vCPU count |

  For each failure it recognises it prints what happened, **who** can fix it — the deployer or whoever administers the subscription — and the exact command or portal page. Where the fix needs more access than the deployer has, it prints a paragraph to forward as-is, with the refused action and scope extracted from the cloud's own message, so the request needs no conversation. Covers both clouds: Azure RBAC and AWS IAM refusals, Marketplace terms and programmatic-deployment enablement, compute quota, leftover resources, provider registration, globally-unique name collisions, and the Postgres HA entitlement.

  Read-only: no cloud credentials, no API calls, so it is safe to run against a log somebody emails you. `deploy.sh` runs it automatically when an apply fails, and falls back to printing a one-line `curl` for it when the wizard was itself run via `curl | bash` and has no sibling files on disk.

  `quickstart/tests/explain_test.sh` (42 assertions) uses real error text rather than paraphrases — the tool matches provider strings, so a paraphrased fixture tests the paraphrase. It also asserts that **nothing is invented**: every script path, module variable and marketplace identifier the tool emits is checked against this repository. Advice that does not work costs a round trip *and* the reader's confidence in everything else printed. Neuter-checked by pointing the tool at a nonexistent script and a non-existent variable; both fail the suite.

### Fixed

- **`network/azure`: every apply after the first planned to remove the Postgres subnet's `Microsoft.Storage` service endpoint.** Azure adds that endpoint when the first Flexible Server is provisioned into the delegated subnet; it carries WAL uploads to Azure Storage, and Microsoft documents that removing it may disrupt the server's connectivity. The module never declared it, so a live HA upgrade plan showed `service_endpoints = [- "Microsoft.Storage"]` on the database subnet. It is now declared, which makes that plan clean and is a no-op for a subnet that already has it. Covered by `tests/postgres_storage_service_endpoint.tftest.hcl`.

- **`unlimited-scale/azure`: the scale set could not read its own Key Vault.** The VMSS identity had no role on the vault, so a node could not fetch the database password the payload pointed it at. That affected SAT too. It now gets `Key Vault Secrets User`.

- **The Azure single-VM quickstart's `console_url` pointed at the Azure portal, not the console.** It passed through the module output of the same name, which is the portal page for the VM, so the README's health check curled the portal. It is now `https://<ip>:3333/` for SAT and `https://<ip>/` for ASM.

- **The SAT autoscale quickstart told readers to fetch a Key Vault secret that tier never creates.** The autoscale tier has no shared admin-password secret (the module says so). The README now uses `initial_credentials_command`, which reads each instance.

- **`preflight-aws.sh` implied a visible AMI meant the account was subscribed.** Marketplace AMIs are visible to every account; a missing subscription shows only at launch, as `OptInRequired`. It now says so.

- **`explain.sh` said the preflight checks generated names for availability.** Neither preflight does. The advice now says to change `customer` or `environment`.

- **A second deployment in one subscription failed on the Marketplace terms, and destroying any deployment cancelled them for all of them.** Terms are per subscription, but every module accepts them through an `azurerm_marketplace_agreement` it then owns. The provider refuses to create one that is already accepted (`already exists - to be managed via Terraform this resource needs to be imported`), and deletes it by *cancelling* the terms, which then breaks image swaps and scale-out for every other HailBytes deployment in the subscription. Found while writing the MSSP runbook, not yet hit in the field, because every deployment so far was the first in its subscription. With `customer` set the quickstart roots now default `accept_marketplace_terms` to `false` and the runbook accepts the terms once with `preflight-azure.sh --accept-terms`. Unset, behaviour is unchanged. The module default is untouched: flipping it would destroy, and so cancel, the agreement on every existing deployment's next apply.

- **`preflight-azure.sh single` checked the wrong quota pool.** It shared HA's default size, `Standard_D2s_v3`, but the single-VM module still defaults to `Standard_D4s_v5`, so it reported room in `standardDSv3Family` for an apply that draws `standardDSv5Family`, the pool most often granted 0. It now checks the size the single tier actually deploys.

- **`quickstart/deploy.sh` writes a `.gitignore` for every deployment.** It was written only on the external-database path, so every other deployment got a working directory holding state and `.terraform/` with nothing excluding them.

- **`public_ip_id` and `appgw_public_ip_id` naming the same address is now refused at plan time.** An Azure public IP attaches to exactly **one** resource, so the load balancer and the Application Gateway cannot share the reserved address DNS already points at — even though that is the only shape in which the hostname never moves, and therefore the first thing an operator tries. Azure refuses it part-way through building the gateway:

  ```
  PublicIPAddressCannotBeUsedBySeveralResources
  ```

  Both inputs are plain variables, so the clash is knowable at plan time. Caught there it costs nothing; caught at apply it leaves a half-built gateway to unpick, typically on the morning of a cutover.

  **The message is product-aware, because the answer is.** On SAT the two frontends are not interchangeable: the gateway carries one listener on 443 to the admin console and has no port-80 path, while the load balancer carries `443 -> admin_port` **and** `80 -> phish_port` on a single frontend — so freeing the load balancer's address for the gateway takes the phishing landing pages off the internet. SAT gets told to reserve a second address. ASM, where the load balancer carries only the admin port, gets both routes including the two-apply handover. This is the same correction `azure-ha-byoip/README.md` received in #107, applied to the module's own error text so it cannot be read in isolation and get it wrong.

- **A plan that will move DNS now says so.** New `check "gateway_frontend_address_moves_dns"` on the Azure HA tier: with `enable_application_gateway = true`, a caller-supplied `public_ip_id` and no `appgw_public_ip_id`, the gateway becomes the front door and creates an address of its own — so a record registered against the reserved address no longer reaches the console. That is a legitimate configuration, and on SAT it is the *correct* one, so this warns rather than blocking. It stays silent when the load-balancer frontend is internal, where no public load-balancer address existed to point at.

  Product-aware for the same reason as above: SAT is told this is two hostnames rather than one moved record — the console on the gateway, the landing pages staying on the load balancer's address — and told explicitly not to free that address up. ASM is told to reserve an address for the gateway.

- **Azure quickstarts and examples set `recover_soft_deleted_key_vaults = false`.** It defaults to `true`, and on `true` the provider will not create a Key Vault until it has checked whether a soft-deleted one already holds the name. That check is a **subscription-scoped** read:

  ```
  Microsoft.KeyVault/locations/<region>/deletedVaults/<name>/read
  ```

  An operator whose access is scoped to a resource group rather than the whole subscription — a common shape in enterprise tenants, where roles are granted per resource group — cannot perform it. The provider does not treat the refusal as "cannot tell": anything other than a clean 404 puts it on the recover path, so it asks Azure to *recover* a vault that never existed and the apply dies with

  ```
  400 SoftDeletedVaultDoesNotExist: A soft deleted vault with the given name
  does not exist.
  ```

  Observed in a customer tenant on 2026-09-07 on a freshly randomised name in a brand-new resource group, so nothing was colliding. The message names soft delete while the cause is RBAC scope, which is why it is expensive to diagnose.

  Fixed in `quickstart/azure-ha`, `quickstart/azure-single`, `quickstart/azure-ha-byoip` and the `single-vm` / `ha-hot-hot` / `unlimited-scale` Azure examples. The `network/azure` example is unchanged — it creates no vault. This lives in the caller's provider block, not in the modules, so anyone with their own root configuration should add it there too; `explain.sh` says so if they hit it.

### Changed

- **`sweep-azure.sh imports` covers the whole deployment, not just the load balancer.** It previously emitted the resource group, the load balancer and its children, one diagnostic setting, the Key Vault and the vnet — roughly a tenth of what a tier module creates, which is not enough to reach a clean plan. It now also covers subnets and their NSG/NAT associations, NSGs and their rules, public IPs, NICs and their pool and NSG associations, VMs, extensions, disks and disk attachments, Redis with its private endpoint and DNS zones, Postgres with its configurations, database and lock, storage with its policy and containers, the App Gateway, the monitor stack, role assignments, and the `random_*` imports read back from Key Vault.

  Two refusals are deliberate. It never invents an address for a resource it does not recognise — it warns instead, because an import under the wrong address stays silent until a later apply proposes to change the wrong thing. And it never emits an import for a public IP supplied through `public_ip_id` or `appgw_public_ip_id`: that address belongs to the customer, and adopting it would let a later `terraform destroy` delete it, which Azure cannot undo.

  Addresses carrying an index or a `for_each` key are derived from the Azure resource name, and flagged where the derivation is not certain — VM ordering under a custom `vm_names`, and the `-lb-nsg` name that both the tier and network modules use.

- **`quickstart/azure-ha-byoip/README.md` corrects what the App Gateway does to the load balancer.** It said the load balancer "becomes an internal hop" once the gateway is enabled. On SAT that is wrong and expensive: the gateway carries one listener on 443 to the admin console and has no port-80 path to the phishing server, so the load-balancer frontend has to stay public or the landing pages leave the internet. The page now says SAT needs **two** reserved addresses and two hostnames, and that freeing up the load balancer's address for the gateway takes the console down for nothing.

- **`asm-azure-ha` and `sat-azure-ha` stop overriding three core defaults.** The wrappers are the public API, so a wrapper default silently beats the core's for every caller. `enable_pre_patch_run_command` was still `true` in both, which would have re-enabled the create-time hazard below for exactly the people the change is for. `db_delegated_subnet_id` and `private_dns_zone_id` were required on `asm-azure-ha` while the core declares them optional (`null`); adding the default only widens what the wrapper accepts, so no existing caller breaks. Caught by the wrapper-drift job, which had been red on `main` for these.

- **`enable_pre_patch_run_command` now defaults to `false` on the Azure HA tier.** `azurerm_virtual_machine_run_command` **executes on create** — it does not merely register the script the way the `aws_ssm_document` it mirrors does. So a first apply ran a pre-patch backup against a brand-new, empty instance, at the one moment such a backup cannot be useful, and let any non-zero exit from it fail the whole deployment. On a customer's 2026-09-07 run that is exactly what happened: the script called an Azure CLI the marketplace image does not ship, exited 127 *after* writing a valid backup bundle, and took the apply red at resource 55 of 59 with every piece of infrastructure already built and working.

  The script is fail-soft about the missing CLI now, but the shape of the hazard was unchanged: a Portal convenience document was wired so that its dry run decided whether a 45-minute deployment succeeded. Turning it **on in a later apply** installs the document and runs it once against a live instance, which is a real backup — that is the recommended way to have it. `enable_post_patch_run_command` stays `true`: executing on create is useful there, because it fails an apply whose nodes are not serving.

  The `unlimited-scale/azure` equivalent is a VMSS extension with empty `settings`, so it does not auto-run and is unaffected.

- **`db_high_availability_mode` documents how to add the standby later, and no longer calls `SameZone` cheaper.** Switching `Disabled` → `ZoneRedundant` once a subscription's zone-redundant Postgres entitlement is granted updates the server **in place** rather than replacing it — `zone` is already in the server's `ignore_changes`, so the pin the module sets while HA is off does not fight the platform for placement once Azure owns it. Worth stating, because the common shape is a deployment that shipped `Disabled` after `MultiAzHaIsOfferRestricted` and adds the standby weeks later, and "will this rebuild my database?" is the question that stalls it.

  The description also claimed `SameZone` "is cheaper with a lower SLA". It is not cheaper: the standby is a full server in both modes, so both bill 2x compute and 2x storage. `SameZone` trades the zone-loss SLA for lower replication latency.

- **Azure `vm_size` now defaults to `Standard_B4ms` (4 vCPU, burstable), not `Standard_D8s_v5`.** All three Azure tier modules and all six Azure product wrappers. AWS `instance_type` is unchanged on `m6i.2xlarge`, so the two clouds no longer default to the same rung.

  The Dsv5 default **could not deploy** in a subscription that had never been granted Dsv5 quota. Every Dsv5 rung — `D2s_v5` through `D64s_v5` — draws one pool, `standardDSv5Family`, and Azure routinely grants that pool a limit of `0`. An HA pair at the old default needed 16 vCPUs of it. Observed on a HailBytes test subscription, 2026-09-07:

  ```
  409 OperationNotAllowed: exceeding approved standardDSv5Family Cores quota.
  Location: northeurope, Current Limit: 0, Current Usage: 0, Additional Required: 2
  ```

  It fails late, which is what makes it expensive: the VMs are created after the network, load balancer, Key Vault and Flexible Server, so the failure lands about twelve minutes into an apply and leaves a part-built stack to tear down. Clearing it needs a support request. B-series quota is granted by default, so `Standard_B4ms` deploys first time.

  **What this costs.** `single-vm/azure` now meters 4 vCores at its default, and the smallest purchasable SKU is 8 — so that tier's default no longer maps to a SKU. HA and autoscale still land on `HB-ESS` (8 metered). And B-series is burstable: it banks CPU credits while idle and throttles to a fraction of a core when they are spent, which suits pilots and steady low load rather than sustained campaign sending. `Standard_D8s_v5` stays on the ladder and stays the published purchasable rung; moving to it is a `vm_size` change once quota is granted. Rationale and the commercial trade: [docs/SKU_DEPLOYMENT_MATRIX.md](docs/SKU_DEPLOYMENT_MATRIX.md).

  `Standard_B4ms` was added to the `vm_size` validation ladder (`Standard_B2s` was already there as the 2-vCPU pilot rung). `quickstart/preflight-azure.sh` now defaults to the same size, maps any `Standard_B*` to the `standardBSFamily` quota pool rather than only `Standard_B2s`, and `quickstart/deploy.sh`'s autoscale cost warning quotes 4 vCPU per node on Azure instead of 8 — quoting 8 would have overstated the bill by double.

  **Existing deployments that rely on the default will see a size change on their next plan.** Pin `vm_size` explicitly to stay where you are.

  New `tests/vm_size_default.tftest.hcl` pins the default, that it is 4 vCPU rather than 2, that the Dsv5 training floor stays selectable, that `B4ms` passes its own validation, and that an off-ladder size is still refused. Nothing asserted the default before this — the other 51 runs passed unchanged when it moved, which is how a default ships broken.

### Added

- **`quickstart/sweep-azure.sh`: find and clean up the leftovers from repeated test deploys.** Debris from a failed or abandoned apply is not inert — a half-built load balancer, an orphaned diagnostic setting or a pre-existing key vault makes the *next* apply stop partway through with `already exists - to be managed via Terraform this resource needs to be imported`, after other resources have already been created, so the failed apply leaves debris of its own. Until now finding that meant a hand-written `az` loop per group, and the child resources most likely to be responsible are invisible to `az resource list`.

  `list` / `show` / `imports` change nothing; only `delete` does. `show` reports the child resources `az resource list` omits. `imports` **prints** `terraform import` commands for a human to read and never runs one — for test debris, deleting is almost always right and importing almost never is, because `terraform import` writes ownership into state and a resource whose settings don't exactly match the configuration is then mutated by the next apply and deleted by the next destroy. When it does emit them it includes the load balancer's children (pool, probes, rules), since importing the load balancer alone just moves the same failure one layer down.

  `delete` refuses outright when the hostname passed to `--hostname` currently resolves to an address inside the group: Azure has **no undelete for a public IP**, so deleting the group loses the address permanently and forces a DNS change. Locks, storage accounts and unattached public IPs are reported before it asks for the group name to be typed. There is no `--force`.

  A failed lookup is never rendered as an empty result: a filter that matches nothing says so and lists what does exist, and an unreadable subscription exits non-zero with the CLI's own error rather than reporting "nothing to clean up" — the answer that would be most costly to believe.

- **`ha-hot-hot/azure` (and `asm-azure-ha` / `sat-azure-ha`): `lb_frontend_public`, to stop traffic bypassing the App Gateway.** The gateway does not sit *in front of* the load balancer — its backend pool points at `azurerm_network_interface.vm[*].private_ip_address`, so the two are **parallel** public entry points to the same `admin_port`. An operator who enabled the gateway specifically to attach a `waf_policy_id` therefore still had a second, un-WAF-ed public route to that port, and no way to close it short of giving up the gateway.

  `lb_frontend_public = false` (valid only with `enable_application_gateway = true`) gives the load-balancer frontend a private address in `lb_subnet_id`, leaving the gateway as the single public route. Two contradictions are refused at plan time rather than silently resolved: without the gateway, an internal frontend would leave nothing publicly reachable at all; and with `public_ip_id`, one of the two inputs would have to be ignored (the gateway's address is `appgw_public_ip_id`).

  **What this does not close.** `var.allowed_cidrs` already bounded both paths, so this was never an open internet surface — it is defence in depth, and it matters most where a WAF policy is attached. It also does not change the *default*: `true` preserves today's behaviour exactly, so no existing deployment moves.

  **Check your egress before setting it.** This module defines no outbound rule, so backend VMs take implicit outbound SNAT from the load balancer's public frontend. Making it internal removes that path. `network/azure` attaches a NAT Gateway to the workload subnet by default and a NAT Gateway takes precedence over LB SNAT regardless, so the documented composition is unaffected — but a hand-built network with no NAT Gateway and no other egress would lose outbound internet, which for SAT means campaign email stops leaving.

  The same gap exists in `unlimited-scale/azure`, where the scale set is a member of both backend pools. It is **not** closed there yet — that public IP has no `count` to branch and the pool membership needs the same treatment — so it is recorded in a comment above the resource instead of half-fixed.

- **`quickstart/azure-ha-byoip`: a first-class path for bring-your-own IP and TLS on your own domain.** [`quickstart/azure-ha`](quickstart/azure-ha) passes neither `public_ip_id` nor any `appgw_*` input, and the `network/azure` module it composes with creates no Application Gateway subnet — so the three things customers running their own authoritative DNS actually ask for (register the A record *before* the first apply, terminate TLS with their own certificate on their own hostname, and name the VMs to a host-naming standard) were reachable only by hand-writing a root module. This quickstart does all three, and documents the two-phase apply that TLS forces.

- **`ha-hot-hot/azure` (and `asm-azure-ha` / `sat-azure-ha`): `appgw_public_ip_id`, to bring your own Application Gateway frontend address.** `public_ip_id` fronts the **load balancer**. When `enable_application_gateway = true` the gateway becomes the front door and the load balancer becomes an internal hop, so a customer who had reserved an address and pre-registered DNS against it found the console answering on a module-created address instead — with no input available to change that. Same contract as `public_ip_id`: Static, Standard SKU, lifecycle stays the caller's, so the address survives a `terraform destroy` and the DNS record stays valid across a rebuild.

- **`ha-hot-hot/azure` (and both HA wrappers): a `key_vault_id` output.** The apply identity receives *Key Vault Secrets Officer*, so when the apply runs as a service principal no human can read or rotate the database password or the shared session keys. Granting an operator afterwards needs the vault's **resource ID** as the role-assignment scope, and the existing `key_vault_uri` output cannot be used for that — callers were left reconstructing the ID by hand. With this, break-glass access is a one-liner against `terraform output` and needs no re-apply:

  ```
  az role assignment create --role "Key Vault Secrets User" \
    --assignee <upn-or-object-id> --scope "$(terraform output -raw key_vault_id)"
  ```

### Fixed

- **`ha-hot-hot/azure`: Postgres HA could not be turned off, so a subscription without the zone-redundant offer had no way through.** `high_availability` was an unconditional block with `mode = var.db_high_availability_mode`, and azurerm has no value meaning "off" — the only way to disable it is to omit the block. A subscription that is not entitled to zone-redundant Postgres therefore failed roughly fifteen minutes into the create, after the server had already been accepted:

  ```
  Status: "MultiAzHaIsOfferRestricted"
  Multi-Zone HA is not supported in this region. Please choose a different
  region. For exceptions to this rule please open a support request...
  ```

  The message is misleading: this is a **per-subscription offer entitlement**, not a regional capability. North Europe supports zone-redundant Postgres; the customer's subscription was not entitled to it, and no amount of changing region would have helped. `terraform plan` cannot see entitlement.

  The block is now `dynamic` on `db_high_availability_mode == "Disabled"`, and the variable validates against `ZoneRedundant | SameZone | Disabled`. **The default is unchanged** — an entitled subscription still gets a zone-redundant standby without asking. `Disabled` costs the *database* its standby, so a zone loss becomes a restore rather than a failover; the application tier stays hot-hot across zones 1 and 2 either way. `tests/db_ha_mode.tftest.hcl` pins all four paths, verified by reverting the block to unconditional and confirming only the `Disabled` run fails.


- **CI: `terraform init` now retries a registry/network failure instead of turning `main` red.** On `36839bd` one of fourteen Azure `terraform validate` jobs failed with `could not connect to registry.terraform.io: ... read: connection reset by peer`, on a commit that changed no Terraform at all — thirteen sibling jobs resolving the same provider from the same registry passed. A red `main` nobody can attribute to a change is worse than a slow one: the next person either re-runs on faith or bisects a phantom.

  `.github/scripts/tf-init-retry.sh` wraps the three `terraform init` sites (module validate, module test, examples validate) with up to 3 attempts and a 5s/15s backoff. It deliberately does **not** blanket-retry: the output is matched against known-transient patterns (registry unreachable, discovery-document failure, connection reset, TLS/i-o timeout, 502/503/504, provider install error) and **anything else fails on the first attempt**, so a bad provider constraint or a missing variable still goes red as fast as it did before. Retrying those would triple time-to-red on the failures that matter and make a genuinely broken config look merely slow. Verified against a stub `terraform` on all four paths: success once, a real error once, transient-then-success, and transient throughout.

- **CI shellcheck covered 5 of the repo's 10 shell scripts.** The step listed paths by hand, so `keyvault-maintenance.sh`, `check-sender-reputation.sh`, both `cloudshell.sh` files — and any script added later — were never linted. It now `find`s every `*.sh` and passes `-x` to follow `source`. All 10 pass at `-S warning` today, so widening the gate turns nothing red; the point is that the next script cannot silently escape it.

- **`quickstart/preflight-azure.sh`: the vCPU quota check had never actually run, and the test suite reported it green.** It read `az vm list-usage --location <loc> -o tsv`, grepped for the family slug, and took the two numbers with `awk '{print $(NF-1)}'` / `awk '{print $NF}'`. That output is tab-separated, but `name.localizedValue` contains spaces — `"Standard DSv5 Family vCPUs"` — and awk's default splitting is on *any* whitespace, so every field shifted: `$NF` landed on the family slug and `$(NF-1)` on the word `vCPUs`. The numeric guard immediately below then rejected them and the script printed *"Could not read quota for <region>"* on every invocation. A pre-flight whose entire job is catching a short quota before a deployment call silently never checked one.

  It now selects both values by name (`--query "[?name.value=='<family>']|[0].currentValue"`), so column order cannot break it, and validates that what comes back is digits before any arithmetic — a bare word reaching `$(( ))` aborts the run outright under `set -u`.

  **The mock is the real fix.** `quickstart/tests/cloud_prereqs_test.sh` emitted the two numbers *last*, shaped so that `$NF` and `$(NF-1)` found them — and its own comment described a different column order than the data it produced. A mock written to satisfy the parser cannot test the parser. It now answers the `--query` form the script actually sends and otherwise emits a realistic row with the multi-word field in place. Restoring the old positional parser against the corrected mock fails three tests; against the old mock it passed all of them.

  One assertion was pinning the bug rather than the behaviour: *"B-series reads the BS quota pool, not DSv5"* counted occurrences of `Standard BS Family` and expected exactly **1**, which held only because the reading line never printed. Fixing the parse made it 2. It is now two assertions on the reading line itself — the right pool is read, and the wrong one is not.

  Found while auditing a customer deployment toolkit that had reproduced the same parse from this script, where it crashed instead of degrading quietly. `shellcheck -S warning` is clean across every script in the repo and cannot see this class of defect; a sweep for the same pattern (`-o tsv` followed by positional `awk`/`cut`) found no other instance.

- **The backup Storage Account could not be created at all: `ZRS` replication is not available for the `BlobStorage` account kind.** `account_kind = "BlobStorage"` was chosen deliberately — it is blob-only, so the azurerm provider makes no queue-service call over a data plane this account closes (shared keys off, public network access off, no private endpoint). But that kind offers **LRS, GRS and RAGRS only**; the zone-redundant tiers are a `StorageV2` / `BlockBlobStorage` feature. With `backup_storage_replication` defaulting to `"ZRS"`, every apply that created the account failed:

  ```
  Error: `account_replication_type` of `ZRS` isn't supported for Blob Storage accounts
  ```

  It failed *partway through*, after the load balancer, Key Vault and Redis were already built — on the Azure HA tier that is over half an hour into the apply.

  The default is now **`GRS`**, and a validation block rejects the zone-redundant values at **plan** time with a message naming the `account_kind` constraint, rather than letting Azure reject them mid-apply. For backup bundles the change is an improvement on its own terms: GRS replicates cross-region and survives the loss of the whole region, where ZRS only survives the loss of a zone.

  Fixed on all three Azure tier modules (`single-vm/azure`, `ha-hot-hot/azure`, `unlimited-scale/azure`) and all six Azure wrappers — the wrappers each carried their own `"ZRS"` default, which would have overridden a core-only fix.

  Found by the live `ha-terraform-smoke` run in `hailbytes-sat`, which is the only thing in CI that applies these modules against real Azure.

  **Upgrade impact:** `account_replication_type` is changeable in place on an existing Storage Account, so a deployment that somehow has a ZRS backup account updates without replacement. Deployments with `create_backup_storage_account = false` (the core default) are unaffected. Anyone who pinned `backup_storage_replication = "ZRS"` explicitly now gets a plan-time validation error instead of a mid-apply failure — that is the fix working, and the value to move to is `GRS`.

- **`b111065`'s storage-safety fix reached nobody: it flipped the default on the three Azure core modules and left the old value on all six Azure wrappers.** That change set `create_backup_storage_account = false` to stop an apply from outside the vnet failing `403 KeyBasedAuthenticationNotPermitted`. The cores got `false`. `sat-azure-ha`, `asm-azure-ha`, `sat-azure-single`, `asm-azure-single`, `sat-azure-autoscale` and `asm-azure-autoscale` kept `true` — and because a wrapper forwards its own value into the core, `true` won for **every caller of the product modules, which are the public API**. The fix was inert where it mattered.

  All six wrappers are now `false`, in step with their cores.

  **The check that was supposed to catch this did catch it, and could not stop it.** `wrapper_drift_check.py` printed six warnings reading `create_backup_storage_account default differs from core: core='false' wrapper='true'`, and the step was non-blocking, so the build stayed green. It now **fails** on a drifted `type` or `default` — both of which change behaviour, since the wrapper's value is the one that reaches the core — and keeps `description` drift as a warning, because that is documentation. Today that is 0 errors and 43 description warnings.

  **Upgrade impact:** callers who relied on the wrapper default to get a backup Storage Account will no longer get one and must set `create_backup_storage_account = true` explicitly — which is the same position core-module callers have been in since `b111065`, and is deliberate: that account cannot currently be created from outside the vnet. Nothing is destroyed by the default change alone; an existing account stays in state and keeps being managed while the value is `true` in your own configuration.


- **`network/azure`: `associate_subnet_nsgs = false` still created the NSGs, so the documented composition with a workload tier module could not be applied.** The flag exists for exactly one purpose — Azure permits one NSG per subnet, so a caller putting this module in front of `single-vm/azure`, `ha-hot-hot/azure` or `unlimited-scale/azure` sets it to `false` and lets the tier module own the subnet's NSG. It gated only the three `azurerm_subnet_network_security_group_association` resources, and left the three `azurerm_network_security_group` resources unconditional. `ha-hot-hot/azure` names its load-balancer NSG `"${var.name_prefix}-lb-nsg"`, which is byte-for-byte the name this module uses, so a caller who had followed the documentation exactly then hit

  ```
  Error: A resource with the ID ".../networkSecurityGroups/<prefix>-lb-nsg" already exists -
  to be managed via Terraform this resource needs to be imported into the State.
  ```

  All three Azure quickstarts pass `associate_subnet_nsgs = false`, so all three were affected; it surfaced in the SAT HA smoke run. The flag now gates creation as well as association: it is the whole baseline, on or off. Nothing is lost by not creating them — these NSGs carry no rules and an unassociated NSG filters nothing — and the default stays `true`, so standalone deployments still get the baseline set and the subnet-must-have-an-NSG control is still satisfied out of the box.

  **Blast radius.** For anyone already running with the default `true`, nothing moves. For anyone running with `false`, the next apply *destroys* three empty, unassociated NSGs — no traffic passes through them, so there is no data-path effect, but it is a destroy in the plan and should be read before it is applied.

- **`unlimited-scale` served no phishing landing pages on either cloud, so SAT's product surface was missing from the tier sold to MSSPs and large enterprises.** SAT *is* phishing simulation: the landing pages and the click/open tracking behind them are the deliverable. `modules/ha-hot-hot/azure/main.tf` already states the principle — an HA pair that only fronts the admin port is not serving the product — and the autoscale tier had exactly that shape. `local.phish_port` was computed in both `unlimited-scale/aws` and `unlimited-scale/azure` and **never referenced**: no target group, no port-80 forwarding rule, no security-group or NSG rule. A SAT autoscale deployment sent its campaign, and every target that clicked reached nothing. No open and no click was recorded, so the failure was silent on the operator's side.

  This was a deliberate deferral, not an oversight — the previous release wired `admin_port` and left the phishing frontend for a follow-up, on the grounds that adding one is a feature rather than a port correction. This is that follow-up.

  **AWS.** For `product = "sat"` the ALB's `:80` listener now forwards to a new phishing target group on `phish_port` instead of 301-redirecting to HTTPS, the ALB's egress and the instances' ingress both open `phish_port`, and the ASG registers instances in both target groups. `enable_http_redirect` (default `true`) becomes **ASM-only and inert on SAT**: `:80` cannot both redirect and serve landing pages, and a 301 sent to a target who clicked a phishing link breaks the simulation. It is gated rather than rejected so the default stays valid for both products — a validation error would have failed `plan` for every SAT caller until they edited their tfvars.

  The target group's health check is the load-bearing part. `ha-hot-hot/azure` probes over `Tcp` deliberately, because landing pages are campaign-specific and no path on the phish server is guaranteed to answer 200 on a fresh deployment. An ALB is `load_balancer_type = "application"` and cannot do TCP checks, so the equivalent is a permissive matcher on `/` rather than a guessed path: `/` falls through the phish server's catch-all route to `PhishHandler`, which answers **404** when the request carries no campaign RID; a landing page with a configured redirect answers **302**; a live campaign URL answers **200**. All three mean the server is up and routing, so the matcher is `200-499` and only 5xx drains a target. Narrowing it would reproduce the empty-pool / permanent-503 failure the `admin_port` fix cured, and would bite harder here — the ASG runs `health_check_type = "ELB"`, so an unhealthy phishing target gets the whole instance terminated and replaced.

  **Azure.** For `product = "sat"` the Standard Load Balancer gains a `Tcp` probe on `phish_port` and a rule fronting `:80`, plus a VMSS NSG rule in its own 1000+ priority band — the same four resources `ha-hot-hot/azure` uses, with the same reasoning. The **Application Gateway deliberately does not carry the phishing surface**: it exists in this module for the WAF story, and an OWASP-style ruleset in front of a simulated credential-harvest page blocks the very interactions the product exists to record. It is also opt-in and off by default, so routing the product's primary surface through it would have shipped the fix to almost nobody. The gateway fronts the admin console; the load balancer fronts the landing pages. The VMSS keeps `health_probe_id` on the admin probe, so a phishing-surface blip drops an instance out of the `:80` rotation without reimaging it.

  **A separate phishing allow-list, on both clouds.** New `phish_allowed_cidrs` on both tier modules and all four autoscale wrappers, which neither tier had. It matters for the same reason it did on the other tiers: the console is for operators on an office or VPN range, and the landing pages are for simulation targets, who are by definition somewhere else. With one shared list, an operator who locks the console down also locks every target out of the landing pages. It defaults to `null`, inheriting `allowed_cidrs`, and is inert on ASM. `unlimited-scale` has no `allow_internet_ingress` flag, so nothing here introduces a `0.0.0.0/0` default — a live simulation sets the list explicitly.

  Two `tflint` `terraform_unused_declarations` warnings on `local.phish_port` are resolved as a side effect. Deleting the local would only have relocated the warning to `variable "phish_port"`, and removing the variable would have broken all four wrappers with `Unsupported argument` — a breaking change to the public API for a lint fix.

  **Upgrade impact.**

  | Cloud | Product | What changes |
  |---|---|---|
  | AWS | SAT | **Creates** a phishing target group and a `:80` forward listener; **destroys** the `:80` redirect listener and its `alb_http_redirect` ingress rules, **replacing** them with `alb_phish` rules on the same port. **Creates** one ALB egress and one instance ingress rule on `phish_port`. The ASG's `target_group_arns` **updates in place** to register both groups; instances are not replaced. |
  | AWS | ASM | **No-op.** The `:80` redirect, its ingress rules and the admin target group are untouched. |
  | Azure | SAT | **Creates** an LB probe, an LB rule and one NSG rule per phishing CIDR. Nothing is replaced; the VMSS is not reimaged. |
  | Azure | ASM | **No-op.** |

  **The public frontend ports do not change on any tier.** 443 stays the admin console and 80 stays the port `:80` was already bound to — on SAT it now answers with landing pages instead of a redirect, which is the fix. With `phish_allowed_cidrs` left `null` the phishing surface inherits `allowed_cidrs`, so the set of CIDRs permitted on `:80` is unchanged by the upgrade; only the resource addresses carrying them move. Existing SAT deployments that relied on the `:80` redirect for operator convenience should reach the console on 443 directly.

  Regression coverage in `modules/unlimited-scale/aws/tests/feature_flags.tftest.hcl` and `modules/unlimited-scale/azure/tests/feature_flags.tftest.hcl` asserts the SAT wiring, the health-check matcher and probe protocol, the allow-list inheritance default, that opening the phishing surface does not widen the admin one, and that an ASM plan creates none of it even when `phish_allowed_cidrs` is set.

  `ha-hot-hot/aws` had the identical gap and is fixed alongside it — see the next entry.

- **`ha-hot-hot/aws` sent real admin traffic to port 443 on instances that do not bind it, while the health check probed the right port and reported green.** `aws_lb_target_group.main` and its health check were corrected to `admin_port` in an earlier release, and the inline comment claimed "only the ALB-to-instance hop moves". The hop did not move for real traffic: `aws_lb_target_group_attachment.vm` carried a literal `port = 443`, and an attachment's `port` **overrides the target group's own** — it is the port on which targets actually receive traffic.

  So on SAT the ALB probed 3333 (`config.json` `admin_server.listen_url = 0.0.0.0:3333`), the probe succeeded, the target reported healthy and the pool looked green, while every request arriving on the 443 listener was forwarded to instance port 443, which nothing binds. **That is worse than the empty pool the `admin_port` fix cured**, because a healthy-looking target group presents as an application fault rather than a network one — there is nothing in the load-balancer console to suggest a misconfiguration.

  ASM was unaffected, but only by coincidence: its `admin_port` derives to 443, so the literal happened to agree. This tier was also the only one carrying the literal — `unlimited-scale/aws` registers instances through the ASG's `target_group_arns`, which inherits the target group's port, and `single-vm/aws` has no load balancer at all.

  The attachment now uses `local.admin_port`, and the target group's comment no longer claims a correction it did not deliver. Three regression runs in `modules/ha-hot-hot/aws/tests/feature_flags.tftest.hcl` assert the attachment port for SAT and for ASM, that an explicit `admin_port` override reaches the attachments too, and — the assertion that would have caught this — that the attachment port and the health-check port are **the same port**, since their disagreement was the entire bug.

  **Upgrade impact:** `port` is part of an attachment's identity, so changing it **replaces both attachments** on SAT — each instance is deregistered from the admin target group and re-registered on 3333. Terraform does not order the two replacements, so plan for both nodes to be briefly out of the admin rotation at once and apply during a window, or apply with `-target` per instance to keep one node serving. Nothing else is replaced: no instance, no database, no listener, and the public 443/80 frontend is untouched. **For ASM the derived value is already 443 and the plan is a no-op.** The phishing attachments added above are unaffected — they were written against `local.phish_port` from the start.

- **`ha-hot-hot/aws` served no phishing landing pages either, and did not even declare `phish_port`.** The same defect as the autoscale tier above, one step worse: on `unlimited-scale` the variable existed and was merely unwired, so an operator could at least see the intent. Here there was no `phish_port` at all — no target group, no port-80 forwarding rule, no security-group rule, and no input to set. SAT on the AWS HA tier sent its campaign and every target that clicked reached nothing. This is the tier most production SAT customers are running today, which is why it is fixed in the same release rather than deferred again.

  The wiring mirrors the autoscale fix exactly, and the reasoning behind each choice is identical, so it is not restated here: for `product = "sat"` the ALB's `:80` listener forwards to a phishing target group on `phish_port` with a `200-499` health-check matcher on `/`, both VMs are attached to it on `phish_port`, the ALB's egress and the VMs' ingress open `phish_port`, and `enable_http_redirect` (default `true`) becomes ASM-only and inert on SAT. New `phish_port` and `phish_allowed_cidrs` on the tier module and on both `sat-aws-ha` / `asm-aws-ha` wrappers, the latter defaulting to `null` so it inherits `allowed_cidrs`.

  One deliberate difference from the admin target group: the phishing group carries **no `stickiness` block**. A landing-page request carries its own recipient ID and is stateless, so pinning a target buys nothing and skews load across a two-node pair.

  **Upgrade impact.**

  | Product | What changes |
  |---|---|
  | SAT | **Creates** a phishing target group, a `:80` forward listener, and one target-group attachment per VM; **destroys** the `:80` redirect listener and its `alb_http_redirect` ingress rules, **replacing** them with `alb_phish` rules on the same port. **Creates** one ALB egress and one VM ingress rule on `phish_port`. **No instance is replaced or restarted.** |
  | ASM | **No-op.** |

  Public frontend ports are unchanged: 443 stays the admin console, and `:80` was already bound — on SAT it now answers with landing pages instead of a redirect. With `phish_allowed_cidrs` left `null`, the set of CIDRs permitted on `:80` is identical after the upgrade; only the resource addresses carrying them move. Existing SAT deployments that relied on the `:80` redirect should reach the console on 443 directly.

  Regression coverage in `modules/ha-hot-hot/aws/tests/feature_flags.tftest.hcl` asserts the SAT wiring, the health-check matcher and protocol, that every VM is attached to the phishing group on `phish_port`, the allow-list inheritance default, that opening the phishing surface does not widen the admin one, and that an ASM plan creates none of it even when `phish_allowed_cidrs` is set.

  With this and the entry above, **every tier now serves SAT's phishing surface on both clouds.**

- **`ha-hot-hot/azure`: `lb_frontend_public = false` is now refused for SAT, because it took the phishing landing pages off the internet along with the admin bypass.** `azurerm_lb.main` declares a *single* `frontend_ip_configuration`, and two rules share it: `azurerm_lb_rule.https` (443 → `admin_port`) and, for SAT only, `azurerm_lb_rule.phish` (80 → `phish_port`). An internal frontend takes **both** internal, and the App Gateway replaces only the first — it declares one `frontend_port` (443) and one `http_listener` routing to the admin backend, with no port-80 path to the phishing server at all. So on SAT the input did not merely close the un-WAF-ed route to the admin console; it removed the product's core function from the internet, and the existing preconditions (gateway enabled, `public_ip_id` not also set) did not catch it.

  A precondition on `azurerm_lb.main` now refuses `product = "sat"` with `lb_frontend_public = false` at plan time. **ASM is unaffected and keeps the input**: `azurerm_lb_rule.phish` has `count = 0` there, so the admin port is the only thing on that frontend and the gateway genuinely does replace it. No default changed, so no existing deployment moves — `true` remains the default for both products.

  Carrying the phishing surface on the gateway instead is not an alternative: the gateway fronts the admin console only, by design — a WAF in front of a simulated credential-harvest page blocks the interactions the product records ([ARCHITECTURE.md](ARCHITECTURE.md)). To bound public access to a SAT admin console, use `allowed_cidrs`; the phishing surface has its own allow-list in `phish_allowed_cidrs`.

- **`network/azure`: the workload subnet now carries the `Microsoft.KeyVault` service endpoint, without which the Key Vault cannot be created at all.** The workload tier modules put `vm_subnet_id` in their Key Vault's `network_acls.virtual_network_subnet_ids`, and Azure validates that **every** subnet named in a Key Vault ACL has that service endpoint — regardless of `key_vault_network_default_action`, so the default `"Allow"` did not avoid it. `azurerm_subnet.workload` declared no `service_endpoints`, so the composition this repo documents (`network/azure` feeding `ha-hot-hot/azure`, which is what both Azure HA quickstarts do) failed with `400 VirtualNetworkNotValid / SubnetsHaveNoServiceEndpointsConfigured`.

  **`terraform plan` could not catch this.** The check is server-side, so the plan succeeds and the apply fails partway through — with the resource group, VNet, Postgres server and Redis cache already created, which then have to be imported or deleted before a retry because they exist in Azure and not in state.

  Found on a customer's first real apply, not in CI. A caller bringing its own network still has to add the endpoint itself; that is now documented on `vm_subnet_id` in the tier module, where someone wiring a hand-built subnet would look. A `terraform test` run pins it — asserting the declared attribute, which is checkable under `mock_provider`, unlike Azure's response.

- **`ha-hot-hot/azure`: composing this module with `network/azure` in one apply no longer fails the plan.** Since [#51](https://github.com/HailBytes/hailbytes-terraform-modules/issues/51), five resources guarding the VM-subnet NSG branched on `var.vm_subnet_id != var.lb_subnet_id` through `count`/`for_each`. Terraform resolves those during **plan**, so any caller that creates its subnets in the same `terraform apply` — passing two IDs that are still *"known after apply"* — got `Error: Invalid count argument` and no plan at all. That is the composition this repo documents: `network/azure` outputs feeding the HA module, as in [`docs/AZURE_PATCHING_AND_MIGRATION.md`](docs/AZURE_PATCHING_AND_MIGRATION.md), [`docs/DEPLOY_FROM_GALLERY.md`](docs/DEPLOY_FROM_GALLERY.md), and the `network/azure` output descriptions. The `ha-hot-hot/azure` README's own example hit it too. It reproduced only against real subnet-creating callers, never in `terraform test`, because every fixture in the suite passes literal subnet ID strings.

  The branch is now the new `vm_subnet_is_lb_subnet` input (default `false`), which is known at plan time — matching how the sibling `unlimited-scale/azure` has always gated the same NSG. A `check` block reports a flag that disagrees with the actual IDs, on the first apply where both are known.

### Changed — BREAKING

- **`enable_managed_redis` now defaults to `false`** on `ha-hot-hot/azure` and both HA wrappers. The variable's own comment has said for some time that this is "not the obvious choice it looks like"; a customer deployment settled it. Three reasons, unchanged: it is **not required for HA** (shared session hash/encryption keys make the cookie store work across nodes, hailbytes-sat#907); at the default Standard SKU it is **not zone-redundant**, so it was a single-zone dependency inside a zone-redundant topology; and when it is unreachable the app does not degrade evenly — the session store is chosen once at boot, so a dead cache logs everyone out *and* blocks logging back in, taking the admin console with it. The practical cost was the clincher: **~40 minutes of a ~45 minute apply**, and about the same again to delete.

  Turning it off removes a single-zone dependency from the login path and saves ~$101/mo. Set `enable_managed_redis = true` to opt back in; with `redis_sku_name = "Premium"` it is genuinely zone-redundant, at ~$304/mo more.

  **Upgrade impact:** an existing deployment that has a cache will plan to **destroy** it on the next apply unless `enable_managed_redis = true` is set explicitly. The destroy takes ~15–20 minutes and runs in parallel with the rest of the graph — nothing depends on the cache resource, so it does not extend the critical path. Sessions survive: the cookie store takes over.

  Five existing tests asserted the old default and were pinning it rather than the behaviour — including two genuine Redis regressions (no private endpoint, no stored access key) that now live behind `enable_managed_redis = true` in `basic.tftest.hcl` so they keep their value. The `redis_mode` output's description also claimed `disabled` meant "HA is not actually safe", which contradicted the variable's own reasoning; corrected.


- **Azure Storage-backed features now default OFF, because on their previous defaults the apply could not succeed.** `enable_flow_logs` on `network/azure` and `create_backup_storage_account` on all three Azure tier modules defaulted to `true`. Both create a Storage Account with `shared_access_key_enabled = false` **and** `public_network_access_enabled = false`, and this repo provisions no storage private endpoint and no `Microsoft.Storage` service endpoint. The `azurerm` provider nevertheless reads those accounts' **queue service properties over the storage data plane**, so an apply run from outside the VNet — Cloud Shell, a laptop, CI — failed with:

  ```
  403 KeyBasedAuthenticationNotPermitted
  "Key based authentication is not permitted on this storage account."
  ```

  Fixing the authentication does not help: `storage_use_azuread = true` moves the call to Entra, which the closed network then refuses instead. So these were not features with a caveat — with `enable_flow_logs` defaulting on, *every* caller composing `network/azure` hit an apply that could not complete. It fails on refresh as well as create, so once such an account exists a plain `terraform plan` cannot complete either.

  **Upgrade impact.** If you relied on either default and somehow have these accounts — an older provider version, or shared keys enabled out of band — the next `apply` will **destroy them**, including any backup bundles. Set the variable explicitly to `true` before upgrading to keep them. In practice a default-`true` apply could not succeed on a current provider, so most callers have nothing to lose here; check rather than assume.

- **The Azure backup Storage Account is now `account_kind = "BlobStorage"`, which REPLACES an existing account.** The provider only manages queue service properties for account kinds that support queues, so a blob-only kind removes the data-plane call that 403s. These bundles are blobs; nothing uses queues, files or tables. Applies to `ha-hot-hot/azure`, `single-vm/azure` and `unlimited-scale/azure`.

  **Upgrade impact.** `account_kind` is replacement-forcing: upgrading with `create_backup_storage_account = true` destroys and recreates the account and **loses any bundles in it**. Copy anything you need out first. Note also that this fix is **reasoned, not yet confirmed against a real apply** — which is why the default stays `false` rather than being turned back on alongside it.

  The flow-log account is deliberately **not** changed the same way: it is written by Azure Network Watcher rather than by us, and Network Watcher has its own requirements on the account type that need verifying before the kind is touched. With the default off, nobody is exposed to it meanwhile.

- **`ha-hot-hot/azure` (and `asm-azure-ha` / `sat-azure-ha`): a shared VM/LB subnet must now be declared, not inferred.** If you pass the *same* subnet ID to both `vm_subnet_id` and `lb_subnet_id`, set `vm_subnet_is_lb_subnet = true`. The module previously detected this by comparing the two IDs; that comparison is what broke every same-apply plan (see *Fixed* above), so it could not be kept.

  **Upgrade impact:** callers with two *distinct* subnets — the default, and everything `network/azure` produces — need no change. Callers sharing one subnet who do not set the flag will have Terraform plan a second NSG association on that subnet, which Azure rejects at apply, and the module's `check` block flags first. Nothing is silently unfiltered.

- **Application-node sizing defaults raised to the 8-vCore training floor, and constrained to a portable ladder.** All six tier modules and all twelve product wrappers previously defaulted to 2 vCPU (`t3.large` on AWS, `Standard_D2s_v5` on Azure) as a deliberately-cheap PoC "starter" shape. They now default to `m6i.2xlarge` / `Standard_D8s_v5` (8 vCore, 32 GB).

  *Why:* the old defaults shipped **below a hard engineering floor**. Per `hailbytes-sat/docs/VM_SCALING.md`, any instance serving training content or running the recurring automations needs 8 vCores — learner video/SCORM streams off local disk through the phish server, certificate PDFs render on the same box, and a one-minute worker tick sweeps recurring campaigns, certificate expiry, risk recomputation and remedial assignment, all contending with the co-located Postgres. Below 8 those workloads starve each other and the automation sweep slips its tick, which the customer sees as reminders arriving late. The floor is enforced per-instance in product code (`controllers/api/sizing.go`, `trainingVCoreFloor = 8`), and training ships with the phish server, so it is the default workload rather than an add-on. The old defaults also matched no purchasable SKU: the marketplace floor is 8 vCPU, so the largest thing this repo deployed by default (6 metered vCores) was smaller than the smallest thing a customer could buy. See [`docs/SKU_DEPLOYMENT_MATRIX.md`](docs/SKU_DEPLOYMENT_MATRIX.md).

  **Upgrade impact:** if you rely on the module defaults, the next `terraform apply` **replaces your instances** and roughly quadruples both the infrastructure bill and the metered licence (2 → 8 vCores per node). To keep existing sizing, pin `instance_type` / `vm_size` explicitly *before* upgrading — but note that a sub-8 node is supported only for phishing-simulation-only deployments.

- **`instance_type` / `vm_size` now reject off-ladder values at plan time.** New `validation` blocks constrain the HailBytes application node to the portable set — 2, 4, 8, 16, 32, 48, 64 vCores, mapped to `m6i.large`/`xlarge`/`2xlarge`/`4xlarge`/`8xlarge`/`12xlarge`/`16xlarge` and `Standard_B2s`/`D2s_v5`/`D4s_v5`/`D8s_v5`/`D16s_v5`/`D32s_v5`/`D48s_v5`/`D64s_v5`.

  *Why:* every rung is a stock general-purpose shape on **both** clouds at the same 4 GB-per-vCore ratio, so a deployment can move between clouds without changing tier. Critically, **neither Azure `Dsv5` nor AWS `m6i` has any general-purpose size between 16 and 32 vCPU**, so a 24-vCore deployment cannot be delivered as one VM *or* as a symmetric pair (2 × 12 does not exist either) — a `Standard_D24s_v5` now fails `terraform plan` with an explanation instead of being discovered at apply, or on an invoice.

  **Upgrade impact:** this is breaking for anyone passing a value outside that set — including the previous defaults `t3.large` (burstable T-family, not on the ladder) and any `m5.*` shape. Migrate to the equivalent `m6i` / `Dsv5` rung at the same vCPU count.

  Only the HailBytes application node is constrained. `db_instance_class`, `db_ec2_instance_type`, `db_vm_size` and `redis_node_type` remain free-form: they are cloud infrastructure, not HailBytes-licensed capacity, and they do not meter.

- **Auto-scaling baseline reduced from 3 nodes to 2** (`asg_min_size`, `asg_desired_capacity`, `vmss_min_count`). A fixed three-node steady state picked an arbitrary point on what is really a range of identical 8-vCore nodes. Two is the smallest baseline that survives a node loss, and it lines up with the HA pair at 16 metered vCores so the two shapes agree. `asg_max_size` / `vmss_max_count` are unchanged at 20. Combined with the size default, the autoscale baseline meters 16 vCores (2 × 8) instead of 6 (3 × 2).

### Added

- **`vm_names` and `db_vm_name` on the Azure HA tier**, so a customer's host-naming standard can govern the VM names outright. `name_prefix` sets every other resource, but the VMs are what a naming policy actually constrains, and `<prefix>-vm-1` cannot be coerced into `svc-web-P-01` through a prefix alone — the `-vm-N` suffix and the 1-based unpadded index are ours. `vm_names` takes exactly two names in zone order (element 0 → zone 1); `db_vm_name` names the self-managed Postgres VM in `db_mode = "vm"`. Both default to `null` and keep the derived names. Renaming an existing VM **replaces** it, which on a two-node pair applied in one go is a full outage — the variable description says so. Forwarded by `sat-azure-ha` and `asm-azure-ha`.

### Changed

- **The Azure preflight is now regional, and checks rather than advises.** `quickstart/preflight-azure.sh` takes `--location` (or `HB_LOCATION`, default `northeurope`) and adds three checks that were previously prose telling the operator to go and look:

  - **Marketplace image availability in that region**, printing the Active version and flagging every version scheduled for deprecation. Accepted terms and an available image are different things — terms are subscription-scoped, availability is regional — and the failure mode is a `terraform apply` that dies at the VM, after the vnet, the Key Vault and the database already exist.
  - **Availability zones for the application SKU.** The HA tier pins zones 1 and 2 and runs a ZoneRedundant Flexible Server; neither is optional and not every region has zones.
  - **Regional vCPU quota**, compared against what the tier will actually request rather than printed for the operator to compare themselves. Short quota now says how much is needed and how much is available.

  `preflight-aws.sh` gains the same needed-vs-available comparison, with the honest caveat that Service Quotas reports the limit and not current consumption, so it can only catch a limit that is too small outright.

  Every new check degrades to a readable "could not read this, here is the command" rather than failing the script — a preflight that exits 1 because the operator lacks subscription read is worse than one that says so.

  `preflight-azure.sh` is now exercised end to end as a subprocess against the mocked CLI in `quickstart/tests/cloud_prereqs_test.sh`, which it never was — only its provider arrays were compared. Nine new subprocess cases and six output assertions, including the three regional failures.

- **A stale claim removed from the preflight output.** It said that below 8 vCPUs "the product's own sizing advisory reports 'upsize' for training workloads". That behaviour changed in `hailbytes-sat`: the advisory now escalates on measured load rather than core count, so a deliberately small instance is not told to upsize while it has headroom.

### Fixed

- **The phishing surface shared the admin allow-list, so a correctly locked-down SAT deployment served nothing to its targets.** `allowed_cidrs` governed both the admin console (443 → `admin_port`) and the phishing/landing surface (80 → `phish_port`) on `ha-hot-hot/azure`, `single-vm/azure` and `single-vm/aws`. Those two surfaces have opposite audiences: the console is for operators on an office or VPN range, and the landing pages are for simulation targets, who are by definition somewhere else.

  With one list, an operator who locks the console to their egress range also locks every target out of the landing pages. The campaign still sends. The targets get a connection timeout, no open or click is recorded, and the deployment presents as a broken product rather than a firewall rule — the failure is silent on the operator's side, which is what makes it expensive.

  New `phish_allowed_cidrs` on all three tier modules and their six wrappers governs the phishing surface alone. It defaults to `null`, which inherits `allowed_cidrs` and reproduces the previous behaviour exactly, so **no existing deployment changes on the next apply**. `allow_internet_ingress` deliberately does not gate it: that flag guards the admin surface, and applying it here would silently strip the `0.0.0.0/0` a live simulation needs, re-coupling the two lists this variable exists to separate. Inert on ASM, which has no phishing surface. Regression tests in `modules/ha-hot-hot/azure/tests/feature_flags.tftest.hcl` assert the inheritance default, the independence of the two lists, and that opening the phishing surface does not widen the admin one.

  Not addressed here: `ha-hot-hot/aws` exposes no phishing surface at all — no ALB rule, no security-group rule — so SAT on the AWS HA tier serves no landing pages. That is a separate gap from this one and is not fixed by this change. Both it and the equivalent gap on `unlimited-scale` were closed in Unreleased.


- **Every tier but `ha-hot-hot` routed traffic to a port SAT does not listen on, and `ha-hot-hot` routed ASM's to a port ASM does not listen on.** The two products bind different ports — SAT serves its admin UI on **3333** (`config.json` `listen_url`, which the image's bootstrap banner prints verbatim as `https://<ip>:3333`) plus **80** for the phishing/landing surface, while ASM runs Django on `:8000` behind a proxy container that publishes **443**. Only `ha-hot-hot` had been corrected (#85, #87), and only for SAT.

  Consequences, all of which present as an application fault rather than a network one:

  - `single-vm/aws` and `single-vm/azure` opened **only 443**, with deny-all behind it. There is no load balancer in this tier to translate 443 to 3333, so a SAT single-VM deployment answered nothing on the address its own bootstrap banner told the operator to visit, and its landing pages — the product — were unreachable on 80.
  - `unlimited-scale/aws` and `unlimited-scale/azure` hardcoded 443 on the target group, its health check, and both sides of the ALB-to-instance hop (Azure: the LB rule, its probe, and the Application Gateway backend settings). A SAT autoscale deployment health-checked a port nothing binds, so the pool stayed empty and the frontend served 503 to everything.
  - `asm-aws-ha` and `asm-azure-ha` defaulted `admin_port = 3333` — SAT's port, inherited by the ASM wrappers. The load balancer probed and forwarded to a port no ASM node binds.

  `admin_port` and `phish_port` now default to `null` in all six tier modules and are **derived from `product`**: 3333/80 for SAT, 443 for ASM. The mapping lives in one place per tier rather than as a literal in each wrapper, because a wrapper carrying its own number is a wrapper that can silently drift from the image it deploys. All twelve wrappers forward both variables. `single-vm` also gained a separate SAT-only phishing rule, mirroring `ha-hot-hot`, so the phishing surface can be revoked independently of the admin surface.

  **Upgrade impact:** for SAT this **replaces security-group rules** on AWS (changing `from_port`/`to_port` forces replacement) and updates NSG rules in place on Azure; on the autoscale tier the target-group port change **replaces the target group**, and the ALB listener is updated to point at the new one. For ASM on `single-vm` and `unlimited-scale` the derived value is 443 and the plan is a no-op. Nothing about the public frontend port changes on any tier: 443 stays 443.

  `unlimited-scale` had **no phishing frontend at all** as of this release — no port-80 LB rule on Azure, and the AWS port-80 listener was an HTTPS redirect rather than the SAT landing surface. `phish_port` was declared there for surface parity but not wired, so SAT landing pages were not reachable through the autoscale tier. **Fixed in Unreleased** — see *`unlimited-scale` served no phishing landing pages on either cloud* above.

- **`ARCHITECTURE.md` and `SECURITY-DEFAULTS.md` described the ports the modules were supposed to open rather than the ones the products bind.** The `single-vm` diagram showed a browser reaching the VM on 443 with no load balancer in the path; the HA diagram still claimed health checks on `/health`, a path corrected to `/api/health` / `/api/ready` in #80. Both now name the real ports and probe paths per product.

- **Removed a committed merge-conflict marker from `CHANGELOG.md`.** A stray `<<<<<<< HEAD` on line 27 had no matching `=======` or `>>>>>>>` — a resolution that kept both sides and left the opening marker behind, rendering as literal text in the changelog.

- **The self-managed database node was wrongly counted as metered, over-stating the licence fee by ~$350/mo.** `COST_SHAPES.md`, `AZURE_COST_SHAPES.md`, `docs/AZURE_PATCHING_AND_MIGRATION.md`, `quickstart/README.md` and `quickstart/deploy.sh` all told customers that in `db_mode = "ec2"` / `"vm"` the database VM "runs the HailBytes image, so it carries the meter too", making that mode *cheaper infrastructure but a higher total*. It does not. `aws_instance.db_ec2` boots `data.aws_ami.ubuntu`, and `azurerm_linux_virtual_machine.db_vm` uses a `Canonical / ubuntu-24_04-lts` `source_image_reference` with **no `plan {}` block** — plain Ubuntu with apt-installed PostgreSQL 16. Only nodes running the HailBytes Marketplace image meter. The self-managed-DB shape is therefore cheaper infrastructure *and* a lower total; what it actually gives up is managed backups, PITR and automatic failover. Metered vCores for that shape drop from 6 to 4. (`docs/SKU_DEPLOYMENT_MATRIX.md` already had this right.)

- **32-vCore annual list corrected from $67,200 to $67,300, and the derivation convention with it.** Prices were computed as `round-to-nearest-$100(monthly) × 12`, which rounds *before* multiplying and so multiplies the rounding error twelvefold. It agreed with the meter up to 16 vCPU and drifted above: −$100 at 32 and 48 vCores, −$200 at 64 and 96, −$300 at 128. Annual list is now `round100(0.24 × vCores × 8760)` and monthly `round10(0.24 × vCores × 730)`, matching `hailbytes-sat/docs/VM_SCALING.md`. Restated in `COST_SHAPES.md` and `docs/SKU_DEPLOYMENT_MATRIX.md`.

- **`HB-STD` (12 vCores) and `HB-ENT` (24 vCores) withdrawn.** Neither size exists as a general-purpose shape on either cloud. `HB-STD` was previously fulfilled as 3 × `m6i.xlarge` — three 4-vCore nodes, each *below* the 8-vCore training floor — so it is withdrawn rather than re-mapped. **Neither code may be reused for a different vCore count**: a procurement system that bought `HB-ENT` as 24 vCores must not silently receive 32. `HB-ENTP` (32) is unchanged apart from its corrected price; `HB-ENTP-HA`, `HB-MSP` and `HB-MSP-L` are proposed codes pending commercial sign-off.

- **`HB-SCALE` no longer quoted at a fixed node count.** It was specified as 48 metered vCores at a 6 × 8 steady state. The autoscale shape is a range of identical 8-vCore nodes, so the meter is `8 × instance count`, quoted from the 2-node baseline upward.

- **`ARCHITECTURE.md` HA cost claim corrected from "~6× cost of single-vm" to ~2.8×**, matching `COST_SHAPES.md`. The *licence* is exactly 2× — the meter counts vCores, not machines — and the remainder is the added load balancer, Multi-AZ database and shared Redis. The failover description now distinguishes **N** (pair of the tier below the roster: meets it normally, half capacity during failover) from **N+1** (pair of the tier the roster needs: full capacity through a failover), instead of implying the surviving node always carries full load.

- **`docs/SKU_DEPLOYMENT_MATRIX.md`: the 8-vCore floor is per instance, not per deployment.** It previously stated "the 8 vCPU floor is per **deployment**, not per instance. 4 × 2 vCPU satisfies Essential." The *commercial* floor is per deployment; the *training* floor is per instance and is checked against `runtime.NumCPU()` on each node, so 4 × 2 vCPU does not satisfy it for anything serving training content.

- **CI `examples-validate` now covers the `HB-PRO-HA` / `HB-SCALE` simplified-SKU examples.** `modules/ha-hot-hot/aws/examples/hb-pro-ha` and `modules/unlimited-scale/aws/examples/hb-scale` exist on disk and are the canonical snippets `ha-hot-hot/aws/README.md`, `unlimited-scale/aws/README.md`, and `COST_SHAPES.md` point customers to for those two named catalog SKUs, but neither was ever added to the `examples-validate` matrix in `.github/workflows/ci.yml` — so a future variable/output rename could silently break the exact example these SKUs' customers are told to copy-paste, with CI staying green throughout. No drift found today; this closes the coverage gap before one occurs.

- **`ha-hot-hot/aws`: `db_mode = "ec2"` data volume now has an actual destroy guard** ([#65](https://github.com/HailBytes/hailbytes-terraform-modules/issues/65)). `aws_ebs_volume.db_data` previously set `prevent_destroy = false` — Terraform's own default, a no-op — regardless of `var.db_deletion_protection`, which only ever protected the `db_mode = "rds"` path. A `terraform destroy`, an accidental resource removal, or a forced replacement (e.g. changing `availability_zone`) would delete the self-managed Postgres data volume with no guard and no snapshot fallback (EBS has none, unlike RDS's `final_snapshot_identifier`). `prevent_destroy` is now hardcoded to `true` unconditionally — it cannot be wired to the variable since Terraform requires a literal there. `db_deletion_protection`'s description (in `ha-hot-hot/aws`, `asm-aws-ha`, `sat-aws-ha`) now states plainly that it governs the RDS path only; EC2-mode protection is separate and always on. No resource replacement for existing deployments — this only adds a destroy guard that was already assumed to exist.
- **`ha-hot-hot/azure`: HA application VMs now get an NSG** ([#51](https://github.com/HailBytes/hailbytes-terraform-modules/issues/51)). Previously, when `vm_subnet_id` differed from `lb_subnet_id`, the app VM subnet had zero inbound filtering from this module — contrary to `SECURITY-DEFAULTS.md`'s "NSGs default to deny all inbound" claim, and unlike every sibling tier (`single-vm/azure`, `unlimited-scale/azure`, `ha-hot-hot/aws`). Adds `azurerm_network_security_group.vm` (allow-443 per `allowed_cidrs` entry, mirroring the existing `lb` NSG) and associates it with `vm_subnet_id`, gated behind a new `associate_vm_subnet_nsg` variable (default `true`) for customers who already manage NSGs on that subnet. When `vm_subnet_id == lb_subnet_id` (the common case per the variable docs), no second NSG is created — a subnet can only have one associated NSG, and the existing `lb` NSG already covers it. New `vm_nsg_id` output; forwarded through `asm-azure-ha` and `sat-azure-ha`.
  **Security-posture change for existing deployments:** if you run `asm-azure-ha` or `sat-azure-ha` with `vm_subnet_id` distinct from `lb_subnet_id`, the next `apply` will associate a new NSG that filters that subnet to port 443 from `allowed_cidrs` only — traffic previously unfiltered (monitoring agents, management tooling, other intra-VNet callers on other ports) will be blocked unless it originates from `allowed_cidrs`. Review `allowed_cidrs` before upgrading, or set `associate_vm_subnet_nsg = false` to opt out and manage the NSG association yourself (the NSG resource is still created and exported via `vm_nsg_id`).
- **HA / autoscale wrappers re-export the full tier output surface.** All 8 product wrappers (`asm`/`sat` × `aws`/`azure` × `ha`/`autoscale`) were missing `post_patch_ssm_document_name` / `post_patch_run_command_name` / `post_patch_run_command_extension_name`, `redis_endpoint`, and `redis_mode` — outputs the patching runbook tells customers to read. Additive only; no resource changes.
- **`ha-hot-hot/aws`: EC2 snapshot IAM scoped to the DB data volume** (`db_mode = "ec2"` only). `ec2:CreateSnapshot` / `ec2:CreateTags` were granted on `Resource = "*"`, letting the self-managed Postgres instance snapshot any volume in the account. Now scoped to the module's data volume and `snapshot/*` ARNs with an `ec2:CreateAction` condition; `Describe*` keeps `*` (no resource-level support).
- **`ha-hot-hot/aws`: `db_backup_retention_days` description matches actual precedence.** The deprecated alias wins over `rds_backup_retention_period` when set (it always did, via `coalesce`); the description previously claimed the opposite.
- **Azure App Gateway inputs fail fast.** `ha-hot-hot/azure` and `unlimited-scale/azure` now validate via plan-time preconditions that `appgw_subnet_id` and the TLS PFX inputs are set when `enable_application_gateway = true`, instead of a cryptic apply-time provider error.
- **`unlimited-scale/azure`: VMSS waits for Postgres read replicas** (`depends_on` previously listed only the primary).
- **azurerm floor raised to `>= 4.0, < 5.0`** (all Azure modules), and the 3.x-era `enable_rbac_authorization` / storage container `resource_manager_id` usages renamed to their 4.x forms (`rbac_authorization_enabled`, container `id`). azurerm 4.x deprecates the old names and 5.x removes them; the 4.x names don't exist in 3.x, so this is a coordinated floor bump done before the first tagged release. No resource changes on apply.

- **Shared Redis is now provisioned by default in every HA / autoscale module.** Previously `ha-hot-hot/{aws,azure}` and `unlimited-scale/{aws,azure}` shipped two-or-more application instances behind a load balancer with no shared session store, which silently broke cross-instance login and the worker-lock heartbeat in production HA deployments. The new default is an ElastiCache (AWS, Multi-AZ) / Azure Cache for Redis (Standard or Premium, zone-redundant) replication group sized at the procurement-friendly tier (`cache.t4g.small` / `Standard C1`). The Azure modules reject the single-node `Basic` SKU at validation time so an unsafe SKU choice fails fast.
- **Pre-patch SSM / Run Command documents fail loud on a missing on-AMI script.** Previously the `if [ -x /opt/hailbytes/bin/ha-pre-patch-backup.sh ]; then ...; else WARN ...; fi` guard masked the case where the AMI was built before the Packer change that installs the script. Customers running an older AMI now see an explicit "rebuild the marketplace image from main" error instead of a silently no-op backup. Same change on Azure pre-patch. Applies to both `ha-hot-hot` and `unlimited-scale`.

### Testing

- **All 12 product wrapper modules now have `terraform test` coverage** ([#42](https://github.com/HailBytes/hailbytes-terraform-modules/issues/42)). Previously only the 10 tier/network modules had `.tftest.hcl` files; the wrappers — the actual public API customers instantiate — had none. Each wrapper's `tests/basic.tftest.hcl` mirrors its core module's mock-provider fixture and asserts every re-exported output is non-empty, including `redis_endpoint`, `redis_mode`, and the post-patch SSM/Run Command outputs that regressed silently in a prior release (see the "HA / autoscale wrappers re-export the full tier output surface" entry above). The `terraform-test` CI matrix now covers all 12 wrappers in addition to the 10 core modules.

### Documentation

- `docs/PATCHING_AND_MIGRATION.md` referenced a nonexistent `v1.1.0` tag; now `v1.0.0` like every other doc. **A `v1.0.0` git tag must be cut on `main` before customers can use any README quickstart** — every snippet pins `?ref=v1.0.0`.
- **README and `docs/PATCHING_AND_MIGRATION.md` now call out that no `v1.0.0` tag exists yet** ([#48](https://github.com/HailBytes/hailbytes-terraform-modules/issues/48)), so a customer copy-pasting a quickstart snippet sees a pin-to-commit-SHA workaround instead of a bare `terraform init` failure. Superseded by cutting the actual tag.
- HA / autoscale READMEs now say to edit `terraform.tfvars` (replacing the `REPLACE` placeholders) before `terraform apply`.
- `COST_SHAPES.md` labels the comparison table as procurement-grade sizing, not module defaults.
- **Azure HA / autoscale: TLS termination tradeoff called out in READMEs.** In the default Standard LB mode the frontend is TCP passthrough on 443, so the browser terminates against the VM's self-signed certificate — and the certificate CN (now the per-VM IMDS hostname after the corresponding `hailbytes-asm` / `hailbytes-sat` `setup.sh` change) does not match the LB public IP nor any DNS record customers point at it. Production deployments should set `enable_application_gateway = true` with a real PFX, or front the module with their own upstream L7 LB. No code change; this documents an existing behavior that was previously silent.

### Added

- **`ha-hot-hot/azure`: customer-managed-key disk encryption** (`enable_customer_managed_key`, default `false`, exposed on `asm-azure-ha` / `sat-azure-ha`). Creates an RSA-4096 key in the module's Key Vault plus a disk encryption set covering app VM OS/data disks and the self-managed Postgres VM's OS/data disks — closing the gap with the single-vm and unlimited-scale tiers.
- **Post-patch verifier SSM / Run Command documents** on every HA / autoscale module (AWS `aws_ssm_document.post_patch_verify`, Azure `azurerm_virtual_machine_run_command.post_patch_verify` / `azurerm_virtual_machine_scale_set_extension.post_patch_verify`). Invokes the on-AMI `/opt/hailbytes/bin/ha-post-patch-verify.sh` five-probe verifier so a rolling-replace can fail fast on a schema-version regression, encryption-key fingerprint mismatch, or worker-lock outage.
- **`COST_SHAPES.md`** at the repo root: single source of truth for the three deployment shapes (`single` / `ha-hot-hot` / `unlimited-scale`) on both AWS and Azure, with per-vCore meter as a first-class line and procurement-grade all-in totals. Anchors module READMEs to a single canonical price reference and an Azure-Cache-for-Redis sizing table.
- **Per-product wrapper modules now expose the full Redis surface** (`enable_managed_redis`, `redis_node_type` / `redis_sku_name`, `redis_endpoint_override`, etc.) plus `enable_post_patch_run_command` on Azure. Customers using `sat-aws-ha` / `asm-aws-ha` / etc. can override every variable the core module accepts.
- **CI suite** (`.github/workflows/ci.yml`, plus the standalone `checkov.yml` / `trivy-iac.yml` workflows): `terraform fmt -check`, `terraform validate` (22-module matrix), `tflint --recursive`, **`checkov`** (findings fail unless waived in `.checkov.yaml`) and **`trivy-iac`** (MEDIUM+ findings fail unless waived in `.trivyignore`) with SARIF upload to code-scanning, **examples validation** (matrix across `modules/*/{aws,azure}/examples/basic`), **marketplace-id consistency** (asserts every `marketplace_product_codes` use carries the canonical AWS AMI codes + Azure publisher/offer slugs), **wrapper variable forwarding** (diffs every wrapper's `variables.tf` against its core module — would have caught the Redis-vars-not-forwarded gap above), **versions.tf existence + `required_version` pin** check, and **`COST_SHAPES.md` sync** check.

### Migration notes (existing customers)

The next `terraform apply` against an upgraded module **will provision a managed Redis replication group** unless you set `enable_managed_redis = false` and supply `redis_endpoint_override`. This is the intended behaviour — a customer-visible deployment whose two SAT/ASM instances were not sharing session state was not actually highly-available, regardless of what the LB topology suggested. Expected plan output:

- **AWS HA / autoscale**: `+ aws_elasticache_replication_group.main`, `+ aws_elasticache_subnet_group.main`, `+ aws_security_group.redis`, `+ aws_vpc_security_group_ingress_rule.redis_from_vm`. Cost impact ≈ +$50/mo at the `cache.t4g.small` default.
- **Azure HA / autoscale**: `+ azurerm_redis_cache.main`. Cost impact ≈ +$55/mo at the `Standard C1` default.

VMs will be **replaced** on apply because `user_data` / `custom_data` now carries `redis_host` / `redis_port` / `redis_tls`. Schedule the apply during a maintenance window. RDS / Postgres / data volumes are untouched.

To preserve the previous behaviour (NOT recommended — silently breaks cross-instance sessions on HA), set `enable_managed_redis = false` and provide `redis_endpoint_override` to wire an existing customer-managed Redis. The HA module emits `redis_mode = "disabled"` when neither managed Redis nor an override is configured — a loud signal in `terraform output` that the deployment is not session-safe.

After applying, **rebuild the marketplace AMIs** from the corresponding application repos (`hailbytes-sat`, `hailbytes-asm`) on the same branch that ships the Packer change which installs `/opt/hailbytes/bin/ha-pre-patch-backup.sh` and `ha-post-patch-verify.sh`. The new pre-patch SSM doc fails loud on a stale AMI rather than silently no-op-ing the backup.

## [Unreleased — prior]

### Added
- Initial repository scaffold
- `modules/single-vm/{aws,azure}` — single marketplace VM deployment
- `modules/ha-hot-hot/{aws,azure}` — active/active behind LB with managed Postgres
- `modules/unlimited-scale/{aws,azure}` — ASG/VMSS with read replicas and full observability
- `modules/network/{aws,azure}` — optional bundled landing zone (VPC/vnet + tiered subnets + NAT/private DNS); salvaged scaffolding from the deprecated byoc-security-architecture-templates repo
- Real marketplace identifiers wired as defaults:
  - AWS product codes: `1n57wg1f6735e30vj5fn420bp` (ASM) and `d19hjbz3gakqdlonlf8twdmll` (SAT); AMI lookup filters on product-code by default
  - Azure: publisher `lcmcon1687976613543`, offers `hardened_ubuntu_with_rengine` (ASM) and `gophish-phishing-simulator` (SAT), SKU `standard-v2`
- Optional `marketplace_product_code` variable on AWS modules for per-deploy overrides
- Optional `marketplace_sku_override` and `marketplace_image_version` variables on Azure modules
- HTTP→HTTPS 301 redirect listener on `ha-hot-hot/aws` and `unlimited-scale/aws` ALBs (default-on, `enable_http_redirect`)
- Postgres slow-query logging (`log_min_duration_statement=1000`) on RDS parameter groups
- Product-first wrapper modules (the public API): `asm-aws-{single,ha,autoscale}`, `asm-azure-{single,ha,autoscale}`, `sat-aws-{single,ha,autoscale}`, `sat-azure-{single,ha,autoscale}` — 12 thin wrappers around the 6 internal tier modules with `product` hardcoded
- SAT auto-scaling tiers (`sat-aws-autoscale`, `sat-azure-autoscale`) for large-population training campaigns and bursty report generation
- Azure auto-scaling for ASM (`asm-azure-autoscale`) — parity with the AWS side
- Top-level docs: README, ARCHITECTURE, BILLING, SECURITY (responsible disclosure), SECURITY-DEFAULTS (module-level posture)
- CI: `terraform validate`, `tflint`, `checkov`, `trivy` IaC scan — matrices expanded to cover all 20 modules
- MPL-2.0 license
