# Blue-green platform runbook: AWS and Azure

Dec 24, 2026 · Pranesh Sathyanarayan

## Start here

Find your situation, then run the pipeline in the column for your stack. In GitLab (AWS) you start one pipeline and choose the `PIPELINE` field. In Azure DevOps each pipeline is separate.

| Situation | AWS: GitLab, `PIPELINE=` | Azure: Azure DevOps pipeline | A person must |
| --- | --- | --- | --- |
| Build or change the infrastructure | `iac` | `iac` | Read the plan, then approve |
| Release a new version | Merge to `main`, or `app` | Merge to `main`, or `app` | Approve the traffic switch |
| Undo the last release | `rollback` | `rollback` | Start it. No approval follows |
| Show or hide the maintenance page | `maintenance` | `maintenance` | Start it. No approval follows |
| Change the text of the maintenance page | `maintenance-publish` | Merge the change. The next “on” uploads it | Start it (AWS only) |
| Move the database, both regions healthy | `db-switchover` | `db-failover`, action `switchover` | Start it and approve |
| Region 1 has failed and writes stopped | `db-promote` | `db-failover`, action `promote` | Start it and approve |
| Change ECS to EKS, or Container Apps to AKS | `iac` with the new platform | `iac` with the new platform | Confirm, then approve |

**Neither stack has run on a real cloud account yet.** The scripts passed tests against emulated or mocked clouds. `terraform validate`, `terraform plan` and the image builds happen for the first time in your first pipeline run, so read the first plan with care.

The examples use the default name `webapp-prod`. Region 1 is `webapp-prod-primary` and region 2 is `webapp-prod-secondary`. Replace `www.example.com` with your domain. Run every command from the root folder of the project.

## How the platform works

Each region always runs two copies of the website, **blue** and **green**. One is live and gets the users. The other is the standby and gets the next release. A release moves users from one to the other, so the old version stays ready for a rollback.

The load balancer in each region has two entrances. Port 443 leads to the live color. Port 8443 leads to the standby, and only release jobs use it for tests.

**Users reach the live color, release jobs test the standby**

```mermaid
flowchart TD
  U["Users"] --> C["CDN and region failover<br/>CloudFront or Front Door"]
  C --> L1
  C -.->|if region 1 fails| L2
  subgraph R1["Region 1"]
    L1["Load balancer<br/>ALB or Application Gateway"]
    L1 -->|port 443| A1["Live color<br/>current release"]
    L1 -.->|port 8443| B1["Standby color<br/>next or old release"]
    A1 --> D1[("PostgreSQL and Redis<br/>database accepts writes")]
    B1 --> D1
  end
  subgraph R2["Region 2"]
    L2["Load balancer<br/>ALB or Application Gateway"]
    L2 -->|port 443| A2["Live color<br/>current release"]
    L2 -.->|port 8443| B2["Standby color<br/>next or old release"]
    A2 --> D2[("PostgreSQL and Redis<br/>database copy, read-only")]
    B2 --> D2
  end
  D1 -->|database copy| D2
```

Both regions run the same release. The database copies from region 1 to region 2, but accepts writes in one region only.

### Terraform and the scripts own different things

- **Terraform** builds the networks, load balancers, databases, caches, registries, and the container platform.
- **The release scripts** decide which image runs, which color is live, and whether the maintenance page is on. Terraform ignores these, so an infrastructure change does not move users.
- **The exception** is a confirmed change of container platform, which removes the running containers.

### The same parts on both stacks

| Part | AWS | Azure |
| --- | --- | --- |
| Pipelines | GitLab CI | Azure DevOps |
| First file that is read | `.gitlab-ci.yml` | One file per pipeline in `pipelines/` |
| Containers, option 1 | ECS on Fargate | Container Apps |
| Containers, option 2 | EKS Auto Mode | AKS |
| Load balancer per region | Application Load Balancer | Application Gateway |
| CDN and region failover | CloudFront and Route 53 | Front Door |
| Database | Aurora PostgreSQL, two regions | PostgreSQL Flexible Server, two regions |
| Default regions | `eu-west-1` and `us-west-2` | `northeurope` and `westeurope` |
| Release number (image tag) | Short commit SHA | Pipeline run number (`Build.BuildId`) |
| Where the previous release is saved | SSM parameter `/webapp-prod-primary/previous-release` | Tag `release-previous` on the gateway |
| Where the platform choice is saved | SSM parameter `/webapp-prod-primary/compute` | Gateway tag `compute-platform`, and the Key Vault secret `release-settings` |
| Sign-in of the pipeline | GitLab token exchanged for a short AWS role | Service connection with workload identity |
| Maintenance page | A small container in each region | A static website in Azure Storage |

