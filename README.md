# Azure blue-green website platform

This repository holds a Node.js website on Azure in two regions. The containers
run on **Azure Container Apps or Azure Kubernetes Service (AKS): you choose one
before the first infrastructure run** (section 4.6). Terraform builds the
platform. Azure DevOps runs the pipelines:

1. **Pipeline 1, infrastructure as code** (`pipelines/iac.yml`)
2. **Pipeline 2, application deploy, blue-green** (`pipelines/app.yml`), and its
   way back (`pipelines/rollback.yml`)
3. **Pipeline 3, maintenance page** (`pipelines/maintenance.yml`)
4. **Database move to the other region** (`pipelines/db-failover.yml`)

**Who owns what.** Terraform creates every Azure resource except the running
containers. The live color, the containers and the maintenance switch belong to
the release scripts. Terraform ignores them. So an apply does not move traffic,
and a release never applies an infrastructure change. The one exception is a
confirmed change between Container Apps and AKS.

**Names in this document.** `<name>` is `<project>-<environment>`, by default
`webapp-prod`. `<stack>` is one region: `webapp-prod-primary` or
`webapp-prod-secondary`. Each region has a resource group with that name. Services
without a region are in `<name>-global`.

**Status.** The code passes its local checks, but it has not run on Azure or in
Azure DevOps yet. See section 5 of `solution_requirements.md`.

---

## 1. Tech stack

| Layer | Technology | Same role on AWS |
| --- | --- | --- |
| Infrastructure | Terraform 1.17.3 (1.11 or later), azurerm provider `~> 5.16` | Terraform |
| CI/CD | Azure DevOps, workload identity federation. No stored keys | GitLab CI with OIDC |
| Compute, option 1 | **Azure Container Apps** | ECS on Fargate |
| Compute, option 2 | **Azure Kubernetes Service** 1.36 | EKS |
| Load balancer | Application Gateway v2 (one per region) | Application Load Balancer |
| Firewall | WAF policies on Application Gateway and Front Door | AWS WAF |
| CDN and region failover | Azure Front Door Premium | CloudFront, Route 53 health check |
| DNS | Azure DNS | Route 53 |
| Certificates | Front Door managed certificate (site), Let's Encrypt in Key Vault (gateways) | ACM |
| Database | Azure Database for PostgreSQL Flexible Server 17, replica in region 2 | Aurora global database |
| Cache | Azure Managed Redis | ElastiCache |
| Images | Azure Container Registry Premium, copied to region 2 | ECR |
| Secrets | Azure Key Vault, one per region | Secrets Manager |
| Static pages | Azure Storage static website, one per region | S3 |
| Logs | Log Analytics, one workspace per region | CloudWatch |
| Website | Node.js 24, `pg` client | The same application |

Azure Cache for Redis is not used. Microsoft is retiring it and no longer allows
new caches. Azure Managed Redis is its successor.

---

## 2. Function of each element

| Element | Function |
| --- | --- |
| `app/server.js` | Starts the HTTP server, the Redis connection and the database access |
| `app/handler.js` | Routes, status rule (200/404/401 pass, all others redirect to `/error`), cached `/api/info` |
| `app/db.js` | PostgreSQL access: reads on the server of the region, writes on the primary |
| `app/cache.js` | Small Redis client: sign-in, `getOrSet`, timeout, reconnect, statistics |
| `app/error.html` | Custom error page. Served by the app and by the static website |
| `app/test/` | Unit tests |
| `maintenance/index.html` | Static maintenance page |
| `iac/main.tf` | Wires the modules: registry, Key Vaults, password, certificate, DNS |
| `iac/compute.tf` | The Container Apps or AKS switch, and the settings for the release scripts |
| `iac/modules/network` | VNet, subnets and the network rules of the gateway |
| `iac/modules/gateway` | Application Gateway: listeners 443 and 8443, blue, green and maintenance pools, WAF |
| `iac/modules/edge` | Front Door: endpoint, origins with priorities, site domain, WAF |
| `iac/modules/site` | Static website with the maintenance page and the error page |
| `iac/modules/database` | PostgreSQL primary, replica, writer name, private endpoints |
| `iac/modules/cache` | Azure Managed Redis with a private endpoint |
| `iac/modules/aca` | Container Apps environment. Only with `aca` |
| `iac/modules/aks` | AKS cluster. Only with `aks` |
| `aca/web.jq` | Definition of one container app. Only with `aca` |
| `k8s/namespace.yaml`, `k8s/service.yaml`, `k8s/web.yaml` | Kubernetes objects of one color. Only with `aks` |
| `scripts/choose-platform.sh` | Reads the Container Apps or AKS switch and protects a running platform |
| `scripts/terraform.sh`, `scripts/install-terraform.sh` | Terraform steps of the iac pipeline |
| `scripts/lib.sh` | Shared functions: settings, gateway changes, network access, HTTP checks |
| `scripts/platform-aca.sh`, `scripts/platform-aks.sh` | How to start, scale and check containers on each platform |
| `scripts/bluegreen.sh` | `deploy`, `switch`, `rollback`, `status`, `remove` |
| `scripts/maintenance.sh` | `toggle`, `on`, `off`, `status` |
| `scripts/db-failover.sh` | `status`, `switchover`, `promote` |
| `pipelines/variables.yml` | Settings of all pipelines |
| `pipelines/templates/az.yml`, `pipelines/templates/approve.yml` | Shared steps: signed-in commands, and the wait for an approval |

