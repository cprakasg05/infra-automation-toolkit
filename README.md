# Infra Automation Toolkit

A set of bash scripts for managing AWS + Kubernetes (EKS) environment
capacity — built to optimize cloud costs by scaling infrastructure up
or down based on need (production traffic vs. performance/load testing
vs. idle periods).

## Scripts

### `scale-env.sh`
Dynamically scales a production-style environment between three capacity
profiles:

- **minimal** — bare-minimum resources for idle periods
- **half** — moderate capacity, suitable for load/performance testing
- **prod** — full production capacity

It manages:
- AWS RDS instance class
- AWS ElastiCache node types (two clusters: app cache + PHP cache)
- EKS node group Auto Scaling Group sizing
- Kubernetes Horizontal Pod Autoscalers (with **self-healing**: if an
  HPA has been deleted, the script automatically recreates it from a
  YAML manifest before patching it)
- Static deployment replica counts

It also includes a `status` mode that continuously monitors all of the
above and reports the overall environment state (minimal / half / prod /
mixed), refreshing until AWS resources finish modifying.

```bash
./scale-env.sh minimal   # scale down for cost savings
./scale-env.sh half      # scale up for load testing
./scale-env.sh prod      # restore full production capacity
./scale-env.sh status    # live status dashboard
```

### `env-lifecycle.sh`
Manages the full lifecycle of non-production / performance-test
environments — spinning them up to a defined capacity for testing, then
tearing them back down to save cost once testing is complete.

For each target environment, it:
- Runs an Ansible playbook to start/stop scheduled cron jobs
- Scales Kubernetes deployments up (to a defined replica profile) or
  down to zero
- On shutdown: cleans up `Completed` / `Evicted` / `Error` pods and
  backs up current deployment replica counts + ASG sizing for later
  reference
- Starts/stops each environment's RDS instance
- Resizes the shared EKS node group ASG

```bash
./env-lifecycle.sh up     # bring environments up for testing
./env-lifecycle.sh down   # tear environments down after testing
```

## Setup

1. Copy `config.env.example` to `config.env`
2. Fill in your actual AWS resource identifiers, ASG prefix, Kubernetes
   namespace(s), Ansible inventory paths, and environment-to-RDS mappings
3. `config.env` is gitignored — it should never be committed, since it
   contains environment-specific identifiers

## Requirements

- AWS CLI (configured with appropriate IAM permissions for RDS,
  ElastiCache, Auto Scaling, and EC2)
- `kubectl` configured for your EKS cluster
- Ansible / `run-playbook` (for `env-lifecycle.sh` only)

## Why this exists

Running full production-capacity infrastructure 24/7 for non-production
or test environments wastes money. These scripts let you scale resources
to match actual need — minimal capacity when idle, half-capacity for
performance/load testing, and full capacity only when required — with a
single command instead of manually touching half a dozen AWS consoles
and `kubectl` commands.
