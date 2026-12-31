# Family cluster

A single-node k3s on romeo where family members host their own apps,
sandboxed from romeo and from each other. They talk to it through a hosted
MCP server and a small `fam` CLI; deploys are GitOps through Forgejo Actions
and land in under 30 seconds.

Status: **built and VM-tested end to end; enabled on romeo for one tenant
(`bclab`, bcnelson).** Module:
[`modules/nixos/familyCluster`](../modules/nixos/familyCluster), Go code:
[`pkgs/fam`](../pkgs/fam) (`fam`, `famd`, `fam-controller`, `fam-deploy`),
romeo's settings and the tenant list:
[`nixos/romeo/services/family-cluster`](../nixos/romeo/services/family-cluster),
test: `nix build .#family-cluster-test -L`.

Measured in the VM test: a cold build and deploy 17.8 s from upload to
live, a config-only change 11.8 s, a warm rebuild 14.9 s; 150/150 requests
answered 200 while an update rolled out.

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
git push main (a repo in the tenant's org on git.bcnelson.dev)
  -> Forgejo Actions job on the `family` runner (romeo, fixed image) runs
     fam-deploy: the commit (git, by SHA) + an Actions OIDC token -> famd
  -> famd: checks the token (org = tenant, main), builds in the tenant's own
     BuildKit (gVisor, warm cache), pushes to the cluster registry, applies
     the FamilyApp as tenant-<t>-deploy, streams progress back to the job
  -> controller renders Deployment/Service/Ingress/claims, rolls out
  -> the job goes green once the app is Live
```

- Git is the only way to change what runs. Unchanged build inputs reuse the
  image (`ctx-<hash>` tag); config-only changes skip the build.
- A run older than the one already applied is refused (run-number guard).

## Parts

| Part | Where | What |
|---|---|---|
| k3s + guardrails | romeo | gVisor for every tenant pod, admission policies, netpols, quotas, RBAC |
| `fam-controller` | romeo (host) | FamilyApp -> Kubernetes objects; Live = new pods ready, old ones gone, route answering |
| `famd` | romeo, `https://fam.apps.nel.family` | CI deploys, sign-in gateway, OAuth server, MCP server, CLI API, CLI downloads |
| family runner | romeo, user `fam-runner` | Forgejo runner, label `family` (`runner.nix`) |
| general runner | romeo, user `fam-jobs` | Forgejo runner, label `family-ubuntu`: tenants' tests and builds (`runner.nix`) |
| Forgejo side | whiskey (`services/forgejo.nix`) | org per tenant, runner registration, one Authorized Integration per member |
| Authentik side | whiskey blueprints `fam.yaml` | OIDC client `fam` (public, PKCE), group `fam-users` |
| `fam` CLI | family members' computers | `login`, `new`, `clone`, `apps`, `status`, `logs`, `restart`, `mcp`, `doctor` |

## Sign-in for apps (Authentik)

Apps choose in `deploy/app.yaml`: `auth: public` (default), `optional`, or
`required` (optionally `groups: [...]`, `publicPaths: [...]`). Traefik sends
every request through two middlewares on its entrypoint: `fam-strip` deletes
any `X-Fam-*` header the visitor sent, then `fam-auth` (forwardAuth) asks
famd's `/v1/authz` on `192.168.3.7:8492` (reachable only from pods, i.e.
Traefik). famd answers with `X-Fam-User`, `-Email`, `-Name`, `-Groups`
(every Authentik group, comma-separated), empty when nobody is signed in.

- Signing in at all needs Authentik group `fam-users`; an app's `groups`
  narrow that further.
- famd's own session (`fam_sso`, 7 days) lives on fam.apps.nel.family; each
  app gets its own host-only `__fam` cookie, traded for a 2-minute ticket
  signed for that host only. One app can't read or replay another's session.
- Apps get `/.fam/login?rd=`, `/.fam/logout`. Scripts get 401, browsers a
  redirect.
- famd's signing key (ES256) is `/var/lib/famd/signing-key.pem`, created on
  first start. Losing it signs everyone out and nothing else.

## Agents and the CLI