Both regions always use the same container platform. The scripts stop if they find a difference.

### How an infrastructure change flows

**Nothing is built before a platform choice and an approval**

```mermaid
flowchart TD
  A["Step 1: Check the Terraform code<br/>AWS: iac:validate, Azure: Validate"] --> B["Step 2: Read the platform switch<br/>choose-platform.sh, in the plan job"]
  B --> C["Step 3: Create and save the plan<br/>AWS: iac:plan, Azure: Plan"]
  C --> D["Step 4: A person reads the plan and approves<br/>AWS: start iac:apply, Azure: approve the run"]
  D --> E["Step 5: Apply exactly the saved plan<br/>AWS: iac:apply, Azure: Apply"]
  B -->|no choice, or change not confirmed| X["The run stops"]
  C -->|no changes| Y["Azure ends here<br/>AWS still offers iac:apply"]
  E -->|plan is stale| Z["Start again<br/>Another apply ran in between"]
  style D stroke-width:3px
```

Step 4, with the thick border, is the only one that waits for a person.

### How a release flows

**Users move only after two tests and one approval**

```mermaid
flowchart TD
  A["Step 1: Test the code<br/>AWS: app:test, Azure: Test"] --> B["Step 2: Build and store the image<br/>AWS: app:build, Azure: Build"]
  B --> C["Step 3: Start it on the standby, test port 8443<br/>AWS: deploy:standby, Azure: Standby"]
  C --> D["Step 4: A person approves<br/>AWS: start deploy:switch, Azure: approve the run"]
  D --> E["Step 5: Test the standby again, both regions<br/>AWS: deploy:switch, Azure: Switch"]
  E --> F["Step 6: Move the users, then test port 443<br/>Same job, one region after the other"]
  F --> G["Step 7: The new release is live<br/>The old release stays on the standby"]
  C -->|fails| W["Users notice nothing<br/>The old release stays live"]
  E -->|fails| X["Stop before the move<br/>No region has changed"]
  F -->|fails| Y["All regions go back<br/>The job does this by itself"]
  G -->|if bad| Z["Rollback pipeline<br/>Brings the old release back"]
  style D stroke-width:3px
```

The release job tests twice because time can pass between the first test and the approval.

## AWS stack, step by step

Everything starts in `.gitlab-ci.yml`, which loads four files from `ci/`: `templates.yml`, `iac-ci.yml`, `app-deploy-ci.yml` and `maintenance-ci.yml`. A push to `main` runs the jobs that match the changed files. For everything else, open **Build > Pipelines > New pipeline**, choose `main`, and set `PIPELINE`.

### AWS: one-time setup

1. Create the S3 bucket for the Terraform state in a third region, with versioning on and public access blocked. The commands are in README section 4.1.
2. In AWS IAM, create an OIDC provider for `https://gitlab.com` and a deploy role that trusts only the `main` branch (README section 4.2). Set its maximum session to 2 hours.
3. In GitLab, make `main` a protected branch.
4. In **Settings > CI/CD > Variables**, add:
   - `AWS_ROLE_ARN`: the deploy role, marked as protected
   - `AWS_ROLE_DURATION_SECONDS`: `7200`
   - `TF_STATE_BUCKET` and `TF_STATE_REGION`: not protected
   - `TF_VAR_domain_name` and `TF_VAR_hosted_zone_id`: not protected
5. Create the provider lock file and commit it (README section 4.5).

### AWS: first run

1. Push the project to GitLab. The first pipeline stops in `iac:plan`, because nobody has chosen a platform. This is expected.
2. Start a pipeline with `PIPELINE=iac` and `COMPUTE_PLATFORM` set to `ecs` or `eks`.
3. Read the output of `iac:plan`. Then start `iac:apply` by hand. It can take close to one hour.
4. Look at `database_endpoints` in the artifact `iac-outputs.json`. If `global_writer` is empty, run `PIPELINE=iac` again with `COMPUTE_PLATFORM=keep`.
5. Start `PIPELINE=maintenance-publish`, so the maintenance page exists before you need it.
6. Start `PIPELINE=app`. When `deploy:standby` is green, start `deploy:switch`. The website is live.

