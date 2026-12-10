# ADR-002: MySQL async GTID replication, binlogs every 5 min, manual DNS failover

## Context
Variant: MySQL, RPO 15 min, RTO 30 min, retention 30 days. Managed databases are not allowed. The smallest GCP snapshot schedule is hourly, so snapshots alone cannot meet a 15 minute RPO.

## Decision
- Primary in europe-west1-b, replica in europe-west1-c, MySQL 8.0 from Ubuntu 24.04.
- Asynchronous replication with GTID auto-positioning. The replica is super_read_only.
- Three backup layers. Hourly snapshots of the data disks (kept 30 days). A full mysqldump every 6 hours to gs://...-files/backups/mysql/full/. Closed binlogs shipped every 5 minutes to backups/mysql/binlog/. Bucket lifecycle deletes backups after 30 days.
- The app connects to mysql.db.internal (Cloud DNS private zone, TTL 30 s). Failover is a script: stop primary, promote replica, move the DNS record, restart app pods.

## Alternatives considered
- Semi-synchronous replication. Zero data loss on failover, but every commit waits for the other zone, and if the replica dies the primary stalls until the timeout. Too much for a 15 minute RPO.
- Group Replication / InnoDB Cluster with automatic failover. Needs 3 nodes, which breaks the vCPU quota and the budget.
- Orchestrator or MySQL Router for automatic failover. More moving parts than I can operate and explain in the time I have; the RTO is 30 minutes, so a scripted manual failover fits.

## Consequences
- Worst case data loss: replication lag (seconds in normal operation). If both nodes are lost: the last 5 minutes of binlogs, plus up to 5 minutes until the timer runs. Both are under 15 minutes.
- Failover needs a human to run scripts/drill-db-failover.sh. The drill measures the time against the 30 minute RTO.
- After a failover the old primary must be rebuilt as a replica. That step is documented in the README.