### Traffic path

```
user
  -> Azure DNS -> Front Door + edge WAF
     sends every request to the healthy origin with the lowest number:
       1  origin-primary.<domain>    Application Gateway region 1 + WAF
       2  origin-secondary.<domain>  Application Gateway region 2 + WAF
       3  static error page in region 2
       4  static error page in region 1
  -> Application Gateway: live color, or the maintenance page
  -> container (blue or green) on Container Apps or AKS
       -> Redis cache of the region
       -> reads:  PostgreSQL server of the region
       -> writes: <db>.writer.postgres.database.azure.com (the primary)
```

Front Door fails over for every HTTP method. `/api/*` is never cached.

Each network has private endpoints to both database servers. So both regions
reach the primary, wherever it is, and the networks are not connected to each
other.

### Gateway listeners

| Listener | Port | Sends traffic to |
| --- | --- | --- |
| Production | 443 | Live color, or the maintenance page |
| Test | 8443 | Standby color, for a smoke test before the switch |

### Who can reach the gateway

- The network rules allow only Front Door on port 443. Port 8443 is closed.
- The WAF also checks the header `X-Azure-FDID`, because other customers use Front
  Door too. Only the health path `/health` works without it.
- A release or maintenance job adds a rule for its agent and removes it at the
  end. For people, set `gateway_allowed_cidrs`. They must send the header too:

  ```bash
  curl -H "X-Azure-FDID: <front door id>" \
    --connect-to www.example.com:8443:<gateway address>:8443 https://www.example.com:8443/health
  ```

  Both values are in the Terraform outputs `front_door` and `gateway_addresses`.
- On AKS, the Kubernetes API has a public address, because Microsoft-hosted agents
  need it. Microsoft Entra ID checks every request. Limit it with
  `aks_api_allowed_cidrs` if your agents have fixed addresses.

---

## 3. Repository layout

```
app/                 Node.js website, tests, Dockerfile, error page
maintenance/         static maintenance page
iac/                 Terraform root and modules
aca/                 container app definition (Container Apps only)
k8s/                 Kubernetes objects (AKS only)
scripts/             pipeline scripts
pipelines/           Azure DevOps pipelines and templates
```

---

## 4. Setup (do this once)

You need an Azure subscription, an Azure DevOps project, and a domain in an
**Azure DNS zone** of the same subscription.

### 4.1 Terraform state

Put the state in a third region, so it is available when a website region is
down. Shared keys are off, so only identities with a role can read it.

```bash
az group create --name terraform-state --location swedencentral
az storage account create --name sttfstate12345 --resource-group terraform-state \
  --location swedencentral --sku Standard_ZRS --min-tls-version TLS1_2 \
  --allow-shared-key-access false --allow-blob-public-access false
az storage account blob-service-properties update --account-name sttfstate12345 \
  --resource-group terraform-state --enable-versioning true
az storage container create --name tfstate --account-name sttfstate12345 --auth-mode login
```

Your own account needs the role `Storage Blob Data Contributor` for the last
command.

