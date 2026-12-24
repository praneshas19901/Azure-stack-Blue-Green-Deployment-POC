# Solution Requirements (Azure)

This document outlines the mandatory architectural, infrastructure, and CI/CD requirements for the Node.js web application solution on Azure. It is the Azure version of the AWS solution. Section 5 shows where each requirement is implemented, and section 6 lists the limits that need acceptance.

---

## 1. Core Architecture & Hosting

### Compute & Scaling
* **Application:** Node.js website deployed on **Azure Container Apps or Azure Kubernetes Service (AKS)**, the Azure equivalents of ECS and EKS.
* **Platform switch:** The user chooses Container Apps **or** AKS before the IaC pipeline builds anything.
  * It is one switch for the whole installation. Mixing is not allowed: both regions always run on the same platform.
  * There is no silent default. Without a choice, the first IaC run must stop.
  * Later runs keep the chosen platform. A change needs an extra confirmation.
  * All other requirements in this document apply to both platforms.
* **Multi-Region Setup:** Deployed across **2 separate Azure regions** for high availability.
* **Scaling:**
  * Minimum of **4 containers per region** for the live color. The standby color has the same minimum.
  * The IaC pipeline must support scaling out to additional containers as needed.

### Networking, Security & Edge
* **Load Balancing:** Connected via an **Azure Application Gateway** in each region.
* **Security:** Protected by **Azure Web Application Firewall** at the gateways and at the edge.
  * The gateways must accept traffic only from this Front Door, health checks and approved networks.
* **CDN:** Fronted by **Azure Front Door** (Azure native CDN).
* **SSL/TLS Certificates:** Certificates must be provisioned and baked directly into the Infrastructure as Code (IaC) pipeline.

### Data & Caching Layer
* **Database:** **PostgreSQL** configured with a **Primary and Secondary** setup across the 2 different regions.
  * **Replication:** Must support **synchronous commit** capability (see section 6).
  * **Backups:** Automated backups at least **every hour**.
  * **Credentials:** The password must not be in code, pipeline variables or Terraform state, and must be available in both regions.
* **Caching:** A **Redis cache layer** deployed on top of the PostgreSQL setup to cache queries and frequently accessed data, improving database response times.

---

## 2. High Availability & Disaster Recovery
* **Regional Failover:** A failure of Azure services in one region (including database, compute, gateway, etc.) must not take the site offline; the website must continue running at **100% availability** from the surviving region (see section 6).
* **Operations during a failure:** Database promotion, rollback and the maintenance switch must work from the surviving region, without the Terraform state.

---

## 3. Error Handling & Maintenance Mode

### Custom Error Handling
* **Status Code Logic:** Implement routing/error-handling logic such that any HTTP status code **other than `200`, `404`, or `401`** automatically redirects to a custom error page.
* The error page must also be shown when no region can answer.

### Manual Maintenance Page
* **Hosting:** Static web app solution hosted on Azure (Azure Storage static website).
* **Control Mechanism:** Managed at the **Application Gateway level** via a dedicated, user-controllable pipeline.
  * **First run:** Switches traffic to the maintenance page.
  * **Rerun (Toggle):** Switches traffic back to the live website.
* The page must answer on every path, must not be cached, and must not depend on the compute platform.

---

## 4. CI/CD Pipelines (Azure DevOps)
All pipelines must be built to run in **Azure DevOps**.

General rules:
* The pipelines sign in with workload identity federation. No stored passwords or keys.
* An infrastructure change reaches Azure only after an approval of the reviewed plan.
* An infrastructure apply must not change the live color, the running images or the maintenance mode. The only exception is a confirmed change between Container Apps and AKS.
* A failed job can be retried without moving traffic in the wrong direction.

### 1. Infrastructure as Code (IaC) Pipeline
* Must offer the Container Apps or AKS switch (section 1).
* Provisions all core Azure infrastructure (Container Apps or AKS, Application Gateway, WAF, Front Door, PostgreSQL, Redis, certificates).
* Must include parameters/options to scale out the containers (minimum 4 per region).
* Must provision the Blue-Green deployment resources (backend pools and gateway listeners).

### 2. Application Deployment Pipeline
* **Trigger:** Builds and deploys from the `main` branch, to the platform that the IaC pipeline built.
* **Strategy:** **Blue-Green deployment** using:
  * **Two backend pools:** `blue` and `green`. One is live, the other is the standby. The roles change with each release.
  * **Two gateway listeners:** Production Listener and Test Listener.
* **Test before traffic:** The new image must pass a check of its version on the Test Listener in both regions before production traffic moves.
* **Rollback:** Returns to the release that was live before the last switch, also when a newer image is already on the standby.

