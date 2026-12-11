# azure-terraform-foundation
Terraform on Azure: a resource group, remote state, and a hub-and-spoke network built from code for a fictional multi-site business. Deploy and destroy with no portal steps, from the terminal or from GitHub Actions.

## Business problem

An online guitar school with two in-person studio locations needs Azure
infrastructure that protects student data, many of whose owners are minors,
while still serving public and members-only content, within a $500/month budget.

| Data | Examples | How it's protected |
|---|---|---|
| Public | School info, offerings, free samples | Public storage, no restrictions |
| Members only | Lesson videos | Private container, short-lived access tokens issued by the app |
| Sensitive | Names, contact info, lesson notes, homework | Public access off, reachable only through a private endpoint |

Studio staff reach student records over site-to-site VPN into a hub network.
Traffic passes through Azure Firewall before it reaches the records network.

Out of scope: the student portal, student sign-in, and payments.

**Cost:** The $500/month budget is the cost of running this design around
the clock. The lab deploys and destroys everything each session, so actual
spend is a few dollars per session.

This is a hypothetical scenario. No real student data is in this repo.

## Built so far
- **Remote state in Azure Storage:** Terraform's record of what exists lives in one shared, locked place instead of on one laptop. The storage account is created by its own stack in `bootstrap/`, so destroying the main stack never deletes its own state.
- **Hub and records spoke via a reusable module:** one network module, called once per VNet with `for_each`, builds the hub and the records spoke.
- **Hub-to-spoke peering:** the hub and records spoke are connected in both directions, one peering resource per side.
- **NSG on the records subnet:** lets the studios in on HTTPS and blocks everything else. It's deployed and attached to the subnet, but I haven't tested the rules with real traffic yet because the studio networks don't exist until the VPN is built.
- **Records storage account, locked down:** public network access is off, HTTPS only, TLS 1.2 minimum, and no container can be made public.
- **Private endpoint for student records:** the records storage account gets a private address inside the records spoke, plus a private DNS zone linked to the hub and records VNets so its name resolves to that address. Configuration is verified in the portal; resolution from inside a VNet hasn't been tested yet (needs a test VM).
- **Members-only videos storage:** a second storage account outside the VNets with a private container. Members will reach videos with short-lived SAS tokens issued by the app, not by network location, because they watch from home. It deploys and destroys cleanly; the SAS path itself isn't tested because the app is out of scope.
- **Pipeline identity for CI/CD:** an identity in Entra ID that GitHub Actions logs in as, using short-lived OIDC tokens instead of a stored password, with access to one resource group only. It lives in `bootstrap/` along with the resource group itself.
- **CI: pull request checks (GitHub Actions):** every pull request into `main` runs fmt, init, validate, and plan, logged in as the pipeline identity with no password. Green on its first real PR (Nov 13).
- **CD: apply and destroy from GitHub (GitHub Actions):** two manual workflows on `main` build the full stack and tear it down, logged in as the same pipeline identity. Applied 17 and destroyed 17 on their first runs (Nov 16).
- **Custom role for the pipeline (least privilege):** Contributor is gone. The pipeline runs on a custom role with 41 explicit actions, built by reading the 403 errors from the apply workflow. The full stack applies and destroys from GitHub with only this role (Nov 23). Now 48 actions after Log Analytics (Dec 1).
- **Access logging for student records (Log Analytics):** a Log Analytics workspace with a 0.1 GB/day ingestion cap, and a diagnostic setting that sends the records storage account's blob read, write, and delete logs to it. Logs from the records account landed and returned rows in the workspace (Dec 1).
- **Saved KQL query for student-records access:** `queries/storage-access-by-method.kql` answers how the records account was accessed and by what method. It returned real rows against a live deployment (Dec 4).
- **Built-in roles for the pipeline:** Network Contributor, Storage Account Contributor, and Log Analytics Contributor on the one resource group, added next to the custom role because every new resource type cost a round of 403s. Applied from bootstrap (Dec 10). Not yet proven by a pipeline run; the custom role stays assigned until it is.
- **Pinned Terraform tooling (supply chain):** after HashiCorp's CI breach, all three workflows pin `setup-terraform` to a commit and Terraform to 1.16.5, and providers stay on the lock file committed before the breach (Dec 11).

## Roadmap (planned, not built yet)
- **Site-to-site VPN for the two studios:** a VPN gateway in the hub, one connection per studio.
- **Azure Firewall Basic with route tables:** studio traffic to student records is forced through one rule set and one log before it reaches the records spoke.

## Network
A reusable network module (`modules/network/`) creates one VNet plus every subnet passed to it. The root calls it once with `for_each` over a map of VNets in `locals`, so adding a VNet means adding a map entry, not another module block.

| VNet | Address space | Subnets |
|---|---|---|
| Records spoke | 10.0.0.0/24 | snet-studentrecords-endpoint (10.0.0.0/27) |
| Hub | 10.1.0.0/24 | AzureFirewallSubnet (10.1.0.0/26), AzureFirewallManagementSubnet (10.1.0.64/26), GatewaySubnet (10.1.0.128/27) |