**Treat this storage account as a secret.** The state holds the Redis keys and the
private key of the gateway certificate. The database password is not in it. The
pipeline also keeps a plan here while it waits for an approval.

### 4.2 Service connection

In Azure DevOps, open **Project settings > Service connections** and create an
**Azure Resource Manager** connection with **workload identity federation**, with
the scope of the subscription. Do not allow it for all pipelines. Azure DevOps
asks once for each pipeline.

Give its identity these roles on the subscription **before the first run**:

| Role | Why |
| --- | --- |
| `Contributor` | Create the resources |
| `Role Based Access Control Administrator` | Give the containers and the gateway access to the registry and Key Vault |
| `Key Vault Administrator` | Write the password, the certificate and the settings |
| `Storage Blob Data Contributor` | Terraform state and the static pages |

A new role can need some minutes before it works. After the first run, you can
limit the roles to the resource groups `<stack>`, `<name>-global`, `terraform-state`
and the one of the DNS zone.

Register the resource providers once:

```bash
for ns in Microsoft.App Microsoft.Cache Microsoft.Cdn Microsoft.ContainerRegistry \
  Microsoft.ContainerService Microsoft.DBforPostgreSQL Microsoft.Insights Microsoft.KeyVault \
  Microsoft.ManagedIdentity Microsoft.Network Microsoft.OperationalInsights Microsoft.Storage; do
  az provider register --namespace "$ns"
done
```

### 4.3 Pipeline settings

Change the values marked with `CHANGE` in `pipelines/variables.yml`. Nothing in
this file is secret.

| Variable | Meaning |
| --- | --- |
| `azureServiceConnection` | Name of the service connection |
| `azureServiceConnectionId` | Its id, from the address bar of its page (`resourceId=...`) |
| `stateStorageAccount` | Storage account of section 4.1 |
| `domainName` | Public name of the website |
| `dnsZoneName`, `dnsZoneResourceGroup` | The Azure DNS zone and its resource group |
| `acmeEmail` | Contact address for Let's Encrypt |
| `approvers` | Who approves an apply, a switch and a database move |
| `namePrefix` | Must equal `<project>-<environment>` |
| `primaryRegion`, `secondaryRegion` | Default `northeurope` and `westeurope`. Both need availability zones |
| `terraformVersion`, `agentImage` | Tools of the pipelines |

### 4.4 Create the pipelines

Create one pipeline for each of these files under **Pipelines > New pipeline >
Existing Azure Pipelines YAML file**:

| File | Suggested name | Starts |
| --- | --- | --- |
| `pipelines/iac.yml` | iac | Push to `main`, every Monday, or by hand |
| `pipelines/app.yml` | app | Push to `main`, or by hand |
| `pipelines/rollback.yml` | rollback | By hand |
| `pipelines/maintenance.yml` | maintenance | By hand |
| `pipelines/db-failover.yml` | db-failover | By hand |

Then:

- Under **Pipelines > Environments**, create `infrastructure`, `staging`,
  `production`, `maintenance` and `database`. Add the check **Exclusive lock** to
  each. Without it, two runs can work on the same region at the same time.
- Under **Project settings > Settings**, limit who can queue pipelines and who can
  change the YAML files. Everyone who can change `main` can change production.
- In Azure Repos, add a **build validation** policy for `iac` and `app` to the
  branch `main`, and require a pull request. With GitHub, the `pr` triggers do it.

### 4.5 Terraform settings you may change

Change the default in `iac/variables.tf`.

