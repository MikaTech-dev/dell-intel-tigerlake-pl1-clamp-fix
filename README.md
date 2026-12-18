# intel-rapl-mmio-pl1-override

A boot-time fix for the 10.5 W Intel RAPL MMIO package power clamp seen on a Dell Vostro 14 5410 with an i5-11300H running CachyOS. The MMIO RAPL long-term limit stayed at 10.5 W while the MSR limit read 30 W. The clamp was confirmed on CachyOS. BIOS, EC firmware and kernel behavior vary, so another Vostro 14 5410 or i5-11300H may not show it. The Dell Inspiron 15 5510 is the sister model and shares the platform. It may be affected, but it has not been tested here.

On the tested machine an 8-thread load boosts for a few seconds and then sits at 10.5 W and 1.5-1.7 GHz at 67 C. Writing 25 W to `/sys/class/powercap/intel-rapl-mmio:0/constraint_0_power_limit_uw` lets the same load hold about 21-23 W and 2.8-2.9 GHz until it reaches the 91 C thermal ceiling.

It was tested on CachyOS (Arch-based), kernel 7.3.8-1-cachyos, systemd 262, KDE Plasma 6 Wayland and BIOS 2.42.0. It targets Linux systems that expose `intel-rapl-mmio` (Tiger Lake-H and similar) and have systemd, polkit and `notify-send`. Only the setup above has been tested.

## What it does

- A root systemd oneshot service writes the configured package limit to the MMIO RAPL knob at boot, reads it back and retries because the EC can undo the write.
- The boot service can save the pre-write value so the edit helper can restore it later. It never overwrites an existing saved value.
- A user service checks the limit at graphical login. It shows the success notification once per boot when the service applied the limit, and shows a Retry and Dismiss notification when the value is wrong. It stays silent when the value is already at target with no change or the fix is disabled.
- Retry restarts only the helper service through a narrow polkit rule. It does not restart the machine or session.
- An edit helper shows the detected setup and can change the target or revert to the saved original.
- Demo mode previews the notifications without changing system settings.

## Requirements

- `/sys/class/powercap/intel-rapl-mmio:0/constraint_0_power_limit_uw` must exist and be writable by root.
- The sibling `constraint_0_max_power_uw` must be readable so the installer and edit helper can validate wattage.
- systemd with a user manager and a desktop session that starts `graphical-session.target`. KDE Plasma 6 Wayland does.
- polkit with the `org.freedesktop.systemd1.manage-units` action.
- libnotify's `notify-send` with `--action` and `--wait` support (0.8.x) and a notification daemon that renders actions. KDE Plasma does.

If your desktop does not start `graphical-session.target`, add `/usr/local/bin/intel-rapl-mmio-pl1-report.sh` to autostart instead.

## Installation

```bash
git clone https://github.com/MikaTech-dev/intel-rapl-mmio-pl1-override.git
cd intel-rapl-mmio-pl1-override
sudo ./install.sh
```

Run the installer as your normal user with sudo, not from a root shell, because it needs to know which desktop user gets the login unit and polkit rule.

Before it writes anything, the installer checks the commands it needs, the session bus, the MMIO knob and platform maximum, notify-send action support, polkit, config and state permissions, and the unit files. It then prints the detected setup:

```text
Detected setup:
  Current MMIO limit : 25 W
  Platform maximum   : 35 W
  Configured target  : 25 W (existing config)
  Original detected  : not captured yet
  Fix enabled        : yes
```

It asks for the package limit in watts. The default is the current target, or 25 W on a first install. The value must be a positive whole number within the platform maximum; bad input asks again with the reason.

Then it asks whether to save the original limit, defaulting to yes. If the live value differs from your target, it offers to save that value. If the live value already equals the target, it offers to capture the original on the next boot before applying the fix. An empty answer means yes. Answering no writes `CPU_PL1_SAVE_ORIGINAL=0` and leaves capture off until a later reinstall offers it again.

The saved value is stored in raw microwatts at `/var/lib/intel-rapl-mmio-pl1/original-limit-uw` so 10.5 W stays exact. The UI and status lines show watts. On each boot, the service refreshes this file once before applying the override (tracked via `/run/intel-rapl-mmio-pl1.status.boot-captured`), so mid-session restarts skip it and any stale value from install time is corrected on the next boot.

If this boot already has 25 W applied by hand, the installer cannot see the original clamp and will not store 25 W as the original. It leaves capture pending, and the boot service saves the real pre-write value on the next boot. Rebooting before installing lets it capture 10.5 W right away.