### 3. Maintenance Mode Pipeline
* A small, standalone pipeline to toggle the gateways between the live application and the static maintenance page. It must not depend on a build, a deployment or an apply, and it must work the same on both platforms.

---

## 5. Implementation Status

"Implemented" means that the code is in this repository. It has not been deployed to Azure yet, so the last column shows what to confirm on the first deployment.

| Requirement | Where | Status | Confirm on Azure |
| --- | --- | --- | --- |
| Platform switch, no mixing | `pipelines/iac.yml`, `scripts/choose-platform.sh`, `iac/compute.tf` | Implemented | The plan shows only the chosen platform |
| Container Apps, 4+ containers | `iac/modules/aca`, `aca/web.jq` | Implemented | Replica count in both regions |
| AKS, 4+ pods | `iac/modules/aks`, `k8s/web.yaml` | Implemented | Pod count in both regions |
| Scale out | `max_replicas`, `aks_max_nodes` | Implemented | Load test |
| Gateway and WAF per region | `iac/modules/gateway` | Implemented | WAF logs in both regions |
| Gateways closed for direct access | `iac/modules/network`, `iac/modules/gateway` | Implemented | A direct request times out, one without the Front Door header gets a 403 |
| CDN and edge WAF | `iac/modules/edge` | Implemented | Failover of pages and of `/api/*` |
| Certificates in IaC | `iac/main.tf`, `iac/modules/edge` | Implemented | The first renewal, about 60 days later |
| PostgreSQL primary and secondary | `iac/modules/database` | Implemented | Reads in region 2, writes from both regions |
| Synchronous commit | Standby in another zone, `synchronous_commit = on` | Partly, see section 6 | |
| Backups at least hourly | Continuous backup of Flexible Server, copy in the paired region | Implemented | A test restore |
| Database credentials | Key Vault in both regions, write-only arguments | Implemented | The password is not in the state |
| Redis cache | `iac/modules/cache`, `app/cache.js` | Implemented | `X-Cache: HIT` on `/api/info` |
| Regional failover | Front Door, `scripts/db-failover.sh` | Partly, see section 6 | Failover exercise |
| Error page rule | `app/handler.js`, `iac/modules/gateway`, `iac/modules/edge` | Partly, see section 6 | A blocked request |
| Maintenance page and toggle | `pipelines/maintenance.yml`, `scripts/maintenance.sh` | Implemented | Toggle on and off |
| IaC pipeline | `pipelines/iac.yml` | Implemented | First apply |
| Blue-green pipeline | `pipelines/app.yml`, `pipelines/rollback.yml` | Implemented | Deploy, switch, rollback |

### Checks done so far

| Check | Result |
| --- | --- |
| Terraform format, and arguments against the azurerm 5.16 provider definitions | Passed |
| Pipelines against the Azure Pipelines schema, YAML and shell linters | Passed. The schema cannot check template expressions |
| Deploy, switch, bad image, rollback, maintenance, region outage and platform switch, on Container Apps and on AKS | Passed with a mock of Azure |
| Options of every Azure CLI command against Azure CLI 2.94 | Passed |
| Kubernetes objects against the 1.36 schema | Passed |
| Database failover script | Passed with a mock |
| Unit tests of the application | Passed |
| `terraform validate`, `terraform plan` and the image build | **Not done yet.** The first pipeline run does them |
| A run in Azure DevOps or on Azure | **Not done yet** |

---

## 6. Limits That Need Acceptance

The requirement owner must accept these limits or change the design.

1. **Synchronous commit across regions.** Commits are synchronous between two zones of the primary region. The copy to the second region is asynchronous. A sudden loss of the primary region can lose the last writes.
2. **100% availability.** No Azure service promises 100%. After the loss of region 1:
   * Pages and reads continue from region 2 after about 1 to 2 minutes.
   * **Writes stop until a person approves the `promote` run of the db-failover pipeline.** This is manual on purpose, because it can lose data.
3. **Certificate renewal needs an approval.** The gateway certificate is renewed by the weekly IaC run. If nobody approves it within 30 days, the website goes down. A certificate from a paid authority in Key Vault would avoid this.
4. **Error page at the edge.** Front Door cannot show a custom page for every error of its own. A request that the edge WAF blocks gets a short block page. When no region answers, the error page has the status 404 instead of the real one.
5. **Change between Container Apps and AKS.** Users see the maintenance page from the apply until the next release. Plan one hour or more.
6. **New database password.** Requests that need a new database connection fail from the apply until the next switch.