| Variable | Default | Effect |
| --- | --- | --- |
| `min_replicas` | `4` | Minimum containers per color per region (rejects less than 4) |
| `max_replicas` | `12` | Maximum containers per color per region |
| `container_cpu` | `0.5` | Cores per container. Memory is always 2 GiB per core |
| `cpu_target_utilization` | `60` | CPU percent that starts scale out |
| `aks_kubernetes_version` | `1.36` | AKS only. Raise it one minor version at a time |
| `aks_node_size` | `Standard_D4ds_v5` | AKS only |
| `aks_max_nodes` | `9` | AKS only. Per region. The minimum is 3, one per zone |
| `aks_api_allowed_cidrs` | `[]` | AKS only. Networks that reach the Kubernetes API. Empty means all |
| `gateway_allowed_cidrs` | `[]` | Extra networks that may reach both gateway listeners |
| `gateway_max_capacity` | `10` | Upper limit of each Application Gateway |
| `primary_vnet_cidr` / `secondary_vnet_cidr` | `10.10.0.0/16` / `10.20.0.0/16` | Address spaces. Choose them before the first run |
| `db_version` | `17` | PostgreSQL major version |
| `db_sku` | `GP_Standard_D2ds_v5` | Size of both servers. Burstable sizes cannot have a replica |
| `db_storage_mb` | `131072` | Storage of each server |
| `db_backup_retention_days` | `35` | How far a restore can go back |
| `db_geo_redundant_backup` | `true` | Copy of the backups in the paired region. Only for new servers |
| `db_password_version` | `1` | Raise it to create a new password |
| `cache_sku` | `Balanced_B1` | Redis size |
| `cache_ttl_seconds` | `30` | Default cache time to live |
| `log_retention_days` | `30` | Log Analytics retention |
| `acme_server_url` | Let's Encrypt | Front Door refuses certificates of the staging service |

A change of the container size, the replica numbers or a variable needs an apply
**and then a run of the app pipeline**, because the scripts start the containers.
The run can use the same commit. Every run makes a new release.

After the first `terraform init` on your computer, create and commit the provider
lock file, so every run uses the same versions:

```bash
terraform -chdir=iac init -backend=false
terraform -chdir=iac providers lock \
  -platform=linux_amd64 -platform=darwin_arm64 -platform=windows_amd64
git add iac/.terraform.lock.hcl
```

### 4.6 Choose the platform: Container Apps or AKS

The switch is the field **Compute platform** when you run the iac pipeline by
hand:

| Value | Meaning |
| --- | --- |
| `aca` | Both regions run on Azure Container Apps |
| `aks` | Both regions run on Azure Kubernetes Service |
| `keep` | Stay on the platform that exists. This is the default |

- **There is no mixing.** It is one switch for both regions. Terraform builds only
  the chosen platform.
- **The first run must choose.** With `keep`, the plan stops and asks. Nothing is
  built by default.
- **Later runs keep the choice.** A push and the weekly run use `keep`.
- **The other pipelines need no choice.** They ask Azure which platform exists, and
  refuse to work if the regions differ after an interrupted apply.

| | Container Apps | AKS |
| --- | --- | --- |
| Good for | One website, small team | Teams that use Kubernetes, more services on one cluster |
| To operate | Nothing below the container | Kubernetes upgrades. Version 1.36 is supported until June 2027 |
| Scaling | Containers | Pods and nodes |
| Cost | Per container and second | Two clusters with at least 3 virtual machines each, and the uptime SLA fee |
| Tools for people | `az` | `az`, `kubectl` and `kubelogin` |

#### Change the platform later

This removes the old platform before the new one serves traffic. **Users see the
maintenance page** from the apply until you switch it off. Plan one hour or more,
and try it in a test environment first.

1. Run the iac pipeline with the new platform and tick **Confirm a platform
   change**. Without the tick, the plan stops.
2. Read the plan. It must not remove a database, cache, gateway or registry.
3. Approve. The job turns the maintenance page on, removes blue and green, and
   applies the plan.
4. Run the app pipeline and approve the switch.
5. Run the maintenance pipeline to show the website again. It refuses while there
   is no live release.

### 4.7 First run

1. Run **iac** by hand and choose `aca` or `aks`. Read the plan, then approve. The
   first apply can take more than one hour.
2. Run **app**. Approve the switch after the standby test.
3. Open the website. Front Door needs up to one hour after the first apply until
   the certificate of the domain works everywhere.

The first push starts the iac pipeline by itself. Its plan stops, because nobody
has chosen the platform yet. Ignore it. The app pipeline also fails until the
infrastructure exists.

If the first apply stops with a missing permission or a certificate error, wait
some minutes and run the pipeline again. It continues where it stopped.

---

## 5. Pipeline 1: infrastructure as code

| Stage | When | What it does |
| --- | --- | --- |
| Validate | Always, also on pull requests | `terraform fmt -check`, `validate`. No Azure access |
| Plan | `main` only | Reads the platform switch and plans with the remote state |
| Apply | `main`, only if there are changes, after an approval | Applies exactly the saved plan |

