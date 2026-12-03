# Automated Cross-Region Disaster Recovery (DR) & Failover System

A lightweight, zero-trust Linux & Bash automation framework that protects multi-instance AWS workloads against regional outages by automating cross-region EBS snapshot replication (ap-south-1 Mumbai to ap-southeast-1 Singapore) and providing a one-click automated failover drill with health verification.

## Key Features
- Multi-Instance Tag Discovery: Dynamically identifies all target production EC2 instances and attached root EBS volumes using AWS tags (DR-Enabled=true).
- OS-Agnostic Boot Mapping: Automatically captures the primary instance RootDeviceName (/dev/sda1 or /dev/xvda) in snapshot metadata tags for seamless AMI registration.
- One-Click Failover Drill (failover_drill.sh): Registers recovery AMIs, provisions standby EC2 instances in the DR region, and validates reachability via HTTP/SSH probes while measuring RTO.
- Zero-Trust Security: Authenticates all AWS API calls via IAM Instance Profiles (zero hardcoded credentials).
- FinOps Cleanup (cleanup_dr.sh): Terminates standby drill instances and deregisters temporary AMIs post-verification.

## Setup & Usage
1. Copy config.env.example to config.env and update your DR region Security Group ID and Key Name.
2. Run backup & cross-region replication: ./backup_dr.sh
3. Execute a simulated regional failover drill: ./failover_drill.sh
4. Tear down DR drill resources after testing: ./cleanup_dr.sh
