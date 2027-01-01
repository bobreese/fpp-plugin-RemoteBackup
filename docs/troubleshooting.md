# Troubleshooting

[← Back to README](../README.md)

- [A Discovered Remote's Address Never Works](#a-discovered-remotes-address-never-works)
- [SSH key failures](#ssh-key-failures)
  - [What the automatic key re-push can and can't fix, and the exit codes involved](#what-the-automatic-key-re-push-can-and-cant-fix-and-the-exit-codes-involved)
  - ["key push failed - click 'Push SSH Key' to retry with a password"](#key-push-failed---click-push-ssh-key-to-retry-with-a-password)
  - ["sshpass is not installed on the Host."](#sshpass-is-not-installed-on-the-host)
  - ["No local SSH key found; re-run the plugin install script."](#no-local-ssh-key-found-re-run-the-plugin-install-script)
  - ["Timed out connecting/authenticating to `<address>`."](#timed-out-connectingauthenticating-to-address)
  - ["Key push failed (rc=N): `<raw ssh output>`"](#key-push-failed-rcn-raw-ssh-output)
  - [Clock skew between the Host and a remote](#clock-skew-between-the-host-and-a-remote)
  - [A reimaged/rebuilt remote ("new SD/boot device")](#a-reimagedrebuilt-remote-new-sdboot-device)
  - [The push reports success, but backups still fail with "Permission denied (publickey)"](#the-push-reports-success-but-backups-still-fail-with-permission-denied-publickey)
- [Backup Destination Missing](#backup-destination-missing)
  - [Plugging the drive back in doesn't automatically resolve this](#plugging-the-drive-back-in-doesnt-automatically-resolve-this)
- [Backup Space Insufficient](#backup-space-insufficient)
- [Remote Playing a Sequence](#remote-playing-a-sequence)
- [Scheduled Backup - Remote(s) Failed](#scheduled-backup---remotes-failed)
- [Settings Reset to Defaults](#settings-reset-to-defaults)
- [Email Notifications Stopped After an FPP OS Upgrade](#email-notifications-stopped-after-an-fpp-os-upgrade)
- [A USB/SSD Drive Shows Two Partitions](#a-usbssd-drive-shows-two-partitions)
- [My Network Share Doesn't Show Up as a Destination / This Doesn't Work in Docker or a VM](#my-network-share-doesnt-show-up-as-a-destination--this-doesnt-work-in-docker-or-a-vm)

## SSH key failures

Checking a remote's box (or manually adding one) pushes the Host's dedicated backup SSH
key to it automatically in the background - see [How Remote Backup
Works](how-it-works.md). This section covers what it looks like when that fails, and how
to fix each case. All of this is handled by `scripts/ssh_setup.sh`, whether it's fired
automatically on selection or manually via the "Push SSH Key" button.

### What the automatic key re-push can and can't fix, and the exit codes involved

A Dry Run or backup that fails because a remote rejects this Host's current SSH key
(detected from the log text `Permission denied (publickey`) is handled automatically:
`run_backup.sh` re-pushes the key itself (the same push "Push SSH Key" does, using
whatever default password is configured) and retries the transfer once, before this
ever reaches you as a failure - across every path through the script (a scheduled run,
a manual Dry Run/Start Backup, or Backup Now). See ["The push reports success, but
backups still fail with Permission denied
(publickey)"](#the-push-reports-success-but-backups-still-fail-with-permission-denied-publickey)
below for what it looks like when you still see that error afterward - this section is
about exactly when that can happen, and when it can't.

Only one retry is ever attempted, and only on that one specific signature in the log.
Two different kinds of limits worth knowing apart: cases that never trigger it at all (a
different problem, correctly left alone), and cases where it's attempted but fails on
its own (reported honestly, not masked).

**Never triggers an automatic retry - a different error entirely:**

- **A stale `known_hosts` entry on the Host's side** (`REMOTE HOST IDENTIFICATION HAS
  CHANGED`) - see [A reimaged/rebuilt remote](#a-reimagedrebuilt-remote-new-sdboot-device)
  below. Already handled by a *different*, already-existing mechanism
  (`rb_clear_stale_host_key()`, run before every connection), which this one doesn't
  duplicate or replace.
- **The remote is simply unreachable** - connection timed out, no route to host,
  connection refused, a DNS failure. No key involved; re-pushing one wouldn't help.
- **Destination-side problems** - the backup drive unmounted/disconnected, disk full on
  the Host. Never reaches the SSH layer at all.
- **The Host backing up itself** (shown as `local=1` in `engine.log`) - no SSH, no key,
  not applicable.
- **A file-level "Permission denied" during the transfer itself** - e.g. a root-owned
  file on the remote rsync can't read. Different message (no `(publickey` suffix); a
  repush wouldn't fix a file permission problem on the remote's filesystem anyway.

**Does trigger an automatic retry, which then fails on its own** (the normal error is
reported either way, exactly as it would have been without this feature):

- **The remote's real password no longer matches the configured default** (or `falcon`)
  - by far the most common case; see the password-mismatch guidance
  [below](#key-push-failed---click-push-ssh-key-to-retry-with-a-password).
- **Password authentication disabled on the remote's `sshd`.** Different from a wrong
  password - even the *correct* one won't work if the server refuses that auth method
  entirely (a common hardening step). No automatic or manual password-based push can fix
  this; the key needs to get onto that remote by some other means (console access, an
  already-trusted different key, etc.).
- **The Host's own key files are missing** - see ["No local SSH key
  found"](#no-local-ssh-key-found-re-run-the-plugin-install-script) below; there's
  nothing to push.
- **`sshpass` missing from the Host** - see
  [below](#sshpass-is-not-installed-on-the-host).
- **The remote's filesystem can't be written to** - read-only remount, disk full -
  `authorized_keys` can't be appended even with the correct password.
- **A firewall/fail2ban-style block** that kicked in from repeated failed attempts.
  Reported as a connection-level failure on the retry, not an auth one.

Either way, `engine.log` shows exactly what happened and why - look for a line like
`<id>: auto key push failed - not retrying: <raw ssh_setup.sh output>`, which carries
the same raw text/code described in [Key push failed
(rc=N)](#key-push-failed-rcn-raw-ssh-output) below.

**On exit codes specifically:** OpenSSH's own `ssh` client exits `255` for *any* error
before the remote command runs - a rejected key, a stale host key, a timeout, a refused
connection, all of it. Since the main backup/dry-run transfer uses `ssh` as rsync's
transport, rsync inherits that same `255` whenever the ssh connection itself never came
up, regardless of *which* of those caused it. That's precisely why `run_backup.sh`
greps the log's actual text rather than branching on the exit code alone for this -
`255` alone can't tell these cases apart; only the message can. Contrast that with `23`
("Partial transfer due to error") and `24` ("Partial transfer due to vanished source
files"), rsync's own documented meanings for a connection that *did* succeed but had
individual files fail or disappear mid-transfer - see the comments in
`scripts/run_backup.sh` for the full reasoning behind how each of those is classified.

[↑ Back to top](#troubleshooting)

### "key push failed - click 'Push SSH Key' to retry with a password"

Shown next to a remote on the Config page right after the automatic push (on
check/manual-add) fails. This is a summary status, not the actual error - click **Push
SSH Key** to see (and fix) what actually went wrong; it opens a password prompt and
retries, and any failure from that retry shows as a toast with the specific reason
(see below).

The most common cause by far is a **password mismatch**: the automatic push tries the
Config page's "SSH password" field if set, otherwise FPP's factory default `falcon` - if
the remote's actual `fpp` user password is something else (changed at some point, or a
custom image), the silent automatic attempt fails. Click **Push SSH Key** and enter the
remote's actual current password.

### "sshpass is not installed on the Host."

The Host is missing `sshpass`, which `ssh_setup.sh` needs to supply a password
non-interactively. `fpp_install.sh` installs it automatically, so this normally only
shows up if it was later removed from the system some other way. Fix: `sudo apt-get
install -y sshpass` on the Host, or skip the button entirely and copy
`~fpp/.ssh/id_rsa_remotebackup.pub` to the remote's `~fpp/.ssh/authorized_keys` by hand.

### "No local SSH key found; re-run the plugin install script."

The Host's own dedicated keypair (`~fpp/.ssh/id_rsa_remotebackup` /
`id_rsa_remotebackup.pub`) is missing - normally only possible if it was deleted outside
the plugin after install. Fix: re-run `scripts/fpp_install.sh` on the Host to regenerate
it, then push the key to each remote again.

### "Timed out connecting/authenticating to `<address>`."

The Host couldn't reach the remote at all within the connection window. Check that the
address/port in the remote's row (or Config's SSH port setting) are correct, that the
remote is powered on and actually reachable on the network from the Host, and that
nothing (a firewall, a VPN, a wrong subnet) is blocking port 22 (or whatever port is
configured) between them.

### "Key push failed (rc=N): `<raw ssh output>`"

The catch-all for anything `ssh`/`sshpass` itself reported that doesn't match one of the
cases above - the raw error text from the attempt is included directly in the message.
Common text to look for inside it:

- **`Permission denied, please try again.`** (possibly repeated) - the password sent was
  wrong. Same fix as the password-mismatch case above: click **Push SSH Key** and enter
  the remote's actual password.
- **`Connection refused`** - something is listening at that address but nothing is
  accepting SSH connections on the configured port; check the remote's `sshd` is running
  and the port is correct.
- **`No route to host`** - a network-level problem reaching the address at all (routing,
  the remote is actually offline, wrong subnet/VLAN).
- **`Could not resolve hostname`** - only relevant if the remote was added by hostname
  rather than IP and that hostname doesn't resolve from the Host; add or re-add the
  remote using its IP address instead as a workaround.

### Clock skew between the Host and a remote

Confirmed in the wild: a remote whose system clock had drifted far enough from the
correct time caused connection/authentication attempts to it to fail outright, in a way
that didn't match any of the specific causes above (not a password mismatch, not a stale
host key, network reachability looked fine) - FPP itself refused to treat the connection
as valid once the clock gap was that large. If a remote is failing for no reason you can
otherwise pin down, check whether its clock has drifted - `date` over SSH on both the
Host and the remote is the fastest way to compare - and that it's actually syncing via
NTP (a remote that's been powered off for a long time, or has no working internet/NTP
access, can drift significantly). Fixing the remote's time sync resolves this.

### A reimaged/rebuilt remote ("new SD/boot device")

A remote that keeps the same IP/hostname but gets new SSH host keys (a fresh SD card, a
factory reset, a from-scratch rebuild) would normally make *every* SSH connection to it
fail outright with `REMOTE HOST IDENTIFICATION HAS CHANGED`, regardless of password. This
plugin clears any stale `known_hosts` entry for a remote's address before every
connection attempt it makes (both the automatic push and the manual "Push SSH Key"
button use the same script), so this specific failure is already handled automatically -
you should not normally see it. If the rebuilt remote's password also changed (e.g. it's
back to the factory default `falcon` after previously having been customized, or vice
versa), that's a plain password mismatch - see above.

### The push reports success, but backups still fail with "Permission denied (publickey)"

This shows up in a remote's own rsync log, or in that remote's error summary on the
Status page, once an actual backup or dry run is attempted - not during the key push
itself. The backup/dry-run connection (`scripts/run_backup.sh`) authenticates with the
key only, no password fallback, so this means the key was never actually accepted by
that remote despite what the Config page's status showed.

**If you're seeing this, the automatic key re-push described
[above](#what-the-automatic-key-re-push-can-and-cant-fix-and-the-exit-codes-involved)
already ran and already failed** - that section covers exactly why that can happen and
how to tell which case you're in from the logs. The permissions cause described below
(an `authorized_keys` file `sshd` silently ignores for being too permissive, from a key
copied there by `scp` or some other tool outside this plugin) is one specific reason the
automatic retry itself can fail, not a reason it would be skipped.

The rarer cause is wrong permissions on the remote's `~/.ssh` directory or
`authorized_keys` file - `sshd` will silently ignore an `authorized_keys` file it
considers too permissive, which looks identical to "the key just isn't there" from the
Host's side. `ssh_setup.sh` always fixes these permissions (`700`/`600`) itself as part
of a push through this plugin (automatic or manual), so this is only really a risk if
the key was ever copied to that remote by some other means. Fix: click **Push SSH Key**
by hand - same as the automatic retry already tried, but worth confirming directly, and
this is where you'd notice if the permissions themselves are the actual blocker rather
than the key or password.

[↑ Back to top](#troubleshooting)

## A Discovered Remote's Address Never Works

The Config page's auto-discovery (`scripts/probe_remotes.sh`) reads FPP's own
MultiSync system list, which reports every address it has ever seen a given system at
- not just one. A remote with a USB Ethernet dongle in addition to its built-in port
(a common way to give a Falcon-controller-driving remote its own private output network
on the built-in interface, separate from the home/show LAN on the dongle) genuinely has
two real addresses, and both get reported under the same hostname. Confirmed in the
field: discovery consistently picked the private output-network address instead of the
reachable LAN one for some remotes, so a push/backup against that auto-filled address
always failed (`Connection refused` or `Connection timed out` in `engine.log`,
depending on whether anything on that private network even answers on port 22) - the
Config page "saw" the remote, it just filled in an address that could never work,
which looked indistinguishable from the remote not being discovered at all.

This is now handled automatically: discovery scores an address that shares a subnet
with one of the **Backup Host's own** interfaces above any other real (non-link-local)
IPv4 address, so it reliably lands on the one actually reachable from here rather than
whichever one happened to sort first in FPP's API response. If you're still seeing a
remote populate with an obviously-wrong address after updating, or you're not sure
which address is "right," check that address against the Host's own subnet (Config
page's Host Info, or `ip addr` on the Host itself) - the one on the same subnet as the
Host is always the correct choice regardless of which physical port it's on at either
end. A remote that genuinely isn't reachable by any address FPP has ever seen it at
still has to be added manually with its real LAN address.

[↑ Back to top](#troubleshooting)

## Backup Destination Missing

If a configured destination drive (USB/NVMe/SSD, anything other than the SD Card/System
Storage fallback) stops being found mounted, a popup titled **"Backup Destination
Missing"** appears on whichever of the Status or Config page happens to be open at the
time - each page checks independently, so it doesn't matter which one you have up:

<img src="../help/Backup_Missing.png" alt="Backup Destination Missing popup, showing the missing drive's mountpoint and the Halt Backups / Use Failover buttons" width="480">

It offers two choices:

- **Halt Backups** - refuses any backup run, manual or scheduled, with a clear reason
  (`data/logs/engine.log`, and FPP's own Scheduler command output for a scheduled run) for
  as long as the situation is unresolved. Use this if you want to investigate (is the
  drive unplugged? did it fail?) before deciding where backups should go next.
- **Use Failover** - immediately switches the destination to SD Card / System Storage
  (the same fallback option always shown in the Config page's storage list) - always
  available since it's just the filesystem root, no drive to plug in or format. Backups
  resume on the next scheduled or manual run, written into a dedicated
  `/home/fpp/media/backups` folder, same as if you'd selected that option yourself. Both
  choices take effect immediately - neither needs a separate "Save Settings" click.

**The popup only appears once per "episode."** It won't re-appear on every poll while the
drive is still missing and you haven't picked yet, and it stays quiet once you've picked
Halt (repeating it would be pure noise - the situation is already handled). It resets and
can appear again the next time the same, or a different, destination goes missing.

**A halt clears itself automatically** - no separate "resume" step needed - the moment
either of these happens:

- The missing drive is seen mounted again at its usual mountpoint (see "Plugging the
  drive back in" below - this takes a couple of manual steps, not just reconnecting it).
- A different destination is saved on the Config page (picking a new one is itself
  the fix).

Choosing **Use Failover** clears it too, immediately, as part of switching the
destination to "/" - which can never itself be reported as "missing," since the root
filesystem always exists.

### Plugging the drive back in doesn't automatically resolve this

Physically reconnecting the same USB drive (or powering it back on) does **not** get it
automatically remounted, and the popup/halt won't clear on its own just because the
drive is physically present again. This plugin's `/etc/fstab` entry only remounts a
drive at *boot time* - there's no hot-plug automount set up (no udev rule, no systemd
automount unit), which is deliberate: the same "type the device path to confirm" safety
model used for Format applies here too, so a drive never gets silently claimed as the
destination again without a step you can see happening.

To actually bring it back:

1. Open the Config page (if it isn't already the one you have up).
2. Click **"Rescan Storage Devices"** - the drive won't show up in the mounted list
   until this runs; simply having reconnected it isn't enough for the plugin to notice.
3. It reappears under **"USB drive(s) detected but not mounted."** Click **"Mount as
   Backups"** next to it (see [Setting up a USB backup drive](usb-drive-setup.md)) -
   Mount now also pre-selects it as the destination automatically, so this one click is
   generally all that's needed on the Config side.
4. Once mounted, the next `status` poll (Status or Config page, whichever is open) sees
   the destination present again and clears the halt automatically - no separate
   "resume" button to find.

[↑ Back to top](#troubleshooting)

## Backup Space Insufficient

**This section is about the primary backup (`run_backup.sh`).** The clone-to-secondary-
drive feature (`clone_backups.sh`) has its own, simpler version of the same idea: a
dry-run estimate against the secondary drive's current free space before starting,
refusing immediately with the estimated-vs-available byte counts if it won't fit. There's
no popup with Start Anyway/Replace Destination/Use Failover buttons for this one - a
refusal just shows up as a normal clone failure (`state: "error"`, with the reason in
`errorDetail`) wherever the Status page already shows clone status, the same as any
other clone error. The fix there is straightforward: free up space on the secondary
drive, or use a larger one.

Everything below is specific to the primary backup. Every real backup run (manual or
scheduled) starts with a pre-flight check: an estimate
of the total transfer size across every selected remote, compared against the
destination's free space right at that moment - the same `rsync --dry-run` pass a
regular Dry Run does, so it correctly credits files that already exist on the
destination instead of assuming a full re-copy every time. If the estimate exceeds
what's actually free, the run is refused before anything is copied, and a **"Backup
Space Insufficient"** popup appears on whichever of the Status or Config page happens to
be open:

**Destination is SD Card / System Storage: a 500MB reserve is always kept back.**
Every other destination (a dedicated USB/NVMe/SSD backup drive) can legitimately be
filled right up to the last byte - worst case, backups just fail until something's freed
up. SD Card/System Storage is different: it's the same filesystem FPP itself, its logs,
its database, and whatever sequence is actively playing all depend on, so running it down
to a few KB free risks the *system* misbehaving, not just backups. The pre-flight check
reserves 500MB there unconditionally (not configurable) - so on this destination, the
popup can appear even when the estimate technically "fits," if fitting would leave less
than 500MB free afterward. This also applies when **autoFailoverOnLowSpace** switches a
scheduled run's destination to SD Card automatically (see below) - it's re-checked against
the SD card's own free space (with the same 500MB reserve) rather than assumed to have
room just because it was switched to.

**This includes eMMC, not just a physical SD card.** Some FPP boards (several
BeagleBone-family boards, some all-in-one controllers) boot from onboard eMMC storage
instead of a removable SD card - as far as this plugin (and FPP itself) is concerned,
that's the same "SD Card / System Storage" destination and carries exactly the same
risk, for the same reason: it's still the filesystem the OS itself is running from,
whichever physical media it happens to be. Everything above - the 500MB reserve, the
`autoFailoverOnLowSpace` re-check, all of it - applies identically whether that storage
is a physical SD card or onboard eMMC.

This is specifically about eMMC acting as the **boot/root device** - some boards can
instead boot from a physical SD card and expose onboard eMMC as separate, non-root
storage (closer to how this plugin already treats a USB drive). An eMMC used that way
doesn't carry the risk described above, since it isn't what the OS depends on to keep
running.

**Confirmed on real hardware: this plugin currently can't use a non-root eMMC as a
backup destination at all.** Verified on a BeagleBone Black Industrial booted from a
physical SD card, with its onboard eMMC present but unmounted: `lsblk` reports the same
`TRAN` value, `"mmc"`, for both the SD card and the eMMC - Linux's MMC/SD controller
stack doesn't distinguish "SD card" from "eMMC" at that layer at all. This plugin's
storage detection only recognizes NVMe, SATA/ATA, and USB-attached drives as selectable
destinations alongside the SD Card/System Storage fallback, so a non-root eMMC - reporting
the same transport type as the SD card it's sitting next to, while also not being the
root disk - matches none of those rules and doesn't appear as an option, mounted or not.
This is a real, current limitation, not a hypothetical one. It's being raised with FPP's
developers to understand whether there's a deliberate reason NVMe/SATA/USB were the ones
supported and eMMC wasn't - this note will be updated once that's resolved either way.

- **Start Anyway** - proceeds despite the warning. Useful if the estimate looks stale
  (e.g. you just freed up space) - the transfer may still only partially complete if it
  genuinely doesn't fit, same as before this check existed.
- **Replace Destination** - pick any other currently-mounted drive with enough room for
  the estimated transfer, right from the popup.
- **Use Failover** - switch to SD Card / System Storage (always available, no drive
  required).
- **Stop Backup** - leave it refused, and make sure nothing is left running. In the
  normal case there's nothing to stop - this refusal always happens before the run is
  ever marked active or any file is transferred - but it also kills any tracked
  per-remote process and clears the active-run flag, the same as the Status page's own
  Stop button, as a safety net. Nothing runs again until you come back and pick one of
  the above, or fix the space situation yourself and try again.

Picking Start Anyway, Replace Destination, or Use Failover automatically retries the
backup right away, using whatever's currently selected on the Config page - you don't
need to click Start Backup again yourself.

**Why this only shows up after a run was attempted, not before you click Start.**
Unlike a missing drive (a fact that's true or false at any moment, checked continuously),
"will this fit" requires actually estimating the transfer size, which takes real time -
there's no cheap way to know in advance. So the check happens as part of every real run
itself, and the popup reflects a run that was just refused, not a warning shown before
you've clicked anything.

**A scheduled run has nobody to answer that popup**, so it applies a fixed policy
instead: refuse and log a clear reason (same as a manual run, just with no popup for
anyone to see until they next open the Status or Config page), unless **"If a scheduled
run's destination doesn't have enough free space, switch automatically to SD Card /
System Storage"** is turned on in Config's Backup Options - off by default, so a
scheduled backup never lands somewhere unexpected without you having explicitly opted
into that.

**The pre-flight check adds real time to every real run** - it's doing a full
Dry-Run-equivalent pass before the actual transfer starts, not a cheap instant check.
For a large or many-remote backup, expect the run to take noticeably longer overall than
it did before this existed. There's no setting to skip it entirely; `--skip-space-check`
(used internally by "Start Anyway") is the only way past it, and it only applies to that
one retry.

[↑ Back to top](#troubleshooting)

## Remote Playing a Sequence

Before a real run touches anything, every selected remote's own FPP API is checked for
whether it's currently playing a sequence - pulling media off a device's SD card while its
own fppd is actively reading those same files risks stutters or dropped frames during a
live show. Config's Backup Options has a setting for what happens next:

- **Stop the whole backup (default)** - refuses the *entire* run, not just the busy
  remote, with a clear reason logged (`data/logs/engine.log`, and FPP's own command output
  for a scheduled run). A manual Start Backup/Dry Run click shows this as an immediate
  error toast instead of even starting.
- **Skip that remote and back up the others instead** - leaves just the busy remote(s) out
  of this run and proceeds with everything else selected. The busy remote's own SD card is
  never read either way, but its own status entry on the Status page shows as **Skipped
  (playing)** rather than silently not appearing, and a manual click gets an immediate
  toast naming who's being skipped. **Worth knowing:** the *other* remotes' rsync transfers
  still run on the same network while the busy one's show is live - that's its own possible
  source of contention/timing risk for a synced show, even though nothing reads from the
  playing device directly. If every selected remote turns out to be playing at once,
  skipping down to nothing is treated the same as Stop - the whole run is refused rather
  than "completing" having backed up nothing.

**A scheduled run has nobody to answer for itself**, so whichever policy is selected just
applies outright, same as a manual run's outcome minus the live toast. Since nobody's
watching it happen, the next time the Status or Config page is opened after a scheduled run
actually hit this (refused entirely, or skipped at least one remote), a one-time popup
titled **"Scheduled Backup - Remote(s) Playing"** reports what happened and, under Skip,
which device(s) were left out. Unlike Backup Destination Missing/Space Insufficient above,
this popup reports something that already finished, not an ongoing condition - it doesn't
come back on a page reload, only clicking its OK button (or a *later* scheduled run hitting
this same situation again) clears it.

[↑ Back to top](#troubleshooting)

## Scheduled Backup - Remote(s) Failed

A per-remote failure (SSH connection trouble, rsync error, a remote refusing the transfer,
etc.) always shows up as a red row in the Status page's table, with the error in a tooltip -
but that only helps if you're actually looking at the page when it happens. For a manual
run you're already watching it live; for a **scheduled** run, nobody is. So the same
"nobody was watching it happen" popup mechanism as Remote(s) Playing above applies here too:
if a scheduled run finishes with one or more remotes in a real error state, the next time
the Status or Config page is opened, a one-time popup titled **"Scheduled Backup -
Remote(s) Failed"** lists which remote(s) failed and why. Like the Remote(s) Playing popup,
this reports something that already finished - it doesn't come back on a page reload, only
clicking its OK button (or a later scheduled run hitting a new failure) clears it. A remote
merely skipped for playing a sequence doesn't trigger this popup - that's Remote(s) Playing's
job above; this one is specifically for real failures.

[↑ Back to top](#troubleshooting)

## Settings Reset to Defaults

If Config suddenly shows every setting back at its default (destination cleared, remote
list empty, options unchecked) with no changes made on purpose, `data/settings.json` itself
became empty or invalid. Nothing about a normal Save Settings, a halt/failover, or any of
this plugin's own writes can produce that outcome (they're all atomic write-then-rename), so
this always traces back to something else touching `data/` from outside a normal Config page
interaction.

**Two backups are kept, in two different places, specifically because one alone wasn't
enough.** The first version of this fix kept a single `data/settings.json.bak` right next
to the live file, refreshed on every successful settings write. That helped, but a real
follow-up incident proved it wasn't independent protection: whatever is doing this wipes
(or replaces) the whole `data/` directory, not just the one file inside it, so a backup
living in that same directory goes down with it. A second copy is now kept entirely outside
`data/` - and outside this plugin's own directory altogether - at
`/home/fpp/media/plugindata/fpp-plugin-RemoteBackup/settings.json.bak`, FPP's own
designated location for plugin data that should outlive the plugin's own installed
directory (a normal uninstall/reinstall never touches `plugindata/`, only
`plugins/<name>`), specifically so a wipe of the plugin's own directory can't reach it.

If the live file is ever found empty or unreadable, it's checked and restored automatically
the next time anything touches it - a page load, an ajax request, or even just a script
sourcing `scripts/lib_common.sh` - trying the in-`data/`-dir backup first, then the external
one if that's also broken. `data/logs/engine.log` and `data/logs/ajax.log` log a `RECOVERED
settings.json from ...` line naming which of the two it recovered from. Only if *both*
backups are found broken at the same time does it fall back to plain defaults and persist
those, rather than continuing to fail (and re-log the same warning) on every single request.

[↑ Back to top](#troubleshooting)

## Email Notifications Stopped After an FPP OS Upgrade

Confirmed in the field: a Host that went through a full FPP OS re-image (not just a
`fpp-update` git pull - `fppd.log` shows a `os-upgrade START/FINISH` line for something
like `Pi64-10.5_2026-12.fppos`) can go completely quiet on email, with no error anywhere
to point at. Right after that kind of upgrade, FPP also force-reinstalls every plugin it
flagged as needing it (`Setting pluginReinstallNeededAfterOS changed from 1 to
fpp-plugin-RemoteBackup` in `fppd.log`, followed by an uninstall/install pair in
`fpp_plugin_manager.log`) - which looks alarming next to a "stopped getting emails"
report, but is a red herring here. That reinstall's `data/settings.json` restore (see
[Settings Reset to Defaults](#settings-reset-to-defaults) above) ran correctly and this
plugin's own `emailNotify*` settings came back untouched.

The real cause is one directory up the stack: FPP's outbound mail relay
(exim4's actual smarthost configuration under `/etc/exim4`) is OS-level
configuration, not data on persistent media. An OS re-image rebuilds `/etc` from the
fresh image, so exim4 comes back unconfigured even though **FPP's own Settings > Email
page still shows your `emailAddress`/`emailserver`/`emailpass`/etc. values** - those live
in FPP's own settings, which did survive. The mismatch between "the settings are all
still there" and "nothing arrives" is what makes this confusing: everything this plugin
reads (`rb_send_status_email()` in `scripts/lib_common.sh`) looks correctly configured,
because it is - the plugin just hands the message to the system `mail` command exactly
like FPP's own Send Test Email button does, and that command accepts it locally
regardless of whether exim4 can actually relay it anywhere afterward.

**Fix:** on FPP's own Settings > Email page, click **Configure Email** again (even
though every field already shows the right values), then **Send Test Email** to confirm
it actually arrives. Re-clicking Configure Email is what re-applies those stored values
into exim4's real relay config - simply having the correct values saved isn't enough by
itself after a re-image.

If Send Test Email already works and you're still not seeing run-summary emails from
*this plugin specifically*, that's a different, simpler cause: `emailNotifyOutcome` on
the Config page defaults to `failed_or_skipped`, so a fully clean run (every remote
`rc=0`, nothing skipped) is working exactly as designed and intentionally doesn't send
anything. Set it to `all` if you want an email after every run regardless of outcome.

[↑ Back to top](#troubleshooting)

## A USB/SSD Drive Shows Two Partitions

If Config's storage list shows a drive split into two entries - a large one already
formatted (exfat/ext4, offered as "Mount as Backups") plus a small extra one (often
around 16 MB, "no filesystem - needs formatting first") - this isn't something this
plugin's own formatting created. **Format & Mount as Backups** always operates on the
*whole disk*, not just whichever partition entry you click: it wipes every signature
on the whole drive (`wipefs -a`) and writes a brand-new GPT table with exactly **one**
partition spanning 0-100% (`parted mklabel gpt mkpart primary 0% 100%`) - there's no
code path that produces a second partition. The button next to the already-formatted
entry is "Mount," not "Format," which is the tell: this plugin never formatted that
partition, so the split predates it - most often factory partitioning on the drive
(a small reserved/utility partition is common on external SSDs) or an earlier format
by something other than this plugin.

To consolidate into one clean partition spanning the whole drive, click **Format &
Mount as Backups** on either entry - it wipes the *entire* disk regardless of which
partition you clicked, leaving a single fresh partition using all of it. This erases
everything currently on the drive, including the already-formatted partition, so only
do it if there's nothing there worth keeping (or back it up elsewhere first).

[↑ Back to top](#troubleshooting)

**Root-caused, in the wild, to this plugin's own uninstall script.** Two occurrences inside
about a day were traced on a real system by cross-referencing `data/logs/ajax.log`/
`engine.log` against that Host's FPP support-zip logs (`logs/fpp_plugin_manager.log`,
`logs/fppd.log`, `logs/syslog.log`). Both times, `settings.json` turned up broken within
seconds to minutes of FPP's own plugin manager reinstalling this plugin - an **uninstall**
of the old version immediately followed by a fresh **install** - which is how FPP applies a
routine update, not just a genuine user-requested removal. `scripts/fpp_uninstall.sh`
unconditionally deleted the external settings backup on every uninstall it ran, at the same
moment FPP's own directory wipe (external to that script, part of FPP's normal uninstall
flow) took the live file and its in-`data/`-dir backup with it - all three copies gone at
once, on every routine update, with nothing left for the self-heal logic above to recover
from.

Fixed: that deletion is now gated behind `--purge-backups`, the same explicit flag already
required to delete backup folders (FPP's own uninstall flow never passes it, whether for a
routine update or otherwise). A routine reinstall now leaves the external backup in place,
so self-heal recovers the live file from it automatically the next time anything touches
settings - a real, deliberate `fpp_uninstall.sh --purge-backups` still removes it. What
actually schedules FPP to reinstall this plugin in the first place (an OS-level systemd
timer/cron job outside FPP's own application source, or something specific to that install)
wasn't pinned down - but with the deletion itself fixed, it no longer matters: a routine
reinstall self-heals instead of losing everything.

[↑ Back to top](#troubleshooting)

## My Network Share Doesn't Show Up as a Destination / This Doesn't Work in Docker or a VM

Both expected, not a bug - see [Network Shares and Virtual
Machines](network-shares-and-virtualization.md) for the plain-language explanation of why a
NAS/SMB/NFS share never appears in the storage list, and why running FPP itself under
Docker, Hyper-V, or another VM isn't something this plugin (or FPP) supports.