### AWS pipeline: infrastructure (`iac`)

It starts when a push changes `iac/`, `app/error.html`, `maintenance/index.html`, `ci/iac-ci.yml`, `ci/templates.yml` or `scripts/choose-platform.sh`, or when you choose `PIPELINE=iac`.

1. **`iac:validate`** checks the format and the syntax of the Terraform code. It needs no AWS access and also runs on merge requests.
2. **`iac:plan`** signs in with `assume-role.sh` and opens the remote state. `choose-platform.sh` then decides between ECS and EKS. The job saves the plan and the choice for 7 days.
3. **You** read the plan and start `iac:apply`.
4. **`iac:apply`** applies exactly the saved plan. For a change from EKS to ECS, it first runs `bluegreen.sh detach`. At the end it saves the Terraform outputs.

`iac:apply` blocks the later stages. If one commit changes `iac/` and `app/`, the build waits for the apply. Merge requests get a plan only if you set `AWS_PLAN_ROLE_ARN`.

### AWS pipeline: release (`app`)

It starts when a push to `main` changes `app/`, `k8s/web.yaml`, `k8s/service.yaml` or `ci/app-deploy-ci.yml`, or when you choose `PIPELINE=app`.

1. **`app:test`** runs the syntax check and the unit tests. It also runs on merge requests.
2. **`app:build`** builds the image and pushes it to the registry in both regions. The tag is the short commit SHA.
3. **`deploy:standby`** runs `bluegreen.sh deploy`. It starts the image on the standby color in both regions and checks it on port 8443.
4. **You** start `deploy:switch`.
5. **`deploy:switch`** runs `bluegreen.sh switch`. It tests both regions again, then moves the users.
6. **`deploy:rollback`** stays available in the same pipeline.

The same commit cannot be released twice, because its tag is already live. To bring new container settings or a new database password to the website, make a new commit first:

```bash
git commit --allow-empty -m "Release new container settings"
git push
```

Then start `PIPELINE=app` and `deploy:switch`.

### AWS pipeline: rollback (`rollback`)

1. Start a pipeline with `PIPELINE=rollback`. You can also start the job `deploy:rollback` in a release pipeline.
2. The job runs `bluegreen.sh rollback`, then `bluegreen.sh status`.
3. Check that `live` points at the color with the old release in both regions.

It needs no build and no approval. It takes seconds if the old release is still on the standby, and some minutes if a newer release has replaced it there.

### AWS pipeline: maintenance page (`maintenance`, `maintenance-publish`)

1. Start `PIPELINE=maintenance`. The job **`maintenance:toggle`** tests the page first, then turns it on in both regions.
2. Do your work.
3. Start `PIPELINE=maintenance` again. The website is back.

After you change `maintenance/index.html`, merge it and start `PIPELINE=maintenance-publish`. The job **`maintenance:publish`** builds and starts the new page. It does not turn the page on or off.

Do not retry a toggle job that succeeded, because it flips the mode again. A failed job restores the old mode, so you can retry it.

### AWS pipeline: database (`db-switchover`, `db-promote`)

1. Start a pipeline with `PIPELINE=db-switchover` for a planned move, or `PIPELINE=db-promote` after a region failure.
2. Start the manual job **`db:failover`**. This click is the approval.
3. The job prints the current state, then runs `db-failover.sh`. It waits up to 30 minutes until the other region has the writer.

## Azure stack, step by step

There is no main pipeline file. You register five files once, and each becomes its own pipeline. All five read their settings from `pipelines/variables.yml` and share two templates:

- `pipelines/templates/az.yml` signs in with the service connection and runs a command.
- `pipelines/templates/approve.yml` waits for a person. Without an answer, the run stops after about one day.

### Azure: one-time setup