1. Change files in `iac/`. Open a pull request and merge it.
2. Read the output of the Plan job.
3. Approve the run. An approval that nobody gives ends after about one day.
4. If the job says that the saved plan is stale, another apply ran in between. Run
   the pipeline again.

**Certificate renewal.** The gateways use a Let's Encrypt certificate. The weekly
run renews it 30 days before its end. **Somebody must approve that run.** Without an
approval the certificate ends, and Front Door cannot reach the gateways.

```bash
terraform -chdir=iac output site_url            # public website
terraform -chdir=iac output compute_platform    # aca or aks
terraform -chdir=iac output front_door          # endpoint and id
terraform -chdir=iac output gateway_addresses   # gateway per region
terraform -chdir=iac output database            # writer name and servers
terraform -chdir=iac output cache_hosts         # Redis per region
terraform -chdir=iac output key_vaults          # Key Vault per region
terraform -chdir=iac output registry            # container registry
terraform -chdir=iac output resource_groups     # resource groups
terraform -chdir=iac output static_sites        # maintenance and error pages
```

The live color and the image tags are not Terraform outputs. Use
`sh scripts/bluegreen.sh status`.

---

## 6. Pipeline 2: build and deploy (blue-green)

| Stage | When | What it does |
| --- | --- | --- |
| Test | Always, also on pull requests | Syntax check and unit tests |
| Build | `main` | Builds `app/` and pushes it with the run number as its tag |
| Standby | `main` | Starts the image on the standby color of both regions, waits until it is healthy, checks color **and version** on the test listener |
| Switch | After an approval | Tests the standby again in both regions, then moves the production listeners |

To go back, run the **rollback** pipeline. It starts without an approval.

### What the scripts guarantee

- **A stage can run again.** A region that already has the wanted release is not
  changed. A retry never moves traffic back.
- **The switch moves only the image of its own run.** If a newer run replaced it on
  the standby color, the job stops.
- **Rollback goes to a release, not to a color.** If a newer deployment replaced the
  old image on the standby color, the job deploys the old image there first. That
  takes some minutes.
- **All or nothing.** If the check after the switch fails in one region, all regions
  go back.
- **A bad image stays off the website.** The job fails before any traffic moves, and
  the old version comes back on the standby color if there was one.
- **Enough capacity.** The standby color gets at least as many containers as the
  live color before the switch.
- **No lost change.** Azure refuses a gateway change if somebody else changed the
  gateway in between. The job then stops without a change.

A change of an Application Gateway usually takes less than a minute. Both colors
run all the time, so users do not notice it.

The old release is saved in the tag `release-previous` of each gateway.

### From a terminal

You need `az` (signed in), `jq`, `curl` and, on AKS, `kubectl` and `kubelogin`.
Your account needs the same roles as the service connection.

```bash
export DOMAIN_NAME=www.example.com
sh scripts/bluegreen.sh status
IMAGE_TAG=<run number> sh scripts/bluegreen.sh deploy
IMAGE_TAG=<run number> sh scripts/bluegreen.sh switch
sh scripts/bluegreen.sh rollback
```

---

## 7. Pipeline 3: maintenance page (manual switch)

It is standalone: it does not wait for a build, a deployment or an apply, and it
works while one of them fails.

1. **Before maintenance:** run the maintenance pipeline. Every path of the website
   shows the maintenance page.
2. **After maintenance:** run it again. The website is back.
3. **To change the page text:** edit `maintenance/index.html` and merge. The pipeline
   uploads the page each time it turns the mode on.

The field **Maintenance mode** can also be `on` or `off`. These do not depend on the
current mode. A run that failed puts the old mode back.

The production rule of each gateway goes to a static website in Azure Storage. The
page does not depend on Container Apps or AKS, so it also works while you change
the platform. Its status is 200 with `Cache-Control: no-store`. A form that a user
sends during maintenance gets the error page instead, because a static website
accepts only GET.

A release during maintenance takes effect for users when the mode goes off.

---

## 8. Error page and status rule

