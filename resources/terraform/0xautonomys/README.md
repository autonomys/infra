# 0xAutonomys Infrastructure

Terraform project for the **0xAutonomys** EC2 instance: an [OpenClaw](https://openclaw.ai) AI agent running on AWS.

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
- System Node.js 24 via NodeSource, held so that `apt upgrade` doesn't change the gateway's Node
- Linger enabled for `autonomys` user (systemd user services)

### Automated (`deploy.sh`, safe to re-run)

- Adds a 2 GiB swapfile at `/swapfile` and lists it in `/etc/fstab`. The instance has no swap of its own, and the gateway's memory peaks while its scheduled jobs run.
- Removes version-manager entries (nvm and similar) from the gateway service's PATH, which `openclaw doctor` warns about, and reloads systemd. The gateway is never restarted.
- Installs the agent's `.env`, the auto-respawn wallet and the Google OAuth client from Infisical, replacing a file only when it differs and keeping each at mode 600. See [Secrets Reference](#secrets-reference).

See [Deploying](#deploying).

### Not Automated (manual steps after provisioning)

These require interactive setup or aren't in the repo yet:

1. **OpenClaw**: `sudo npm install -g openclaw@2026.10.34 --allow-scripts=openclaw` on the system Node, then `openclaw onboard` as `autonomys` (interactive wizard)
2. **systemd override**: Drop-in for EnvironmentFile
3. **Telegram pairing**: Via OpenClaw onboarding
4. **gog sign-in**: `gog auth` as the agent's Google account, since its tokens aren't in Infisical
5. **Workspace files**: `SOUL.md`, `AGENTS.md`, skills
6. **Cron job**: Disk usage alert via Telegram (under `ubuntu` user)

## Prerequisites

- Terraform >= 1.5
- AWS credentials with EC2/VPC/EIP permissions
- Terraform Cloud access (org: `subspace-sre`)
- SSH key pair `0xautonomys` already registered in AWS (private key in password manager), loaded into your SSH agent (`ssh-add ~/.ssh/0xautonomys.pem`) so Terraform can run `deploy.sh`
- `INFISICAL_CLIENT_ID`, `INFISICAL_CLIENT_SECRET` and `INFISICAL_INFRA_PROJECT_ID` set in the environment, so `manage.sh` can fetch the box's secrets from the infra project's `/0xautonomys` folder

## Setup

### 1. Create Terraform Cloud Workspace

Create a workspace named `0xautonomys` in the `subspace-sre` org. Set execution mode to **Local**.

### 2. Configure Secrets

Create `user.auto.tfvars` with your AWS credentials and the SSH key's name in your agent:

```bash
cp user.auto.tfvars.example user.auto.tfvars
# Edit user.auto.tfvars with your AWS access key and secret key, and set
# ssh_agent_identity to the key's comment as `ssh-add -l` shows it, or to the
# absolute path of its key file
```

The box's ECDSA host key (`host_key`) is the same for everyone, so it is kept in Infisical as `common.auto.tfvars` and fetched with the secrets. Terraform checks it before it sends `deploy.sh` or the secrets, so a server answering in the box's place gets none of them. It isn't committed, since scanners index SSH host keys. A replaced box has new host keys, so its first deploy fails the check: take the new ECDSA key from the instance's console output, where cloud-init prints it between the `SSH HOST KEY KEYS` markers, put it in `common.auto.tfvars`, and plan and apply again. The apply stores it back in Infisical.

### 3. Plan and Apply

```bash
./resources/terraform/manage.sh 0xautonomys init
./resources/terraform/manage.sh 0xautonomys plan
./resources/terraform/manage.sh 0xautonomys apply
```

`init` fetches the box's secrets from Infisical into this directory, where they are gitignored, and `apply` stores them back. Run `deploy.sh --check` (below) before an apply that will run the script.

`plan` doesn't fetch. If it replaces `null_resource.deploy` because `secrets_hash` changed and you haven't edited a secret, your copies are older than Infisical's and applying would put the old ones back. Run `fetch-secrets` and plan again.

## Deploying

`deploy.sh` brings the live box in line with this repo and with the box's secrets in Infisical. Each step changes only what differs, and it never restarts the gateway or touches the agent's files as root. Terraform runs it on `apply` whenever the script or a secret changes. It uploads the secrets to a directory only `ubuntu` can read, and the script removes them however it ends. A file it replaces is kept beside it as `<file>.deploy-bak`, mode 600.

To see what it would change, from the repo root (`--check` changes nothing and exits 1 when the box differs):

```bash
ssh 0xautonomys 'sudo bash -s -- --check' < resources/terraform/0xautonomys/deploy.sh
```

That leaves the secrets out. To compare them too, upload the copies `manage.sh` fetched, which the check removes again. It names the `.env` keys that differ, never their values:

```bash
ssh 0xautonomys 'install -d -m 0700 deploy/0xautonomys/secrets'
scp resources/terraform/0xautonomys/{agent.env,auto-respawn-wallet.json,google-oauth-client.json} 0xautonomys:deploy/0xautonomys/secrets/
ssh 0xautonomys 'sudo SECRETS_DIR=/home/ubuntu/deploy/0xautonomys/secrets bash -s -- --check' < resources/terraform/0xautonomys/deploy.sh
```

Terraform won't re-run an unchanged script, so run it by hand after `openclaw onboard`, `openclaw gateway install`, or a service repair accepted in `openclaw doctor`. Each rewrites the gateway service, and adds nvm to its PATH when run from a shell with nvm loaded:

```bash
ssh 0xautonomys 'sudo bash -s' < resources/terraform/0xautonomys/deploy.sh
```

## Post-Provision Manual Steps

After Terraform provisioning (or on an existing instance), complete these steps as the `autonomys` user:

```bash
# 1. Install OpenClaw on the system Node (as ubuntu, with sudo). npm 11.16 and
# later run only the install scripts that --allow-scripts names, so its warning
# about other packages' scripts is expected.
ssh 0xautonomys
sudo npm install -g openclaw@2026.10.34 --allow-scripts=openclaw

# SSH in as autonomys for the rest
ssh 0xautonomys-agent

# 2. Run onboarding (interactive)
openclaw onboard
# - Select gateway mode
# - Configure Telegram channel
# - Set model to anthropic/claude-sonnet-4-6

# deploy.sh has already installed ~/.openclaw/.env, the wallet and the
# Google OAuth client from Infisical

# 3. Add systemd override for EnvironmentFile
mkdir -p ~/.config/systemd/user/openclaw-gateway.service.d
cat > ~/.config/systemd/user/openclaw-gateway.service.d/override.conf << 'EOF'
[Service]
EnvironmentFile=%h/.openclaw/.env
EOF
systemctl --user daemon-reload
systemctl --user restart openclaw-gateway

# 4. Sign gog in as the agent's Google account (gog auth), using the
# client_secret_*.json in ~/.openclaw/credentials/

# 5. Place workspace files
# - ~/.openclaw/workspace/SOUL.md
# - ~/.openclaw/workspace/AGENTS.md
# - ~/.openclaw/workspace/skills/ (auto-memory, auto-respawn, engagement-tracker)

# 6. Set up cron job (as ubuntu user, not autonomys)
# ssh 0xautonomys
# crontab -e
# Add disk usage alert (see spec for full cron line)
```

## Upgrading OpenClaw

`openclaw update` can't write to the root-owned package, so upgrades go through the system npm. Snapshot the instance first. Read the release notes between the two versions: a release can stop migrating older state, so a long jump may need intermediate versions, each followed by its own `doctor --fix`.

1. As `autonomys` (`ssh -t 0xautonomys-agent`), take nvm out of the shell, since its default Node is older than OpenClaw needs. Then stop the gateway and back up its state. The backup holds the secrets, hence the umask:

   ```bash
   nvm deactivate; hash -r; umask 077
   systemctl --user stop openclaw-gateway.service
   tar -C ~ -czf ~/openclaw-pre-upgrade.tgz .openclaw .config/systemd/user
   ```

2. As `ubuntu`: `sudo npm install -g openclaw@<version> --allow-scripts=openclaw`.
3. As `autonomys`: `openclaw doctor --fix`. It migrates the state and then restarts the gateway itself, so stop the gateway again before installing another version. Answer No if it offers to add `~/.nvm/current/bin` to the service PATH; it only asks because `NVM_DIR` is set in the shell.
4. Check with `env -u NVM_DIR openclaw gateway status --deep`, a Telegram message, a Slack mention and `deploy.sh --check`.

If a release needs a newer Node, install it between steps 1 and 2, with the gateway stopped. `nodejs` is held, so release the hold with `sudo apt-mark unhold nodejs` first and set it again with `sudo apt-mark hold nodejs` after.

OpenClaw refuses to manage the service while `~/.config/systemd/user` or a directory above it is group or world writable, as the `autonomys` user's default umask leaves them. Run `chmod go-w` on each of those directories, not recursively.

Gateway settings this setup relies on, which live in `~/.openclaw/openclaw.json` on the box:

- `channels.slack.channels` is keyed by the channel's `C...` ID. OpenClaw ignores a name it can't resolve, and resolving names needs the `groups:read` scope, which the Slack app doesn't have.
- `agents.defaults.bootstrapMaxChars` is 30000, because `AGENTS.md`, which took in the old `TOOLS.md`, is over the 20000 default and would be truncated.

The agent's own Slack sends, such as the daily report, hit the same limit: a send to the channel's name fails with `missing_scope`, so its jobs and workspace notes target `channel:<id>`.

## Secrets Reference

None of these are in the repo. The box's own secrets are kept in the infra project's `/0xautonomys` folder in Infisical, one file each, and `deploy.sh` installs them. Box paths are under `/home/autonomys` unless marked, and the other copies listed are not managed, so a secret kept in more than one place must be changed in each when it is rotated:

| Secret | In Infisical | On the box | Source |
|--------|--------------|------------|--------|
| AWS credentials | No | `user.auto.tfvars` on your machine | Your own AWS credentials |
| SSH private key | No | `~/.ssh/0xautonomys.pem` on your machine | Password manager |
| `ANTHROPIC_API_KEY` | `agent.env` | `.openclaw/.env` | Anthropic console |
| `TELEGRAM_BOT_TOKEN` | `agent.env` | `.openclaw/.env`, `ubuntu`'s crontab | BotFather |
| `TELEGRAM_APPROVAL_CHAT_ID` | `agent.env` | `.openclaw/.env`, `ubuntu`'s crontab | Telegram |
| `AUTO_DRIVE_API_KEY` | `agent.env` | `.openclaw/.env` | Auto Drive |
| `GOG_ACCOUNT` | `agent.env` | `.openclaw/.env` | The agent's Google account |
| `GOG_KEYRING_PASSWORD` | `agent.env` | `.openclaw/.env` | Chosen at gog setup, encrypts gog's token keyring |
| `GITHUB_TOKEN` | `agent.env` | `.openclaw/.env`, `.git-credentials` | GitHub |
| `MOLTBOOK_API_KEY` | `agent.env` | `.openclaw/.env`, `.config/moltbook/credentials.json` | Moltbook |
| `SLACK_BOT_TOKEN` | `agent.env` | `.openclaw/.env` | Slack app settings |
| `SLACK_APP_TOKEN` | `agent.env` | `.openclaw/.env` | Slack app settings |
| `AUTO_RESPAWN_PASSPHRASE` | `agent.env` | `.openclaw/.env` | Chosen with the wallet, unlocks the wallet keyfile |
| Wallet keyfile | `auto-respawn-wallet.json` | `.openclaw/auto-respawn/wallets/0xautonomys.json` | The auto-respawn skill's wallet |
| Google OAuth client | `google-oauth-client.json` | `.openclaw/credentials/client_secret_<client id>.json`, `.config/gogcli/credentials.json` | Google Cloud console |
| gog OAuth tokens | No | `.config/gogcli/keyring/` | `gog auth` sign-in as `GOG_ACCOUNT` |

`openclaw gateway install` also copies `.env` into `.openclaw/gateway.systemd.env`. The override's `EnvironmentFile` loads `.env` after it, so `.env` wins.

### Changing a secret

1. `./resources/terraform/manage.sh 0xautonomys fetch-secrets`, so you start from Infisical's copy.
2. Edit the file in this directory, or edit it in Infisical and fetch again.
3. `plan` and `apply`. The apply installs the change on the box and stores the files back to Infisical.
4. A changed `.env` takes effect when the gateway next starts: `ssh 0xautonomys-agent systemctl --user restart openclaw-gateway`.
5. Change the other copies in the table by hand.

A new Google OAuth client is installed beside the old one, since the file is named after its client ID. Once `gog auth` has signed in with the new one, delete the old `client_secret_*.json` from `~/.openclaw/credentials/`. `validate.sh` fails until only one is left.

## Validation

Run `validate.sh` to verify the live instance matches the spec:

```bash
./validate.sh              # uses SSH host "0xautonomys"
./validate.sh 0xautonomys  # explicit host
```

This checks OS-level configuration (swap, SSH hardening, UFW, fail2ban, users, Node.js, OpenClaw service, workspace files). Use alongside `terraform plan`, which checks AWS-level resources, and `deploy.sh --check`, which checks what the script manages.

## Security Notes

- SSH is currently open to `0.0.0.0/0` because not all operators have static IPs. Security relies on key-only auth + fail2ban.
- Consider AWS Systems Manager Session Manager as an alternative to direct SSH exposure.
- The `.env` file is chmod 600 and owned by the `autonomys` user.
- IMDSv2 is enforced (`http_tokens = "required"`).