1. Create the storage account for the Terraform state in a third region (README section 4.1). Treat it as a secret, because the state holds the Redis keys and the private key of the gateway certificate.
2. In **Project settings > Service connections**, create an Azure Resource Manager connection with workload identity federation.
3. Give its identity four roles on the subscription **before the first run**: `Contributor`, `Role Based Access Control Administrator`, `Key Vault Administrator` and `Storage Blob Data Contributor`.
4. Register the resource providers (README section 4.2).
5. In `pipelines/variables.yml`, change every value marked `CHANGE`. The line `approvers` decides who can approve.
6. Under **Pipelines > New pipeline > Existing Azure Pipelines YAML file**, add `iac.yml`, `app.yml`, `rollback.yml`, `maintenance.yml` and `db-failover.yml`.
7. Under **Pipelines > Environments**, create `infrastructure`, `staging`, `production`, `maintenance` and `database`. Add the check **Exclusive lock** to each.
8. In Azure Repos, add build validation for `iac` and `app` to the branch `main`.
9. Create the provider lock file and commit it (README section 4.5).

The domain must be in an Azure DNS zone in the same subscription.

### Azure: first run

1. Run **iac** by hand and set **Compute platform** to `aca` or `aks`.
2. Read the output of the Plan job, then approve. The first apply can take more than one hour.
3. Run **app**. Approve the switch after the standby test.
4. Open the website. The certificate of the domain can need up to one hour after the first apply.

The first push also starts **iac** by itself. That run stops in the Plan job, because nobody has chosen a platform. This is expected. If the first apply stops with a missing permission, wait some minutes and run it again.

### Azure pipeline: infrastructure (`iac.yml`)

It starts by hand, every Monday at 04:17 UTC, and on a push to `main` that changes `iac/`, `app/error.html`, `maintenance/index.html`, its own pipeline files, `choose-platform.sh`, `install-terraform.sh` or `terraform.sh`.

1. **Validate** installs Terraform and checks the code. It needs no Azure access and also runs on pull requests.
2. **Plan** runs `terraform.sh plan`. `choose-platform.sh` decides between Container Apps and AKS. If there are changes, the plan goes to the state storage account.
3. **You** read the plan and approve. If there are no changes, the run ends here.
4. **Apply** runs `terraform.sh apply`, which applies exactly the saved plan and then deletes it.

**Do not ignore the Monday run.** It renews the gateway certificate 30 days before its end, and it needs your approval. If nobody approves within those 30 days, the website goes down.

### Azure pipeline: release (`app.yml`)

It starts by hand, or on a push to `main` that changes `app/`, `aca/`, `k8s/` or `pipelines/app.yml`.

1. **Test** runs the syntax check and the unit tests in a container. It also runs on pull requests.
2. **Build** builds the image and pushes it once. The registry copies it to region 2. The tag is the run number.
3. **Standby** runs `bluegreen.sh deploy`. It starts the image on the standby color in both regions and checks it on port 8443.
4. **You** approve.
5. **Switch** runs `bluegreen.sh switch`. It tests both regions again, then moves the users.

Every run makes a new release, also for the same commit. To bring new container settings or a new password to the website, run **app** again.

### Azure pipeline: rollback (`rollback.yml`)

1. Run **rollback** by hand. Leave **Regions** on `primary secondary`.
2. The job runs `bluegreen.sh rollback`, then `bluegreen.sh status`.
3. Check that `live` points at the color with the old release in both regions.

It starts at once, with no approval.

### Azure pipeline: maintenance page (`maintenance.yml`)

1. Run **maintenance**. With `toggle`, the page goes on in both regions.
2. Do your work.
3. Run it again. The website is back.

Choose `on` or `off` if you do not want to depend on the current mode. “On” uploads `maintenance/index.html` first, so there is no publish step. “Off” refuses if there is no live release.

### Azure pipeline: database (`db-failover.yml`)

1. Run **db-failover** and choose `switchover` for a planned move, or `promote` after a region failure.
2. The **Status** job shows both servers and their roles.
3. **You** approve.
4. The **Move** job runs `db-failover.sh`. It waits up to 30 minutes until the other server is the primary, then turns on its standby in another zone.
5. Read the end of the log. A warning there means that you must turn on high availability by hand.

## Incident procedures

Look at the state before you change anything. These two commands only read, and they are the same on both stacks. They need a terminal that is signed in to the cloud, with the rights of the pipeline.

```bash
sh scripts/bluegreen.sh status
sh scripts/db-failover.sh status
```

The first prints one line per region: platform, live color, the release on blue and on green, the previous release, and the maintenance mode.

