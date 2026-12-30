# Infrastructure operations

This is the procedure for creating and managing one Lightsail server in the Seoul region of the personal AWS account with Terraform. App deploys, rollbacks, auto-deploy, and DB backup restore inside the server follow the app repo doc (workout-memo `docs/deployment.md`).

Run every command in this repo's folder. The profile name in the examples is `workout-personal`.

## Setup and costs

| Item | Value | Monthly cost (before tax, estimate) |
|---|---|---|
| Lightsail `small_3_0`, Seoul (resized from `micro_3_0` on 2026-11-15, section 11) | 2GB RAM, 60GB SSD, public IPv4, 3TB transfer, Ubuntu 24.04 | $12.00 |
| Static IP | While attached to the instance | $0 |
| Automatic snapshots | Daily at 03:00 (Seoul time), AWS keeps the latest 7, $0.05/GB-month by used size | about $1-2 |
| DB dump | Daily at 03:30 (Seoul time), kept for 14 days in `/var/backups/workout` on the server (also included in the snapshots) | $0 |
| Off-server copy of the DB dump (#7) | S3 `sirloinbh-db-backups-<account ID>`, a daily dump and a row-count file per app, kept for 30 days (overwritten earlier versions also 30 days), locked against deletion for 30 days (#28, section 24) | under $0.1 because the dumps are small (S3 Standard $0.025/GB-month, a few hundred upload requests a month) |
| study-log files (#53) | S3 `sirloinbh-study-log-files-<account ID>`, the original PDFs and photos of exercises; deleted or overwritten files stay recoverable for 30 days | a few cents for a few hundred MB (S3 Standard $0.025/GB-month), requests under $0.01 |
| money-ledger receipt photos (money-ledger#300) | S3 `sirloinbh-money-ledger-photos-<account ID>`, private, deleted or overwritten photos stay recoverable for 30 days | cents for a few GB (S3 Standard $0.025/GB-month) |
| cert-manager course certificate files (#136, cert-manager#238) | S3 `sirloinbh-cert-manager-files-<account ID>`, private, one PNG, JPEG or PDF (5 MB at most) per course certificate; deleted or overwritten files stay recoverable for 30 days | under $0.01 for tens of MB (S3 Standard $0.025/GB-month) |
| life-journal item photos (#145, life-journal#29) | S3 `sirloinbh-life-journal-photos-<account ID>`, private, the photos of bucket-list items under `photos/`; deleted or overwritten photos stay recoverable for 30 days | under $0.01 for tens of MB (S3 Standard $0.025/GB-month) |
| Terraform state (#63) | S3 `sirloinbh-terraform-state-<account ID>`, the state of this repo and its lock file; earlier versions kept 90 days (the newest 20 always) | under $0.01 (a few hundred KB, a few hundred requests a month) |
| Reading the app keys (#8, #27) | SSM Parameter Store standard parameters, an IAM user | $0 |
| App subdomains (#33) | Route 53 A records `<app>.daysofme.com` in the zone the domain registration created. The domain and the zone are billed yearly (project-standards `docs/costs.md`) | about $0.50 for the zone, queries under $0.01 |
| Audit trail (#102) | CloudTrail trail `sirloinbh-audit`, management events only, in S3 `sirloinbh-cloudtrail-logs-<account ID>`, logs kept 365 days (section 14) | $0 for the first management-event trail; S3 storage under $0.1 a month for one person's account ($0.025/GB-month, a few MB of logs a month) |
| Logs | Docker json-file, 10MB x 3 rotation per container | $0 |
| AWS Budgets | `monthly_budget_usd`, default $20. Email at 50% and 80% of actual spend and 100% of forecasted spend | Free (a budget used only for alerts) |
| Cost anomaly detection (#100) | A `SERVICE` monitor and a daily email subscription to `budget_emails`, sent when one service's unexpected spend reaches `cost_anomaly_threshold_usd` (default $5) | Free |
| Total | | **about $14-15** (plus 10% VAT, about $15-17) |

- The budget alert does not stop spending. It covers the cost of the whole personal account. Keep `monthly_budget_usd` above the monthly total with VAT, or the forecast alert fires every month; check that `terraform.tfvars` does not override it with a lower value.
- Cost anomaly alert (#100, `cost.tf`): the budget fires late and only on the total, so AWS Cost Anomaly Detection also watches each service and sends a daily email when the unexpected spend is at least `cost_anomaly_threshold_usd`. A leaked key that creates resources shows up first as one service jumping. Before the first apply, run `aws ce get-anomaly-monitors --profile <personal profile>`: an account allows only one dimensional `SERVICE` monitor, so if AWS already made one, import it (`terraform import aws_ce_anomaly_monitor.services <monitor ARN>`) instead of creating a second. After apply, `aws ce get-anomaly-subscriptions` should list the subscription with your email. The `terraform-uptime-alerts` policy gives Terraform the `ce` actions, inside the boundary of #98.
- Cost sources: [Lightsail pricing](https://aws.amazon.com/lightsail/pricing/), [Budgets pricing](https://aws.amazon.com/aws-cost-management/aws-budgets/pricing/). The actual bill follows the prices and taxes at billing time.
- ECR and CloudWatch Logs are not used. S3 holds the DB dump copies and study-log's files. The user decided to keep an off-server copy instead of leaving a long-lived AWS key on the server (2026-10-27, project-standards#262), and to add a key for study-log's files because the server cannot use an IAM role (2026-11-17, #53). The server has five keys: one that can only upload to the backup bucket, one that can read only the app keys in SSM, one that can only write the certificate challenge record, one that can only read, write and delete study-log's files (section 10), and one that can only send the two uptime metrics and publish to the uptime topic (#105, section 8).
- Each app is `https://<app>.daysofme.com`, open to everyone on 443 since #132 (2026-11-28); every app checks the shared sign-in (sirloinbh/shared-auth) before its `/api` routes, and only `/api/health` is public. SSH (22) and HTTP (80) stay on the allowed IPs. The shared reverse proxy on the server (project-standards#253) takes 80 and 443 and forwards each name to the app's web port on `127.0.0.1`, which is not open in the firewall.

## 1. One-time setup

### 1-1. Tools

Install the Terraform CLI and the AWS CLI. The Terraform version follows `versions.json` (`terraform.cli`) in `sirloinbh/project-standards`.

```powershell
winget install --id Hashicorp.Terraform --version <terraform.cli in versions.json> --exact
winget install --id Amazon.AWSCLI --exact
```

### 1-2. AWS credentials and the Terraform user's permissions (do not create a root key)

Create an IAM user only for Terraform and use that user's access key. Since #79 Terraform manages that user's own `terraform-*` policies, inside a permissions boundary that only the account administrator can change. Steps 1-3, 5, and 6 are done by hand, once.

1. Sign in to the console as the root account, then go to IAM → Users → Create user. Name: `terraform-workout` (`iam.tf` and `scripts/bootstrap-iam.sh` use this name). Do not give console access.
2. Permissions tab → Add permissions → Create inline policy → JSON (if you already created the user, replace the existing inline policy with this content. `BackupBucket` and `ServerUsers` were added in #7 and #8). This inline policy stays outside Terraform: the user cannot edit its own inline policies.
   ```json
   {
     "Version": "2012-10-17",
     "Statement": [
       { "Sid": "Lightsail", "Effect": "Allow", "Action": "lightsail:*", "Resource": "*" },
       {
         "Sid": "BackupBucket",
         "Effect": "Allow",
         "Action": "s3:*",
         "Resource": ["arn:aws:s3:::sirloinbh-db-backups-*", "arn:aws:s3:::sirloinbh-db-backups-*/*"]
       },
       {
         "Sid": "ServerUsers",
         "Effect": "Allow",
         "Action": [
           "iam:CreateUser", "iam:DeleteUser", "iam:GetUser", "iam:UpdateUser", "iam:TagUser", "iam:UntagUser", "iam:ListUserTags",
           "iam:PutUserPolicy", "iam:GetUserPolicy", "iam:DeleteUserPolicy", "iam:ListUserPolicies",
           "iam:ListAttachedUserPolicies", "iam:ListAccessKeys", "iam:ListGroupsForUser"
         ],
         "Resource": "arn:aws:iam::*:user/sirloinbh-apps-*"
       },
       {
         "Sid": "Budgets",
         "Effect": "Allow",
         "Action": [
           "budgets:ViewBudget", "budgets:ModifyBudget",
           "budgets:ListTagsForResource", "budgets:TagResource", "budgets:UntagResource"
         ],
         "Resource": "*"
       }
     ]
   }
   ```
3. Bootstrap (#79, #85, #88): open AWS CloudShell in the console as the root account or an administrator (any region) and paste:
   ```bash
   curl -fsSL https://raw.githubusercontent.com/sirloinbh/shared-aws-infrastructure/main/scripts/bootstrap-iam.sh | bash
   ```
   It prints one `OK ...` line per step and ends with `OK bootstrap finished`; a `FAIL ...` line stops it. Running it again changes only what differs, so it is also how a boundary change reaches AWS. It does this:
   - Creates the policy `terraform-server-user-boundary` (#88): the most any server user `sirloinbh-apps-*` can do, namely exactly what the four inline policies of section 10 allow together: upload to the backup bucket, write the `_acme-challenge.<root_domain>` TXT record (and list zones and wait for the change), read SSM parameters under `/sirloinbh/` in `ap-northeast-2`, and get, put, delete, and list the study-log files, and (#105) put CloudWatch metrics in the `ProjectStandards/Uptime` namespace and publish to the `sirloinbh-uptime-alerts` topic. It looks up the hosted zone of `daysofme.com`, so it stops if the zone is missing.
   - Creates the policy `terraform-boundary` and sets it as the user's permissions boundary. Whatever other policies say, the user can do no more than this: Lightsail, Route 53, Budgets, S3 buckets named `sirloinbh-*`, SSM parameters under `/sirloinbh/`, and, since #98, SNS topics, CloudWatch alarms and CloudTrail trails named `sirloinbh-*` or `workout-memo-*`, Cost Explorer anomaly monitors and subscriptions (read access to Cost Explorer), and the account-level S3 public access block, and IAM only on the server users `sirloinbh-apps-*`, the `terraform-*` policies, and itself. It cannot assume roles, and it cannot attach any policy whose name does not start with `terraform-`. It cannot create or change IAM roles at all (#187): Terraform makes none, so a first role needs a boundary change here, with a cap of its own. For the server users (#88), it can create a `sirloinbh-apps-*` user, write its inline policy, or set its boundary only when that boundary is `terraform-server-user-boundary`, it cannot attach a managed policy to one, and it can never remove a user's boundary. The `iam:CreateUser` and `iam:PutUserPolicy` of step 2 are therefore capped by this rule.
   - Creates the policy `terraform-iam-self` and attaches it to the user: create, version, and delete policies named `terraform-*`, attach and detach them only on `user/terraform-workout`, read its own user, set `terraform-server-user-boundary` on a `sirloinbh-apps-*` user, and (#138) create, update (deactivate), and delete the access keys of `sirloinbh-apps-*` users for `scripts/server-key.sh` (section 10; the boundary allows the same three actions on the same users, so the key script never reaches the Terraform user or any other user) (the inline policy of step 2 does not allow `iam:PutUserPermissionsBoundary`, and the user cannot edit it).
   - The policies deny removing or changing the user's boundary, removing any user's boundary, and editing `terraform-boundary`, `terraform-iam-self`, or `terraform-server-user-boundary`. The last lines check this, the role and server user rules above, and what a server user can do under its boundary, with the IAM policy simulator.
   - Deletes the policy `terraform-role-boundary` of the old wiki if it still exists, and stops if anything uses it (#187, section 12).
   - The boundary is a managed policy, which AWS limits to 6,144 characters without whitespace; it uses about 4,840 since #187. `bash scripts/test-bootstrap-policies.sh` prints the size of each bootstrap policy without calling AWS; run it after every change to them. Prefer wildcards and the `AccountWide` statement over new statements.
4. The other managed policies are Terraform resources in `iam.tf`; each document is `iam-policies/<name>.json`. They are managed policies, not inline ones, because all inline policies of one user share a 2,048-character limit, which the policy in step 2 nearly fills.

   | Policy | Since | What it lets Terraform do |
   |---|---|---|
   | `terraform-route53-dns` | #33, #69 | Read the hosted zone and change its records, and manage the parameter that holds the static IP and let the PC read it (project-standards `server-ip` and `server-ssh`); since #30 and #210 also DNSSEC signing, its KMS key and the `sirloinbh-dnssec-*` alarms |
   | `terraform-state` | #63, #53 | Create the state bucket, and read and write the state and its lock file; manage the study-log files bucket |
   | `terraform-uptime-alerts` | #105, #100 | The `sirloinbh-uptime-alerts` topic and its email subscriptions, the `sirloinbh-uptime-*` alarms, and the Cost Explorer anomaly monitors and subscriptions. Created by Terraform, not imported |
   | `terraform-guardrails` | #101, #102 | The account-level S3 public access block, and the `sirloinbh-audit` CloudTrail trail with its log bucket. Created by Terraform, not imported |

   - **The per-user limit** (#116): an IAM user can have at most 10 managed policies (20 after a quota increase). The user has `terraform-iam-self` (made by the bootstrap) and the four policies above, five in all. The names are historical: a policy holds the statements of its area, not only what its name says. Put new statements into the fitting document if it stays under 6,144 characters without whitespace; add a new policy only for a new area.
   - **Merging policies** (#116, the apply order): the change updates four policies in place and deletes four (`terraform-server-ip`, `terraform-app-files`, `terraform-cost-anomaly`, `terraform-cloudtrail`) with their attachments. Terraform may delete in parallel with the updates, so apply in two steps and nothing loses a permission: (1) `terraform plan -out=<file> "-target=aws_iam_policy.terraform[\"terraform-route53-dns\"]" "-target=aws_iam_policy.terraform[\"terraform-state\"]" "-target=aws_iam_policy.terraform[\"terraform-uptime-alerts\"]" "-target=aws_iam_policy.terraform[\"terraform-guardrails\"]"` shows four in-place updates only (new versions that add statements); apply that file. (2) Then a normal plan and apply shows the four deletions (attachment and policy each) and `0 to add`; the merged policies already hold the permissions. Neither step attaches anything, so the 10-policy limit cannot block it. A policy that never reached AWS (for example `terraform-cost-anomaly` if its attach failed) is simply missing from the plan. If a run stops half way, plan again; the state tells what is left.
   - **Changing or adding a policy** is a normal PR: edit the JSON file, or add `iam-policies/terraform-<name>.json` and its name to `local.terraform_policies`. Then plan and apply as in section 2 with the `workout-personal` profile. The name must start with `terraform-`.
   - **A change that needs a service or resource outside the boundary** still fails with AccessDenied after apply. Change the boundary in `scripts/bootstrap-iam.sh` in a PR, and after the merge the user runs step 3 again.
   - **Adopting the existing policies**: before #79 these were made by hand in the console (five then; #116 merged two of them away and #187 removed one, two remain). The `import` blocks in `iam.tf` adopt them, so the first plan after the bootstrap shows `4 to import` and no changes for them. If it shows a change to them, do not apply: the JSON file differs from the policy in AWS.
   - **A brand-new account**, where the two imported policies do not exist yet: delete the two `import` blocks in `iam.tf`. With the local backend of 3-2, run `terraform apply "-target=aws_iam_user_policy_attachment.terraform"` first so the user gets its policies (including `terraform-state`), then continue with 3-2 and section 2.
5. Security credentials tab → Create access key → use case "Command Line Interface (CLI)". In the description tag, write which PC it is for.
6. Register it under a name so it does not mix with the company profile, and check the account.
   ```powershell
   aws configure --profile workout-personal       # region ap-northeast-2
   aws sts get-caller-identity --profile workout-personal
   ```
   It is correct if `Arn` is `...:user/terraform-workout` and `Account` is the personal account.

Do not leave key values in the repo, chat, or issues. When the AWS CLI asks on its first run whether to install the skill and MCP server for AI agents, answer `n` if you do not need them.

### 1-3. SSH key

Create one per PC, only for this server. Keep the private key only on that PC. If the server already exists, the new key does not reach it through Terraform: the registered key pair keeps the key it was made with (`ignore_changes`, #193). Add the new public key to the server with section 5.

```powershell
New-Item -ItemType Directory -Force "$HOME\.ssh" | Out-Null
ssh-keygen -t ed25519 -f "$HOME\.ssh\workout-memo-lightsail" -C "<pc-name>-workout-memo"
(Get-Content "$HOME\.ssh\workout-memo-lightsail.pub").Count   # must be 1
```

Paste the command as one line. If PowerShell breaks the line (a `>>` prompt appears), a line break enters the comment and the public key becomes two lines.

### 1-4. Variables file

Copy `terraform.tfvars.example` to `terraform.tfvars` and fill in the values. This file is excluded from git.

- `aws_profile`: the profile name from 1-2
- `expected_account_id`: the plan fails if the credentials belong to another account.
- `allowed_cidrs`: for example `["1.2.3.4/32"]`. Check your current public IP at `https://checkip.amazonaws.com`. If the server already exists, look at the current rules (`aws lightsail get-instance-port-states`) and match them.
- `budget_emails`
- `instance_name` and `bundle_id`: the name and plan of the **running** instance (now `sirloinbh-apps` and `small_3_0`, which are also the defaults). Check them with `aws lightsail get-instances --profile workout-personal --query "instances[].{name:name,bundle:bundleId}" --output table`. Another value makes Terraform want to replace the server; since #193 the plan then stops with `Instance cannot be destroyed`. If you see that error, correct these two values, do not remove the guard.

Copy `state.tfbackend.example` to `state.tfbackend` (also excluded from git) and fill in `bucket` (the `state_bucket` output, `sirloinbh-terraform-state-<account ID>`) and `profile` (the same as `aws_profile`). `terraform init` reads it to find the remote state (section 3).

When you create the files in PowerShell 5.1, write them as UTF-8 without BOM: `[IO.File]::WriteAllText(<path>, <content>, (New-Object Text.UTF8Encoding $false))`.

## 2. Apply the infrastructure

```powershell
terraform init "-backend-config=state.tfbackend"
terraform plan "-out=deploy.tfplan"   # the list of creates and changes, and the account check (without quotes, PowerShell splits `-out=` at the dot)
terraform apply deploy.tfplan
terraform output                      # static_ip, ssh, app_urls, server_ip_parameter, backup_bucket, the server IAM user names
```

- What gets created: the SSH key registration, the instance, the static IP and its attachment, the firewall (ports 22 and 80 open only to the allowed IPs, 443 open to everyone, #132), the monthly budget alert, the S3 buckets for DB dump copies and study-log files, the S3 bucket for the Terraform state (#63), the app subdomain records, five IAM users for the server (section 10), the uptime alert topic and two alarms (section 8), and the Terraform user's own `terraform-*` policies (section 1-2, #79).
- In a new account the state bucket does not exist yet, so `terraform init` with the backend fails. Create the bucket first as in 3-2.
- If the plan has a replacement (`-/+`) or a deletion, do not apply. Recreating the static IP changes the public address. The instance, the static IP and the DNSSEC KMS key have `prevent_destroy` (#193), so a plan that would delete or replace one of them stops with an error.
- `user-data.sh` runs on the first boot. Lightsail runs user_data with `/bin/sh`, so an sh wrapper writes and runs a bash script (`/usr/local/sbin/server-init`). It sets up only the host baseline: the time zone, 2GB of swap, Docker and Compose, and the Docker log limits. It takes a few minutes. Apps, the proxy, certificates, the shared `.env`, and timers are not set up; a lost server comes back from a snapshot (section 13).
- `user_data` runs only on the first boot. Changing it does not recreate the existing instance (`ignore_changes`).

## 3. State management

- The state lives in the S3 bucket `sirloinbh-terraform-state-<account ID>` (`state_bucket` output) under the key `shared-aws-infrastructure/terraform.tfstate` (#63). `versions.tf` has the `backend "s3"` block; the bucket name and the profile come from the git-ignored `state.tfbackend` (1-4).
- Every plan and apply takes a lock: a `terraform.tfstate.tflock` object next to the state (`use_lockfile`, Terraform 1.10 or later). A second run at the same time stops with "Error acquiring the state lock". Wait for the other run. Only if a run was killed and no other run is going, remove the lock with `terraform force-unlock <lock ID from the error>`.
- Nothing has to be copied after an apply. Back up only `terraform.tfvars` and `state.tfbackend` outside the repo when you change them (they hold personal values, not the state). Avoid folders that sync to the cloud, such as OneDrive.
- On another PC: clone the repo, put `terraform.tfvars` and `state.tfbackend` in this folder, then `terraform init "-backend-config=state.tfbackend"` and `terraform plan` must show "No changes" (or only changes that are merged and not applied yet). That PC's own SSH key file (1-3) must exist, but a different key does not change the plan (#193); add it to the server with section 5.
- Raising the provider version saves the state in a new format that cannot be undone. Merge the version-change PR first, then apply.

### 3-1. First move from the local state (once)

The bucket was created while the state was still local (#74). Do this once on the PC that has `terraform.tfstate`.

1. Check the tools and rights: `terraform version` is 1.10 or later, and the Terraform user has the `terraform-state` policy (1-2 step 4).
2. Before pulling the backend change (main at the merge of #74, the state still local), apply the bucket if you have not yet, and read its name. If main on your PC already has the `backend "s3"` block, run this step in `git switch --detach <merge commit of #74>` and come back with `git switch main`:
   ```powershell
   terraform plan "-out=deploy.tfplan"   # the state bucket and its 6 settings; nothing to change or destroy
   terraform apply deploy.tfplan
   terraform output -raw state_bucket
   ```
3. Keep one last copy of the local state outside the repo, as before:
   ```powershell
   $bak = "$HOME\Backups\terraform-$(Get-Date -Format yyyyMMdd)-before-s3"
   New-Item -ItemType Directory -Force $bak | Out-Null
   Copy-Item terraform.tfstate*, terraform.tfvars $bak
   ```
4. Create `state.tfbackend` from the example (1-4) with the bucket name from step 2.
5. Pull main with the backend block and move the state. Answer `yes` when Terraform asks to copy the existing state to the new backend.
   ```powershell
   git pull --ff-only
   terraform init "-backend-config=state.tfbackend" -migrate-state
   terraform plan                        # must show "No changes"
   aws s3 ls "s3://<state_bucket>/shared-aws-infrastructure/" --profile workout-personal
   ```
6. Move `terraform.tfstate` and `terraform.tfstate.backup` out of this folder (the copy from step 3 stays). Terraform no longer reads them, and leaving them invites an old copy being used by mistake.

If `plan` in step 5 shows changes, do not apply; the state did not move as expected. Report it before doing anything else; the step 3 copy is the state from before the move.

### 3-2. Bootstrapping the bucket itself

The state bucket is managed by the same configuration whose state it holds. If it ever has to be created from nothing (a new account, or after it was deleted), the backend cannot be used yet: in a local, uncommitted copy remove the `backend "s3"` block, run `terraform init -reconfigure`, apply so the bucket exists, put the block back, and move the state as in 3-1 step 5.

### 3-3. Go back to an earlier state

Versioning keeps every earlier state for 90 days (`state_version_days`; the newest 20 are always kept). Use this when an apply wrote a wrong state or the state object was deleted.

```powershell
$b = "<state_bucket>"; $k = "shared-aws-infrastructure/terraform.tfstate"; $p = "--profile","workout-personal"
aws s3api list-object-versions @p --bucket $b --prefix $k --query "Versions[].{id:VersionId,time:LastModified,latest:IsLatest}" --output table
aws s3api get-object @p --bucket $b --key $k --version-id <id> restored.tfstate
terraform show restored.tfstate         # check it is the one you want
terraform state push -force restored.tfstate
terraform plan                          # compare with the real resources before any apply
```

`-force` is needed because the older copy has a lower serial. Delete `restored.tfstate` afterwards (it is git-ignored, but do not leave states lying around).

## 4. When you lose the state (recreate it with import)

First try an earlier version in the bucket (3-3). Use this section only when no usable version is left. If the bucket itself is gone, recreate it first (3-2), with the import file below in the same local run.

If you plan without a state, Terraform tries to create every resource anew. Do not apply as is; import the existing resources instead.

### 4-1. Check the resources

```powershell
$p = "--profile","workout-personal"
aws lightsail get-instances @p --query "instances[].{name:name,state:state.name,key:sshKeyName}" --output table
aws lightsail get-static-ips @p --query "staticIps[].{name:name,attachedTo:attachedTo}" --output table
aws lightsail get-key-pairs @p --query "keyPairs[].name" --output table
aws lightsail get-instance-port-states @p --instance-name sirloinbh-apps --output table
```

### 4-2. What is imported and what is created again

[`imports.tf.example`](../imports.tf.example) in the repo root lists every resource that can be imported, with its ID. Terraform does not load that file; you copy it in 4-3. The IDs that AWS made itself (KMS key, GuardDuty detector, cost anomaly items, email subscriptions, alert targets) come from `scripts/recovery-ids.sh`, which only reads.

**Only these may show as `will be created`:**

| Resource | Why it is not imported | What apply does |
|---|---|---|
| `aws_lightsail_key_pair.deploy` | Import is not possible | Registers this PC's public key again. Delete the existing key pair first (4-3, step 6). The running server does not change |
| `aws_lightsail_instance_public_ports.app` | Import is not possible | Overwrites the firewall with the same rules |
| `aws_guardduty_detector_feature.off[*]` (6) | Import is not possible | Sets the paid features to off again |
| `terraform_data.account_guard` | Exists only in the state | Nothing in AWS |
| An email subscription (`aws_sns_topic_subscription`) that nobody confirmed | It has no ID yet; the script prints a `NOTE` | Sends the confirmation mail again |
| A resource that was merged but **never applied** | It does not exist in AWS | Creates it for the first time. Confirm in the console that it does not exist (4-3, step 3) |

**Import only, never create:** `aws_kms_key.dnssec`, `aws_route53_key_signing_key.root` and `aws_route53_hosted_zone_dnssec.root`. If the zone is signed and the plan wants to create one of them, stop. A new key does not match the DS record at the registrar, and then every name under the domain stops resolving (section 25). The buckets are also import only, because they hold the only copy of their data.

Not in Terraform at all: the bootstrap policies `terraform-boundary`, `terraform-iam-self` and `terraform-server-user-boundary` (section 1-2, step 3), and the access keys of the server users. Both keep working without the state.

### 4-3. Procedure

Do this in the repo folder with `terraform.tfvars` and `state.tfbackend` in place (1-4). Check first that `instance_name` and `bundle_id` match the running server.

1. Copy the list. Git ignores `imports*.local.tf`.
   ```powershell
   Copy-Item imports.tf.example imports.local.tf
   ```
2. Look up the IDs that AWS made, in Git Bash or WSL. The two cost anomaly lookups are paid requests (0.01 USD each).
   ```bash
   bash scripts/recovery-ids.sh workout-personal > imports-ids.local.tf
   ```
   The file holds the alert email addresses. Do not commit or paste it.
3. If the script or the plan says that something does not exist or that access is denied, check it in the console with an admin sign-in. Do not guess, because a denied lookup looks the same whether or not the resource exists.
   - **It does not exist** (merged but never applied): delete its `import` block from `imports.local.tf`. For a part the script looks up, also add `--skip dnssec`, `guardduty`, `security-alerts` or `cost` (joined with commas) to the command in step 2.
   - **It exists**: fix the permission first (usually the bootstrap has to be run again, section 1-2, step 3), then repeat step 2.
   - For DNSSEC, look at Route 53 → Hosted zones → the domain → DNSSEC signing. Skip it only if signing is off.
4. Plan:
   ```powershell
   terraform init "-backend-config=state.tfbackend"
   terraform plan "-out=import.tfplan"
   ```
5. Compare the plan with these rules, not with a number, because the counts change with every app. If one is broken, do not apply.
   - Every `will be created` line is in the table of 4-2.
   - There is no `will be destroyed` and no `must be replaced`.
   - Every `will be updated in-place` line has a reason you know. Email subscriptions show one after an import. A resource also shows one when a merged change to it was not applied yet. Anything else means that AWS differs from the code; find out why first.
6. In the Lightsail console, go to Account → SSH keys and delete `workout-memo-deploy` in the Seoul region. The running instance is not affected.
7. After `terraform apply import.tfplan`, check that `terraform plan` shows "No changes".
8. Delete `imports.local.tf`, `imports-ids.local.tf` and `import.tfplan`.
9. If this PC's SSH key is not on the server yet, add it with section 5.

If the state bucket itself is gone, delete the `module.terraform_state` blocks from `imports.local.tf` as well, and do steps 4 to 7 in the local copy of 3-2.

### 4-4. Check the list without a lost state

This plan starts from an empty local state, so it does not read, lock or write the real one. Never run `apply` in the copy.

1. Copy the repo's `.tf` files, `.terraform.lock.hcl`, `apps.json`, `user-data.sh`, `modules/` and `iam-policies/` to a new folder outside the repo.
2. In the copy, create `backend_override.tf` with `terraform { backend "local" {} }` (three lines: the outer block, the inner block, the closing brace), and add the two import files of 4-3, steps 1 to 3.
3. Run `terraform init` and `terraform plan "-var-file=<path of the real terraform.tfvars>"`, and compare it with 4-3, step 5.
4. Delete the folder. The plan output and the ID file hold personal values.

Last checked on 2026-12-30 (#194): `162 to import, 60 to add, 6 to change, 0 to destroy`. Of the 60, 9 are in the first four rows of 4-2. The two cost anomaly items were left out on purpose, because their lookup costs money. The other 49 belong to merged parts that were not found in AWS, or that the Terraform user could not read, on that day (4-3, step 3).

## 5. Add a new PC's SSH key to the server

If you can connect with an existing key, add it to `authorized_keys` from that PC. If you lost the existing key, briefly allow Lightsail browser SSH and add it that way.

1. Console → Instance → Networking → edit the SSH (22) rule → check **Allow Lightsail browser SSH** → Save.
2. Run this from the Connect tab, Connect using SSH (two `>` characters):
   ```bash
   echo '<new public key, one line>' >> ~/.ssh/authorized_keys
   tail -n 2 ~/.ssh/authorized_keys
   ```
3. Edit the SSH rule again → uncheck **Allow Lightsail browser SSH** → Save. If the setting stays on, SSH is open beyond `allowed_cidrs`, and the next `terraform plan` shows a replacement of `aws_lightsail_instance_public_ports.app`. Do not apply that plan; remove the leftover aliases as in section 6. Check it yourself now:
   ```powershell
   aws lightsail get-instance-port-states --profile workout-personal --instance-name sirloinbh-apps --query "portStates[].{port:fromPort,aliases:join(',',cidrListAliases)}" --output table   # aliases must be empty
   ```
4. On the first connection, compare the server fingerprint it shows with the AWS value, then answer `yes`.
   ```powershell
   aws lightsail get-instance-access-details --profile workout-personal --instance-name sirloinbh-apps --protocol ssh --query "accessDetails.hostKeys[].{alg:algorithm,sha256:fingerprintSHA256}" --output table
   ssh -i "$HOME\.ssh\workout-memo-lightsail" ubuntu@<static_ip> "hostname; uptime"
   ```

## 6. Connecting

The server's static IP is also stored in the SSM parameter `/sirloinbh/shared/server-static-ip` (a plain String, #69; `terraform output server_ip_parameter`). Tools read it from there: `aws ssm get-parameter --name /sirloinbh/shared/server-static-ip --query Parameter.Value --output text --profile workout-personal --region ap-northeast-2`. project-standards has `server-ip` and `server-ssh` for this, so nobody types the address by hand. If the address changes (a recreated static IP), `terraform apply` updates the parameter in the same run. In Git Bash, put `MSYS_NO_PATHCONV=1 ` before any `aws` command in this document whose argument starts with `/` (`--name /sirloinbh/...`); otherwise Git Bash turns it into a Windows path (#192). PowerShell, Linux and WSL need nothing.

- **Browser**: `https://<app>.daysofme.com` from any network (#132); `http://<static_ip>` opens only from the allowed IPs.
- **SSH**: `ssh -i ~/.ssh/workout-memo-lightsail ubuntu@<static_ip>`
- **SSH tunnel** (encrypted transport): run `ssh -i ~/.ssh/workout-memo-lightsail -L 8101:127.0.0.1:8101 ubuntu@<static_ip>`, then open `http://localhost:8101`. Use it when the shared proxy (`https://workout-memo.daysofme.com`) is down.
- **Do not use the Lightsail console's "Connect using SSH" (browser SSH).** The one exception is section 5, when the only SSH key is lost, and it ends with switching browser SSH off again. It adds the `lightsail-connect` and `lightsail-connect-ipv6` ranges to port 22, which opens SSH beyond `allowed_cidrs`, and the next `terraform plan` then wants to replace the firewall. If they appear, remove them without Terraform: re-send the current rules with `aws lightsail put-instance-public-ports` and leave out `cidrListAliases`, then confirm `terraform plan` reports "No changes" (#43).

## 7. Change the allowed IPs

Add or remove entries in `allowed_cidrs` in `terraform.tfvars`, then run plan and apply. Only the firewall rules change, and the instance stays as it is. Opening to everyone (`/0`) is rejected by variable validation. The list covers 22 and 80; 443 is open to everyone in `main.tf` (#132), so changing the list does not affect app access.

### 7-1. CAA record (#103)

`aws_route53_record.caa` (`dns.tf`) puts a CAA record at the zone apex: `0 issue "letsencrypt.org"`. Only this authority, which the server's certbot uses, may issue certificates for the domain and its subdomains. With no `issuewild` entry, the `issue` entry also covers the wildcard certificate.

- **Plan**: adds only this record (`1 to add`). No `-/+`.
- **Check after apply**: `nslookup -type=CAA <root_domain>` shows this one entry. Then confirm the next certbot renewal (`cert.sh` dry run, project-standards `docs/server-proxy.md`) still works.
- **Another authority later**: add one more `0 issue "<ca-domain>"` string to `records` in `dns.tf` and apply, before requesting a certificate from it. If a renewal fails with a CAA error, this record is the first thing to check.

## 8. Alarms (optional)

The Terraform AWS provider has no resource for Lightsail metric alarms. Create them with the CLI if you need them. Each alarm costs about $0.10 a month, and an email contact works only after you approve the AWS confirmation email.

```powershell
aws lightsail create-contact-method --profile workout-personal --protocol Email --contact-endpoint <email>
aws lightsail put-alarm --profile workout-personal --alarm-name workout-memo-status --monitored-resource-name sirloinbh-apps --metric-name StatusCheckFailed --comparison-operator GreaterThanOrEqualToThreshold --threshold 1 --evaluation-periods 2 --notification-enabled --contact-protocols Email
```

### 8-1. Uptime alerts (#105)

The server judges its own signals and sends two numbers to CloudWatch (project-standards `docs/server-proxy.md`, "AWS alert path"; `signals.sh evaluate` runs at the end of every 5-minute `public-check.sh` run). `uptime.tf` creates the receiving side, all in `var.region`:

| Resource | What it does |
|---|---|
| SNS topic `sirloinbh-uptime-alerts` | Receives the alarms and the server's own messages. The server's message names the failing signals (an alarm mail carries only the alarm name) |
| Email subscription | One per address in `uptime_alert_emails`, or in `budget_emails` when that is empty. Each recipient must confirm the AWS email; until then the subscription stays pending and no mail arrives |
| Alarm `sirloinbh-uptime-heartbeat` | `HeartbeatOk` (always 1 per run), sum over 5 minutes, below 1 for 3 periods in a row. Missing data counts as breaching, so a dead server, a stopped timer, a broken network, or a revoked key raises it after about 15 minutes. It sends a mail when it fires and when it recovers |
| Alarm `sirloinbh-uptime-failing-signals` | `FailingSignals` (how many signals fail or are stale) above 0 for one 5-minute period. Missing data keeps the current state, so a dead server does not send a false OK mail |
| IAM user `sirloinbh-apps-uptime-alerts` | `cloudwatch:PutMetricData` with the condition `cloudwatch:namespace` = `ProjectStandards/Uptime` and `sns:Publish` on this topic, nothing else. It is separate from the upload-only backup key; key rotation follows #104 |
| Policy `terraform-uptime-alerts` | What the Terraform user needs for the topic, subscriptions and alarms (section 1-2, step 4) |

- **Cost**: inside the free tier. 2 custom metrics (the free tier has 10), 2 alarms (10 free), about 17,000 API requests a month (1 million free), and email through SNS (1,000 free a month). The metrics and alarms cost nothing; check the first bill.
- **Names**: the namespace, the topic name, and the alarm names are written in `uptime.tf`, `iam-policies/terraform-uptime-alerts.json`, and `scripts/bootstrap-iam.sh` (`UPTIME_NAMESPACE`, `UPTIME_TOPIC`). Change all places together; the server's `AWS_ALERT_NAMESPACE` must equal the namespace.
- **Order**: merge the PR, run the bootstrap again (section 1-2, step 3: the server user boundary gets `cloudwatch:PutMetricData` and `sns:Publish`, and `terraform-boundary` gets the alert services of #98), then plan and apply. Before the bootstrap, the apply fails with AccessDenied.
- **The plan** adds exactly: the policy `terraform-uptime-alerts` and its attachment, the topic, one subscription per recipient, the user and its inline policy, and two alarms, with no `-/+` and no change to existing resources. The existing five policies stay imports.
- **After apply** [user]: confirm the SNS email, create the access key of `sirloinbh-apps-uptime-alerts` (section 10, steps 1-2), put the five `AWS_ALERT_*` keys in `/opt/project-standards/.env`, and set `NOTIFY_SINK=both`. To test it, stop `public-check.timer` for 15 minutes (the heartbeat alarm mails) and start it again (the OK mail).
- **Silence an alarm**: in the console, CloudWatch → Alarms → the alarm → Actions → Disable alarm actions (mail stops, state keeps updating), and enable it again afterwards. To silence everything for a long time, set `NOTIFY_SINK=healthchecks` on the server. Do not delete the subscription for a short silence: the recipient would have to confirm again.

## 9. Teardown

Running `terraform destroy` deletes the instance, static IP, firewall, and budget, and the DB and dumps inside the server go with them. Bring the backups you need to your PC first (the app repo doc). The automatic snapshots are deleted together with the instance. If you may ever need the server again, copy one to a manual snapshot first and check that it is `available` (section 13-1). Manual snapshots stay after the teardown and keep costing money until you delete them.

Every S3 bucket comes from `modules/private_bucket`, which has `prevent_destroy` (#63, #80), so `terraform destroy` stops with an error while the buckets are in the configuration. The instance, the static IP (`main.tf`) and the DNSSEC KMS key (`dnssec.tf`) have the same guard (#193). For a full teardown, first remove those `prevent_destroy` lines from `modules/private_bucket/main.tf`, `main.tf` and `dnssec.tf` in a local, uncommitted copy (for the KMS key, first follow "Undo" in section 25), and empty the buckets you no longer need. Also move the state back to a local file first (remove the `backend` block in the same copy, then `terraform init -migrate-state`), or the destroy deletes the bucket that holds the state it is writing to.

## 10. Creating the server keys (#7, #8)

You cannot attach an IAM role to the server, so the server needs access keys to use AWS. Terraform does not create the keys (so that no secret key stays in the state). Since #138 the script `scripts/server-key.sh` creates each key after apply and writes it into the server's `.env` over SSH, without printing the secret. The console steps stay as a fallback (step 1).

The script runs on your PC in Git Bash, WSL or Linux bash, with the `workout-personal` profile (the Terraform user), reads the server address from the SSM parameter of section 6, and connects as `ubuntu` with `~/.ssh/workout-memo-lightsail` (override with `--ssh-host`, `--ssh-user`, `--ssh-key` or `SERVER_KEY_SSH_*`). It knows the variable names of the table below for each user; for another name pass `--vars <ID_VAR>,<SECRET_VAR>`. **One-time requirement**: the Terraform user may call `iam:CreateAccessKey`, `iam:UpdateAccessKey` and `iam:DeleteAccessKey` on `sirloinbh-apps-*` only after the bootstrap (section 1-2, step 3) is run again once after #138 is merged; before that the script stops with AccessDenied.

**Trade-off (#138)**: the `workout-personal` key on your PC can now make keys for the server users, so a stolen PC key could mint a working key for any of them (each stays inside `terraform-server-user-boundary`, section 10-1, and the user cannot touch other users or itself). Before #138 it could only list them. The cost is accepted because it removes hand copying of secrets; keep the PC key protected like the server keys.

All apps on the server share these users, so they are named `sirloinbh-apps-*`, not after a specific app (project-standards ADR-0010). On 2026-10-29 they were first created as `workout-memo-*` and renamed the same day (`iam:UpdateUser`, plan `2 to add, 2 to change, 2 to destroy`: the users are renamed in place and the inline policies are attached again). While renaming, the `Resource` of `ServerUsers` in 1-2 must contain both the old and the new names.

| IAM user (`terraform output`) | What it can do | Keys in the server's shared file `/opt/project-standards/.env` |
|---|---|---|
| `sirloinbh-apps-backup-uploader` | Only upload files to the backup bucket (no read, list, or delete) | `BACKUP_S3_BUCKET` (= the `backup_bucket` output value), `BACKUP_AWS_ACCESS_KEY_ID`, `BACKUP_AWS_SECRET_ACCESS_KEY` |
| `sirloinbh-apps-certbot` | Only write the `_acme-challenge.<root_domain>` TXT record in the domain's hosted zone (#33, project-standards ADR-0012). It cannot change any other record | `CERTBOT_AWS_ACCESS_KEY_ID`, `CERTBOT_AWS_SECRET_ACCESS_KEY` (read by `cert.sh` of the server reverse proxy, project-standards `docs/server-proxy.md`) |
| `sirloinbh-apps-study-log-files` (#53) | Only get, put and delete objects in the study-log files bucket, and list its keys so a missing file reads as not found. It cannot change the bucket or remove earlier versions | Not in the shared file: only study-log uses it. Put `FILE_BUCKET` (= the `study_log_files_bucket` output value), `AWS_REGION=ap-northeast-2`, `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY` in study-log's server `.env` (`/opt/study-log/.env`), which its compose file passes to the API |
| `sirloinbh-apps-money-ledger-photos` (money-ledger#300) | Only get, put and delete objects in the money-ledger photo bucket, and list its keys so a missing photo reads as not found. It cannot change the bucket or remove earlier versions | Not in the shared file: only money-ledger uses it. Put the `money_ledger_photos_bucket` output value (the bucket name the app reads from its config), `AWS_REGION=ap-northeast-2`, `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY` in money-ledger's server `.env`. The backup (money-ledger#298) reads the photos with the same key |
| `sirloinbh-apps-cert-manager-files` (#136, cert-manager#238) | Only get, put and delete objects in the cert-manager files bucket, and list its keys so a missing file reads as not found. It cannot change the bucket or remove earlier versions | Not in the shared file: only cert-manager uses it. Put `FILE_BUCKET` (= the `cert_manager_files_bucket` output value), `AWS_REGION=ap-northeast-2`, `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY` in cert-manager's server `.env` (`/opt/cert-manager/.env`), which its compose file passes to the API. Without them the app answers file calls with 503 and everything else works. The DB backup does not copy the files; versioning (30 days) is their only recovery |
| `sirloinbh-apps-life-journal-photos` (#145, life-journal#29) | Only get, put and delete objects under `photos/` in the life-journal photos bucket, and list the bucket so a missing photo reads as not found. It cannot change the bucket or remove earlier versions | Not in the shared file: only life-journal uses it. Put `PHOTO_BUCKET` (= the `life_journal_photos_bucket` output value), `AWS_REGION=ap-northeast-2`, `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY` in life-journal's server `.env`. Without `PHOTO_BUCKET` the app answers photo calls with 503 and everything else works. The DB backup does not copy the photos; versioning (30 days) is their only recovery |
| `sirloinbh-apps-study-log-mail` (#120) | Only `ses:SendEmail`, from the one verified address `study_log_mail_address` (`ses:FromAddress` is pinned to it). It cannot send raw email, change identities or send from another address | Not in the shared file: only study-log uses it. Put `SES_AWS_ACCESS_KEY_ID` and `SES_AWS_SECRET_ACCESS_KEY` (this user's key), `SES_REGION` (= the `study_log_mail_region` output value), `REMINDER_EMAIL_FROM` (= the `study_log_mail_identity` output value) and `REMINDER_EMAIL_TO` (the same address, see below) in `/opt/study-log/.env`. `AWS_ACCESS_KEY_ID` there stays the files user's key |
| `sirloinbh-apps-uptime-alerts` (#105) | Only put CloudWatch metrics in the `ProjectStandards/Uptime` namespace and publish to the `sirloinbh-uptime-alerts` topic. It cannot read metrics, change alarms or subscribe | `AWS_ALERT_ACCESS_KEY_ID`, `AWS_ALERT_SECRET_ACCESS_KEY`, plus `AWS_ALERT_TOPIC_ARN` (= the `uptime_alert_topic_arn` output), `AWS_ALERT_REGION` and `AWS_ALERT_NAMESPACE` (read by `signals.sh` of the server proxy, project-standards `docs/server-proxy.md`, "AWS alert path") |
| `sirloinbh-apps-secrets-reader` | Only read (`ssm:GetParameter`) SSM parameters under `/sirloinbh/shared/` and `/sirloinbh/<app>/` for the apps in `local.registry.secretApps` (the generated `apps.json`, read in `registry.tf`; project-standards ADR-0014) | `SECRETS_AWS_ACCESS_KEY_ID`, `SECRETS_AWS_SECRET_ACCESS_KEY` (read by every app whose `.env.example` tags a key with `@ssm=`, and by apps that use the Claude API) |

1. Make the key and write it into the server file with the script (it backs up the file as `<file>.bak.<time>` first, keeps mode 600, and deletes the new key again if the write provably failed; see section 10-2 for a dropped connection). Example for cert-manager (the user suffix is the part after `sirloinbh-apps-`; `FILE_BUCKET` and `AWS_REGION` are set separately, see the table):
   ```bash
   bash scripts/server-key.sh create cert-manager-files /opt/cert-manager/.env --profile workout-personal
   ```
   Without the script: console → IAM → Users → the user above → Security credentials → Create access key → use case "Application running outside AWS", description "lightsail-server", and type the values only on the server.
2. The shared file `/opt/project-standards/.env` holds the keys of the shared users, not each app. The script writes into an existing directory and creates the file if it is missing (mode 600); do not leave values in chat or docs. For a first setup of the shared file:
   ```bash
   sudo install -d -o ubuntu -g ubuntu -m 700 /opt/project-standards
   install -m 600 /dev/null /opt/project-standards/.env
   ```
   For an app's deploy script to read this file, the sync PR from project-standards#266 must be merged into that app.
3. Backup: run `sudo bash /opt/<app>/deploy/install-backup.sh`, then `bash /opt/<app>/deploy/backup.sh dump`, and check that "uploaded ... to s3://..." appears.
4. App keys: create the SSM parameter from your PC with `node tools/app-secrets.mjs set <parameter>` (project-standards; without a parameter it stores the Claude key at `/sirloinbh/shared/anthropic-api-key`), then check on the server that `bash /opt/<app>/deploy/ssm-get.sh <parameter> > /dev/null && echo ok` prints `ok` (the value is not printed).
5. After the script wrote a key, recreate the app container that reads that `.env` with the app's own deploy script, then run the check of the matching step. To change a key, follow section 10-2. If a server key leaks, delete this user's keys (`bash scripts/server-key.sh deactivate` then `delete`, or the console) and replace every app key in SSM too.

### 10-0. Email for study-log (#120)

study-log sends one review reminder a day through AWS SES (sirloinbh/study-log#365). Terraform (`mail.tf`) creates the SES email identity for `study_log_mail_address` (set in the git-ignored `terraform.tfvars`) and the user `sirloinbh-apps-study-log-mail`.

1. **Bootstrap first**: merge the PR, then run the bootstrap again (section 1-2, step 3) so both boundaries allow SES, then plan and apply. Before that the apply fails with AccessDenied. The Terraform user's SES permission is the `MailIdentities` statement in `terraform-uptime-alerts` (#123), so no extra managed policy is attached.
2. **Verify the identity**: after apply, SES mails a verification link to the address. Open it once; the identity stays `Pending` until then (`aws sesv2 get-email-identity --email-identity <address> --region ap-northeast-2 --query VerifiedForSendingStatus`, with the personal profile, prints `true` when done).
3. **Sandbox**: a new SES account can send only to verified addresses and at most 200 a day. The reminder goes to the same verified address it is sent from, so the sandbox is enough. Asking AWS for production access is not needed for one mail a day.
4. **Key and server**: make the access key as in step 1 above, put the five values from the table in `/opt/study-log/.env` and recreate the API container with study-log's deploy. Type the values only on the server.
5. **Check**: the study-log API logs `reminder_sent` the first morning after 08:00 Asia/Seoul with a review due, and the mail arrives (check the spam folder once).
6. **Stop**: empty `REMINDER_EMAIL_TO` or `REMINDER_EMAIL_FROM` in study-log's `.env` and recreate the container; the job stays off.

### 10-1. Server user boundary (#88)

All server users carry the permissions boundary `terraform-server-user-boundary` (`permissions_boundary` on each `aws_iam_user`), which the bootstrap makes (section 1-2, step 3). The server keys are long-lived, so whatever inline policy Terraform writes, a key can do no more than the table above. The Terraform user cannot create a `sirloinbh-apps-*` user or write its inline policy without that boundary, and cannot remove it.

- **Order**: merge the PR, run the bootstrap again (section 1-2, step 3) so `terraform-server-user-boundary` exists and `terraform-boundary` and `terraform-iam-self` have the new rules, then plan and apply. Before the bootstrap, the apply fails with AccessDenied.
- **The plan** shows, for this change, four in-place updates and nothing else: `aws_iam_user.backup_uploader`, `.certbot`, `.secrets_reader`, and `.study_log_files` (adds `permissions_boundary`), `0 to add, 4 to change, 0 to destroy`. The access keys and inline policies stay as they are. If an update still fails with AccessDenied because IAM has not spread the new policy versions yet, wait a minute and apply again.
- **After apply**, check that the server jobs still work: steps 3 and 4 above, a study-log file upload, and a certificate renewal dry run with the reverse proxy's `cert.sh` (project-standards `docs/server-proxy.md`).
- **Email (#120)**: `terraform-server-user-boundary` allows `ses:SendEmail` on identities in `ap-northeast-2` (the script cannot know the address), and the inline policy in `mail.tf` narrows it to the one identity and its `From` address. `terraform-boundary` lets the Terraform user manage SES identities (not send).
- **A new permission for a server user** needs it in both places: the inline policy in the `.tf` file and `terraform-server-user-boundary` in `scripts/bootstrap-iam.sh` (then the bootstrap again). The boundary pins the region `ap-northeast-2` and the domain `daysofme.com`; change `REGION` and `ROOT_DOMAIN` in the script if `var.region` or `var.root_domain` changes.

### 10-2. Rotate the server keys (#104)

The keys are long-lived and Terraform does not track them, so their age is checked by hand.

- **Interval**: replace every key at least every 90 days, and at once when one may have leaked. Check the ages every 90 days (put it in your calendar).
- **Age**: this lists each key's status and creation time for every server user (the fixed ones, `money-ledger-photos`, and the per-app readers `secrets-<name>` of section 22, whose names come from `secretApps` in `apps.json`), with the personal profile. The Terraform user may call `iam:ListAccessKeys` on `sirloinbh-apps-*` (and, since #138, create, update and delete their keys):
  ```bash
  # The per-app readers are listed from apps.json, so a new app is covered without editing this loop (#176).
  secrets=$(sed -n '/"secretApps"/,/]/p' apps.json | grep -o '"[a-z-]*"' | tr -d '"' | grep -vx secretApps | sed 's/^/secrets-/')
  for u in backup-uploader certbot study-log-files study-log-mail uptime-alerts secrets-reader cert-manager-files life-journal-photos money-ledger-photos security-events-uploader security-events-reader $secrets; do
    echo "== sirloinbh-apps-$u"
    aws iam list-access-keys --user-name "sirloinbh-apps-$u" --profile workout-personal \
      --query 'AccessKeyMetadata[].{Key:AccessKeyId,Status:Status,Created:CreateDate}' --output table
  done
  ```
  Run it from this repo's root. When a user is added in a `.tf` file, add it to the fixed names too (keep this list equal to `aws_iam_user` names starting with `sirloinbh-apps-`). A key past 90 days (compare `Created` with today) must be rotated. To see when a key was last used, run `aws iam get-access-key-last-used --access-key-id <key ID>`. That action is not in the Terraform user's boundary (it is read only; allowing it means a change to `scripts/bootstrap-iam.sh`), so run it with an admin identity or read "Last used" in the console (IAM → Users → the user → Security credentials). A key that was never used or not used for a long time can be deleted without a replacement, after you check which app reads it.
- **Steps** (one user at a time; a user holds at most two keys, and the script refuses a user that already has two):
  1. Make the second key and write it into the server file: `bash scripts/server-key.sh rotate <user suffix> <server .env path> --profile workout-personal`, for example `rotate certbot /opt/project-standards/.env` or `rotate study-log-files /opt/study-log/.env`. The old key stays Active so the running app keeps working. (`--deactivate-old` deactivates it in the same run; use it only when you recreate the app right away.)
  2. Recreate the app container that reads that file with the app's own deploy script, so it starts with the new key.
  3. Check the apps with the commands of the table's matching step: backup (step 3), SSM read (step 4), a study-log file upload, a certificate renewal dry run with `cert.sh`, or an uptime alert test.
  4. Deactivate the old key: `bash scripts/server-key.sh deactivate <user suffix> <old access key ID> --profile workout-personal` (the script printed the exact line). Wait a day for failures.
  5. Delete the old key: `bash scripts/server-key.sh delete <user suffix> <old access key ID> --profile workout-personal` (it refuses a key that is still Active). If something fails after step 4, make the old key active again (console, or `aws iam update-access-key --status Active`), fix the cause, and repeat.
  6. Remove the `.env.bak.*` backups on the server (they hold the old secret).
- **The script checks the file first** (#191), before it makes a key, because several users share the names `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY`. `rotate` goes on only if the file holds this user's current key ID, and `create` only if the variable is missing or empty. Otherwise it stops with `no key was made`: check the path. `--overwrite` skips the check; use it only when you know that the ID in the file is dead (section 13).
- **If the connection drops while the script writes** (#190): the server file may already hold the new key, so the script reconnects and looks for the new key ID in it. If the ID is there, the run counts as done. If it is provably not there, the script deletes the new key and says "nothing changed". If it cannot look, it keeps the key, says `UNKNOWN`, and prints the check, restore and delete commands: run the check first, and delete the new key only when the check ran and did not find the ID. A server that cannot be reached at the start stops the script before a key is made.

## 11. Resize the server (from a snapshot)

Lightsail cannot change a running instance's plan. Changing `bundle_id` alone asks Terraform for a new instance that has only the `user-data.sh` host baseline (no apps) and none of the DB, so `prevent_destroy` stops that plan with an error (#193). Resize by building a new instance from a snapshot, then point Terraform at it. Done on 2026-11-15 from 1 GB (`micro_3_0`) to 2 GB (`small_3_0`) (#38, project-standards#564).

1. Note the time. The state bucket keeps the state from before the resize, and 3-3 brings it back if a step below goes wrong.
2. Snapshot: `aws lightsail create-instance-snapshot --instance-name <old> --instance-snapshot-name <old>-resize-<date>`, and wait until `get-instance-snapshot` says `available` (about 3 minutes for 1 GB). The app keeps running.
3. New instance with a **new name** (two instances cannot share one): `aws lightsail create-instances-from-snapshot --instance-names <new> --availability-zone ap-northeast-2a --instance-snapshot-name <snapshot> --bundle-id <bundle> --key-pair-name workout-memo-deploy --ip-address-type ipv4 --add-ons 'addOnType=AutoSnapshot,autoSnapshotAddOnRequest={snapshotTimeOfDay=18:00}' --tags key=Project,value=workout-memo`.
4. As soon as it exists, close the default firewall (it opens 22 and 80 to everyone): `aws lightsail put-instance-public-ports --instance-name <new> --port-infos file://ports.json`, with 22 and 80 limited to `allowed_cidrs` (build the file from `terraform output -json allowed_cidrs`) and 443 open to `0.0.0.0/0` (#132).
5. Move the static IP: `aws lightsail attach-static-ip --static-ip-name workout-memo-ip --instance-name <new>`. It detaches from the old instance in the same call. The containers start on their own (`restart: unless-stopped`); the proxy answers 502 for about 10 seconds until they are up.
6. Check `https://<app>.<root_domain>/api/health`, then stop the old instance (`aws lightsail stop-instance`) so its timers do not deploy, back up, or ping health checks twice.
7. Terraform: set `instance_name = "<new>"` and `bundle_id = "<bundle>"` in `terraform.tfvars`, then
   ```bash
   terraform state rm aws_lightsail_instance.app aws_lightsail_static_ip_attachment.app aws_lightsail_instance_public_ports.app
   terraform import aws_lightsail_instance.app <new>
   terraform import aws_lightsail_static_ip_attachment.app workout-memo-ip
   terraform plan    # must be 1 to add (the firewall rule, same values), 0 to change, 0 to destroy
   terraform apply
   ```
   `prevent_destroy` does not block these steps: `state rm` only forgets the old instance, and nothing is destroyed. Afterwards, change the defaults of the two variables in `variables.tf` and the values in `terraform.tfvars.example` and 1-4 in a PR.
   `aws_lightsail_instance_public_ports` cannot be imported, so apply adds it again with the same rules.
8. After about a week without problems, delete the stopped old instance. **First keep a restore point (section 13-1)**: deleting the instance also deletes all its automatic snapshots. Only when a manual snapshot of the old instance is `available`, run `aws lightsail delete-instance --instance-name <old>`. Delete the manual snapshots (`delete-instance-snapshot`) only after the new instance has automatic snapshots of its own that you trust, for example a full week of them; until then they are the only way back to the old server.

## 12. Study notes wiki (develop-skill#103)

The wiki runs on the app server behind the shared sign-in; `wiki.tf` holds only its DNS record. How it is built, deployed and rolled back is in develop-skill `docs/wiki-site.md`.

Until #184 (applied on 2026-12-30) the wiki was a CloudFront site with one shared password. #187 removes the rights that only that site used: the Terraform user's policy `terraform-wiki-site`, the CloudFront, ACM, OIDC provider and role statements of `terraform-boundary`, and the policy `terraform-role-boundary`. After the merge, in this order:

1. **[User] Bootstrap** (section 1-2, step 3). It narrows `terraform-boundary` and `terraform-iam-self` and deletes `terraform-role-boundary`. If it says that this policy is still used, it deletes nothing; send that line.
2. **[User] Plan only the Terraform user's policies**, because `main` also holds other changes that are not applied yet:
   ```powershell
   terraform plan "-target=aws_iam_policy.terraform" "-target=aws_iam_user_policy_attachment.terraform" "-out=wiki-rights.tfplan"
   ```
   It must say `0 to add, 1 to change, 2 to destroy`. The two deletions are `aws_iam_policy.terraform["terraform-wiki-site"]` and `aws_iam_user_policy_attachment.terraform["terraform-wiki-site"]`; the change is the pending update of `terraform-route53-dns` (#210), or `0 to change` if that is applied already. Then run `terraform apply wiki-rights.tfplan` and delete the file.

The Terraform user keeps every right it needs in between. The right to detach and delete a `terraform-*` policy comes from `terraform-iam-self`, not from the deleted policy, and no remaining resource uses CloudFront, ACM, an OIDC provider or a role.

## 13. Recover the server from a snapshot (#64)

The Lightsail snapshot is the only recovery path for the whole server (user decision 2026-11-21). The server holds every app, shared-auth, shared-ai, the nginx proxy, the certbot certificates, the shared `.env`, and the timers, and no repo can rebuild them all; `user-data.sh` gives a new instance only the host baseline. Use this when the instance is broken or lost. To change the plan size instead, use section 11.

1. Back up the state as in section 3.
2. Pick the snapshot. The automatic ones are daily at 03:00 Seoul, and AWS keeps the latest 7:
   ```powershell
   aws lightsail get-auto-snapshots --profile workout-personal --resource-name <old> --query "autoSnapshots[].{date:date,status:status}" --output table
   ```
   These exist only while `<old>` exists: deleting an instance deletes its automatic snapshots, so do not delete `<old>` before step 7. A manual snapshot (`get-instance-snapshots`) also works, and it stays when the instance is gone. Take one before any risky server change: `aws lightsail create-instance-snapshot --instance-name <old> --instance-snapshot-name <old>-<date>`.
3. Build a new instance with a **new name** from it. From an automatic snapshot:
   ```powershell
   aws lightsail create-instances-from-snapshot --profile workout-personal --instance-names <new> --availability-zone ap-northeast-2a --source-instance-name <old> --restore-date <YYYY-MM-DD> --bundle-id <bundle> --key-pair-name workout-memo-deploy --ip-address-type ipv4 --add-ons 'addOnType=AutoSnapshot,autoSnapshotAddOnRequest={snapshotTimeOfDay=18:00}' --tags key=Project,value=workout-memo
   ```
   From a manual snapshot, use `--instance-snapshot-name <snapshot>` instead of `--source-instance-name` and `--restore-date`.
4. Do steps 4-7 of section 11: close the default firewall, move the static IP, check `https://<app>.<root_domain>/api/health` for every app in `apps.json`, stop the old instance if it still runs, and point Terraform at the new instance (`instance_name` in `terraform.tfvars`, `state rm`, `import`, a plan with 1 to add, 0 to change, 0 to destroy).
5. **Check the restored access keys.** `/api/health` does not use them. A key that was rotated after the snapshot (section 10-2) may be deactivated or deleted in IAM, and the restored `.env` files still hold it, so backups, SSM reads and certificate renewal would fail later.
   1. On the new instance, list the key IDs in the `.env` files (an ID is not secret; the pattern leaves the secret lines out):
      ```bash
      sudo sh -c "grep -HE '^[A-Z_]*ACCESS_KEY_ID=' /opt/*/.env"
      ```
   2. On your PC, list the keys in IAM with the loop in section 10-2 (it uses `aws iam list-access-keys`). Every ID from the server must be there and `Active`, under the user that the table in section 10 names for that variable.
   3. For each ID that is missing or `Inactive`, write a new key: `bash scripts/server-key.sh rotate <user suffix> <server .env path> --profile workout-personal` (`create` if the user has no key left). If the script says that the file holds another key ID, add `--overwrite`: here the ID in the restored file is known to be dead (#191). If the user already has two keys, the script stops: first delete the `Inactive` one (if both are `Active`, deactivate and delete the older one). Then recreate the app container with that app's deploy script. The user's other key was only on the old server, so deactivate it, and delete it a day later (section 10-2, steps 4 and 5).
   4. Run one backup (section 10, step 3), one SSM read (section 10, step 4) and a certificate renewal dry run with `cert.sh` (project-standards `docs/server-proxy.md`). All three must succeed.
6. Data written after the snapshot is not on the new instance. If an app needs it, restore that app's latest off-server dump from S3 `sirloinbh-db-backups-<account ID>` with the app repo's backup restore steps.
7. After about a week without problems, delete the old instance, as in section 11 step 8: keep a restore point first (13-1), because the old instance's automatic snapshots are deleted with it.

If no snapshot is left (for example, the instance was deleted, its automatic snapshots went with it, and there was no manual one), there is no scripted rebuild: build a server with `terraform apply`, then install each app with its own repo's deploy docs and restore the databases from the S3 dumps.

### 13-1. Keep a restore point before you delete an instance (#195)

Lightsail deletes the automatic snapshots of an instance together with the instance. Only manual snapshots stay ([AWS: automatic snapshots](https://docs.aws.amazon.com/lightsail/latest/userguide/amazon-lightsail-configuring-automatic-snapshots.html)). So before **every** instance deletion (sections 9, 11 and 13), copy an automatic snapshot to a manual one:

```powershell
$p = "--profile","workout-personal","--region","ap-northeast-2"
aws lightsail get-auto-snapshots @p --resource-name <old> --query "autoSnapshots[].{date:date,status:status}" --output table
aws lightsail copy-snapshot @p --source-region ap-northeast-2 --source-resource-name <old> --restore-date <YYYY-MM-DD> --target-snapshot-name <old>-keep-<YYYY-MM-DD>
aws lightsail get-instance-snapshot @p --instance-snapshot-name <old>-keep-<YYYY-MM-DD> --query "instanceSnapshot.{state:state,progress:progress}" --output table
```

- Pick a date on which the server was healthy, not simply the newest one. Copy more than one date if you are not sure.
- Repeat the last command until `state` is `available`. If the copy is missing, `pending` or `error`, do not delete the instance.
- If the instance has no automatic snapshot, make a manual one with `aws lightsail create-instance-snapshot` (section 11, step 2) and check it the same way.
- A manual snapshot costs $0.05 per GB a month until you delete it.

## 14. Audit trail (CloudTrail, #102)

The account only had the 90-day CloudTrail event history. If a server key leaks, older events are gone. The trail `sirloinbh-audit` (`cloudtrail.tf`) keeps management events (who created, changed or deleted what, and every other control-plane call) in the private S3 bucket `sirloinbh-cloudtrail-logs-<account ID>` (the `cloudtrail_log_bucket` output).

- **What it records**: management events for reads and writes, in all regions, plus global service events (IAM, STS, CloudFront). Log file validation is on, so a changed or deleted log file can be detected. Data events (S3 object reads, Lambda invokes) and Insights are not recorded because they are billed.
- **Cost**: the first trail that records management events in an account is free. Only S3 storage is paid, under $0.1 a month here. A second management-event trail would be billed, so do not add one. Logs expire after 365 days (`cloudtrail_retention_days`).
- **Bucket**: it comes from `modules/private_bucket` (no public access, SSE-S3, HTTPS only, no versioning). Its policy lets only the CloudTrail service write, only for this trail (`aws:SourceArn`), under `AWSLogs/<account ID>/`.
- **Before the plan**: confirm no trail exists, so this one is the free first trail: `aws cloudtrail describe-trails --profile workout-personal --region ap-northeast-2 --query "trailList[].{name:Name,multi:IsMultiRegionTrail}"`. If one exists, stop and decide before applying.
- **Order**: merge, run the bootstrap again if `terraform-boundary` has not been updated for #98 (section 1-2, step 3), then plan and apply. The plan should add only the bucket and its settings, the trail, and, in the `terraform-guardrails` policy, the trail rights, with no `-/+`.
- **Check after apply**: `aws cloudtrail get-trail-status --name sirloinbh-audit --profile workout-personal --region ap-northeast-2 --query IsLogging` prints `true`. The first log file appears in the bucket within about 15 minutes.
- **Read the logs**: console → CloudTrail → Event history covers the last 90 days. For older events, open the bucket (`AWSLogs/<account ID>/CloudTrail/<region>/<yyyy>/<mm>/<dd>/*.json.gz`) and download the files for the day, or list them with `aws s3 ls s3://<bucket>/AWSLogs/ --recursive`. Check integrity with `aws cloudtrail validate-logs --trail-arn <trail ARN> --start-time <UTC time>`.
- **Remove the trail**: delete `aws_cloudtrail.audit` first. The log bucket has `prevent_destroy`, as every bucket from the module does.


## 15. (removed)

The money-ledger Kakao skill webhook edge (#118) was removed (#141, applied 2026-11-30: the distribution and function were destroyed and the firewall resource was replaced without port 8443): Kakao moves to mock-trading, which gets its own route later (#140). The receipt photo bucket stays (section 10).

## 16. cert-manager course certificate files (#136)

cert-manager lets the owner attach a PNG, JPEG or PDF to a course certificate (cert-manager#238, user decision: S3 like money-ledger). `cert-manager.tf` adds the bucket `sirloinbh-cert-manager-files-<account ID>` (same rules as the study-log files: private, encrypted, HTTPS only, versioning, earlier versions expire after `app_file_recovery_days`) and the server user `sirloinbh-apps-cert-manager-files`.

- **Terraform user permission**: `terraform-state` (`iam-policies/terraform-state.json`) gains the bucket in `AppFileBuckets`. The bucket waits for the policy update (`depends_on`), so one apply does both; if the bucket still fails with AccessDenied because IAM has not spread the new version yet, wait a minute and apply again.
- **Order**: merge; run the bootstrap again in CloudShell (section 1-2, step 3) because the server user boundary gained the `CertManagerFiles` statements; plan and show the user; apply only with the user's OK. The plan adds the bucket and its 6 settings, one IAM user and its inline policy, and changes `aws_iam_policy.terraform["terraform-state"]` in place; it must show no replacement or deletion.
- **After apply (user steps)**: make the access key in the console (section 10, step 1), put the four values from the section 10 table in `/opt/cert-manager/.env`, and recreate the API container with cert-manager's deploy. Then upload, open and delete a certificate file in cert-manager.
- **Backup**: the DB dump does not include the files. Versioning keeps an overwritten or deleted file for 30 days, as for the study-log files; no extra copy (decision on #136).

## 17. news-digest on the server (project-standards#1356, infra#149)

news-digest (slot 14) is the 10th app. This section lists the steps in order. Steps 2, 3 and 5 to 8 were done on 2026-12-30, and the DNS record and the IAM user of step 1 exist; a `terraform plan` that confirms an empty step 1 is still open (infra#148). On a rebuild, each step marked **[server]** needs the user's go, and each **[User]** step is the user's own. Values are never written here, only key names.

1. **[User] Terraform (infra#148).** `apps.json` already lists news-digest. Run the plan, read what it adds (expected: the `news-digest.daysofme.com` DNS record; `secretApps` now contains `news-digest`) and apply only if it matches.
2. **[server] App folder.** Clone `sirloinbh/news-digest` to `/opt/news-digest` as the `ubuntu` user (public repository, no token needed to clone). The first deploy creates `.env` with `deploy/bootstrap-env.sh`: `POSTGRES_DB=news`, `POSTGRES_USER=news`, a generated `POSTGRES_PASSWORD`, `WEB_BIND=127.0.0.1`, `WEB_PORT=8114`.
3. **[User] Keys in `/opt/news-digest/.env`:** `NODE_AUTH_TOKEN` (read:packages PAT, to pull `ghcr.io/sirloinbh` images and install private packages). The shared file `/opt/project-standards/.env` already holds `BACKUP_*` and `SECRETS_AWS_*` for every app, so nothing new goes there. Optional ping URLs: `HEALTHCHECK_URL_HEALTH`, `HEALTHCHECK_URL_DEPLOY`, `HEALTHCHECK_URL_BACKUP`, `HEALTHCHECK_URL_RESTORE`, `HEALTHCHECK_URL_REPORT`.
4. **[User] SSM parameters** (SecureString, readable by the secrets-reader user): `/sirloinbh/shared/ai-tools-public-key` is already shared with the other apps (the `@ssm=` tag in `.env.example` for `AI_TOOLS_PUBLIC_KEY`). Source keys come later, under `/sirloinbh/news-digest/`, one per source that needs a key (names are fixed in news-digest `docs/sources.md` and the `.env.example` `@ssm=` tags when each adapter merges: Reddit, Saramin, Work24, DART, and the security-alert read credential). Until then the app runs without them.
5. **[server] Networks.** `deploy/remote-deploy.sh` creates the external `shared-ai` network if missing; the `shared-auth` network comes from the shared-auth compose project, which must be running (it is, for the other apps).
6. **[server] Timers.** `sudo bash /opt/news-digest/deploy/install-autodeploy.sh` and `sudo bash /opt/news-digest/deploy/install-backup.sh` (units `news-autodeploy`, `news-backup`, `news-restore-check`, `news-health`, `news-report`). The first auto-deploy runs two minutes after the install and deploys `origin/main` once its CI passed.
7. **[server] Proxy.** Until the server's `nginx/apps.conf` equals the generated one again (project-standards#1763), do not copy the generated file: it also adds hosts that do not run and a listener on 8443. Generate it on the PC and copy only the news-digest `server` block and its name on the port 80 redirect line into the server's file. Keep a copy of the old file, and write into the existing file (`tee`, not `mv`): the container mounts that one file, so a replaced file is not seen. Then run `sudo bash cert.sh reload` (it runs `nginx -t` first), check every other host, and add the host to the `hosts` list of `public-check.sh`. Port 443 is public, so check first that every `/api` route sits behind the shared sign-in (news-digest registers it before its routes).
8. **Check.** `https://news-digest.daysofme.com` without a session redirects to the sign-in; `/api/me` without a session returns 401; `/api/health` returns 200; `journalctl -u news-autodeploy.service --since -10min` shows the deploy of the main commit; `.deployed` in `/opt/news-digest` equals the main commit.
9. **Rollback.** `server-ssh "bash /opt/news-digest/deploy/remote-deploy.sh rollback"` from the PC returns to the previous deploy (news-digest `docs/deployment.md` section 3; it stops with `no previous deployment` after the very first deploy). Or remove the proxy block and reload nginx to take the host offline.

## 18. life-journal item photos (#145)

life-journal lets the owner attach photos to bucket-list items (life-journal#29, user decision 2026-11-29: S3). `life-journal.tf` adds the bucket `sirloinbh-life-journal-photos-<account ID>` (same rules as the cert-manager files: private, encrypted, HTTPS only, versioning, earlier versions expire after `app_file_recovery_days`) and the server user `sirloinbh-apps-life-journal-photos`, which may touch only objects under `photos/`. Nothing here has been applied.

- **Terraform user permission**: `terraform-state` (`iam-policies/terraform-state.json`) gains the bucket in `AppFileBuckets`. The bucket waits for the policy update (`depends_on`), so one apply does both; if the bucket still fails with AccessDenied because IAM has not spread the new version yet, wait a minute and apply again.
- **Order (user steps marked)**: merge; **[User]** run the bootstrap again in CloudShell (section 1-2, step 3), because the server user boundary gained the `LifeJournalPhotos` statements and the check lines; plan and show the user; **[User]** apply only with the user's OK. The plan adds the bucket and its 6 settings, one IAM user and its inline policy, and changes `aws_iam_policy.terraform["terraform-state"]` in place; it must show no replacement or deletion.
- **After apply (user steps)**: make the access key (`bash scripts/server-key.sh create life-journal-photos /opt/life-journal/.env --profile workout-personal`, section 10, step 1), put `PHOTO_BUCKET` (the `life_journal_photos_bucket` output) and `AWS_REGION=ap-northeast-2` next to it in that file, and recreate the API container with life-journal's deploy. Then add, open and delete a photo in life-journal.
- **Backup**: the DB dump does not include the photos. Versioning keeps an overwritten or deleted photo for 30 days, as for the other file buckets; no extra copy.

## 19. Security events bucket with object lock (#159)

`security-events.tf` adds the bucket `sirloinbh-security-events-<account ID>` for the daily export of `shared-security` (project-standards#1608, ADR-0033 section 3). It exists so the breach records survive a server compromise.

- **Bucket**: the same rules as the other buckets (private, encrypted, HTTPS only, versioning) plus an **object lock in governance mode**: every new object version cannot be deleted or overwritten for `security_events_lock_days` (400, about 13 months). The server's key never holds `s3:BypassGovernanceRetention`, so even a stolen key cannot erase records. Versions expire after `security_events_keep_days` (800). The lock can only be set when the bucket is made and cannot be turned off; to change the mode or the days of the default retention, edit `object_lock_days` (the days apply to new versions only).
- **Users** (both carry the server user boundary, which gained `SecurityEventsPutAndRead` and `SecurityEventsList` in `scripts/bootstrap-iam.sh`):
  - `sirloinbh-apps-security-events-uploader`: only `s3:PutObject` on `events/*` (no get, list, delete, retention or bypass action). Its key goes in `/opt/project-standards/.env`.
  - `sirloinbh-apps-security-events-reader`: get and list only. Its key goes on the owner's PC for the restore test and must never be put on the server.
- **Terraform user permission**: `terraform-state` gains the bucket in `AppFileBuckets`. The bucket waits for the policy update (`depends_on`), so one apply does both; if it still fails with AccessDenied because IAM has not spread the new version yet, wait a minute and apply again.
- **Order (user steps marked)**: merge; **[User]** run the bootstrap again in CloudShell (section 1-2, step 3) so the boundary has the new statements and the check lines pass; plan and show the user (expect 1 bucket with its 7 settings plus the lock configuration, 2 users and 2 inline policies, `0 to change`, `0 to destroy`); **[User]** apply only with the user's OK.
- **Keys (user steps)**: `bash scripts/server-key.sh create security-events-uploader /opt/project-standards/.env --profile workout-personal` writes `EVENTS_AWS_ACCESS_KEY_ID` and `EVENTS_AWS_SECRET_ACCESS_KEY`; add `EVENTS_S3_BUCKET` (the `security_events_bucket` output) and `EVENTS_S3_REGION=ap-northeast-2` next to them. Make the reader key in the console (IAM, the user, Security credentials) and keep it on the PC. Rotation follows section 10-2 (add both users to its loop).
- **Check**: after the first export, `aws s3 ls s3://<bucket>/events/ --profile <reader profile>` lists a day, `aws s3api head-object` shows `ObjectLockMode: GOVERNANCE` and a retain-until date, and a `DeleteObject` with the uploader key is denied.

## 20. Security event alerts (#26, sirloinbh/shared-security#26)

`security-alerts.tf` emails the owner within minutes when one of the account events below happens. CloudTrail (section 14) records the events; EventBridge rules match them and an SNS topic sends the mail. It adds no cost: EventBridge rules on management events and SNS email are free at this volume.

- **Two regions.** EventBridge reaches an SNS topic only in the same region, so `modules/event_alerts` is called twice, with the same topic name `sirloinbh-security`: in `us-east-1`, where AWS delivers the global events (console sign-in and IAM), and in `ap-northeast-2` (`var.region`), where the trail and its bucket live. Each recipient confirms **two** subscription emails after the first apply, one per region. Until it is confirmed, nothing arrives.
- **Recipients**: `security_alert_emails` in `terraform.tfvars`; empty means the same as `uptime_alert_emails` (and then `budget_emails`).
- **The rules** (the rule name is `sirloinbh-security-<key>`; the mail starts with the key):

  | Key | Fires when | Region of the rule | First steps |
  |---|---|---|---|
  | `root-signin` | The root user signs in to the console | us-east-1 | If it was not you: reset the root password, rotate the root MFA, then list the recent events (section 14) |
  | `signin-without-mfa` | A console sign-in succeeded without MFA | us-east-1 | Check who and from which IP; turn MFA on for that user or delete its console password |
  | `access-key-or-user` | `CreateAccessKey`, `CreateUser`, `CreateLoginProfile` or `UpdateLoginProfile` | us-east-1 | A key made by `scripts/server-key.sh` or a Terraform apply is expected; any other is a leak: deactivate the key at once (section 10-2) |
  | `iam-policy-change` | Attach, put, create or change of an IAM policy; a permissions boundary removed; a role trust policy changed | us-east-1 | An apply that changes `terraform-*` policies or the bootstrap run is expected; otherwise check what the policy now allows |
  | `trail-tamper` | `StopLogging`, `DeleteTrail`, `UpdateTrail` or `PutEventSelectors` | both | Start logging again (`aws cloudtrail start-logging --name sirloinbh-audit`), then find who did it in the event history, which keeps 90 days |
  | `trail-bucket-change` | The trail bucket's policy or lifecycle was changed or deleted | ap-northeast-2 | An apply that changes `cloudtrail.tf` is expected; otherwise check the bucket policy still lets only CloudTrail write |

- **Expected mail**: your own applies and key rotations trigger `access-key-or-user` and `iam-policy-change`. The mail names the user (`who`), the source IP and the time; match them with what you just ran. That is the price of watching the identity that can change IAM, and it makes a change you did not make stand out.
- **Console sign-in without MFA**: the rule matches `additionalEventData.MFAUsed = No` with a successful result. A failed sign-in does not mail, to avoid noise from bots.
- **Regional sign-in endpoint**: the root user and IAM users who sign in through the global address are logged in `us-east-1`. A console sign-in through a regional endpoint is logged in that region and is not matched; use the global address `https://<account ID>.signin.aws.amazon.com/console`.
- **Not covered**: CloudTrail delivers events in 1 to 5 minutes, rarely longer. Events the trail does not record (S3 object reads, data events) are not alerted; GuardDuty (section 23) covers unusual API use.
- **Terraform user permissions**: `terraform-guardrails` gains `SecurityAlertTopics` (SNS, any region, only the topic `sirloinbh-security`) and `SecurityAlertRules` (EventBridge, only `sirloinbh-security-*` rules). `terraform-boundary` gains `AlertRules` (`events:*` on `rule/sirloinbh-*`) in `scripts/bootstrap-iam.sh`.
- **Order (user steps marked)**: merge; **[User]** run the bootstrap again in CloudShell (section 1-2, step 3) so the boundary has `AlertRules` and the new check lines pass; plan and show the user (expect 2 topics, 2 topic policies, 2 email subscriptions per recipient, 7 rules and 7 targets (5 in `us-east-1`, 2 in `ap-northeast-2`), and the in-place update of `terraform-guardrails`; `0 to destroy`); **[User]** apply only with the user's OK, then confirm the two subscription emails.
- **Test (user step)**: in the console, create a throwaway IAM user with no permissions, create an access key for it, then delete the key and the user. An `access-key-or-user` mail arrives within a few minutes. Do not use a key that a server reads.

## 21. Server keys work only from the server's IP (#24, sirloinbh/shared-security#24)

`server-key-ip.tf` gives ten server users a second inline policy, `deny-outside-server-ip`: an explicit `Deny` on every action when `aws:SourceIp` is not the server's static IP (`aws_lightsail_static_ip.app`, `/32`). A leaked key in a server file is useless from any other address. An explicit deny wins over every allow, so no other policy changed and the server user boundary (section 10-1) did not need a new statement.

- **Covered users**: the per-app SSM readers of section 22 and backup-uploader, certbot, cert-manager-files, life-journal-photos, money-ledger-photos, secrets-reader, security-events-uploader, study-log-files, study-log-mail, uptime-alerts.
- **Not covered, on purpose**: `security-events-reader` (its key lives on the owner's PC for the restore test), the PC's personal profile (`workout-personal`) and the Terraform user. Do not put the reader's key on the server.
- **Calls made by a service**: the condition is `Deny` only when `aws:ViaAWSService` is false or missing, so a call that an AWS service makes with the key's permissions (for example SSM decrypting a SecureString) is not blocked.
- **Order (user steps marked)**: merge; plan and show the user (expect 10 new `aws_iam_user_policy.server_ip_only[...]`, `0 to change`, `0 to destroy`); **[User]** apply only with the user's OK. No bootstrap run is needed.
- **Check after apply (user steps)**:
  1. From the PC, with a server key in a temporary profile (delete it afterwards): for secrets-reader, `aws ssm get-parameter --name /sirloinbh/shared/server-static-ip --profile <temp profile>` must return `AccessDenied` with "explicit deny in an identity-based policy".
  2. On the server the same command (`deploy/ssm-get.sh` of an app, or `aws ssm get-parameter` with the key in the environment) must succeed. Then run one backup (step 3 of section 10), a certificate renewal dry run with `cert.sh`, a study-log file upload, an uptime alert test and the next security events export.
- **If the static IP changes** (a new `aws_lightsail_static_ip`, or the server is rebuilt with another address): every server key fails with `AccessDenied` until the policies are updated. Update the IP first when you can: the policy follows the Terraform resource, so apply right after the address changes. In an emergency, delete the inline policy `deny-outside-server-ip` from the user in the console (IAM → Users → Permissions) and apply again afterwards to restore it.
- **IPv6**: the server calls AWS over IPv4 (the default endpoints). A dual-stack endpoint (`*.api.aws`) would arrive from an IPv6 address and be denied; do not configure one.

## 22. One SSM reader key per app (#25, sirloinbh/shared-security#25)

`secrets-per-app.tf` makes one IAM user per app and shared service in `apps.json` `secretApps` (16 today): `sirloinbh-apps-secrets-<name>`, for example `sirloinbh-apps-secrets-health-log` or `sirloinbh-apps-secrets-shared-auth`. Each may call `ssm:GetParameter` on `/sirloinbh/<name>/*` and on the shared parameters it needs, nothing else. A leaked key now exposes one app's keys, not all of them (threat C1). The shared reader `sirloinbh-apps-secrets-reader` (`secrets.tf`) stays until every app uses its own key.

- **Design choice**: one user per app now, not one shared user split later. The users are free, the server user boundary already allows `ssm:GetParameter` on `/sirloinbh/*` (no bootstrap run is needed), and each user carries the same boundary and the IP condition of section 21.
- **Shared parameters**: Terraform does not know which `/sirloinbh/shared/<name>` parameters an app needs (they are tagged in each app's `.env.example`). Until you list them in `app_secret_shared_names` in `terraform.tfvars` (for example `{ "health-log" = ["anthropic-api-key"] }`), every user may read all of `/sirloinbh/shared/*`; that is the remaining exposure. An app that is listed can read only those names.
- **Order (user steps marked)**: merge; plan and show the user (expect 16 users, 16 inline policies and 16 `deny-outside-server-ip` policies, `0 to change`, `0 to destroy`); **[User]** apply only with the user's OK.
- **Keys (user steps)**: `bash scripts/server-key.sh create secrets-<name> /opt/<app>/.env --profile workout-personal` writes `SECRETS_AWS_ACCESS_KEY_ID` and `SECRETS_AWS_SECRET_ACCESS_KEY` into that app's own server `.env` (today the single shared key is in `/opt/project-standards/.env`). Rotation follows section 10-2 with the user suffix `secrets-<name>`.
- **Retire an app (user steps, #200)**: delete the app's key before the apply that removes its name from `secretApps`. Terraform did not make the key, so IAM refuses to delete a user that still has one.
  1. Stop the app on the server, so nothing reads with the key any more.
  2. Find the key ID, deactivate the key, and delete it a day later if nothing failed. Do this for every ID in the list (at most two):
     ```bash
     aws iam list-access-keys --user-name sirloinbh-apps-secrets-<name> --profile workout-personal --query 'AccessKeyMetadata[].[AccessKeyId,Status]' --output text
     bash scripts/server-key.sh deactivate secrets-<name> <access key ID> --profile workout-personal
     bash scripts/server-key.sh delete secrets-<name> <access key ID> --profile workout-personal
     ```
  3. Plan. It destroys the user `secrets_app["<name>"]`, its policies `read-own-app-keys` and `deny-outside-server-ip`, and the app's DNS record if the name also left `apps`. Apply only if nothing else is destroyed. An app with its own files or mail user in a `.tf` file needs the same key steps for that user in the pull request that removes it.
  - **If the apply already failed with `DeleteConflict`**: the user and its active key are still there, but the policy that limits the key to the server's IP may be gone. Do step 2 at once without the day of waiting, then plan and apply again.
  - **Not chosen: `force_destroy` on the user.** Terraform would then delete the keys itself, but the provider also looks for the user's MFA devices, SSH keys, signing certificates and sign-in profile. The Terraform user has no right to that, so the boundary would need more IAM actions.
- **App change (project-standards follow-up)**: `deploy/remote-deploy.sh` and `deploy/ssm-get.sh` must read the key of the app they deploy (from that app's `.env`) instead of the shared file. Until that ships, the per-app keys are created but unused and the shared reader keeps working.
- **After every app uses its key**: delete `secrets.tf` and the shared key in a small PR, and remove `secrets-reader` from the server-IP list in `server-key-ip.tf`.
- **Check (user step)**: with `secrets-health-log`'s key on the server, `aws ssm get-parameter --name /sirloinbh/life-journal/<name>` returns `AccessDenied`, its own path returns the value, and every app still starts with its secrets after the deploy.

## 23. GuardDuty and Access Analyzer (#27, sirloinbh/shared-security#27)

`guardduty.tf` and `access-analyzer.tf` turn on two detection services in `var.region`; findings are emailed through the regional alert topic of section 20 (rules `guardduty-finding` and `access-analyzer-finding`, in `security-alerts.tf`).

- **GuardDuty** reads CloudTrail management events, DNS logs and VPC flow logs that AWS collects itself, and flags a key used from an unusual place, unusual API calls and known bad addresses. Only findings of **severity 4 or more** (medium and high) are mailed; the console shows the rest. The paid add-ons (S3 data events, EKS audit logs, EBS malware protection, RDS login events, Lambda network logs, runtime monitoring) are written down as `DISABLED` in `aws_guardduty_detector_feature.off`; turn one on only when the trial shows a need.
- **Access Analyzer** (`sirloinbh-account`, external access, type `ACCOUNT`) flags a bucket, role, key or other resource that becomes reachable from outside the account. It is free. It watches `var.region`, where the buckets are. Archive an expected finding in the console with a reason (Access Analyzer → Findings → Archive).
- **Cost**: GuardDuty is free for 30 days, then about a few USD a month for this account. **[User]** after the first apply, note the trial end date (console → GuardDuty → Settings → Usage) and the real monthly cost in this section: trial ends: _unknown until applied_; cost: _unknown until applied_.
- **Terraform user permissions**: `terraform-guardrails` gains `GuardDuty` and `AccessAnalyzer`; `terraform-boundary` gains `guardduty:*` and `access-analyzer:*` in `Services`. The service-linked roles (`AWSServiceRoleForAmazonGuardDuty`, `AWSServiceRoleForAccessAnalyzer`) are made by the bootstrap (step 0b), because the Terraform user cannot create roles.
- **Order (user steps marked)**: merge; **[User]** run the bootstrap again in CloudShell (section 1-2, step 3); plan and show the user (expect 1 detector, 6 detector features, 1 analyzer, 2 rules and 2 targets in `var.region`; the in-place update of `terraform-guardrails`; `0 to destroy`); **[User]** apply only with the user's OK.
- **Test (user step)**: `aws guardduty create-sample-findings --detector-id <id> --finding-types Recon:EC2/PortProbeUnprotectedPort --profile workout-personal` (the Terraform user does not hold this action: run it with an administrator identity or in CloudShell) sends a GuardDuty mail within about 5 minutes. Sample findings are marked as samples in the console. Access Analyzer: the console shows no active findings, or each one is explained.

## 24. Object lock on the backup bucket (#28, sirloinbh/shared-security#28)

`backup.tf` turns on S3 Object Lock on `sirloinbh-db-backups-<account ID>`: every dump version cannot be deleted or overwritten for `offsite_backup_days` (30) after it is written, even with an admin or Terraform key. The upload key could only `PutObject` and versioning kept old files, but a leaked admin key could still delete every backup; now the last copy of the data survives that.

- **Compliance, not governance (decision, 2026-12-22)**: in governance mode anyone who holds `s3:BypassGovernanceRetention` (the Terraform user's boundary allows `s3:*` on `sirloinbh-*`; an administrator or root can always) can still delete early, which is the leaked admin key this card protects against. In compliance mode nobody can, not even root, until the retention ends. The cost: a version cannot be removed early, and the bucket cannot be emptied or deleted for up to 30 days (the dumps are tiny, so a mistaken upload costs almost nothing). To use governance instead, change `object_lock_mode` in `backup.tf` before the first apply; later the mode of existing versions cannot be loosened.
- **Existing bucket**: the lock is switched on through `aws_s3_bucket_object_lock_configuration` alone (versioning is already on). The module variable `object_lock_on_existing` keeps `object_lock_enabled` unset on `aws_s3_bucket`, because setting it would force a replacement of the bucket and its backups (`prevent_destroy` would stop it with an error). **If the plan shows `-/+` for `module.backups.aws_s3_bucket.this`, do not apply** and report it.
- **Lifecycle agrees with the lock**: the current version expires after `offsite_backup_days` (a delete marker, which the lock does not block) and an earlier version expires `offsite_backup_days` after it became noncurrent, so expiry always comes after the lock of the same days has ended. A locked version is never removed by the rule early. Raise both numbers together if you want a longer lock.
- **Order (user steps marked)**: merge; plan and show the user (expect `1 to add`: `module.backups.aws_s3_bucket_object_lock_configuration.this[0]`, `0 to change`, `0 to destroy`); **[User]** apply only with the user's OK. No bootstrap run is needed. Dumps written before the apply are not locked; only new versions get the default retention.
- **Check (user step)**: `aws s3api get-object-lock-configuration --bucket <bucket> --profile workout-personal` shows `ObjectLockEnabled: Enabled` and a default retention `Mode: COMPLIANCE, Days: 30`; after the next nightly dump, `aws s3api head-object --bucket <bucket> --key <dump key>` shows `ObjectLockMode: COMPLIANCE` and a retain-until date, and `aws s3api delete-object --bucket <bucket> --key <dump key> --version-id <id>` fails with AccessDenied (the call with a version ID is the one that would delete it).

## 25. SPF, DMARC and DNSSEC for the root domain (#30, sirloinbh/shared-security#30)

`mail-auth.tf` and `dnssec.tf` stop mail that fakes `daysofme.com` and sign the zone, so DNS answers cannot be forged on the path.

- **SPF and DMARC** (`aws_route53_record.spf` and `.dmarc`): the apex TXT `v=spf1 -all` (no server may send as the domain) and `_dmarc` TXT `v=DMARC1; p=reject; adkim=s; aspf=s` (a message that fails both aligned checks is refused; the subdomains follow). There is no `rua` report address, to keep addresses out of the code.
- **Who sends today**: study-log sends its reminder through SES from the one verified *address* `study_log_mail_address`. An address identity does not align with the domain's SPF or DKIM, so if that address were `@daysofme.com`, `p=reject` would drop its mail. The SPF record carries a `precondition`: **the plan fails if the address is on this domain**. Check it before the plan: it must be on another domain (a personal mailbox is). Nothing else sends mail.
- **Existing TXT records**: `allow_overwrite` is false, so if the apex already has a TXT record set (a site verification, say) the apply fails rather than replacing it. Check first: `aws route53 list-resource-record-sets --hosted-zone-id <zone ID> --query "ResourceRecordSets[?Type=='TXT']" --profile workout-personal`. If there is one, add its values to `records` in the same set (a name has one TXT set), keeping `v=spf1 -all` as the only SPF value.
- **When apps start sending mail from the domain**: make `daysofme.com` an SES domain identity (Easy DKIM, a custom MAIL FROM subdomain) so SPF and DKIM align, then change the SPF record to `v=spf1 include:amazonses.com -all` and keep `p=reject`. Add a `rua` address first and watch the reports for a week if the senders are unclear.
- **DNSSEC** (`dnssec.tf`): an asymmetric KMS key in `us-east-1` (ECC_NIST_P256, sign and verify, about 1 USD a month), a key signing key `sirloinbh_ksk`, and the hosted zone's `SIGNING` status. Only the Route 53 DNSSEC service may sign with the key (key policy, limited to this account's hosted zones); the Terraform user may create and describe it but `terraform-boundary` has no `kms:Sign`.
- **Order (user steps marked)**: merge; **[User]** run the bootstrap again in CloudShell (section 1-2, step 3; it carries the `DnssecKey` statement and the SES consolidation of the earlier PR); check the TXT records and the mail address (above); plan and show the user (expect 1 KMS key, 1 key signing key, 1 DNSSEC resource, 2 alarms, 2 TXT records, the in-place update of `terraform-route53-dns`; `0 to destroy`); **[User]** apply only with the user's OK. Signing starts at once, but nothing changes for resolvers until the DS record exists.
- **The DS record (user step, last)**: wait **at least 2 days** after signing starts. Resolvers must first drop the unsigned records they hold, so AWS says to wait for at least the longest cache time (TTL) in the zone. That is 2 days here: the NS record has 172,800 seconds, all other records less. AWS also recommends watching for problems for 2 weeks after signing starts. Before you go on, both alarms below exist and their test mail arrived. Then add the DS record at the registrar. The domain is registered in Route 53, so use the console (Route 53 → Registered domains → `daysofme.com` → DNSSEC keys → Add key: key type 257 (KSK), algorithm 13 (ECDSAP256SHA256), the public key from the output `dnssec_key_tag_and_algorithm`), or give the output `dnssec_ds_record` (key tag, algorithm 13, digest type 2, digest) to the registrar if it is elsewhere. Resolvers see it only when their NS record expires, up to 2 days later, so watch for that long at least; AWS recommends up to 2 weeks.
- **Alarms** (`aws_cloudwatch_metric_alarm.dnssec`, #210): AWS strongly recommends both. They live in `us-east-1`, the only region with these metrics, and mail the `us-east-1` topic of section 20, so its subscription must be confirmed. Route 53 sends one value every 4 hours, so a mail can come hours after the problem starts. A mail also comes when it ends, and once when an alarm gets its first value (`OK`).

  | Alarm | Fires when | First steps |
  |---|---|---|
  | `sirloinbh-dnssec-internal-failure` | `DNSSECInternalFailure` is 1: something in the zone is in the state `INTERNAL_FAILURE` | Open Route 53 → Hosted zones → the domain → DNSSEC signing and read the status message. If names stop resolving, start the undo below with its first step |
  | `sirloinbh-dnssec-key-needs-action` | `DNSSECKeySigningKeysNeedingAction` is 1 or more: Route 53 cannot use the KMS key | Check in KMS (`us-east-1`) that the key is enabled, is not scheduled for deletion, and still has the policy of `dnssec.tf`. Restore what differs |

  - **Cost**: $0. CloudWatch has 10 free alarms and this repo then uses 4 (2 here, 2 in section 8-1). Beyond the free ones it would be $0.10 per alarm a month.
  - **Test (user step, before the DS record)**: in CloudShell as an administrator, because the Terraform user may not do this: `aws cloudwatch set-alarm-state --region us-east-1 --alarm-name sirloinbh-dnssec-internal-failure --state-value ALARM --state-reason "test"`. A mail arrives within minutes. The alarm returns to OK with the next evaluation that has data.
- **Check**: `nslookup -type=TXT _dmarc.daysofme.com` shows the record, `nslookup -type=TXT daysofme.com` shows `v=spf1 -all`, and a DNSSEC checker (dnsviz.net or `dig +dnssec daysofme.com` with the `ad` flag from a validating resolver) shows a valid chain.
- **Undo, and what breaks**: a wrong DS record or a deleted KMS key makes every name under the domain fail to resolve on validating resolvers (the apps, the wiki, sign-in). Undo in this order:
  1. Remove the DS record at the registrar (Registered domains → DNSSEC keys). Always first.
  2. Wait until `(Invoke-RestMethod "https://dns.google/resolve?name=daysofme.com&type=DS").Answer` returns nothing, then one more day, because resolvers keep the old DS record for its TTL (1 day in `.com`). Visitors can be affected until then.
  3. Only then disable DNSSEC signing in the hosted zone and deactivate the key signing key.
  4. Watch the names resolve for 1 to 2 weeks, as AWS advises. Then delete the key signing key and the KMS key (30 days waiting period), and change `dnssec.tf` in the same step so that no plan creates them again.

  Never disable signing and never delete the key while the DS record exists. Before the DS record was ever added, steps 1 and 2 fall away.
- **Sources**: AWS on [enabling signing](https://docs.aws.amazon.com/Route53/latest/DeveloperGuide/dns-configuring-dnssec-enable-signing.html), [disabling signing](https://docs.aws.amazon.com/Route53/latest/DeveloperGuide/dns-configuring-dnssec-disable.html), [the recommended alarms](https://docs.aws.amazon.com/Route53/latest/DeveloperGuide/dns-configuring-dnssec.html) and [the metrics](https://docs.aws.amazon.com/Route53/latest/DeveloperGuide/monitoring-hosted-zones-with-cloudwatch.html); [CloudWatch pricing](https://aws.amazon.com/cloudwatch/pricing/). Read on 2026-12-30.
- **Rotation and cost**: the key signing key stays valid until replaced; rotate by adding a second key signing key and a new DS record, and removing the old ones in that order (AWS documents the steps). KMS key about 1 USD a month, plus almost nothing for the signing requests.

## 26. Limiting the Kakao skill port (research, #29, sirloinbh/shared-security#29)

**Status: nothing to change yet.** The card assumed `aws_lightsail_instance_public_ports.app` opens `var.kakao_origin_port` to `0.0.0.0/0`. That port is gone: the money-ledger Kakao edge, including port 8443, was removed (#141, section 18), and `main.tf` now opens only 22 and 80 (the allow list) and 443. The Kakao skill route returns with mock-trading (#140, still open). Do this section's work with it, not before.

- **Research (2026-12-22)**: does Kakao publish the source IP ranges of the chatbot (OpenBuilder) skill server? Kakao publishes IP lists for its API platform and callbacks (the firewall and IP lookup pages on developers.kakao.com, which it says to use for allow lists, with change notices on DevTalk), but a search found no official list for the skill-server requests of Kakao i OpenBuilder. I could not confirm one. Treat the answer as **no published range** until Kakao support or the OpenBuilder documentation says otherwise.
- **Decision for when the route returns**: do not narrow `cidrs` of the port by guessing addresses; a wrong list silently stops the bot, and Kakao says addresses change. Use a **shared secret check** in the reverse proxy instead: the skill's header (OpenBuilder lets you add a custom header to the skill call) must carry a long random value kept in SSM (`/sirloinbh/mock-trading/kakao-skill-secret`), and the proxy answers `403` for `POST /kakao/skill` without it. That also covers the case where the route goes through CloudFront on 443 instead of a separate port (then the port question disappears). The proxy change belongs in `sirloinbh/project-standards` (`scripts/lib/proxy.mjs`, owned by another lane); the secret is made by the owner.
- **If a range is published later**: narrow only the Kakao port's `cidrs` to it and keep the header check as a second layer; leave 22 and 80 on `allowed_cidrs`.
- **Check**: the route answers `403` to a request without the secret header and the Kakao skill still works with it.

## 27. Root and console sign-in check (sirloinbh/shared-security#23)

Terraform cannot set or check root MFA, so the owner checks it by hand in the console. No setting was changed through this repo.

| Date | What was checked | Result | How it was confirmed |
|---|---|---|---|
| 2026-12-26 | Root user | MFA is on, no active access keys, 0 IAM security recommendations | The owner's screenshot of the IAM dashboard |
| 2026-12-26 | IAM users | Console access is disabled for every user, so none needs console MFA | The owner's report; not checked with the CLI |

- **CLI check not run**: the local profile is denied `iam:GetAccountSummary`. With an administrator identity, `aws iam get-account-summary` should show `AccountMFAEnabled: 1` and `AccountAccessKeysPresent: 0`, the same two facts as the screenshot.
- **To check again (user step)**: console → IAM → Dashboard → Security recommendations, then IAM → Users → the "Console access" column. If a user needs console access later, turn on MFA for it at the same time. Add a row to the table with the date.

## 28. Host patching (#213)

Every app, shared-auth and the proxy share one Ubuntu server and one kernel. Security updates install by themselves, but a new kernel or C library (`libc6`) protects the server only after a reboot. **The reboot is a user step**; no agent and no timer does it.

- **Installs by itself**: Ubuntu's security updates (`unattended-upgrades`). It does not reboot the server.
- **Does not update by itself**: the apps and their images (each app's own deploy), and a new Ubuntu release.
- **How you notice**: the server signal `server.reboot` fails when a reboot has been pending for more than 7 days, and the alert of section 8-1 mails its name. It works once the current `signals.sh` is on the server and the signals go to AWS (project-standards `docs/server-proxy.md`, "AWS alert path"). To look yourself (`server-ssh` opens the server):
  ```bash
  cat /var/run/reboot-required.pkgs   # the packages that wait; "No such file" means nothing waits
  uname -r                            # the kernel that runs now
  ```
- **When**: within a week of the signal. All apps and the sign-in are down for some minutes. Not at these times (Seoul):

  | Time | Why |
  |---|---|
  | 08:50 to 15:40 on trading days | mock-trading trades |
  | 03:00 to 05:00 | Server snapshot (03:00), database backups (03:30), reports (04:00), restore checks (Sunday 04:30) |
- **Before** [User]: last night's backups must have succeeded, and no deploy or backup may be running. The second command must print nothing.
  ```bash
  systemctl show '*-backup.service' -p Id,Result,ExecMainExitTimestamp
  systemctl list-units '*-autodeploy.service' '*-backup.service' --state=activating --no-legend
  docker ps --format '{{.Names}}' | sort > ~/containers-before-reboot.txt
  systemctl list-timers --all --no-legend | awk '{print $(NF-1)}' | sort > ~/timers-before-reboot.txt
  ```
- **Reboot** [User]: `sudo reboot`. Connect again after about two minutes. If the server does not answer after 10 minutes, choose Reboot in the Lightsail console, and Stop and Start after 10 more; the static IP stays. The last way back is a snapshot (section 13).
- **After** [User], two minutes after the first login:
  ```bash
  uname -r; ls /var/run/reboot-required   # a newer kernel (if one waited), and "No such file"
  docker ps --format '{{.Names}}' | sort | diff ~/containers-before-reboot.txt - && echo same containers
  docker ps --filter health=unhealthy --filter health=starting --format '{{.Names}} {{.Status}}'   # prints nothing
  systemctl list-timers --all --no-legend | awk '{print $(NF-1)}' | sort | diff ~/timers-before-reboot.txt - && echo same timers
  sudo bash /opt/project-standards/proxy/public-check.sh quick   # health of every app
  sudo bash /opt/project-standards/proxy/signals.sh status       # server.reboot ok, nothing failing
  ```
  Then sign in at `https://auth.daysofme.com` and open one app.

The first reboot with these steps, for the update that has waited since 2026-12-25, has its own owner card with more detail: sirloinbh/shared-security#109. The commands here come from that card and had not been run on the server when this section was written.
