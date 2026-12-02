# 0xAutonomys Infrastructure

Terraform project for the **0xAutonomys** EC2 instance — an [OpenClaw](https://openclaw.ai) AI agent running on AWS.

## What This Manages

### Automated (Terraform)

| Resource | Description |
|----------|-------------|
| `aws_instance.zeroxautonomys` | t3.medium EC2, Ubuntu 24.04 LTS, 20GB gp3 |
| `aws_security_group.this` | SSH ingress (currently open), all egress |
| `aws_eip.this` | Elastic IP for stable public address |

### Automated (cloud-init, first boot only)

The `cloud-init.yaml` configures the OS on first boot:

- Hostname (`0xautonomys`) and timezone (UTC)
- SSH hardening (no root login, no password auth, key-only)
- UFW firewall (deny incoming, allow SSH + all outbound)
- fail2ban (sshd jail, 1h ban, 5 retries)
- Unattended security upgrades (auto-reboot disabled)
- Disable unused services (ModemManager, multipathd, fwupd, packagekit)
- journald log rotation (500MB max, 30 day retention)
- `autonomys` service user with sudoers entry and SSH key
- System Node.js 22 via NodeSource
- Linger enabled for `autonomys` user (systemd user services)

### Automated (`deploy.sh`, safe to re-run)

- Removes version-manager entries (nvm and similar) from the gateway service's PATH, which `openclaw doctor` warns about, and reloads systemd. The gateway is never restarted.

See [Deploying](#deploying).

### Not Automated (manual steps after provisioning)

These require interactive setup or contain secrets:

1. **OpenClaw**: `sudo npm install -g openclaw@2026.5.4` on the system Node, then `openclaw onboard` as `autonomys` (interactive wizard)
2. **`.env` file**: Create at `/home/autonomys/.openclaw/.env` (chmod 600)
3. **systemd override**: Drop-in for EnvironmentFile
4. **Telegram pairing**: Via OpenClaw onboarding
5. **Google OAuth**: Client secret JSON at `/home/autonomys/.openclaw/credentials/`
6. **Workspace files**: `SOUL.md`, `HEARTBEAT.md`, skills
7. **Cron job**: Disk usage alert via Telegram (under `ubuntu` user)

## Prerequisites

- Terraform >= 1.5
- AWS credentials with EC2/VPC/EIP permissions
- Terraform Cloud access (org: `subspace-sre`)
- SSH key pair `0xautonomys` already registered in AWS (private key in password manager), loaded into your SSH agent (`ssh-add ~/.ssh/0xautonomys.pem`) so Terraform can run `deploy.sh`
- `INFISICAL_CLIENT_ID`, `INFISICAL_CLIENT_SECRET` and `INFISICAL_INFRA_PROJECT_ID` set in the environment. `manage.sh` exits without them, even though this project fetches nothing from Infisical.

## Setup

### 1. Create Terraform Cloud Workspace

Create a workspace named `0xautonomys` in the `subspace-sre` org. Set execution mode to **Local**.

### 2. Configure Secrets

Create `user.auto.tfvars` with your AWS credentials and the SSH key's public key:

```bash
cp user.auto.tfvars.example user.auto.tfvars
# Edit user.auto.tfvars with your AWS access key and secret key, and set
# ssh_agent_identity to the output of: ssh-keygen -y -f ~/.ssh/0xautonomys.pem
```

### 3. Plan and Apply

```bash
./resources/terraform/manage.sh 0xautonomys init
./resources/terraform/manage.sh 0xautonomys plan
./resources/terraform/manage.sh 0xautonomys apply
```

Run `deploy.sh --check` (below) before an apply that will run the script.

## Deploying

`deploy.sh` brings the live box in line with this repo. Each step changes only what differs, and it never restarts the gateway or touches the agent's files as root. Terraform runs it on `apply` whenever the script changes.

To see what it would change, from the repo root (`--check` changes nothing and exits 1 when the box differs):

```bash
ssh 0xautonomys 'sudo bash -s -- --check' < resources/terraform/0xautonomys/deploy.sh
```

Terraform won't re-run an unchanged script, so run it by hand after `openclaw onboard` or `openclaw gateway install`. Both rewrite the gateway service, and add nvm to its PATH when run from a shell with nvm loaded:

```bash
ssh 0xautonomys 'sudo bash -s' < resources/terraform/0xautonomys/deploy.sh
```

## Post-Provision Manual Steps

After Terraform provisioning (or on an existing instance), complete these steps as the `autonomys` user:

```bash
# 1. Install OpenClaw on the system Node (as ubuntu, with sudo)
ssh 0xautonomys
sudo npm install -g openclaw@2026.5.4

# SSH in as autonomys for the rest
ssh 0xautonomys-agent

# 2. Run onboarding (interactive)
openclaw onboard
# - Select gateway mode
# - Configure Telegram channel
# - Set model to anthropic/claude-sonnet-4-6

# 3. Create .env file
cat > ~/.openclaw/.env << 'EOF'
ANTHROPIC_API_KEY=<secret>
TELEGRAM_BOT_TOKEN=<secret>
TELEGRAM_APPROVAL_CHAT_ID=<secret>
AUTO_DRIVE_API_KEY=<secret>
GOG_ACCOUNT=<secret>
GOG_KEYRING_PASSWORD=<secret>
GITHUB_TOKEN=<secret>
MOLTBOOK_API_KEY=<secret>
SLACK_BOT_TOKEN=<secret>
SLACK_APP_TOKEN=<secret>
AUTO_RESPAWN_PASSPHRASE=<secret>
EOF
chmod 600 ~/.openclaw/.env

# 4. Add systemd override for EnvironmentFile
mkdir -p ~/.config/systemd/user/openclaw-gateway.service.d
cat > ~/.config/systemd/user/openclaw-gateway.service.d/override.conf << 'EOF'
[Service]
EnvironmentFile=%h/.openclaw/.env
EOF
systemctl --user daemon-reload
systemctl --user restart openclaw-gateway

# 5. Place workspace files
# - ~/.openclaw/workspace/SOUL.md
# - ~/.openclaw/workspace/HEARTBEAT.md
# - ~/.openclaw/workspace/skills/ (auto-memory, auto-respawn, engagement-tracker)

# 6. Set up cron job (as ubuntu user, not autonomys)
# ssh 0xautonomys
# crontab -e
# Add disk usage alert (see spec for full cron line)

# 7. Google OAuth setup
# Place client_secret_*.json in ~/.openclaw/credentials/
```

## Secrets Reference

These secrets are NOT stored in the repo. They must be provisioned manually. Box paths are under `/home/autonomys` unless marked, and a secret kept in more than one place must be changed in each when it is rotated:

| Secret | Location | Source |
|--------|----------|--------|
| AWS credentials | `user.auto.tfvars` | Your own AWS credentials (not in Infisical) |
| SSH private key | `~/.ssh/0xautonomys.pem` | Password manager |
| `ANTHROPIC_API_KEY` | `.openclaw/.env` | Anthropic console |
| `TELEGRAM_BOT_TOKEN` | `.openclaw/.env`, `ubuntu`'s crontab | BotFather |
| `TELEGRAM_APPROVAL_CHAT_ID` | `.openclaw/.env`, `ubuntu`'s crontab | Telegram |
| `AUTO_DRIVE_API_KEY` | `.openclaw/.env` | Auto Drive |
| `GOG_ACCOUNT` | `.openclaw/.env` | The agent's Google account |
| `GOG_KEYRING_PASSWORD` | `.openclaw/.env` | Chosen at gog setup, encrypts gog's token keyring |
| `GITHUB_TOKEN` | `.openclaw/.env`, `.git-credentials` | GitHub |
| `MOLTBOOK_API_KEY` | `.openclaw/.env`, `.config/moltbook/credentials.json` | Moltbook |
| `SLACK_BOT_TOKEN` | `.openclaw/.env` | Slack app settings |
| `SLACK_APP_TOKEN` | `.openclaw/.env` | Slack app settings |
| `AUTO_RESPAWN_PASSPHRASE` | `.openclaw/.env` | Chosen with the wallet, unlocks the wallet keyfile |
| Wallet keyfile | `.openclaw/auto-respawn/wallets/0xautonomys.json` | The auto-respawn skill's wallet |
| Google OAuth JSON | `.openclaw/credentials/`, `.config/gogcli/credentials.json` | Google Cloud console |
| gog OAuth tokens | `.config/gogcli/keyring/` | `gog auth` sign-in as `GOG_ACCOUNT` |

`openclaw gateway install` also copies `.env` into `.openclaw/gateway.systemd.env`. The override's `EnvironmentFile` loads `.env` after it, so `.env` wins.

## Validation

Run `validate.sh` to verify the live instance matches the spec:

```bash
./validate.sh              # uses SSH host "0xautonomys"
./validate.sh 0xautonomys  # explicit host
```

This checks OS-level configuration (SSH hardening, UFW, fail2ban, users, Node.js, OpenClaw service, workspace files). Use alongside `terraform plan`, which checks AWS-level resources, and `deploy.sh --check`, which checks what the script manages.

## Security Notes

- SSH is currently open to `0.0.0.0/0` because not all operators have static IPs. Security relies on key-only auth + fail2ban.
- Consider AWS Systems Manager Session Manager as an alternative to direct SSH exposure.
- The `.env` file is chmod 600 and owned by the `autonomys` user.
- IMDSv2 is enforced (`http_tokens = "required"`).
