# ADR-001: One Cloud NAT for both zones

## Context
The app and db subnets have no public IPs. Nodes still need outbound access for apt, the k3s installer, the Ops Agent repo and the ClickHouse repo. On AWS the usual answer is one NAT gateway per AZ, because a NAT gateway lives in one AZ. The monthly cap in my variant is 40 USD.

## Decision
Use one Cloud NAT on one Cloud Router in europe-west1. It covers the app and db subnets. The public subnet is not NATed because nothing runs there.

## Alternatives considered
- Two NAT gateways, one per zone. On GCP this gives nothing: Cloud NAT is a regional, software-defined service and is not tied to a zone.
- A NAT instance on a VM. Cheaper by a few dollars, but it is one more VM to patch and it is a single point of failure in one zone.
- No NAT, Private Google Access only. Google APIs would work, but apt mirrors, get.k3s.io and packages.clickhouse.com would not.

## Consequences
- Losing a zone does not cut egress for the other zone.
- Cost is about 0.0014 USD per VM-hour plus 0.045 USD/GB processed. With 6 to 7 VMs that is about 6 USD a month.
- NAT logs are on with ERRORS_ONLY, so dropped connections are visible without paying for full logs.