### The new release is bad

1. Start the **rollback** pipeline.
2. Run `sh scripts/bluegreen.sh status` and check the live release in both regions.
3. Open the website, then fix the problem in a new commit.

If the job says that there is no earlier release, only one version has ever been live. Fix forward with a new release, or turn on the maintenance page.

### Region 1 is down

Users move to region 2 without your help, and reads continue. **Writes stop until a person promotes the database.** The project has no alert for this, so somebody has to notice it.

1. Confirm that the region has really failed. Use the status page of the cloud provider and the two status commands. For `bluegreen.sh`, set the variables in step 5 first.
2. Decide whether to promote. It can lose the last writes that did not reach region 2.
3. Start the database pipeline with promote:
   - AWS: `PIPELINE=db-promote`, then the job `db:failover`
   - Azure: **db-failover** with `promote`, then approve
4. Check that the site answers with data: `curl -sS https://www.example.com/api/info`
5. Until region 1 is back, work on region 2 only:
   - AWS: add the variables `REGION_KEYS=secondary` and `AWS_DEFAULT_REGION=us-west-2` to the pipeline
   - Azure: choose `secondary` in the field **Regions**

The application needs no restart and no DNS change. The infrastructure pipeline does not work until region 1 is back.

| During the outage | AWS | Azure |
| --- | --- | --- |
| Rollback and maintenance page | Work with the two variables | Work with `secondary` |
| New release | Not by pipeline, because the build pushes to both regions | Works if the build can reach the registry |
| Release an image that exists already | From a terminal | From a terminal |

To release an existing image from a terminal on AWS:

```bash
export REGION_KEYS=secondary AWS_DEFAULT_REGION=us-west-2 DOMAIN_NAME=www.example.com
IMAGE_TAG=<short commit SHA> sh scripts/bluegreen.sh deploy
IMAGE_TAG=<short commit SHA> sh scripts/bluegreen.sh switch
```

On Azure, leave out `AWS_DEFAULT_REGION` and use the run number as `IMAGE_TAG`.

### Region 1 is back

1. Run `sh scripts/db-failover.sh status` until both database members show. On Azure, a server that could not recover must be deleted and created again.
2. Run `sh scripts/bluegreen.sh status`. If region 1 has an older release, release the same version to both regions:
   - AWS: run `deploy`, then `switch`, with the same `IMAGE_TAG` from a terminal
   - Azure: run **app** for the same commit
3. Optional: move the database back with a planned switchover, during low traffic.
4. Read the next Terraform plan with care. It must not replace a database.

### Turn on the maintenance page in a hurry

If the CI system is not available, use a terminal:

```bash
export DOMAIN_NAME=www.example.com
sh scripts/maintenance.sh on
sh scripts/maintenance.sh off
```

### Change the container platform

Plan one hour or more, and try it in a test environment first.

| Step | AWS | Azure |
| --- | --- | --- |
| 1. Start | `PIPELINE=iac`, the new `COMPUTE_PLATFORM`, and the variable `CONFIRM_PLATFORM_CHANGE=yes` | **iac**, the new platform, and the box **Confirm a platform change** |
| 2. Read the plan | Only the old platform may go. Database, cache, load balancer and images stay | The same |
| 3. Approve | Start `iac:apply` | Approve the run |
| 4. What users see | **The site is down**, and the maintenance page too | The maintenance page |
| 5. Bring the site back | `maintenance-publish`, then `app` and `deploy:switch` | **app** and its approval, then **maintenance** with `off` |

### Change the database password

New database connections fail from the apply until the next traffic switch. Do it during low traffic, and use the maintenance page if you can.

1. Raise `db_master_password_version` (AWS) or `db_password_version` (Azure) by one in `iac/variables.tf`, and merge.
2. Approve the infrastructure pipeline.
3. Release at once. AWS needs a new commit first. Azure can use the same one.

### Restore the database

A restore always creates a new server. The application does not use it until you change the configuration. The commands are in section 9.6 of each README.

- **AWS:** hourly backups with a copy in region 2, kept 7 days. Daily backups in region 1 and point-in-time recovery, both 35 days.
- **Azure:** point-in-time restore for 35 days, and a copy of the backups in the paired region.

## Script reference