After the prompts the installer runs the test suite against the effective config, including your chosen wattage. If a check fails it prints the failure and exits without installing. If everything passes, it asks for confirmation and then writes `/etc/intel-rapl-mmio-pl1.conf`, installs the helper and scripts, saves the original when needed, installs and starts the boot service, writes the polkit rule, and enables the login unit. Before the install commits, it checks the desktop notifications: the success notification waits (up to 15s before timeout and proceeding) for the window to close, and the failure notification waits for Retry or Dismiss. A failed notification check, a service failure, or an interrupt rolls back the installed files and services and restores the previous power limit.

### Installer options

| Option | What it does |
| --- | --- |
| `--check` | Runs the environment checks and test suite without prompting or installing. |
| `--yes`, `-y` | Skips the prompts and notification checks, uses the existing target or 25 W on a first install, and agrees to save the original limit. |
| `-h`, `--help` | Prints the usage summary. |

These are the only user-facing install options. The `PL1_*` environment overrides exist for the test suite and temporary installs; they are not needed for normal use.

## Usage

### Boot service

`intel-rapl-mmio-pl1.service` runs at boot. It writes the configured target, waits for the value to settle, reads it back and retries on a mismatch. It writes one status line to `/run/intel-rapl-mmio-pl1.status`.

The unit has no automatic restart or start burst limit. The retry loop lives in the script.

### Login report

`intel-rapl-mmio-pl1-report.service` runs the report script at graphical login. The script needs no root privileges.

| Command | What it does |
| --- | --- |
| `/usr/local/bin/intel-rapl-mmio-pl1-report.sh` | Runs the login check, shows a success notification after a boot-time change, and shows the failure notification when the limit is wrong. |
| `/usr/local/bin/intel-rapl-mmio-pl1-report.sh --check` | Prints the live value and status. Exits 0 when the value matches or the fix is disabled, and exits 1 on a mismatch. |
| `/usr/local/bin/intel-rapl-mmio-pl1-report.sh --demo` | Shows the example failure notification. Clicking Retry shows the example success notification. |
| `/usr/local/bin/intel-rapl-mmio-pl1-report.sh --demo-success` | Shows only the example success notification and waits for it to close or time out after 15 seconds. |
| `/usr/local/bin/intel-rapl-mmio-pl1-report.sh --success-check` | Shows the success notification and waits up to 15 seconds for it to close. Used by the installer. |
| `/usr/local/bin/intel-rapl-mmio-pl1-report.sh --notify-success` | Shows the success notification without waiting. Used by the edit helper. |
| `/usr/local/bin/intel-rapl-mmio-pl1-report.sh --help` | Prints the usage summary. |

The demo commands do not read or write the power limit and do not need root.

### Edit helper

`intel-rapl-mmio-pl1-edit.sh` shows the detected setup and changes the configured target or restores the saved original. It needs root.

| Command | What it does |
| --- | --- |
| `sudo /usr/local/bin/intel-rapl-mmio-pl1-edit.sh` | Shows the setup and offers to change the limit, revert to the original, or quit. |
| `sudo /usr/local/bin/intel-rapl-mmio-pl1-edit.sh --show` | Prints the setup summary and exits. |
| `sudo /usr/local/bin/intel-rapl-mmio-pl1-edit.sh --set WATTS` | Sets the target in whole watts, enables the fix, restarts the service and checks the live value. |
| `sudo /usr/local/bin/intel-rapl-mmio-pl1-edit.sh --revert` | Writes the saved original back with retries and readback checks, disables the fix and writes a `DISABLED` status. |
| `sudo /usr/local/bin/intel-rapl-mmio-pl1-edit.sh --help` | Prints the usage summary. |

`--set` rejects a value above the platform maximum. It updates the target and enabled flag while preserving comments and other config lines, restarts the service, and shows a success notification. `--revert` refuses if no valid original was saved, or if the stored file is malformed or unsafe. If either command fails or is interrupted, it restores the previous config, status and service state, then writes the previous power limit back. The saved original and target stay in place after a revert, so you can enable the fix again later with `--set` or a reinstall.

### Service and status commands

```bash
systemctl status intel-rapl-mmio-pl1.service
cat /run/intel-rapl-mmio-pl1.status
sudo systemctl restart intel-rapl-mmio-pl1.service
```

The restart command is the same one the notification's Retry button runs.

## Configuration

The fix, report and edit scripts read `/etc/intel-rapl-mmio-pl1.conf`. The repository ships `config/intel-rapl-mmio-pl1.conf`:

```sh
CPU_PL1_ENABLED=1
CPU_PL1_SAVE_ORIGINAL=1
CPU_PL1_WATTS=25
CPU_PL1_FILE=/sys/class/powercap/intel-rapl-mmio:0/constraint_0_power_limit_uw
CPU_PL1_STATUS_FILE=/run/intel-rapl-mmio-pl1.status
CPU_PL1_ORIGINAL_FILE=/var/lib/intel-rapl-mmio-pl1/original-limit-uw
CPU_PL1_ATTEMPTS=10
CPU_PL1_RETRY_DELAY=2
CPU_PL1_VERIFY_DELAY=1
```

