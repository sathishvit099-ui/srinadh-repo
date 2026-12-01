# EaaS: costs and recommended next steps

The current version of EaaS is standalone: every app has its own network and services, and nothing connects to or
changes an existing network. That keeps the sandbox test and the demo simple. This page shows what an app costs in that
form and what we recommend after approval: join the organisation's existing hub and share the expensive services per
tier.

## 1. What one app costs today

Pay-as-you-go list prices in US dollars for East US, from the Azure Retail Prices API on 2026-11-14, for 730 hours a
month, without reservations, savings plans, Hybrid Benefit or enterprise discounts.

| Tier (one app) | Idle, deployed | With light usage | Notes |
|---|--:|--:|---|
| uat | $1,328 | $1,470 | $1,082 and $1,220 if the three VMs run only on workdays |
| prod | $4,019 | $4,178 | everything runs around the clock |

- **Almost all of it is fixed.** Light usage adds only $142 in uat and $159 in prod.
- **Included:** every resource of the app and the resource groups Azure creates for it, VM backup storage, and the
  Defender plans of a real tier subscription ($127 in uat, $175 in prod; a sandbox has none).
- **Not included:** dev and qa, the Application Gateway (built by hand), Power BI (the organisation's existing Fabric
  capacity), data growth and egress beyond the light figures, licences outside Azure, taxes and support.
- An earlier estimate of about $1,720 (prod) and $275 (uat) counted only the fixed platform fees, including a Fabric F2
  ($263) that is no longer deployed. Without it, the same items cost $1,456 (prod) and $272 (uat) today; the rest of the
  bill is VMs, AKS nodes, databases, private networking, Defender and backup.

**What drives the cost**

| prod item | $/month | uat item | $/month |
|---|--:|---|--:|
| Service Bus Premium (needed for private endpoints) | 677 | AKS (Standard tier, 2 nodes) | 253 |
| SQL Server VM with a pay-as-you-go Standard licence | 511 | SQL Server VM (Developer edition) | 219 |
| Azure SQL, zone-redundant, never pauses | 426 | Windows VM | 157 |
| AKS (Standard tier, 3 nodes in 3 zones) | 350 | VPN gateway without a connection | 153 |
| Front Door Premium | 330 | Defender plans | 127 |
| PostgreSQL with zone-redundant high availability | 270 | | |
| App Service, 2 x P1v3 | 226 | | |
| Bastion Standard | 212 | | |
| VPN gateway without a connection | 153 | | |
| 19 private endpoints | 139 | | |

## 2. Recommended next step after approval: join the existing hub

Make the uat and prod app networks spokes of the organisation's existing hub network, and share the expensive services
once per tier instead of buying them per app. dev and qa stay standalone.

| Today, per app | After the change |
|---|---|
| a VPN gateway in every uat and prod app | the hub's existing VPN or ExpressRoute gateway, through peering with gateway transit |
| the app's own DNS | the hub firewall's DNS proxy (or resolver) as DNS server |
| 19 private DNS zones in every prod app | the organisation's central private DNS zones |
| a Bastion in every prod app | the hub's Bastion |
| a Front Door profile in every uat and prod app | one Front Door profile per tier, with an endpoint per app |
| a Service Bus Premium namespace in every prod app | one shared Premium namespace in prod, with each app's own queues and topics |
| Power BI | already uses the existing Fabric capacity: nothing per app |

Everything else stays in the app's own resource group: the VNet with its NAT gateway, Key Vault, VMs, databases, AKS,
Container Apps, App Service, Functions and the rest. Internet traffic keeps leaving through the app's own NAT gateway.

**Saving per app per month, at 10 apps per tier** (fixed platform fees only):

| Tier | Fixed fees today | With the hub | Saving | Total per app after |
|---|--:|--:|--:|--:|
| uat | $272 | $84 | about $188 | about $1,140 |
| prod | $1,456 | $177 | about $1,279 | about $2,740 |

- prod saves about a third of its cost: Service Bus $609 (shared at one messaging unit), Front Door $297, Bastion $215,
  and the VPN gateway with its IP $157. The central DNS zones save up to $9 more. uat saves the VPN gateway and most of
  its Front Door fee.
- The shared Service Bus namespace autoscales to at most 2 messaging units; each extra unit adds $68 per app at 10
  apps. If the network team manages spokes with Azure Virtual Network Manager and charges it back, add $15 per app.
  Peering traffic ($0.01 per GB each way) is not included.
- It also lifts the private DNS zone limit (about 50 prod apps per subscription today) and cuts the public IP addresses
  per app from 2-3 in uat and 3-4 in prod to 1-2 (public IPs and vCPUs are the quotas that run out first).

**Trade-offs**
- One shared failure and change domain per tier: a hub change (DNS, routing) reaches every app, and the shared Front Door
  (10 endpoints per Standard profile, 25 per Premium) and Service Bus namespace (5,000 connections) have shared limits.
- A new app waits for the network team's steps (peering, DNS records, return routes) unless those are automated.
- Peered spokes become reachable from the hub and from on-premises, so the app NSGs need an explicit deny rule.
- If on-premises advertises a default route, it would override the app's NAT gateway; that needs an agreed override.

**If the hub cannot take EaaS spokes,** EaaS can build its own small hub per tier (Bastion, central DNS zones, an
optional VPN gateway) with most of the same savings, but without the organisation's firewall and on-premises routes.

