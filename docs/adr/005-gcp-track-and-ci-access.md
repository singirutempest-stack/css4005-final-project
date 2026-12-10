# ADR-005: GCP track, and CI deploys over IAP SSH instead of a public Kubernetes API

## Context
I started on AWS. Account activation stopped at phone verification: the SMS code never arrived and AWS support answers in about a day, which did not fit the deadline. The assignment allows GCP with the same requirements and points.

CI has to run kubectl against a cluster whose API server has only a private IP.

## Decision
- Use GCP (own project, trial credits), region europe-west1, zones b and c.
- GitHub Actions authenticates with Workload Identity Federation. The provider only accepts tokens from my repository. No service account keys exist.
- The deploy job copies deploy/ and k8s/ to the k3s server and runs deploy/deploy.sh there over an IAP TCP tunnel with OS Login. The CI service account has IAP tunnel access, OS Admin Login and actAs on the node account, nothing on Secret Manager.

## Alternatives considered
- Expose 6443 on a public IP limited to GitHub's IP ranges. Those ranges are large and change often.
- A self-hosted runner on a VM in the app subnet. One more VM and quota.
- Store a kubeconfig in GitHub Secrets. A long-lived cluster-admin credential outside the cloud.

## Consequences
- No public IP on any VM, no port 22 open to the internet (only from the IAP range 35.235.240.0/20).
- The Kubernetes Secret is built on the server from Secret Manager with the node service account. CI never sees DB passwords.
- Deploys are a bit slower (IAP SSH adds about 10 seconds).