Every VNet is a /24, and subnets are carved out of it. The hub subnets use Azure's reserved names exactly, because Azure finds the firewall and gateway subnets by name. They skip my naming convention on purpose. No gateway or firewall is deployed yet.

The module takes a `private_endpoint_network_policies` value (default `Disabled`). The root sets it to `Enabled` for the records VNet only, so the records NSG applies to private endpoint traffic.

### Peering
`peerings.tf` connects the hub and the records spoke with one `azurerm_virtual_network_peering` per direction: hub → records and records → hub. Azure marks a peering Connected only when both sides exist. With one side, nothing flows.

Peering is not transitive. A studio peered to the hub couldn't reach records through it, which is why the hub will get a VPN gateway and firewall instead. Gateway transit and forwarded traffic are off until those are built.

Each peering references the module's `vnet_name` and `vnet_id` outputs, and the resource group by reference (`data.azurerm_resource_group.lab.name`), not as a typed-out string. A string gives the same name but tells Terraform nothing about what must exist first.

Terraform builds in waves, not top to bottom. Everything with nothing to wait for starts at the same time, and each reference makes a resource wait for the one it points at. The order comes from references between resources, not from where anything sits in a file.

Both peerings also have `depends_on = [module.vnets]`, so they wait until every VNet and subnet in the module is finished. Without it, Terraform created a peering at the same moment as a subnet on the same VNet, and Azure rejected the peering because it locks a VNet during a subnet change. The tradeoff: the peerings wait for every subnet in both VNets, not only the one they conflict with. On a clean deploy that added about 14 seconds.

What broke:
- A plan kept repeating an error I had already fixed. The file wasn't saved. Fix: save all files before every validate and plan.
- A VNet entry missing `name` showed as "each.value is object with 3 attributes." Fix: every VNet entry needs `name`, `address_space`, and `subnets`.
- Earlier, in the first single-VNet version, two subnets got the same name, so the second silently overwrote the first. The plan showed it; I didn't read it. Fix: read every name in the plan before apply.
- The first apply with the private endpoint built 15 of 16 resources. `peer-hub-to-records` failed with a 400 (`ReferencedResourceNotProvisioned`): the records VNet was still "Updating" from its subnet. Nothing in my code connected the peering to the subnet, so Terraform ran them in parallel. Re-running apply fixed it, and `depends_on` keeps it from happening again. Confirmed on a clean deploy (Nov 9): all 16 resources built with no error, and the log shows both peerings starting only after the last subnet finished.

Cost: VNets and subnets are free. Peering bills per GB transferred, so an idle lab costs nothing.

## Security
The records subnet has one NSG, in `nsg.tf`, with two rules:

- **Priority 100, allow:** HTTPS (443) from the two studio networks, 10.2.0.0/24 and 10.3.0.0/24. Studio staff are the only ones who should reach student records.
- **Priority 4096, deny all:** a catch-all for anything the allow rule doesn't let in.

Azure checks rules from the lowest number up and stops at the first match. I need the deny because Azure's default rule at 65000 trusts anything from a peered VNet. Without my deny, the hub, a studio on any port other than 443, or any spoke I add later could reach student records.

I put the NSG at the root instead of in the network module because only the records subnet needs one. The module builds every VNet, and Azure doesn't allow NSGs on the hub's firewall and gateway subnets.

By default, NSG rules don't apply to private endpoint traffic. The records subnet has private endpoint network policies set to `Enabled`, so the NSG filters traffic to the endpoint and route tables will apply when the firewall is built.

Not verified yet:
- The rules haven't been tested with real traffic. That happens once the studio VPNs are built.

What broke:
- Autocomplete filled in `source_address_prefixes` (which takes a list) where I needed `source_address_prefix` (one value) for `"*"`. `terraform validate` caught it. Now I check whether the value is one item or a list before I accept a suggestion.

### Records storage
`storage.tf` creates the storage account that will hold sensitive student data. It lives in the main stack, separate from the remote-state storage in `bootstrap/`.

- **Public network access disabled:** the account is closed to the internet. The only way in is the private endpoint in the records spoke.
- **HTTPS only, minimum TLS 1.2:** unencrypted connections and older, weaker encryption versions are refused.
- **No public containers:** `allow_nested_items_to_be_public = false`, so nobody can make a single container public later.
- **Standard / LRS / StorageV2:** the cheapest tier that fits. `account_kind` is the default, but I wrote it out so a provider upgrade can't change it.

The name is `stjbrecords<env>scus`. Storage account names allow only lowercase letters and numbers, no hyphens, 24 characters max, and must be unique across all of Azure, so the naming convention is shortened: `scus` is South Central US.

What broke:
- I copied an example that referenced `azurerm_resource_group.rg`, but my resource group's name is `lab`. Terraform said the resource was "not declared." That meant nothing in my files had that name, not that I needed to add a resource group. Fix: when I copy a block, check that every reference points at a name that exists in my code.

Cost: an empty Standard/LRS account costs pennies per session.