**Plan:** confirm the conditions below with the network team, then pilot one uat app and one prod app before moving
the others. The change touches about 20 files; existing apps need a one-time clean-up (remove their VPN gateway, then
switch their DNS once the records exist).

**Test on the pilot apps before rollout** (these behaviours are undocumented or not yet verified):
- a redeploy of a peered app network keeps the hub-created peering connected, also when Azure Virtual Network Manager
  manages the peerings (the owner's rule: a redeploy never removes what the network team adds);
- the 0.0.0.0/0 override keeps internet traffic on the app's NAT gateway for every subnet type (App Service, Functions,
  Container Apps, AKS, Databricks), while on-premises ranges still use the hub gateway;
- the switch to the hub DNS, and name resolution of the private endpoints through the central zones;
- the prod AKS private cluster behind the hub DNS;
- the new NSG deny rule together with the load-balancer probes and the AKS nodes;
- two apps deploying to the shared Front Door profile or Service Bus namespace at the same time;
- a clean-up with the peering in place (and with Virtual Network Manager, the order of removing the network from its
  group, the peering and the network).

## 3. The rule for the existing network

The owner's rule: **never change the existing network; reuse what exists.**

- **EaaS never creates, changes or deletes** anything in the organisation's network: the hub network and its peerings,
  the VPN and ExpressRoute gateways, the Azure Firewall with its rules and DNS proxy, the hub route tables, the central
  private DNS zones and their records, the hub Bastion, and the IP plan.
- **EaaS creates only in its own tier subscriptions:** the app network with its subnets, NSGs and NAT gateway, at most
  its own side of a peering, and its network's DNS setting. It refers to existing resources by ID only, configured once
  per tier by setup.
- **The network team does the hub side:** the hub-side peering with gateway transit, firewall rules and return routes,
  Bastion access, and the DNS records of the prod private endpoints. With the change, the deploy summary will also print
  what they need: the network ID, its address range, and each private endpoint's FQDN and IP. Today it shows only the
  address range and the NAT IP.
- **Front Door and Service Bus:** using an existing organisation profile or namespace would mean changing it, so EaaS
  creates its own shared one per tier, unless the owner is allowed to use an existing one.
- **Address ranges:** the network team allocates one block per tier from the organisation's IP plan; today's ranges
  (10.16.0.0/12 to 10.64.0.0/12) are placeholders and may overlap existing ones.

**To confirm with the network team first**
- Which hub the uat and prod spokes join, and whether it is a hub network or a Virtual WAN hub. Earlier platform code
  suggests an ExpressRoute gateway, an Azure Firewall used as DNS proxy, central private DNS zones and a Standard
  Bastion; they must confirm it.
- Headroom on the hub gateway: each prod app adds roughly 30 VMs and private endpoints behind it.
- Peering by fixed membership or by hand, never by tag: app admins can set tags.
- Whether on-premises advertises a default route to the spokes.
- The IP blocks per tier, and who registers the prod DNS records and how fast.
- Any charge-back: peering traffic, firewall data, Virtual Network Manager, a larger gateway.

## 4. Other recommendations

| Recommendation | Why | Effect per app per month |
|---|---|---|
| Request quota per tier subscription and region before onboarding: public IPs (100), vCPUs (100 or more; prod 200 or more), AKS clusters, Azure OpenAI tokens | the defaults (for example 10 public IPs and 20 vCPUs per region) fit only one or two apps | avoids failed deploys |
| Agree the IP plan with the network team before any VPN connection or peering | overlapping ranges cannot be peered without rebuilding the app | - |
| Access model: PIM groups per tier (admin, optional reader) with activation policies; a role-assignable prod admin group with approval; quarterly access reviews; a monthly review of subscription-scope role assignments | access is deferred today; the deploy identity can grant its allowed roles anywhere in its subscription | - |
| A delete lock on each prod app's resource group after its first deploy | the clean-up workflow then refuses to remove it | - |
| One-year reservations or savings plans for always-on compute, bought at platform level | VMs, AKS nodes, App Service and PostgreSQL run around the clock | about $73 (uat) and $355 (prod) with reservations |
| Azure Hybrid Benefit, if Windows Server and SQL Server licences with Software Assurance exist | removes the Windows and SQL Server licence charges | about $134 (uat) and $426 (prod) |
| Keep uat VMs to working hours | the 19:00 UTC shutdown exists; nobody needs to restart them at night | about $245 (uat) |
| Decide whether to keep the per-app VPN gateways before a connection exists | they cost money with no connection; the matrix lists them | $157 per uat and prod app |
| A Cost Management budget per tier subscription, with alerts | budgets are not in the code | - |
| A complete What-If preview: build resource names and conditions from the request instead of other modules' outputs | What-If skips most modules today and lists them as `not analysed`; deploys are not affected | - |
| Fabric: confirm the existing capacity's size and admins | below F64, every Power BI viewer needs a Pro or Premium Per User licence | - |
| Later hardening when the budget allows: Logic Apps Standard for private workflows, Azure Monitor Private Link, Container Insights in prod, VNet flow logs, Databricks front-end Private Link, an immutable backup vault | closes the remaining public endpoints and gaps listed in [SECURITY.md](SECURITY.md#accepted-exceptions) | adds cost |

Not recommended: Service Bus Standard in prod (saves $675 per app, but reopens a public endpoint against the prod
private-only rule) and Front Door Standard in prod (saves $295, but loses the managed WAF rules and Private Link).