| Condition | Result |
| --- | --- |
| Status 200, 404 or 401 | Sent to the user unchanged |
| Any other status from the app | `302` redirect to `/error?code=<status>` |
| 400, 403, 405, 408, 500, 502, 503 or 504 from the gateway | The gateway shows the error page |
| No gateway answers | Front Door shows the static error page (status 404, or 200 for `/`) |
| Front Door blocks a request | A short block page with status 403 |

`app/handler.js` holds the rule. `/health` is not redirected, so the health checks
see the real status.

---

## 9. Failover: what happens and what you do

### 9.1 Automatic, no action

| Event | What Azure does | Time |
| --- | --- | --- |
| A container stops or fails its health check | Container Apps or AKS starts a new one | About 1 to 2 minutes |
| One availability zone fails | Gateway, containers, PostgreSQL and Redis go on in the other zones | About 1 to 5 minutes |
| Region 1 does not answer | Front Door sends every request to region 2 | About 1 to 2 minutes |
| No region answers | Front Door shows the static error page | About 1 to 2 minutes |
| Redis fails | The app reads PostgreSQL | Immediate |

### 9.2 Check the state

```bash
# Platform, live color, images and maintenance mode of both regions
sh scripts/bluegreen.sh status

# Which server is the primary
sh scripts/db-failover.sh status

# Health of the pools of one gateway
az network application-gateway show-backend-health \
  --resource-group webapp-prod-primary --name webapp-prod-primary-gateway \
  --query 'backendAddressPools[].{pool:backendAddressPool.id,servers:backendHttpSettingsCollection[].servers[].health}'

# Only on AKS
az aks get-credentials --resource-group webapp-prod-primary --name webapp-prod-primary
kubectl -n webapp get deployments,hpa,services
```

### 9.3 Whole primary region failure

What stays up by itself: Front Door, the region 2 gateway, its containers, its
Redis cache, and **reads** from the region 2 database server.

What stops: **writes**, until you promote region 2. Azure does not do this by
itself.

1. Run the **db-failover** pipeline with `promote` and approve. Or, from a terminal:

   ```bash
   sh scripts/db-failover.sh status
   sh scripts/db-failover.sh promote
   ```

2. Check the site: `curl -sS https://www.example.com/api/info`

`promote` accepts data loss: the last writes that did not reach region 2 are gone.
Use it only for a real failure.

The writer name moves by itself. **No DNS change, Terraform run or container restart
is needed.**

To release, roll back or use the maintenance page while region 1 is down, choose
`secondary` in the field **Regions** of the pipeline. In a terminal, set
`REGION_KEYS=secondary`. The home region of the registry is region 1. If the Build
stage cannot reach it, roll back or deploy an image that exists already. The iac
pipeline does not work until region 1 is back.

### 9.4 Planned move of the primary

Run **db-failover** with `switchover`. It moves the primary without data loss.
Writes stop for about 1 to 3 minutes. Both regions must be healthy.

Azure does not keep the standby in another zone when a server changes its role. The
script turns it on for the new primary. If that fails, the job shows a warning.

### 9.5 After the old primary region comes back

1. The old primary comes back as a replica. Check it with
   `sh scripts/db-failover.sh status`. If Azure could not recover it, it must be
   deleted and created again.
2. Run `sh scripts/bluegreen.sh status`. If you released to region 2 only, release
   the same commit to both regions.
3. Optional: run `switchover` to put the primary back. The script always moves it to
   the other region.
4. Read the next Terraform plan with care. It must not replace a database server.

### 9.6 Restore from a backup

Azure backs up the primary all the time. You can restore to any moment of the last
35 days, normally with a loss of 5 minutes at most. That is better than an hourly
backup. A restore always creates a new server:

```bash
# Any moment, in the region of the primary
az postgres flexible-server restore --resource-group webapp-prod-primary \
  --name <new-server> --source-server <server> --restore-time "2026-12-24T10:00:00Z"

# From the copy in the paired region (up to one hour old)
az postgres flexible-server geo-restore --resource-group webapp-prod-secondary \
  --name <new-server> --source-server <resource id of the server> --location westeurope
```

After a promotion, wait for the first backup of the new primary before you rely on
a restore. The copy in the paired region exists only for the server that was created
as the primary.

---

## 10. Cache (Redis)

Each region has its own Azure Managed Redis with a copy in another zone, TLS and a
private endpoint. The app signs in with a key from Key Vault.

