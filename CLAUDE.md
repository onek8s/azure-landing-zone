# OneK8s landing zone - notes for Claude sessions

The shared working notes for all OneK8s repos are in `onek8s/aks-terraform/CLAUDE.md`. Read that first.

This repo builds the tenant foundation (ALZ, hub, management, deployment identities) and the AKS
policy assignments (`stacks/aks-policy`). It holds **no AKS clusters**: the old
`stacks/aks-stateless-cell` and `stacks/aks-environment` were removed on purpose - clusters and their
shared resources live in aks-terraform. `docs/design-mapping.md` maps the design's requirements to
the code across all repos; keep it current when a decision changes. `docs/traffic-flows/<spoke>/` holds the **generated**
traffic flow pages (design section 5.3): a Mermaid picture per application namespace and per isolation zone, written by
aks-ai-agents' `aks-agent docs traffic` (aks-terraform workflow `Traffic flow docs`) from the rule files in
`stacks/platform-extensions/firewall-applications/`, the cell tfvars, the applications' Flux configuration and the fleet's
allow-lists - never edit them by hand; regenerate them after a change to a rule file.

**Policy `h2c-upstream` (2026-10-18, design D69/D70; deny since 2026-10-19, D82):** every port of every Service in an application namespace
(the `kubernetes_excluded_namespaces` left out) declares `appProtocol: kubernetes.io/h2c`, so the zone gateway speaks
HTTP/2 to the pod, never HTTP/1.1. Stateless clusters only: boot-log's busybox Service (HTTP/1.1) runs in the stateful one.
The one exception is named, not left to the namespace exclusions (2026-10-19, design D78): `exemptServices =
["flux-system/webhook-receiver"]` - notification-controller's Service behind the platform gateway's `/hook/` route, which
GitHub's webhook deliveries reach over HTTP/1.1 (`<namespace>/<name>`; the definition's default is `[]`) - and since
2026-10-19 `default/kubernetes`, the API server's own Service.

**Policy `gateway-tls` removed (design v5.0, the user):** App Routing's Istio
cannot refuse HTTP/1.1 or TLS 1.2 on a listener, so there is nothing to read back; `h2c-upstream` stays (HTTP/2 to the pod).

**Deployment safeguards' mutation report (2026-10-19, #99):** the built-in initiative's one warn-only member,
`printMutationsAnnotations`, reports every pod carrying Gatekeeper's `gatekeeper.sh/mutations` annotation as
non-compliant ("resource was mutated by platform mutation") - every application pod, since the platform's zone,
architecture and spot mutations change them on purpose (design 2.3, R8). The assignment sets
`effectForWarnOnlyPolicies = Disabled`; the mutations stay (placement cannot be injected without a mutation or a
second admission engine, R15) and the validations check what they wrote. Its stale results left Azure Policy's
compliance data by 2026-10-20 (`az policy state list` with Lab admin: none for `aks-dev-k8s-deployment-safeguards`).

**ALZ assignments (2026-10-19, the user):** only those for what the AKS platform runs on stay assigned; Defender for
Cloud / Endpoint is not used (a third-party security tool, design D81) - its assignments are removed, Defender for
Storage is `Disabled` inside `Enforce-GR-Storage0`, and Defender for Cloud's own `SecurityCenterBuiltIn` assignment
(created outside Terraform per subscription) was deleted with aks-terraform's Lab admin; delete it again if it
reappears. Non-AKS build tenant resources (bootstrap state, management and hub subnets, labfw) are exempt from the
platform guardrails in `stacks/platform-extensions/main.policy.exemptions.tf`. Key Vault purge protection is assigned
in prd only. The user's rule: **every policy goes to Deny (enforcement `Default`) once it shows 0 non-compliant
resources** (D82): ALZ assignments in `accelerator/config/policy-deny.yaml` (then `scripts/update-policy-enforcement.sh`,
`scripts/sync-platform.sh`), AKS rules in `kubernetes_deny`. An assignment that evaluates nothing waits until it has.

**Exposure at the zone level only (design v5.3, 2026-12-04, the user):** one hub Firewall and one child Firewall Policy
for every environment (`firewall_environments`, the child named `afwp-hub-int-germanywestcentral` in the lab -
`firewall_child_policy_name` - so labfw's policy was never replaced), rule collection group `rcg-aks-<env>`, rule files
in `firewall-applications/<env>/`. A zone's exposure is its name's first part: the corporate network reaches the
`int-` zones' gateways; the parent's `exposure-guard-rails` deny every `ext-` zone the corporate network and the
`int-` zones. `stacks/aks-policy` has no `exposure`; `k8s-internal-load-balancers` leaves out the `ext-` zones'
gateway namespaces and `platform-gateway`.

**Firewall log summaries (2026-10-20, design D84):** `modules/firewall-log-summaries`, wired in
`stacks/platform-extensions/main.labfw.logs.tf` (`labfw.log_analytics.summaries`, on by default): three summary rules on
labfw's workspace `log-labfw-germanywestcentral` - `firewall-denied-flows` -> `FirewallDeniedFlows_CL` and
`firewall-rule-hits` -> `FirewallRuleHits_CL` (60 min bins, 90 days), `firewall-zone-traffic` ->
`FirewallZoneTraffic_CL` (1440 min, 395 days); the tables are Terraform's (created ahead, `ignore_changes = [column]`
for the rules' own `_Rule*`/`_Bin*` columns), the run log goes to `LASummaryLogs` (diagnostic setting `SummaryLogs`).
Every `SourceIp` is attributed to `Environment`/`Zone` from `firewall_environments` (zones, then `system`, `shared`) and
the build tenant's `management`, `client`, `vpn`, `hub` (else `other`) - a new zone is attributed from its first flow.
The egress agent still reads the raw `LabfwFirewallLog_CL`. A bin is aggregated after it closes plus about 3.5 min to
10 % of the bin: the hourly tables show a denial 1-2 h later, the daily one the next day. API version
`summaryLogs@2025-07-01` (the newest in azapi 2.13's schema).