- **MCP**: `https://fam.apps.nel.family/mcp`, streamable HTTP. famd is its
  own OAuth 2.1 authorization server (dynamic client registration, PKCE,
  consent page; sign-in via Authentik). Tools: `platform_guide`,
  `list_docs`, `read_doc`, `search_docs`, `whoami`, `list_apps`,
  `app_status`, `app_logs`, `restart_app`, `data_sources`, `query_data`;
  every docs page is also a
  resource (`fam://docs/<page>`), and prompts `new_app` / `fix_app` start
  the common jobs. The app tools read with
  famd's service account, limited to the tenants whose `members` include the
  caller. Nothing there changes what runs: that is `git push`.
- **Data access** (`data_sources`, `query_data`, `fam data`;
  `internal/data`): famd adds the data helper (`data-image.nix`: sqlite3,
  psql, busybox, a `fam-data` script) to the app's newest running pod as
  an ephemeral container, then execs into it. In the app's own pod because
  that's the only place a SQLite reader shares the app's file locks and
  WAL shared memory (gVisor's are per sandbox); Postgres is then
  127.0.0.1. SQLite opens `-readonly -safe` (no writes, ATTACH, .shell or
  extensions); Postgres gets `default_transaction_read_only` (a guard
  against mistakes, not a lock: `SET` undoes it, and it's the tenant's own
  data). 30s per query, 4 MiB of output, 2000 rows. Postgres must trust
  local connections (password-only ones are reported, not supported).
  famd acts as `fam-data` in `tenant-<name>-data` (ClusterRole
  `fam-tenant-data`: pods get/list, `pods/ephemeralcontainers`, exec), and
  `fam-tenant-ephemeral` admits only the helper image under a `fam-data*`
  name. famd logs who queried what (not the rows). Ephemeral containers
  can't be removed: they go with the pod at the next deploy or restart.
- **CLI**: `curl -fsSL https://fam.apps.nel.family/install.sh | sh` (macOS,
  Linux, WSL), or `irm https://fam.apps.nel.family/install.ps1 | iex` on
  Windows, which asks Windows or WSL: Windows puts fam.exe in
  `%LOCALAPPDATA%\Programs\fam` and on the user's PATH; WSL sets WSL up
  if needed (`wsl --install -d Ubuntu`, elevated; usually a restart and a
  rerun) and runs install.sh inside it. Scripts: `internal/install/`. `fam login` is OAuth with
  PKCE back to 127.0.0.1. Git credentials come from `fam git-credential`:
  an hour-long JWT famd signs (audience `https://git.bcnelson.dev/fam/<user>`),
  which that member's Authorized Integration accepts. Nothing long-lived on
  their computer.
- **Documentation** for family members lives in
  `pkgs/fam/internal/docs/pages/*.md` (tutorials, guides, reference; front
  matter gives title, summary, kind and order). famd serves it at `/docs`
  (HTML, family members only: famd's sign-in cookie or a fam access token),
  `/docs/<page>.md` and `/docs/search.json` (`fam docs`), and through the
  MCP docs tools. Pages write `{{server}}`, `{{domain}}` and `{{forgejo}}`
  for this deployment's addresses. `go test ./internal/docs` checks every
  link and anchor between pages, the placeholders, and that YAML examples
  use only real app settings; `internal/portal` checks the MCP tools page
  lists exactly the tools there are.
- **The guide** agents read first (`platform_guide`, and AGENTS.md in every
  new repo) is `internal/docs/guide.md`, the short version pointing at the
  pages; `fam new` copies `internal/docs/template/`.

## The family runner

Its own user (uid 1011), rootless Podman, a fixed image built by Nix (bash,
git, fam-deploy, CA certs; never pulled), every job together capped by the
user slice. nftables (`inet fam-runner-egress`) lets that user reach famd's
port and DNS on romeo, and the internet; not the LAN, tailnet or romeo's
other ports. Registered globally (Forgejo can't scope a runner to several
orgs); a non-tenant repo that asks for `family` gets the same locked box and
famd refuses to deploy it.

The general runner (`family-ubuntu`) is for everything else tenants run in
CI. Same isolation, its own user (uid 1012), any image, `services:` and
actions/cache, but no Docker socket and no famd. Two jobs at once and 6 GB
for all tenants together; images and caches live on a 40 GB filesystem in
`/var/lib/fam-jobs.img`, so jobs can't fill romeo's root disk. Also global:
any Forgejo account can use it.

## Adding a tenant

1. Put the members in Authentik group `fam-users`.
2. Have each member sign in once at https://git.bcnelson.dev with
   "authentik": that creates their Forgejo account, which step 3 needs
   (forgejo-provision fails for a member without one).
3. Add the tenant to `nixos/romeo/services/family-cluster/tenants.nix` (name:
   no dashes; members: Authentik = Forgejo usernames).
4. Push. whiskey creates the org and their integrations, romeo the
   namespaces and builder.

## What phase 1 guarantees (and the test checks)

| Rule | Enforced by |
|---|---|
| Tenant pods run under gVisor | ValidatingAdmissionPolicy `fam-tenant-pods` |
| No API credentials in tenant pods | same policy |
| No host namespaces / hostPath / privileged | Pod Security `baseline` (enforce), `restricted` warns |
| Services are ClusterIP, no externalIPs | `fam-tenant-services` |
| Ingress hosts are `<app>-<tenant>.<domain>` or the tenant's `extraHosts`; no Traefik annotations | `fam-tenant-ingresses` |
| Egress: internet + own namespace + DNS only | NetworkPolicies per tenant (`blockedNetworks`) |
| Pods can't open connections to romeo except API/kubelet/authz | nftables table `inet fam-pod-to-host` on `cni0` |
| Traefik (internet-facing) reaches only tenant pods + API | NetworkPolicy `traefik-egress` |
| All pods share a fixed memory budget | kubelet `systemReserved` + `enforceNodeAllocatable` |
| Tenants read their namespace, exec/logs, delete pods; nothing else | ClusterRole `fam-tenant` bound to group `tenant-<name>` |
| Ephemeral containers: only the platform's data helper | `fam-tenant-ephemeral`; famd's `fam-data` identity per tenant |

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
- **Volumes:** apps with volumes use Recreate and at most one replica (the
  CRD refuses more: ReadWriteOnce still lets two pods on one node mount a
  claim, and two copies on one SQLite file corrupt it). Claims are not
  owned: deleting an app keeps its data.
- **Health:** an HTTP GET of `healthPath` by default; `healthCheck: tcp`
  (private apps only) probes the port instead, for databases and caches,
  and Live is then a TCP connect through the Service.
- **Service:** port 80 for `http://<app>`, plus the app's own port when it
  differs, so `db:5432` works.
- **One repository per app name:** a deploy refuses an app whose
  `fam.nel.family/repository` annotation names another repository (run
  numbers only compare within one).
- **Known lag:** kube-router adds a new pod to its namespace's policy sets
  ~0.1 s after it is Ready, so a pod's very first connection to a sibling
  (e.g. its database) can be refused. Apps should retry at start-up.

## Operating it

- **nftables is required** (an assertion): kube-router (k3s's network
  policies) restores iptables' whole filter table, which raced reloads of the
  iptables NixOS firewall and left the host dropping everything, ssh and
  loopback included. With nftables the NixOS firewall has its own tables.
- Images and containerd: `/var/lib/rancher` on romeo's NVMe root. Volumes
  (apps', the registry, build caches): ZFS `vault/data/level4/fam-volumes`
  (`volumePath`), snapshotted and replicated with level4.
- `reserved.memory` (64Gi) leaves ~30 GB for pods on romeo's 94 GB.
- `*.apps.nel.family` is a CNAME to `h.b.nel.family` (`main.tf`); the
  wildcard cert is `security.acme.certs."apps.nel.family"`.
- Removing a tenant from Nix does not delete its namespace (k3s only
  applies manifests): `kubectl delete ns t-<name> b-<name>` afterwards.
- Not built yet: per-tenant metrics/log retention (logs are what the pods
  still have), secrets for apps (`secret_request` with a one-time link),
  `fam shell`, preview deploys.