### Private endpoint
`private-endpoint.tf` creates three things:

- **Private endpoint** in the records subnet. Azure gives it a network interface with a private IP, and `private_service_connection` plugs it into the storage account's blob service.
- **Private DNS zone** `privatelink.blob.core.windows.net`. The endpoint's `private_dns_zone_group` writes the storage account's name and private IP into it.
- **Two VNet links** (`for_each` over hub and records), so lookups from inside those VNets get the private IP. The studio VNets aren't linked, because real studios are on-prem and would need DNS forwarding instead.

**Why a private endpoint instead of a service endpoint?** A service endpoint only covers traffic coming from subnets inside Azure. Our traffic comes from studio staff over the VPN, so a service endpoint would not cover them. A private endpoint gives the storage account a private IP, and the private DNS zone points its name at that IP, so public access can stay fully off. Worth the small cost (about $7.30/month) to protect minors' data.

Verified:
- Portal: endpoint Approved, A record in the zone, both VNet links Completed, records subnet policy Enabled.
- From my laptop (outside Azure): the storage name resolves through the `privatelink` alias to a public IP, and a request returns 403. The public door is locked.

Not verified yet:
- Resolution to the private IP from inside a VNet. That needs a test VM, planned with the firewall build.

What broke:
- Two references guessed module outputs that don't exist (`.id` and `["records_subnet_id"]`). Fix: a module only returns what's in its `outputs.tf` (`vnet_id`, `subnet_ids`, `vnet_name`), so I check that file instead of guessing.

Cost: a private endpoint is about $0.01/hour plus $0.01/GB processed in South Central US, and the DNS zone is about $0.50/month. A lab session costs pennies.

### Videos storage
`videos-storage.tf` creates a second storage account, `stjbvideosdevscus`, for members-only lesson videos, plus a container in it called `lesson-videos`. It's separate from the records account and from the remote-state storage, and it sits outside the VNets.

- **Network access on, anonymous access off:** a storage account has two different "public" settings. `public_network_access_enabled` decides whether the account can be reached from the internet at all. `allow_nested_items_to_be_public` decides whether someone can read a file without any credential. Members watch from home, so network access stays on. Anonymous access is off, so every request needs a SAS token.
- **Private container:** `container_access_type = "private"`.
- **HTTPS only, minimum TLS 1.2, Standard / LRS / StorageV2:** same as the records account.

**Why SAS tokens instead of a private endpoint?** Since these videos need to be accessible on the internet with the SAS token, a private endpoint would fail because this would mean that only people from inside the network or VPN would be able to access it.

Verified:
- Deployed and destroyed cleanly with the rest of the stack (Nov 10, 18 resources). The log shows the container starting on the line right after the account finished, because the container references the account's ID.

Not verified yet:
- No video uploaded and no SAS token issued. Issuing tokens is the app's job, and the app is out of scope.

Cost: an empty Standard/LRS account costs pennies per session.

### Pipeline identity
`bootstrap/` creates the identity GitHub Actions will use to reach Azure, plus the resource group the main stack deploys into.

