# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

Terraform IaC for **Autonomys Network** blockchain infrastructure. Manages multiple environments (mainnet, chronos testnet, devnet) across AWS and Cloudflare.

## Common Commands

All project management goes through `resources/terraform/manage.sh` (requires Bash 4+):

```bash
# Usage: ./resources/terraform/manage.sh <project> <action>
# Requires env vars: INFISICAL_CLIENT_ID, INFISICAL_CLIENT_SECRET, INFISICAL_INFRA_PROJECT_ID

./resources/terraform/manage.sh <project> fetch-secrets   # Fetch secrets from Infisical before working
./resources/terraform/manage.sh <project> init            # Initialize terraform (also fetches secrets)
./resources/terraform/manage.sh <project> upgrade         # Upgrade providers (also fetches secrets)
./resources/terraform/manage.sh <project> plan            # Generate plan file at <project>/<project>.tfplan (stops if local secrets are outdated; takes terraform plan options such as -target)
./resources/terraform/manage.sh <project> apply           # Apply the plan made by `plan`, if its secrets are unchanged (also stores edited secrets back)
./resources/terraform/manage.sh <project> destroy         # Destroy resources (also stores edited secrets back)
./resources/terraform/manage.sh <project> output          # Show terraform outputs
./resources/terraform/manage.sh <project> store-secrets   # Store every secret file to Infisical, edited or not
```

## Architecture

### Repository Layout
- `modules/` - Reusable Terraform modules
- `resources/terraform/` - Individual Terraform projects (one dir per workspace)
- `scripts/` - Shared provisioning scripts (installer.sh, acme.sh)

### Modules (in `modules/`)
- **network-primitives** - Core module for blockchain node infrastructure (consensus nodes, domain nodes, farmer nodes, VPC, security groups, DNS, load balancers)
- **chain-indexer** - Blockchain indexing with PostgreSQL + Docker + Traefik
- **chain-alerts** - Chain monitoring and alerting
- **operator-reward-distributor** - Automated reward distribution
- **node-utils** - Docker image with Rust CLI tools for secret management

### Providers
- **AWS** - EC2, VPC, EBS, security groups, load balancers
- **Cloudflare** - DNS records across 8 domains (autonomys.xyz, autonomys.net, autonomys.network, subspace.network, subspace.net, subspace.foundation, continuum.co, ai3.storage)

### Backend
All projects use Terraform Cloud (org: `subspace-sre`) with local execution mode - state stored remotely, execution runs locally.

## Key Conventions

- **Secrets management**: Infisical via Docker (`ghcr.io/autonomys/infra/node-utils`). Never commit `.tfvars`, `config.toml`, or `proxied.json`.
- **Variable naming**: kebab-case for complex object variables (e.g., `consensus-rpc-node-config`), snake_case for simple variables (e.g., `aws_access_key`).
- **Deployment**: Docker containers on EC2 instances, provisioned via `null_resource` with `remote-exec`. Some nodes run on bare metal (Hetzner) with fixed IPs.
- **DNS**: The `dns/` project manages standalone DNS records. Infrastructure-linked DNS is handled by `network-primitives` module.
- **Workflow**: All changes via PR to main branch. Plan locally, get review, then apply.
- **New workspace setup**: Change execution mode from remote to local in Terraform Cloud workspace settings.