The scripts are in `scripts/`. The pipelines run them, and you can run the ones marked “yes” from a terminal. Scripts with the same name do the same work on both stacks.

| Script | Stack | Who runs it | Run by hand? |
| --- | --- | --- | --- |
| `bluegreen.sh` | Both | Release, rollback and infrastructure pipelines | Yes |
| `maintenance.sh` | Both | Maintenance pipeline. On Azure also the platform change | Yes |
| `db-failover.sh` | Both | Database pipeline | Yes, but **no approval protects you** |
| `choose-platform.sh` | Both | Infrastructure pipeline | Only `current` is useful |
| `lib.sh` | Both | Loaded by `bluegreen.sh` and `maintenance.sh` | No |
| `platform-ecs.sh`, `platform-eks.sh` | AWS | Loaded by `lib.sh` | No |
| `platform-aca.sh`, `platform-aks.sh` | Azure | Loaded by `lib.sh` | No |
| `assume-role.sh` | AWS | Every job that needs AWS | No |
| `terraform.sh`, `install-terraform.sh` | Azure | Infrastructure pipeline | No |

### Values the scripts read

| Variable | Meaning | Default |
| --- | --- | --- |
| `DOMAIN_NAME` | Public domain. Needed for every action that tests the site | None. On AWS it uses `TF_VAR_domain_name` |
| `IMAGE_TAG` | Release for `deploy` and `switch`, and for `publish` on AWS | None |
| `NAME_PREFIX` | Project and environment | `webapp-prod` |
| `REGION_KEYS` | Regions to work on | `primary secondary` |
| `RUNNER_CIDR` | Address that may reach the load balancer for tests | Public address of the machine |
| `ATTEMPTS`, `SLEEP_SECONDS` | Tries, and seconds between them | 30 and 10 on AWS, 40 and 10 on Azure |

### `bluegreen.sh`

**`deploy`** puts a release on the standby:

1. Open the load balancer for this machine, for the time of the job.
2. Find the live color in each region. Skip a region where the release is already live.
3. Start the image on the standby and wait until it is healthy.
4. Ask `/health` on port 8443. The color and the release must both match.

**`switch`** moves the users:

1. Check in every region that the standby runs this release. Stop if a newer release has replaced it.
2. Test the standby again on port 8443.
3. If the live color has scaled out, give the standby the same number of containers.
4. Save the old release for a rollback, then move port 443 to the standby. Do this region by region.
5. Test port 443. If a region fails, put every moved region back on the old release.

**`rollback`** goes to a release, not to a color:

1. Read the previous release in each region. Stop if there is none, or if the regions disagree.
2. If a newer image has replaced it on the standby, start the old image there again.
3. Move the users with the same steps as `switch`.

**`status`** only reads, and prints one line per region.

**`detach`** (AWS, EKS only) and **`remove`** (Azure) belong to a platform change. **They take the website offline.** `remove` refuses unless the maintenance page is on.

You can run `deploy`, `switch` and `rollback` again after an error. A region that already has the right release does not change.

### `maintenance.sh`

`toggle` flips the mode, `on` and `off` set it, and `status` shows it.

1. Read the mode in both regions. If one region is on, `toggle` turns both off.
2. Before “on”, make sure that the page answers. On Azure, upload it first.
3. Change the rule on port 443 in each region.
4. Test the result. If it fails, restore the old mode everywhere.

On AWS, `publish` starts a new version of the page. It does not change the mode.

### `db-failover.sh`

1. Ask the cloud which region has the writer. The target is always the other one.
2. `switchover` asks for a planned move without data loss. `promote` forces the move and accepts data loss.
3. Wait up to 30 minutes until the target is the writer.
4. On Azure, turn on the standby in another zone for the new primary.

Because the target is always the other region, running it again moves the writer back.

### `choose-platform.sh`

1. Read which platform exists now.
2. `keep` means the existing one. If nothing exists yet, stop and ask for a choice.
3. If the choice differs from the existing platform, stop unless the change is confirmed.
4. Print the result for Terraform.

### `lib.sh`

It holds the shared functions:

- **Region settings:** finds the load balancer, the platform and the settings of a region, and stops if the regions have different platforms.
- **Temporary access:** opens ports 443 and 8443 for this machine and closes them when the script ends, also after an error.
- **HTTP tests:** asks the load balancer directly with the site name, so the certificate is checked too.
- **Traffic changes (Azure):** changes the gateway in one step. Azure refuses it if somebody else changed the gateway in between.

