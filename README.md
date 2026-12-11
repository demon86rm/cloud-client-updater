# cloud-client-updater

Install or update these CLIs, detecting OS, architecture and install location automatically:
`oc` (+ `kubectl`), `ocm`, `tkn`, `kn`, `helm`, `rosa`, `aws`, `az`.

| Platform | Script |
|---|---|
| Linux (any distro), macOS | `cloud-updater.sh` (bash 3.2+) |
| Windows (PowerShell 5.1 / 7+) | `cloud-updater.ps1` |

```
./cloud-updater.sh [-c oc,rosa|all] [--dest DIR] [--dry-run] [--force] [--no-sudo] [-y] [-l] [--list] [-d]
.\cloud-updater.ps1 [-Client oc,rosa|all] [-Dest DIR] [-DryRun] [-Force] [-Log] [-List]
```

No prompts unless run from a terminal. Default client set: `all`.

How it decides:
- **Destination**: where the client already is; otherwise `~/.local/bin` (if in `PATH`) or `/usr/local/bin` on Unix, `%LOCALAPPDATA%\Programs\cloud-clients` (added to the user `PATH`) on Windows. `sudo` is used only when the directory is not writable (`--no-sudo` forbids it: such clients fail with a hint to use `--dest`).
- **Up to date?** The published sha256 is compared with the last installed one, so nothing is downloaded when unchanged. Downloads are verified against the mirror's checksums.
- **macOS**: Homebrew is used for new installs and for clients already managed by brew; if brew is missing you are asked whether to install it (`-y` accepts, no TTY declines and falls back to direct download). Clients installed elsewhere are updated in place.
- **az / aws**: Linux uses the package manager if `az` came from one, `az upgrade` otherwise, and a private venv for a fresh `az`; `aws` uses the official installer into a user dir. Windows uses the official MSI via `msiexec` (UAC prompt if not admin).
- `oc` ships a `kubectl` next to it; it is installed/updated too.

Exit code is 1 if any client failed.
