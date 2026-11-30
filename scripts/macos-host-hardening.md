# macOS host hardening

`macos-host-hardening.sh` brings a macOS host that we reach over SSH, such as a rented Mac mini, to a known baseline, and checks that it stays there. Use it on a fresh install, after a provider reset, and on any new macOS machine.

It was written against macOS 27 on an M1 Mac mini. It runs with the `/bin/bash` that macOS ships (3.2) and needs nothing installed.

## Modes

| Command | What it does |
|---|---|
| `sudo bash macos-host-hardening.sh check` | Read-only. Prints `ok`, `FAIL` or `warn` for each control and exits 1 if anything failed. |
| `sudo bash macos-host-hardening.sh apply --user NAME=PUBKEY_FILE` | Applies everything below, then runs the check. Safe to re-run. |

Repeat `--user` once per person. `--hostname NAME` also sets the computer, local and host names.

## What `apply` changes

| Area | Change | Why |
|---|---|---|
| SSH | Keys only (no passwords or keyboard-interactive), no root login, only the `--user` accounts, no agent or X11 forwarding. Keys live in root-owned `/etc/ssh/authorized_keys/<user>`, and `~/.ssh/authorized_keys` is ignored. The settings are in `/etc/ssh/sshd_config.d/000-hardening.conf`. | Password logins are the usual way into a Mac on a public address. Root-owned key files stop a user, or anything running as one, from adding a key. |
| Remote desktop | Screen Sharing, Remote Management, Remote Apple Events and SMB file sharing off. | None of these should face the internet. See [Screen Sharing when you need it](#screen-sharing-when-you-need-it). |
| pf | Drops inbound TCP 88, 445, 548, 3031, 3283, 5000, 5900 and 7000, and UDP 88, 137, 138, 3283 and 5353, on every interface but loopback. The rules are in `/etc/pf.anchors/autonomys`. At boot, the `xyz.autonomys.pf` launch daemon enables pf and loads them as the anchor `com.apple/050.autonomys`, which Apple's stock `/etc/pf.conf` already evaluates. `/etc/pf.conf` itself isn't edited, because macOS updates replace it. SSH is not filtered. | If one of those services is turned on later, it still can't be reached from outside. |
| Application firewall | On, with stealth mode. On macOS 27, stealth mode only took effect after the next restart. | Unsigned programs can't accept connections, and the host doesn't answer ping or probes of closed ports. Monitor it with a TCP check on port 22, not ping. |
| Accounts | Guest account and automatic login off. | Automatic login keeps the password in a reversible form in `/etc/kcpassword`. |
| Updates | Automatic downloads, security responses and macOS updates. macOS checks for updates by itself. | |
| Power | Never sleeps, and starts again after a power cut. | A sleeping headless Mac drops off the network until something wakes it. |

`check` also warns about any launch daemon or agent that neither this script nor the host agent installed, and lists the TCP ports listening beyond loopback. Software you add, such as Homebrew services, shows up there. Anything you can't explain is worth a look.

## Deliberately left out

- **Installing updates.** On Apple silicon, installing a macOS update needs a volume owner's password and a restart, so it's a manual step (step 7 below).
- **FileVault.** With FileVault on, macOS waits for a password at every restart, including those after automatic updates. Nothing sensitive should be kept on these hosts.
- **Allow-listing SSH sources.** Our addresses change. If a host should only accept SSH from known addresses, add a rule to the anchor, or put the host on a private network such as WireGuard or Tailscale.
- **A default-deny pf ruleset.** One mistake with DHCP or ICMPv6 would take the host off the network, with no console to fix it. The fixed port list plus the application firewall covers the services macOS ships.
- **Creating accounts.** See [Adding a person](#adding-a-person).

## Setting up a fresh host

1. Log in with the password the provider sent. Compare the host key fingerprint your SSH client showed with this, run on the host (from the provider's console if there is one):

   ```bash
   ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub
   ```

2. Before anything else, stop the Mac sleeping. A fresh install may be set to sleep after a minute with nobody logged in, and a sleeping Mac drops off the network until someone wakes it:

   ```bash
   sudo pmset -a sleep 0
   ```

   Then change the password with `passwd`. Use a new random one, and keep it in Bitwarden.
3. From your machine, copy the script and each person's public key to the host:

   ```bash
   scp scripts/macos-host-hardening.sh you.pub hetzner@HOST:
   ```

4. Look before changing anything. On a fresh install, most checks fail:

   ```bash
   sudo bash macos-host-hardening.sh check
   ```

5. Apply. The account you are logged in as must be one of the `--user` entries, or the script refuses to run:

   ```bash
   sudo bash macos-host-hardening.sh apply --user hetzner=you.pub --hostname mac-test-1
   ```

6. Keep that session open. From a second terminal, a key login must work, and a login without a key must fail with `Permission denied (publickey)`:

   ```bash
   ssh hetzner@HOST true
   ```

   ```bash
   ssh -o PubkeyAuthentication=no hetzner@HOST
   ```

7. Install updates and restart:

   ```bash
   sudo softwareupdate --install --all --restart
   ```

   After the restart, run `check` again. It should pass, which also shows that pf came back at boot.

Run `check` again after every macOS update, to confirm nothing was reset. Then install the [host agent](macos-host-agent.md), which sends the host's metrics and logs to the monitoring host like the rest of the fleet.

## Adding a person

1. Create their account, as a standard user unless they need admin rights. The `-` makes it prompt for a password. Use a random one from Bitwarden: with keys-only SSH, they only need it for `sudo` or a desktop session.

   ```bash
   sudo sysadminctl -addUser NAME -fullName "Full Name" -password -
   ```

2. If Remote Login is limited to certain users (System Settings > General > Sharing > Remote Login), add them there.
3. Re-run `apply` with everyone, because `AllowUsers` becomes exactly the `--user` list:

   ```bash
   sudo bash macos-host-hardening.sh apply --user hetzner=you.pub --user NAME=NAME.pub
   ```

To remove someone, re-run `apply` without them and delete `/etc/ssh/authorized_keys/NAME`.

## Screen Sharing when you need it

Turn it on, connect through an SSH tunnel, and turn it off when you are done. pf drops port 5900 from outside, but not traffic that arrives through the tunnel. These commands have not been tried on macOS 27 yet.

```bash
sudo launchctl enable system/com.apple.screensharing
```

```bash
sudo launchctl bootstrap system /System/Library/LaunchDaemons/com.apple.screensharing.plist
```

From your machine, run `ssh -L 5901:localhost:5900 hetzner@HOST`, then open `vnc://localhost:5901`. To turn it off again, re-run `apply`.

## Resetting a rented Mac mini

Erasing a Mac yourself ends at Setup Assistant, with no way to log in remotely, and on Apple silicon Recovery needs someone to hold the power button. So the provider has to do it.

- **Hetzner:** in Robot, open Support, pick the server, and send a general technical request. Ask for:
  - a full erase of the internal disk and the newest macOS they can install;
  - Remote Login on, with Screen Sharing and Remote Management off;
  - your public key added to the `hetzner` user.

  They reply with a new password. Don't count on the key being added; add it yourself if it isn't there.
- **Fallback:** book a KVM console with the provider, then use System Settings > General > Transfer or Reset > Erase All Content and Settings. Finish Setup Assistant over the KVM, turn on Remote Login, and carry on from [Setting up a fresh host](#setting-up-a-fresh-host).

## Undoing a change

| Area | Undo |
|---|---|
| SSH | `sudo rm /etc/ssh/sshd_config.d/000-hardening.conf`. New logins go back to passwords and `~/.ssh/authorized_keys`. |
| pf | `sudo launchctl bootout system/xyz.autonomys.pf`, `sudo rm /Library/LaunchDaemons/xyz.autonomys.pf.plist`, `sudo pfctl -a com.apple/050.autonomys -F rules`, then `sudo rm /etc/pf.anchors/autonomys`. |
| Application firewall | `sudo /usr/libexec/ApplicationFirewall/socketfilterfw --setglobalstate off` |