### Platform scripts

Each pair has the same functions: which image runs, how many containers, scale, and roll out.

| Script | How it starts a release | If the image is bad |
| --- | --- | --- |
| `platform-ecs.sh` | Copies the newest task definition, sets the image, updates the service | ECS goes back by itself, and the script reports it |
| `platform-eks.sh` | Installs the AWS Load Balancer Controller if needed, then applies the files in `k8s/` | Undoes the rollout |
| `platform-aca.sh` | Fills `aca/web.jq` and sends it to Azure | Sends the old definition again |
| `platform-aks.sh` | Applies the files in `k8s/` | Undoes the rollout |

On EKS and AKS, the script copies the database password into a Kubernetes Secret at each release. If `kubectl` is missing, the script downloads it.

### `assume-role.sh` (AWS)

It exchanges the GitLab token of the job for short-lived AWS credentials. On `main` it uses `AWS_ROLE_ARN`. On other branches it uses the optional read-only `AWS_PLAN_ROLE_ARN`. It stops the job if neither is set.

### `terraform.sh` and `install-terraform.sh` (Azure)

`install-terraform.sh` downloads one fixed Terraform version and checks its checksum.

`terraform.sh plan` chooses the platform, creates the plan and stores it in the state storage account. `terraform.sh apply` gets that plan and applies it. For a platform change, it first turns on the maintenance page and removes blue and green.

## Troubleshooting

| Message or symptom | Stack | What to do |
| --- | --- | --- |
| “choose the platform first” | Both | Run the infrastructure pipeline by hand and choose a platform |
| “the website runs on …” | Both | You chose the other platform. Use `keep`, or confirm the change |
| “the regions have different platforms” | Both | An apply stopped halfway. Run the infrastructure pipeline again with the platform you want |
| The saved plan is stale | Both | Another apply ran in between. Run the infrastructure pipeline again |
| “the standby color … runs …, not …” | Both | A newer release replaced yours. Use the newer pipeline run |
| The image did not become healthy | Both | Read the job log, then the container logs. Users are not affected |
| Every test attempt is a timeout | Both | The runner uses several addresses. Set `RUNNER_CIDR` |
| `/api/info` shows the error page | Both | Database problem. Run `sh scripts/db-failover.sh status` |
| Writes fail after a region failure | Both | Nobody has promoted the database yet |
| No jobs in a manual pipeline | AWS | Choose a `PIPELINE` value other than `auto`, on `main` |
| The job fails while it assumes the role | AWS | Check `AWS_ROLE_ARN`, the trust policy, and that `main` is protected |
| Expired token during an apply | AWS | Raise `AWS_ROLE_DURATION_SECONDS` and the session limit of the role |
| “is already live”, but you changed settings | AWS | Release a new commit |
| “the maintenance page does not answer” | AWS | Run `PIPELINE=maintenance-publish` first |
| A form or API call gets a 403 error page | AWS | Only paths under `/api/` accept POST, PUT, PATCH and DELETE |
| Every Azure step fails at once | Azure | Check the service connection name and id in `pipelines/variables.yml` |
| 403 from Key Vault or Storage | Azure | Check the four roles. New roles need some minutes |
| “the gateway … refused the change” | Azure | Somebody else changed it at the same time. Run the stage again |
| Certificate or 404 error after the first apply | Azure | Wait up to one hour, then check the domain in Front Door |

**Container logs on AWS:** `/ecs/webapp-prod-primary-blue` on ECS (one group per color), or `/aws/containerinsights/webapp-prod-primary/application` on EKS. **On Azure:** the Log Analytics workspace of the region.

**After a killed job,** remove its leftover access rule by hand. On AWS it is in the security group `webapp-prod-primary-alb-ci`. On Azure it starts with `ci-` in the network security group `webapp-prod-primary-gateway`.

## Open decisions

- [ ] Name the people who are on call for a region failure. No alert exists yet.
- [ ] Name at least two approvers, so one absence does not block an incident.
- [ ] Decide who approves the Monday certificate run on Azure.
- [ ] Accept that a region failure can lose the last writes, on both stacks.
- [ ] Practice a rollback, the maintenance page and a planned database move in a test environment.
