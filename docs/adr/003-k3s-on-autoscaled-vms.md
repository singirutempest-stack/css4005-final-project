# ADR-003: k3s server VM plus a regional MIG of Spot agents, Traefik NodePort behind a global ALB

## Context
Variant cluster type: k3s-on-autoscaled-vms. Traffic pattern: spiky. HPA target 60 %. A new trial project has a 12 vCPU quota that cannot be raised.

## Decision
- One k3s server (e2-small) in zone b, tainted CriticalAddonsOnly so app pods only run on agents.
- Agents: a regional managed instance group over zones b and c, n1-standard-1 Spot VMs, min 2, max 3. Each VM reads the join token from Secret Manager at boot and joins by itself.
- Node scaling: autoscaler target 60 % CPU. Scale-in is limited to 1 VM per 10 minutes, so the second spike does not land on a cluster that has just shrunk.
- Pod scaling: HPA at 60 % CPU, min 2, max 8, scale up with no stabilization, scale down by 1 pod a minute after 3 minutes.
- Ingress: k3s Traefik exposed as NodePort 30080. The global external Application LB sends traffic to the MIG on that port, with a /readyz health check through Traefik.

## Alternatives considered
- GKE. Managed control plane, but the variant says k3s on autoscaled VMs.
- 3 server nodes with embedded etcd for an HA control plane. Better, but 3 x e2-small is 6 vCPU and the quota is 12 in total.
- e2-small agents. Each e2 shared-core VM counts as 2 vCPU against quota, n1-standard-1 counts as 1 and has 3.75 GB RAM.
- On-demand agents. About 3 times the price. Agents are stateless, and preemption is just another node failure that the MIG already handles.

## Consequences
- The control plane is a single VM. If it dies, running pods keep serving (kubelet and kube-proxy keep working), but no scheduling happens until the VM is back. Accepted for the course; listed in Reflection.
- Spot VMs can be reclaimed. Pods move to the other node, the MIG creates a new VM, and a node GC timer on the server deletes nodes that stay NotReady for 10 minutes.
- Peak usage: 2 (server) + 3 x 2 (db tier) + 3 x 1 (agents) = 11 vCPU, under the quota.
