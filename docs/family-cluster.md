# Family cluster

A single-node k3s on romeo where family members host their own apps,
sandboxed from romeo and from each other. They talk to it through a hosted
MCP server and a small `fam` CLI; deploys are GitOps through Forgejo Actions
and land in under 30 seconds.

Status: **phase 1 (platform floor) and phase 2a (FamilyApp controller) are
written and VM-tested; nothing is enabled on romeo yet.** Module:
[`modules/nixos/familyCluster`](../modules/nixos/familyCluster), controller:
[`pkgs/fam`](../pkgs/fam), test: `nix build .#family-cluster-test -L`.

Measured in the VM test: first deploy of an app 4.2 s from apply to live,
an update 2.2 s, and 150/150 requests answered 200 while it rolled out.

## Why this shape

- **Threat model.** Unlike [bwnelson's container](guest-container.md), these
  apps face the internet, so the adversary is whoever pops a tenant's app, not
  the tenant. Every tenant pod runs under gVisor and the network is
  default-deny; the shared host kernel is never one syscall away.
- **Limited technology on purpose.** Tenants describe an app in one
  `deploy/app.yaml`; our controller turns it into Kubernetes objects. They
  never write Deployments, Services or Ingresses themselves.
- **Everything about a tenant is declared in Nix** (`tenants.<name>`), so
  onboarding is a nix-config commit.

## Flow

```
git push main (their repo on git.bcnelson.dev)
  -> Forgejo Actions job (tiny image) runs fam-deploy: OIDC token + sha -> famd
  -> famd: git fetch (persistent clone), BuildKit (per-tenant, warm cache)
           -> local registry on romeo -> apply FamilyApp (image@digest)
  -> controller renders Deployment/Service/Ingress/..., rolls out
  -> job goes green when the app answers on its URL; commit status "fam/live"
```

- Git is the only way to change desired state. Rollback = revert commit
  (digest reused, no rebuild). Config-only changes skip the build.
- Deploy budget (warm, code-only change): ~12-25 s. Cold builds and dependency
  changes take as long as npm/pip/cargo take.

## Interfaces

- **Hosted MCP (`famd`, public at mcp.apps.nel.family).** OAuth 2.1; famd is
  its own authorization server and delegates login to Authentik. The tenant
  comes from the token, never from tool arguments. Kubernetes calls use
  impersonation as `tenant-<name>`, so namespace RBAC stays the boundary.
  Writes are commits; ops (logs, exec, restart, db_query) are direct.
  Secrets are never accepted as tool input: `secret_request` returns a
  one-time link.
- **`fam` CLI (Go, cross-platform), local things only:** `login`, `clone`
  (clone + git credential helper + agent config), `setup` (register the MCP
  server with Claude Code / Codex / Desktop), `secret set`, `update`,
  `doctor`. Git credentials are short-lived Forgejo OAuth tokens fetched from
  famd on demand. Server enforces a minimum CLI version.

## Phases

1. **Platform floor** (done, VM-tested): k3s, gVisor RuntimeClass, Traefik
   behind nginx, admission policies, per-tenant namespace/quota/netpol/RBAC,
   host firewall for pod -> host.
2. a. **FamilyApp CRD + controller** (done, VM-tested): see below.
   b. OIDC (Authentik for humans, Forgejo Actions for CI as
   `tenant-<name>-deploy`) via structured authentication config; the
   reusable deploy workflow; the template repo.
3. famd: build service (per-tenant rootless BuildKit), local registry,
   fam-deploy, MCP server, `fam` CLI v1.
4. Observability: a multi-tenant Loki (whiskey's has `auth_enabled = false`,
   so it can't be shared), prom-label-proxy, per-tenant Grafana orgs, ntfy
   alerts.
5. Extras: `fam shell`/`port-forward`/`dev`, preview deploys, offsite
   backups.

## What phase 1 guarantees (and the test checks)

| Rule | Enforced by |
|---|---|
| Tenant pods run under gVisor | ValidatingAdmissionPolicy `fam-tenant-pods` |
| No API credentials in tenant pods | same policy |
| No host namespaces / hostPath / privileged | Pod Security `baseline` (enforce), `restricted` warns |
| Services are ClusterIP, no externalIPs | `fam-tenant-services` |
| Ingress hosts are `<app>-<tenant>.<domain>` or the tenant's `extraHosts`; no Traefik annotations | `fam-tenant-ingresses` |
| Egress: internet + own namespace + DNS only | NetworkPolicies per tenant (`blockedNetworks`) |
| Pods can't open connections to romeo except API/kubelet | `nixos-fw` rules on `cni0` |
| Traefik (internet-facing) reaches only tenant pods + API | NetworkPolicy `traefik-egress` |
| All pods share a fixed memory budget | kubelet `systemReserved` + `enforceNodeAllocatable` |
| Tenants read their namespace, exec/logs, delete pods; nothing else | ClusterRole `fam-tenant` bound to group `tenant-<name>` |

## The FamilyApp controller

`fam-controller` (pkgs/fam) runs on the host as the `fam-controller` service
account -- not cluster admin -- and turns each FamilyApp into a Deployment,
Service, Ingress and volume claims. Tenants never write those objects; the
admission policies still check what the controller writes.

- **Who writes FamilyApps:** only group `tenant-<name>-deploy` (CI). Humans in
  `tenant-<name>` can read them. Git is the way to change what runs.
- **Ready condition** (`kubectl get fa`): `RollingOut` -> `WaitingForIngress`
  -> `Live`, or `RolloutFailed` / `Invalid` / `Paused`. Its
  `observedGeneration` tells a waiter whether it describes the spec it just
  applied. `status.rolloutSeconds` times each generation;
  `fam_rollout_seconds` on 127.0.0.1:9480 is the histogram.
- **Live** means the new pods are ready *and* the app answers 2xx/3xx at
  `healthPath` through Traefik with its Host header. Traefik's own 404 for a
  route it has not loaded does not count.
- **Fails fast:** CrashLoopBackOff, image errors, OOMKilled, unschedulable and
  quota denials surface within seconds, with the reason, while the old
  version keeps serving (maxUnavailable 0).
- **No 502s on rollout:** pods sleep 5 s in preStop so Traefik (throttle
  500 ms) moves off them before they stop.
- **Volumes:** apps with volumes use Recreate (two copies on one SQLite file
  corrupt it), and claims are not owned: deleting an app keeps its data.
- **Known lag:** kube-router adds a new pod to its namespace's policy sets
  ~0.1 s after it is Ready, so a pod's very first connection to a sibling
  (e.g. its database) can be refused. Apps should retry at start-up.

## Before enabling on romeo

- `/var/lib/rancher` sits on romeo's ext4 root: images and local-path volumes
  would land there. Mount a ZFS dataset (`vault/data/level4/k3s`, with a
  quota) there first; replace local-path with OpenEBS ZFS-LocalPV in phase 2.
- `reserved.memory` default (64Gi) leaves ~32 GB for pods on romeo's 96 GB.
- DNS: `*.apps.nel.family` CNAME -> `h.b.nel.family` in `main.tf`, and a
  wildcard cert (`nginx.acmeHost`).
- Removing a tenant from Nix does not delete its namespace (k3s only
  applies manifests): `kubectl delete ns t-<name>` afterwards.
