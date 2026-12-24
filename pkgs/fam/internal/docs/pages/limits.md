---
title: Limits and the sandbox
summary: Your tenant's CPU, memory, storage and app budget, what apps can reach, and what the sandbox allows.
kind: reference
order: 2
---
# Limits and the sandbox

## Your tenant's budget

Each tenant has a budget, shared by all its apps. Unless Bradley set
different numbers for yours:

| | Budget | Counted from |
|---|---|---|
| CPU | 4 cores | each copy's `resources.cpu` |
| Memory | 8Gi | each copy's `resources.memory` |
| Storage | 100Gi | every volume's `size`, including ones no app uses any more |
| Copies | 30 | every running copy of every app |

A deploy that wouldn't fit fails with "exceeded quota". Remember that while
an app without volumes deploys, its old and new copies run side by side for
a moment, so leave room for one extra copy of your biggest app.

Builds have their own budget and don't count against these.

## What apps can reach

- The internet: any address, any port.
- Your own apps, by name.

Not other tenants' apps, not Bradley's home network, and not the server the
apps run on. Builds can reach the internet (to download packages) and
nothing else.

## The sandbox

Apps run in gVisor, a sandbox that gives each app its own kernel. Almost
everything works: web servers, databases, every common language. Things
that may not:

- Programs that need special kernel features (some VPNs, some monitoring
  tools, anything that loads kernel modules).
- Very disk- or network-heavy work is somewhat slower than outside the
  sandbox.

Apps also can't:

- Run privileged or gain extra privileges.
- See or control other apps' processes.
- Talk to the cluster's own control plane.

## Sizes

| | Limit |
|---|---|
| App name | 30 characters |
| Copies per app | 3 (1 with volumes) |
| Volumes per app | 4 |
| Environment variables | 100 per app |
| Start-up | 2 minutes to answer the health check |
| Files sent to a build | 512 MiB (the repository, uncompressed) |