| Key | Meaning |
| --- | --- |
| `CPU_PL1_ENABLED` | `1` applies the fix. `0` leaves the limit untouched, writes a `DISABLED` status and keeps the login report silent. |
| `CPU_PL1_SAVE_ORIGINAL` | `1` allows saving the pre-write limit. `0` disables capture. |
| `CPU_PL1_WATTS` | Long-term package limit in whole watts. |
| `CPU_PL1_FILE` | The RAPL MMIO package limit knob. |
| `CPU_PL1_STATUS_FILE` | Where the boot service writes its status line. |
| `CPU_PL1_ORIGINAL_FILE` | Where the saved original limit is stored in raw microwatts. |
| `CPU_PL1_ATTEMPTS` | Number of write and readback attempts. |
| `CPU_PL1_RETRY_DELAY` | Seconds between attempts. |
| `CPU_PL1_VERIFY_DELAY` | Seconds to wait before reading the value back. |

Reinstalling preserves comments and other edits, and updates only the target, enabled and save-original fields. The scripts reject invalid numbers, missing keys, bad flags and relative paths. As root, they also reject a config that is not root-owned or is group/other writable. A non-root preview reads the repository config.

The platform maximum is in `constraint_0_max_power_uw` (35 W on the tested machine). Sustained load on this laptop levels off around 21-23 W at 91 C, so a target above about 25 W mostly affects short bursts. Check the fan, heatsink and thermal paste before raising it.

## Checking status and troubleshooting

A successful boot line looks like this:

```text
OK time=2026-12-16T17:34:24+00:00 old=10.5W value=25W changed=1 attempts=1
```

A failure line includes the reason:

```text
FAIL time=... reason=readback_mismatch:got=10.5W:wanted=25W live=10.5W attempts=10
```

Common status reasons:

| Reason | What it means |
| --- | --- |
| `missing_or_unwritable:<path>` | The knob was missing or not writable during the attempts. |
| `write_failed:<error>` | The write itself failed. |
| `readback_mismatch:got=...:wanted=...` | The write was accepted but the value changed back, usually because the EC reset it. |

When the fix is disabled, the report check prints `DISABLED` and exits 0. The login check stays silent. A Retry that cannot restart the service shows the systemctl error in the next notification.

If the boot service keeps failing, check that the MMIO device exists, that the kernel exposes the expected knob, and that no other tool is resetting the same limit. The report's `--check` output includes the status line and the live value.

## Tests

Run the suite as root:

```bash
sudo ./tests/run-tests.sh
```

It checks the hardware knob, platform maximum, config validation and ownership, polkit, notify-send and the unit files. It then simulates the fix, report and edit scripts, including original capture and non-overwrite, disabled mode, a late or missing knob, EC readback mismatches, real Retry success and failure with a fake systemctl, success and failure notification checks, invalid config, leading-zero wattage, service restart failures, and rollback on failures and signals during install, edit and uninstall.

Installer simulations use temporary paths and fake systemctl/runuser, so they do not touch the installed system. A run inside `unshare -r` cannot prove sysfs writability; use real root for that check.

## Uninstall

```bash
sudo ./uninstall.sh
```

Uninstall has no options. It removes the fix, report and edit scripts, the shared helper, units and enable symlinks, config file, polkit rule, status file and the `/var/lib/intel-rapl-mmio-pl1` state directory. If it fails or is interrupted before completion, it restores the files and service state it had already removed.

The current limit stays applied until reboot because it is a runtime sysfs value. Restore the original with the edit helper before uninstalling if you want it back.

## Notes and caveats

The clamp is in the platform MMIO RAPL/PCS limit, not the MSR limit shown by `/sys/class/powercap/intel-rapl:0` or MSR 0x610. The MSR limit on the tested machine stayed at 30 W long-term and 51 W short-term.

The 25 W target is the package domain, shared by cores, uncore and integrated graphics. It is not a whole-machine cap. Short-term power stays at 51 W, and platform power reads about 35 W when the package is at 25 W.

Notifications need a daemon that supports actions; KDE Plasma does. This only applies to machines that expose `intel-rapl-mmio:0`. The Inspiron 15 5510 may behave similarly but is untested, and other laptops, distributions, BIOS versions or EC firmware may differ or not need the fix.

Raising a power limit increases heat and power draw. Use it at your own risk; the license has no warranty. Not affiliated with Dell.

## License

Copyright (C) 2026 Mikatech-dev

Licensed under the GNU Affero General Public License v3.0 or later (AGPL-3.0-or-later). See [LICENSE](LICENSE).
