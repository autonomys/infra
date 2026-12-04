# macOS host agent

`macos-host-agent.sh` installs the fleet's [host agent](../resources/terraform/host-agents/README.md) on a macOS host. It runs natively under launchd rather than in Docker, because Docker on a Mac runs in a Linux VM, so the exporters would measure the VM. The host's metrics carry the same `host` and `instance` labels and go to the same place as the Linux agent's. So the host gets the same alerts as the rest of the fleet, and its logs go to Loki.

Install it after [macos-host-hardening.sh](macos-host-hardening.md) `apply`. It's written for Apple silicon and macOS 27, and it runs with the `/bin/bash` 3.2 that macOS ships.

## What it installs

| Component | Runs as | Listens on | Role |
|---|---|---|---|
| vmagent v1.155.0 | `_hostagent` | `127.0.0.1:8430` | Scrapes the components below and writes to `vmetrics.subspace.network` with the fleet's credential. Buffers up to 1 GB while it can't. |
| node_exporter 1.13.1 | `_hostagent` | `127.0.0.1:9100` | CPU, memory, load, filesystems and network, plus the disk-count textfile |
| smartctl_exporter 0.15.0, with smartmontools 7.5 | root | `127.0.0.1:9633` | SMART data for `disk0`, the internal SSD |
| Grafana Alloy v1.22.0 | `_hostagent` | `127.0.0.1:12345` | Sends SSH, `sudo`, `su` and login events, and the agent's own logs, to Loki |
| auth-log | root | nothing | `log stream` of those events into `/var/log/autonomys/auth.ndjson` |

The script downloads each component at a version and SHA-256 pinned in it. The versions match `local.images` in `resources/terraform/host-agents`. `_hostagent` is a hidden service account with no shell and no password, which the script creates.

| Path | Contents |
|---|---|
| `/usr/local/autonomys/host-agent/bin/` | The binaries; `logged`, which appends a job's output to its log a line at a time so the log can be rotated; and a `smartctl` wrapper that leaves out the error-log read Apple's SSDs refuse, which otherwise makes smartctl_exporter drop the disk |
| `/usr/local/autonomys/host-agent/etc/` | `scrape.yml` and `config.alloy` |
| `/usr/local/autonomys/host-agent/credentials/` | The write credential, readable by `_hostagent` only |
| `/usr/local/autonomys/host-agent/textfiles/` | `disks.prom` (`node_disks_expected 1`), which DiskMissing compares with the disks smartctl_exporter has a SMART reading for |
| `/Library/LaunchDaemons/xyz.autonomys.*.plist` | The five jobs above |
| `/var/log/autonomys/` | `auth.ndjson` and a log per job, rotated at 10 MB by `/etc/newsyslog.d/xyz.autonomys.host-agent.conf` |

## Alerts

A macOS host gets the same alerts as a Linux server: ServerSilent, ScrapeTargetDown, MetricsDropped, SmartFailed, SpareBlocksLow, MediaErrorsRising, DiskMissing and FilesystemNearlyFull. On a Mac, FilesystemNearlyFull watches the APFS data volume only, because every APFS volume reports the free space of the container they share. The RAID and bootloader rules don't apply. As on the rest of the fleet, CPU, memory and load are recorded but not alerted on.

The scrape config also has a job for Alloy, so ScrapeTargetDown says when the host stops sending logs.

The logs are in Grafana's Explore view: `{host="NAME", job="macos-auth"}` for logins and privilege changes, and `{host="NAME", job="host-agent"}` for the agent.

## Installing

1. Harden the host first.
2. From your machine, copy the script:

   ```bash
   scp scripts/macos-host-agent.sh hetzner@HOST:
   ```

3. Have the fleet's write credential ready. It's `vmetrics_fleet_username` and `vmetrics_fleet_password` in the host-agents tfvars in Infisical.
4. Install, with the server's name as on its Notion card, in lower case. The script asks for the credential. The first run downloads about 250 MB. It then waits until every component answers and vmagent has written to the monitoring host.

   ```bash
   sudo bash macos-host-agent.sh install --name mac-test-1
   ```

5. Check it, now or at any time later:

   ```bash
   sudo bash macos-host-agent.sh status
   ```

6. In Grafana, `up{host="mac-test-1"}` should show four targets at 1: node, smartctl, vmagent and alloy.

## Updating a component

Change the version, URL and SHA-256 in the script, keeping them in step with `local.images` in host-agents. Then copy the script over and run `install` again. It downloads only the components whose version changed, and restarts every job.

## Rotating the credential

Change the credential as in the host-agents README, then run `install --name NAME --new-credential` on the host.

## Removing the agent

```bash
for job in node-exporter smartctl-exporter vmagent alloy auth-log; do
  sudo launchctl bootout "system/xyz.autonomys.$job"
  sudo rm "/Library/LaunchDaemons/xyz.autonomys.$job.plist"
done
```

```bash
sudo rm -rf /usr/local/autonomys/host-agent /var/log/autonomys /etc/newsyslog.d/xyz.autonomys.host-agent.conf
```

```bash
sudo dscl . -delete /Users/_hostagent && sudo dscl . -delete /Groups/_hostagent
```

ServerSilent then fires until the server's record is deleted on the monitoring host. See [Forgetting a server](../resources/terraform/monitoring/README.md#forgetting-a-server).