- **App registration and service principal:** the identity itself, in Entra ID. Roles are assigned to the service principal, not the app registration.
- **Two federated credentials:** trust rules that accept GitHub's token only for this repo, one for pull requests and one for the main branch. Login uses OIDC: GitHub issues a short-lived signed token, so no password or client secret is stored anywhere. The subjects use GitHub's ID-based format (`repo:<owner>@<owner-id>/<repo>@<repo-id>:...`), so a renamed or re-created repo with the same name can't match.
- **Pipeline role assignments:** three built-in roles (Network Contributor, Storage Account Contributor, Log Analytics Contributor) and a custom role (`tf-pipeline-deployer`), all on `rg-networking-dev-southcentralus` only (see [Custom role for the pipeline](#custom-role-for-the-pipeline-least-privilege) and [Pipeline permissions: built-in roles](#pipeline-permissions-built-in-roles)), and Storage Blob Data Contributor on the remote-state storage account. Until Nov 17 this was Contributor on the resource group. The custom role comes off once a pipeline run proves the built-in roles cover the stack.
- **My user's state access:** Storage Blob Data Contributor on the remote-state storage account for whoever runs bootstrap (`data.azurerm_client_config.current`). The backend uses Entra auth, and Owner alone doesn't include reading blob data.
- **Resource group moved to bootstrap:** the main stack now reads it with a data source (`data.azurerm_resource_group.lab`) instead of creating it.
- **Provider registration off in the main stack:** `resource_provider_registrations = "none"`, because an identity scoped to one resource group can't register resource providers across the subscription.

**Why resource-group scope instead of subscription?** Least privilege is the main reason here: I want to restrict the blast radius if something bad were to happen. If the pipeline had Contributor on the subscription, anything in the subscription could be wiped clean, including the state storage. With the narrower scope it can only operate in one resource group. The tradeoff is that it can't create resource groups or register resource providers, so the RG moved to bootstrap and provider registration is turned off in the main stack.

**Why does the identity live in bootstrap?** The identity and its trust rules have to be created, and its access set up, before the pipeline can operate within its parameters. It can't create its own login or permissions. The resource group lives in bootstrap too, because it's the room that has to exist before anything else. If the main stack owned the identity and I ran destroy, it would wipe everything, including the identity and the RG.

The client ID, tenant ID, and subscription ID are stored as GitHub repository secrets, never in code. They're secrets rather than plain variables because this repo is public, and secrets are masked in workflow logs.

**How a run gets in:** GitHub never holds any Azure permissions. Each workflow reads the three IDs from secrets and hands them to Terraform as `ARM_*` environment variables, with `ARM_USE_OIDC: true`. The runner (a temporary machine GitHub starts for each run) gets a signed token from GitHub saying which repo and branch it came from. Entra ID matches that token against a federated credential and logs the runner in as the service principal. That's authentication. ARM then checks the service principal's role assignments on every request. That's authorization. Logging in decides who the runner is; the role assignments decide what it can touch.

Verified:
- Bootstrap applied 7 resources (Nov 12). The resource group shows Succeeded, and Contributor was assigned on it (replaced by the custom role on Nov 17).
- The main stack plans 17 resources while reading the resource group through the data source.

Verified (Nov 13):
- The pull request workflow logged in as the pipeline, read state, and planned 17 resources. That proves the pull request credential, the state role, and the resource group role.
- My own `terraform init -reconfigure` succeeds with the Entra backend.

Verified (Nov 16):
- The main-branch credential. The apply and destroy workflows logged in with it on their first runs.

What broke:
- Autocomplete offered `application_id` on the service principal; azuread 3.x renamed it `client_id`. I also typed the resource type with hyphens (`azuread-service-principal`) instead of underscores. Both were caught in review before running plan.
- Renaming 14 references with find-and-replace across files ran more than once and produced `data.data.`. Fix: replace `data.data.` with `data.` until no results are left, then `git grep` to check every reference.

Cost: $0. App registrations, service principals, role assignments, and an empty resource group are free.

### CI: pull request checks (GitHub Actions + OIDC)
`.github/workflows/terraform.yml` runs on every pull request into `main`: `terraform fmt -check`, `init`, `validate`, and `plan`, on a GitHub-hosted runner. The runner logs into Azure with OIDC, so there is no client secret anywhere. The pipeline identity can only touch one resource group (built-in roles plus the custom role) and the state storage (Storage Blob Data Contributor).

**How to use:** open a PR. The check runs automatically, and the plan output is in the job log. Nothing deploys from a PR. CI only checks the main stack; changes in `bootstrap/` are planned and applied locally.

**Backend:** `use_azuread_auth = true`, so Terraform reaches state with Entra ID instead of the storage account key. Anyone running locally needs Storage Blob Data Contributor on the state account. After pulling this change, run `terraform init -reconfigure`.

Verified:
- PR #22: green check, plan log shows `17 to add, 0 to change, 0 to destroy`.
- `fmt -check` caught a misaligned `=` in `versions.tf` before the first push. I ran it locally first, the same check the pipeline runs.

What broke:
- The first run failed at `init` with `AADSTS700213: No matching federated identity record found`. GitHub's OIDC token now includes the owner and repo ID numbers in its subject, and my federated credentials still had the older name-only format. Azure compares subjects exactly, so I copied the subject from the error log into both credentials, re-applied bootstrap, and re-ran.

Cost: $0. Runners are free for public repos, and federated credentials and role assignments aren't billed. Nothing in the main stack was deployed.

### CD: apply and destroy from GitHub
Two manual workflows run from the Actions tab (**Run workflow**, `main` branch):

- **terraform-apply** (`.github/workflows/terraform-apply.yml`): `init` → `plan` saved to a file (`tfplan`) → `apply` that saved plan.
- **terraform-destroy** (`.github/workflows/terraform-destroy.yml`): `init` → `plan -destroy` saved to `tfplan` → `apply` that saved plan.

Both log in with OIDC through the main-branch federated credential. OIDC is the login, the service principal is the identity, and its role assignments on `rg-networking-dev-southcentralus` decide what it can touch. The resource group is managed in `bootstrap/` and only looked up here, which is why a full plan shows 19 resources, not 20.

The apply workflow always builds from `main`. Code on a branch isn't deployed until it's merged, even if the run is started from that branch.

Saving the plan to a file and applying that file means the apply does exactly what the plan showed, and the full plan stays in the run log. The `-destroy` flag on the plan step is what makes a run tear down instead of build; the apply step just carries out the saved plan.

Nothing deploys automatically. A pull request only runs the CI check; deploying is a button on `main`.

Verified (Nov 16, still on Contributor):
- terraform-apply: `Apply complete! Resources: 17 added, 0 changed, 0 destroyed.` (2m 53s)
- `terraform state list` on my laptop showed the same resources (17, plus the resource group lookup), so the laptop and the pipeline share one remote state.
- terraform-destroy: `Apply complete! Resources: 0 added, 0 changed, 17 destroyed.`
- `terraform state list` came back empty afterward.
- The PR check runs on `actions/checkout@v5` and `hashicorp/setup-terraform@v4` (Node 24), replacing versions that raised a Node 20 deprecation warning. (`setup-terraform` is now pinned to a commit; see [Supply-chain pinning](#supply-chain-pinning-hashicorp-ci-breach-dec-2026).)

What broke:
- My first destroy workflow was a copy of the apply workflow with only the name changed. Running it would have built the stack instead of tearing it down. Fix: `terraform plan -destroy`. Caught in review before it was committed.
- Review also caught secret names written as `secrets.ARM_*` instead of `secrets.AZURE_*`, and `env:` and `jobs:` indented under `permissions:`.

Cost: the stack was up about 15 minutes, pennies. The VPN gateway and firewall stay off by default.

### Supply-chain pinning (HashiCorp CI breach, Dec 2026)
On Dec 5, 2026, attackers used two compromised HashiCorp bot accounts to push credential-stealing workflows into 12 HashiCorp repos, including `terraform-provider-azurerm` (HashiCorp bulletin HCSEC-2026-64). HashiCorp paused releases while it rotates credentials. Until that's confirmed, this pipeline shouldn't pull anything new from HashiCorp.

- **`setup-terraform` pinned to a commit:** all three workflows use `hashicorp/setup-terraform@dfe3c3f87815947d99a8997f908cb6525fc44e9e` (v4.0.1) instead of `@v4`. A tag can be moved to point at different code. A commit SHA can't.
- **Terraform pinned to 1.16.5:** it was `~1.16`, which pulled the newest 1.16.x patch on every run.
- **Providers held by the lock file:** `.terraform.lock.hcl` pins azurerm 4.81.0 and was last committed Nov 12, before the breach. `terraform init` checks every provider download against the checksums in it.

Upgrades happen on purpose, on a branch: `terraform init -upgrade`, then `git diff .terraform.lock.hcl` before merging.

Verified (Dec 11):
- Both lock files last committed Nov 12 (`git log -1 --format=%cd -- .terraform.lock.hcl bootstrap/.terraform.lock.hcl`).
- Azure Activity Log, last 7 days: no actions by the pipeline identity, and no callers besides me.
- No HCP Terraform account, so nothing to rotate there.
- PR #38 check green with the pinned versions.

What broke:
- I first added `terraform init -lockfile=readonly`. `validate` failed: `the cached package for registry.terraform.io/hashicorp/azurerm 4.81.0 ... does not match any of the checksums recorded in the dependency lock file`. The lock file was generated on Windows, so it had zip checksums (`zh:`) for every platform but an unpacked-files checksum (`h1:`) only for Windows. Before, the Linux runner added its own `h1:` to its copy on each run; readonly blocked that. Fix: dropped readonly. Init still rejects any download that doesn't match the `zh:` checksums.
- My first Activity Log check (`--start-time`) came back empty for everyone, including me, even though my own bootstrap change on Dec 10 should have shown up. An empty result would have looked like proof that nothing happened. Fix: `--offset 7d` showed my activity, so the empty result for the pipeline could be trusted. An empty result only means something once the query can see an event I know happened.

Cost: $0.

### Custom role for the pipeline (least privilege)
`bootstrap/custom-role.tf` replaces Contributor on the resource group with a custom role and gives it to the pipeline.

**Status (Dec 10):** being replaced by built-in roles (see [Pipeline permissions: built-in roles](#pipeline-permissions-built-in-roles)). It stays assigned until a pipeline run proves the built-in roles cover the stack on their own.

- **Role definition** (`azurerm_role_definition.pipeline_deployer`): what the role allows. Named `tf-pipeline-deployer`, 48 explicit actions (41 on Nov 23, 7 added for Log Analytics on Dec 1), no wildcards, and assignable only on `rg-networking-dev-southcentralus`.
- **Role assignment** (`azurerm_role_assignment.pipeline_deployer`): who gets it and where. The pipeline's service principal, on that one resource group.

The definition is what, the assignment is who and where. Permissions add up: while Contributor was still assigned, the custom role changed nothing, so Contributor came off in the same apply that added the custom role.

**How the list was built:** I started with read, write, and delete for each resource type the stack creates (25 actions), removed Contributor, and ran the apply workflow. Each failed run ended in a 403 that named the missing action. I added it in `bootstrap/`, applied bootstrap locally, waited about 10 minutes for Azure to pick up the change, and ran the workflow again. Eight failed runs named 11 actions. I added 4 more to complete read/write/delete for two resource types the seed list missed (blob containers and private DNS zone groups), and predicted 1 (`privateDnsZones/join/action`) from the pattern instead of waiting for its 403. Each action in the file has a comment saying why it's there.

The pattern: anything that attaches to something else needs permission on the thing it attaches to.

| Attaching | Needs |
|---|---|
| NSG → records subnet | `networkSecurityGroups/join/action` |
| DNS zone link → VNet | `virtualNetworks/join/action` |
| Private endpoint → subnet | `virtualNetworks/subnets/join/action` |
| Private endpoint → storage account | `storageAccounts/PrivateEndpointConnectionsApproval/action` |
| Private endpoint → DNS zone | `privateEndpoints/privateDnsZoneGroups/write`, `privateDnsZones/join/action` |
| Peering → remote VNet | `virtualNetworks/peer/action` |
| Diagnostic setting → Log Analytics workspace | `OperationalInsights/workspaces/sharedKeys/action` |

The rest came from the azurerm provider checking resources after it creates them (`listKeys`, `blobServices/read`, `fileServices/read`, `privateDnsZones/SOA/read`).

A `LinkedAuthorizationFailed` error means the pipeline was allowed to create the thing but not allowed to touch the thing it links to. A plain `AuthorizationFailed` means the action on the thing itself is missing.

**Why a custom role instead of Contributor?** Contributor can create anything in the resource group, including a $140/month VPN gateway. The custom role can only do what this stack does. The tradeoff is upkeep: every new resource type (gateway, firewall, route tables) needs another round of 403s.

**Why explicit actions instead of wildcards?** Wildcards like `Microsoft.Network/*` would have skipped every 403, but they also grant actions Azure adds later, and nobody can read the list and say exactly what the pipeline is allowed to do.

The workflow never reads `custom-role.tf`. The pipeline's permissions come from the role in Azure, and the role only changes when I apply bootstrap locally. Merging the file is for the record, not for the permissions.

Verified (Nov 23):
- Azure shows 41 actions on the role (`az role definition list`).
- terraform-apply run #10: green in 2m 2s, the full main stack built with only the custom role.
- terraform-destroy: green, the full main stack destroyed with only the custom role.
- `terraform state list` in the main stack came back empty afterward.

Not verified yet:
- Whether `privateDnsZones/join/action` is really needed. It was added before a 403 asked for it.

What broke:
- I edited the role file but never applied bootstrap, then ran the workflow twice and got the same 403 both times. Fix: no workflow run until I've seen bootstrap's `Apply complete! Resources: 0 added, 1 changed, 0 destroyed.`
- I replaced the whole file with a snippet that only had the role definition, so the plan wanted to destroy the role assignment, which would have cut off the pipeline. I caught it before apply. `Select-String` missed the word "destroyed" because of color codes in the output. Fix: every bootstrap plan must show 0 to destroy, and I check it with `terraform plan -no-color`.
- Pasting a new action over an existing line silently deleted `networkSecurityGroups/join/action`, and the next run failed on it again. Fix: `git diff` before every bootstrap plan.

Cost: role definitions and assignments are free. Each failed run left part of the stack deployed until the destroy, which cost pennies.

### Pipeline permissions: built-in roles
`bootstrap/role-assignments.tf` gives the pipeline's service principal three built-in roles, all scoped to `rg-networking-dev-southcentralus`:

| Role | Covers in this stack |
|---|---|
| Network Contributor | VNets, subnets, peerings, the NSG, the private endpoint, the private DNS zone and its links, and the planned VPN gateway |
| Storage Account Contributor | the records and videos storage accounts and the `lesson-videos` container |
| Log Analytics Contributor | the Log Analytics workspace and the diagnostic setting |

**Why built-in roles instead of growing the custom role?** The custom role cost a round of 403s for every new resource type, and the VPN build alone adds four (gateway, public IP, local network gateway, connection). The resource group scope is what limits the blast radius, and that doesn't change: the pipeline still can't touch anything outside the one resource group, including the state storage.

**The tradeoff:** the built-in roles allow more inside the resource group than this stack uses. Network Contributor can create any network resource there, including a VPN gateway, so the role no longer stops an expensive resource from being built. That job now falls on expensive resources being off by default behind variables, plus the budget alerts. Log Analytics Contributor also includes reading storage account keys, which the custom role already needed for the provider's checks.

**How it was applied:** bootstrap is applied from my laptop, never by the pipeline, because the pipeline can't grant itself permissions. Merging the change to `main` changes nothing in Azure. The custom role stayed in place, so the plan only added.

Verified (Dec 10):
- Bootstrap plan: `3 to add, 0 to change, 0 to destroy`.
- Bootstrap apply: `Apply complete! Resources: 3 added, 0 changed, 0 destroyed.`

Not verified yet:
- No pipeline run under the built-in roles yet. Permissions add up, so while the custom role is still assigned, a green run doesn't prove the built-in roles cover the stack on their own. The proof is removing the custom role in its own change (the bootstrap plan should show only the role definition and its assignment to destroy), then a full apply and destroy from GitHub. The VPN build needs actions the custom role doesn't have, so it's the first real test of Network Contributor.

What broke:
- `git diff` before commit showed a change to `README.md` I didn't mean to make (a typo saved by accident). Fix: `git restore README.md`, then `git --no-pager diff` again until only the intended file showed.
- I started to commit on an old branch (`docs/readme-kql`). Fix: `git status` first, then `git switch main`, `git pull`, and a new branch.

Cost: $0. Role assignments are free.

### Logging: Log Analytics + diagnostic settings
`log-analytics.tf` creates two things:

- **Log Analytics workspace** (`log-networking-dev-southcentralus`): PerGB2018 (pay per GB), 30-day retention, and `daily_quota_gb = 0.1`. Without the cap, ingestion is unlimited.
- **Diagnostic setting** (`diag-record-blob`): sends StorageRead, StorageWrite, and StorageDelete logs from the records storage account to the workspace. It targets the account's **blob service** (`<account id>/blobServices/default`), not the account itself. The account level only offers metrics, not access logs. The setting lives on the source of the logs, so in the portal it's under the storage account, not the workspace.

**Why:** the school has to be able to show who accessed student records and how. Every read, write, and delete on the records blob service is recorded, including the method used (`AuthenticationType`).

**Pipeline permissions:** I kept the custom role and predicted the new actions from the docs instead of switching to the built-in Log Analytics Contributor, which also grants things the pipeline doesn't need, like reading storage account keys. 6 predicted actions (workspace and diagnostic setting read/write/delete) plus 1 linked action named by a 403 got the apply green on the second run. (On Dec 10 the pipeline moved to built-in roles after all, including Log Analytics Contributor; see [Pipeline permissions: built-in roles](#pipeline-permissions-built-in-roles).)

Verified (Dec 1):
- `StorageBlobLogs | take 10` in the workspace returned real rows from the records account (`ListContainers`, `GetContainerProperties`, `GetBlobServiceProperties`) about 10 minutes after I opened the account in the portal.
- Portal: the records account's blob service shows `diag-record-blob` sending to the workspace.
- Destroy workflow: 19 destroyed, `terraform state list` empty.

Verified (Dec 4):
- Portal: the workspace's Daily cap is ON at 0.100 GB/day, matching `daily_quota_gb` in code.
- The saved KQL query (below) returned real rows from the records account.

What broke:
- The apply workflow went green but built only the old 17 resources. It builds from `main`, and my new code was still on a branch. A green check only proves the run succeeded, not which code it ran. Fix: check the `Plan:` line before trusting green.
- `LinkedAuthorizationFailed`: the pipeline could write the diagnostic setting but lacked `workspaces/sharedKeys/action` on the workspace it links to. Fix: added it to the custom role, applied bootstrap, waited 10 minutes, re-ran.
- I swapped the label and the Azure name in the workspace block. References use the label (`azurerm_log_analytics_workspace.records.id`); `name =` is only for Azure.

Cost: logs from a few portal clicks are kilobytes, so a session costs pennies at most. The 0.1 GB/day cap means it can't run away. Destroyed every session.

### Querying the logs (KQL)
`queries/storage-access-by-method.kql` answers: *how was the student-records storage account accessed, and by what method?* It reads `StorageBlobLogs` from the last hour and counts requests grouped by `OperationName` and `AuthenticationType`.

KQL reads like a PowerShell pipeline: start with a table, filter it with `where`, then group and count with `summarize ... by`.

**How to run:** deploy the stack, generate some activity on the records account (opening its Containers page in the portal is enough), wait about 5–15 minutes for logs to arrive, then open the workspace → **Logs** → switch to **KQL mode** → paste the query → **Run**.

Result (Dec 4): 29 requests in three operations (GetContainerProperties 16, ListContainers 8, GetBlobServiceProperties 5), all `TrustedAccess`, meaning the portal reaching storage through Azure's trusted path. No account-key, SAS, or anonymous access showed up in that window.

The query is a saved file, not Terraform. Terraform only reads `.tf` files, so it ignores the `queries/` folder.

What broke:
- My first version grouped by `AuthenticationType` instead of adding it next to `OperationName`. It showed the method but lost which operations used it. Fix: list both columns after `by`, separated by a comma, so each row shows an operation and its method together.
- `git add` failed with `pathspec ... did not match any files` because the `.kql` file hadn't been created and saved yet. The commit was empty and the push sent an empty branch. Fix: create the file, save it (no dot on the tab), confirm it with `Get-ChildItem`, then add.
- I pasted the `PS C:\...>` prompt along with the commands. `PS` is PowerShell's alias for `Get-Process`, so the paste errored. Fix: copy only from the command itself.

## File layout
- `main.tf`: resource group lookup (data source); the resource group itself is created in `bootstrap/`
- `vnet.tf`: the VNet list and studio address prefixes (`locals`) and the module call
- `peerings.tf`: hub ↔ records peering, one resource per direction
- `nsg.tf`: records subnet NSG and its association
- `storage.tf`: records storage account
- `private-endpoint.tf`: records private endpoint, blob private DNS zone, and its VNet links
- `videos-storage.tf`: videos storage account and its private container
- `log-analytics.tf`: Log Analytics workspace (daily cap) and the records blob diagnostic setting
- `queries/storage-access-by-method.kql`: saved KQL query for records access (not Terraform)
- `modules/network/`: the module (variables, VNet and subnet resources, outputs)
- `bootstrap/`: the separate stack, applied by hand and never destroyed: remote-state storage, the resource group, the pipeline identity with its role assignments (built-in roles and state access in `role-assignments.tf`), the pipeline's custom role (`custom-role.tf`), and my user's state access
- `.github/workflows/terraform.yml`: the pull request check workflow
- `.github/workflows/terraform-apply.yml` and `terraform-destroy.yml`: manual deploy and teardown from `main`
- `outputs.tf`, `variables.tf`, `providers.tf`, `versions.tf`

Terraform merges every .tf file in a folder. File placement is for readability and doesn't change the build order.

## Outputs
After `terraform apply`, Terraform prints three outputs:
- `resource_group_id`
- `vnet_ids`: VNet IDs keyed by VNet (`records`, `hub`)
- `subnet_ids`: subnet IDs grouped by VNet

Now: outputs let me verify what Terraform built right in the terminal, without opening the Azure portal.

Later: route tables will use these IDs. The peerings and the private endpoint read the module's outputs directly.

## Deploy and destroy

Prerequisites: Terraform (from HashiCorp's website), Azure CLI, an active Azure subscription. Run `az login` once before starting.

1. **Bootstrap first (once):** `cd bootstrap`, then `terraform init` and `terraform apply`. This creates the remote-state storage, the resource group, the pipeline identity with its roles (built-in and custom), and your own Storage Blob Data Contributor role on the state account. Bootstrap keeps local state (ignored by git) and is never destroyed. Then `cd ..` for the main stack.
2. `terraform init`: downloads the Azure provider and the module, and connects to remote state using your Entra login (not the storage key). Run once after cloning. If the backend block changes, run `terraform init -reconfigure`. A new role can take a few minutes to take effect, so a 403 right after bootstrap usually means wait and retry.
3. `terraform validate`: checks the configuration for syntax and internal errors. It doesn't contact Azure.
4. `terraform plan`: shows what Terraform will create, change, or destroy, without touching anything. Currently expect 19 to add: 2 VNets, 4 subnets, 2 peerings, the NSG, its subnet association, the records storage account, the private endpoint, the private DNS zone, 2 DNS VNet links, the videos storage account and its container, the Log Analytics workspace, and the diagnostic setting. The resource group isn't in the count because bootstrap creates it.
5. `terraform apply`: Terraform reads the .tf files, calls Azure's APIs through the provider, and records what it built in state. Read the plan, then type `yes` to proceed. In the portal, each VNet's Peerings page should show Connected, the records storage account's Networking page should show public network access Disabled, the private endpoint should show Approved, the `lesson-videos` container should show access level Private, and the records account's blob service should list `diag-record-blob` under Diagnostic settings.
6. `terraform destroy`: removes everything in the main stack from Azure. Run it at the end of every session. The resource group and the pipeline identity stay, because bootstrap owns them.
7. `terraform state list`: must come back empty after destroy.

No portal steps are required.

**From GitHub instead of the terminal** (after bootstrap): Actions tab → **terraform-apply** → **Run workflow** on `main`. To tear down: **terraform-destroy** → **Run workflow**. Then run `terraform state list` locally; it must come back empty.

**Changing the pipeline's permissions:** edit `bootstrap/role-assignments.tf` (built-in roles) or `bootstrap/custom-role.tf`, run `git diff`, then `terraform plan` in `bootstrap/` (it must show 0 to destroy unless you're deliberately removing a role), `terraform apply`, wait about 10 minutes, then run the workflow. To see the result in the portal: the resource group → **Access control (IAM)** → **Role assignments**.

## What I'd change at scale

- **Student sign-in with MFA:** Left out because it's application-layer authentication. It belongs to the student portal, not to the infrastructure or the CI/CD pipeline. It comes in when the portal gets built.
- **Azure Firewall Premium:** The design uses Firewall Basic, which filters and logs traffic but doesn't inspect inside encrypted connections. Premium adds intrusion detection and TLS inspection at roughly $1,278/month. It comes in if an audit or contract requires inspecting encrypted traffic.
- **Multiple environments (dev, staging, prod):** Left out because a second copy doubles the infrastructure to run and maintain. It comes in once real students depend on the system and a broken change would cost the school. The network module is built to be called more than once, so the same code can deploy each environment with different variable values.
- **Pipeline permissions:** I first built a custom role from 403s to learn exactly what Terraform touches, then moved the pipeline to built-in roles (Network Contributor, Storage Account Contributor, Log Analytics Contributor) scoped to the lab resource group, because every new resource type cost a round of 403s. At scale, I'd give each environment its own pipeline identity, keep built-in roles scoped to that environment's resource groups, use Azure Policy to block what no pipeline should do (such as expensive SKUs), and give the pull request check a read-only identity, since it only plans.
- **Folder layout:** This repo keeps the module and the stacks together. At scale, modules would live in their own repo with version tags, and the deployed stacks would live in a separate repo, one folder and one state file per layer: bootstrap (identity and state), then platform (hub network, firewall, VPN), then workloads (each app's storage and endpoints). A change to one layer can't accidentally plan a change to another.