```js
const result = await cache.getOrSet(`user:${id}`, 60, async () => {
  const { rows } = await db.read('SELECT * FROM users WHERE id = $1', [id]);
  return rows[0];
});
// result.value is the data, result.cache is HIT, MISS or BYPASS
```

| Endpoint | Result |
| --- | --- |
| `/api/info` | Cached PostgreSQL query, header `X-Cache: HIT`, `MISS` or `BYPASS` |
| `/api/cache` | State of the cache |
| `/health` | Always live, never cached |

- Never cache writes. Use `db.write()`, then let the key expire.
- The cache is per region. A failover starts with a cold cache, which is safe.
- If Redis is down, the site keeps working (`BYPASS`).

---

## 11. Scaling

- `min_replicas` and `max_replicas` set the floor and the ceiling per color per
  region. Average CPU scales between them.
- On AKS, the cluster also adds nodes, up to `aks_max_nodes`.
- Load doubles in the surviving region after a failover.
- On Container Apps, a switch can raise the minimum of the new live color to the
  number that ran before. The next release sets it back.

---

## 12. Database notes

- **Names.** `DB_READER_HOST` is the server of the region. `DB_WRITER_HOST` is the
  writer name, which follows the primary.
- **Synchronous commit.** `synchronous_commit = on`, and the primary has a standby in
  another zone. A commit waits for it. The copy to region 2 is asynchronous.
- **Password.** Terraform creates it with ephemeral values and write-only arguments,
  so it is not in the state or the plan. Both Key Vaults have it.
- **New password.** Raise `db_password_version`, apply, then run the app pipeline at
  once. Until the switch, new database connections of the live containers fail. Do
  it in maintenance mode if you can.
- **`db.write()`** has no caller in the demo. Test it before you depend on it.
- **Protection.** Terraform refuses to delete the servers (`prevent_destroy`). Remove
  that setting by hand if you really want to delete the platform.

---

## 13. Cost warning

Both colors run 4 containers in both regions: 16 at the floor. Add two Application
Gateways with WAF, Front Door Premium, two PostgreSQL servers plus a standby, two
Redis caches with a copy each, and a Premium registry with a copy. On AKS, add two
clusters with at least 3 virtual machines each.

To lower the bill in a test environment, use a smaller `db_sku`, `cache_sku` and
`aks_node_size`. Check the prices in the Azure pricing calculator first.

---

## 14. Troubleshooting

| Symptom | Check |
| --- | --- |
| Plan: "choose the platform first" | Run iac by hand with `aca` or `aks`. See section 4.6 |
| Plan: "the website runs on ..." | You chose the other platform. Use `keep`, or read "Change the platform later" |
| "the regions have different platforms" | An apply did not finish. Run iac again with the platform that you want |
| Every Azure step fails at once | `azureServiceConnection` and `azureServiceConnectionId` in `pipelines/variables.yml` |
| "authorization failed" or 403 from Key Vault or Storage | The roles of section 4.2. New roles need some minutes |
| Apply: DNS challenge fails | `dnsZoneName`, and is the domain really delegated to Azure DNS? |
| Apply: the size is not available | Choose another region, `db_sku` or `aks_node_size` |
| Apply: saved plan is stale | Run iac again |
| Website: certificate or 404 error of Front Door after the first apply | Wait up to one hour. Then check the domain in the Front Door profile |
| Deploy: "did not become healthy" | The job log shows events. Logs are in Log Analytics |
| Deploy: every attempt is a timeout | The agent uses several addresses. Set `RUNNER_CIDR` for the job |
| Deploy: every attempt is a 403 | WAF log of the gateway in Log Analytics |
| Switch: "standby runs ..., not ..." | A newer run replaced the image. Approve that run |
| "the gateway refused the change" | Another change ran at the same time. Run the stage again |
| `/api/info` redirects to `/error?code=500` | Database problem: `sh scripts/db-failover.sh status` |
| Slow reads, `X-Cache: BYPASS` | `/api/cache`, and the Redis key in Key Vault |
| Writes fail after a region failure | Did `promote` run? See section 9.3 |
| A rule `ci-...` is left in `<stack>-gateway` | A job was killed. Remove the network rule by hand |
