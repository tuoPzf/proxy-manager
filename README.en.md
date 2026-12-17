<h1 align="center">proxy-manager</h1>

<p align="center">
  <em>Multi-device proxy pool management: centralized scheduling, per-device measurement and self-apply</em>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/license-GPL--3.0-blue.svg" alt="License">
  <img src="https://img.shields.io/badge/release-1.1.1-brightgreen.svg" alt="Release">
  <img src="https://img.shields.io/badge/packages-6-informational.svg" alt="Packages">
  <img src="https://img.shields.io/badge/platform-Linux%20%7C%20Android%20%7C%20Windows-lightgrey.svg" alt="Platforms">
</p>

<p align="center">
  English · <a href="README.md">中文</a>
</p>

---

## What this is

proxy-manager turns "subscription aggregation → latency ranking → snapshot build → multi-device publish →
local apply" into a repeatable pipeline. The controller only fetches, measures, ranks and schedules.
Each device re-measures on its own network, builds its configuration and atomically switches Xray.
Devices do not share rankings and do not forward traffic for each other.

The controller connects to devices with the system `ssh`/`scp`; no Ansible or other configuration
management tool is required. Every deployment value (install prefix, ports, service names, schedule,
device identity) comes from configuration and the tools fail closed when a required value is missing.

## The six packages

| Package | Role | Prerequisites |
|---|---|---|
| `proxy-distributor` | Controller: fetch subscriptions through an egress, score, build snapshots, publish over SSH, collect receipts | Linux + python3 + jq + SSH access to devices (key-based); one subscription URL |
| `proxy-agent-linux` | Linux device agent: adopt or create the Xray unit, claim and apply snapshots | root + systemd; xray/jq/curl shipped in the package |
| `proxy-agent-android` | Android device agent: guard daemon, claim/apply, firewall checks | root + Magisk + busybox; transparent proxying needs iptables support |
| `proxy-agent-windows` | Windows device agent: WinSW service supervision, claim/apply | Administrator + PowerShell 5.1; start the supervisor manually after install |
| `proxy-relay` (optional) | Landing relay: xray SS2022, only TCP/443 egress allowed | Linux + nft + ss + one free port (choose ≥1024) |
| `proxy-egress` (optional) | Controller-side subscription egress (loopback SOCKS5): 443 via relay, other ports via the local agent | Linux + systemd + jq; reads `relay.profiles` from the controller config |

`src/common/` is the shared core (validation, sampling, scoring, snapshot build) injected into every
package at build time; it is not published on its own.

## Prerequisites

- **Controller**: Linux, `python3` 3.8+, `jq` 1.6+, `curl`, `ssh`/`scp`, `sha256sum`, `flock`.
  Clash YAML sources additionally need PyYAML; share-link sources do not.
- **Linux device**: root, systemd, sshd; xray/jq/curl and geo data ship in the package.
- **Android device**: root, Magisk (busybox), sshd; xray/jq and geo data ship in the package.
- **Windows device**: Windows 10/11, PowerShell 5.1, administrator rights, OpenSSH Server;
  xray/jq/WinSW and geo data ship in the package.
- **relay / egress**: see their `docs/INSTALL.md`; neither participates in the device publish loop.

## Install order

1. Install `proxy-distributor` on the controller, finish its configuration and register devices.
2. Install the Linux / Android / Windows agents per their `docs/INSTALL.md`.
   Linux and Android enter the claim loop immediately; Windows requires starting the supervisor manually.
   *Device inboxes must exist before the controller's first publish.*
3. **(Optional)** Install `proxy-relay` on an overseas VPS and add the generated profile to the
   controller's `relay.profiles.<name>`.
4. **(Optional)** Install `proxy-egress` on the controller host, then point `sources.egress` at
   `127.0.0.1:20808`.
5. Run one publish round: `systemctl start proxy-distributor` (oneshot; exits when done).

## Minimal working path

One controller, one device agent and one subscription URL are enough for a full round trip.

Controller:

```sh
tar -xzf proxy-distributor-1.1.1.tar.gz
cd proxy-distributor-1.1.1
sha256sum -c MANIFEST.sha256
sh install.sh --subscription-file /root/example/sub.url \
  --device 'id=web1,platform=linux,host=10.0.0.5,user=root,key=/root/example/.ssh/id_ed25519,sudo=yes'
```

Device (Linux example; fill in the configuration per `docs/INSTALL.md` first):

```sh
tar -xzf proxy-agent-linux-1.1.1.tar.gz
cd proxy-agent-linux-1.1.1
sha256sum -c MANIFEST.sha256
sh bin/install.sh --config config/package.conf.example --device web1 --prefix /opt/proxy-manager/agent
```

Publish and inspect:

```sh
systemctl start proxy-distributor
bin/pd-status --config /etc/proxy-manager/config.json
```

`--device` may be repeated; add `--dry-run` first to review the plan. Subscription URLs and connection
credentials live only in the controller's private directory and never enter the repository or device
packages.

## Health checks

All three device agents use the same per-member rule: each member is probed through its own loopback SOCKS inbound on one private temporary Xray instance, with relay hops included through `dialerProxy`; one member failure never fails its whole pool. Minimum available members start at `1→1, 2→1, 3→2, 4→2`: reaching the minimum passes, falling below it fails and rolls back, and a provably fail-closed empty pool reports degraded (`applied-degraded`). Concurrency is bounded by `HEALTH_PROBE_WORKERS` (default 2, 1..8), and the timeout budget covers prework, port selection, Xray start-up and probing. Output keeps `HEALTH/POOLS/PROTECTED/UNVERIFIED` and adds per-member `MEMBER` and per-pool `SITE` lines; device-side failure/degraded evidence is written to `state/diagnostics/health-last.log` (read-only guard ticks do not write it).

## Tests and verification

Each package ships its own test suite:

| Suite | Result (1.1.1) |
|---|---|
| common | 1030 PASS |
| linux (full delivery tree with vendor) | 444/444 PASS; without vendor 435/436, sole environment item `install-replace-binaries/bin/vendor-present` |
| android | 1176/1177 PASS (no mksh on this host; sole environment item `lock-shell-mksh/mksh/available`, all pass when mksh is present) |
| windows | 775 structural assertions PASS, no PowerShell runtime |
| distributor | ctl 88 / publish 210 / allow 23 / root 78 / cleanup 119 / relay 46 (source unchanged this round; existing numbers) |
| relay | local fault-injection ok=99 fail=3 (host root/crontab/mount environment; source unchanged); in-package 102 checks unchanged |
| egress | local fault-injection ok=120 fail=2 (host root/crontab/mount environment; source unchanged); in-package 124 checks unchanged |

Built archives can be verified file by file: run `sha256sum -c SHA256SUMS` next to `SHA256SUMS`.
**The Windows suite is a static structural test; real-machine verification is described in the
[delivery notes](docs/DELIVERY-v1.1.md).**

## Security and privacy

- No user data collection and no telemetry; logs stay on the host.
- No subscriptions, nodes, keys or real addresses are built in; examples use placeholders and
  documentation-only address ranges.
- Subscription URLs, connection credentials and relay keys exist only in controller-private
  configuration (`0600`/`0700`) and never enter the repository or archives.
- The publish channel is the operator's own SSH key; the repository contains no channel credentials.
- The relay allows only public TCP/443 egress by default and rejects loopback, private ranges,
  metadata addresses and UDP.

## Build from source

Requirements: `sh`, `python3`, `jq`, `zip`, `sha256sum`. The repository does not publish `vendor/`
(third-party binaries and geo data); place it at the repository root as described in
[docs/BUILD.md](docs/BUILD.md) before building.

```sh
./build.sh
```

Artifacts land in `out/` with `out/SHA256SUMS`. Archives are not reproducible: rebuilding the same
source yields different sha values, so always verify against the `SHA256SUMS` from that build.

## Repository layout

```text
.
├── build.sh              # builds the six delivery packages
├── src/
│   ├── common/           # shared core (validation/sampling/scoring/snapshot)
│   ├── distributor/      # controller
│   ├── linux/            # Linux device agent
│   ├── android/          # Android device agent
│   ├── windows/          # Windows device agent
│   ├── relay/            # optional landing relay
│   └── egress/           # optional subscription egress
├── docs/                 # delivery notes, status summary, architecture, build docs
├── NOTICE                # third-party components and licenses
├── LICENSE               # GPL-3.0
└── README.md / README.en.md
```

`vendor/` and `packages/` are listed in `.gitignore` and are not published with the repository.

## Documentation

| Document | Contents |
|---|---|
| [docs/DELIVERY-v1.1.md](docs/DELIVERY-v1.1.md) | Delivery notes: artifacts and checksums, roles, install order, test numbers, unverified items, rollback |
| [docs/STATUS-SUMMARY.md](docs/STATUS-SUMMARY.md) | Status summary: version, tests, audit results, known issues |
| [docs/relay-architecture.md](docs/relay-architecture.md) | Relay layer: chaining, configuration, probing and failure semantics |
| [docs/egress-architecture.md](docs/egress-architecture.md) | Subscription egress: topology, components, verification, rollback |
| [docs/BUILD.md](docs/BUILD.md) | Build steps and `vendor/` layout |
| [src/distributor/docs/INSTALL.md](src/distributor/docs/INSTALL.md) | Controller install and first publish |
| [src/linux/docs/INSTALL.md](src/linux/docs/INSTALL.md) | Linux agent install |
| [src/android/docs/INSTALL.md](src/android/docs/INSTALL.md) | Android agent install |
| [src/windows/docs/INSTALL.md](src/windows/docs/INSTALL.md) | Windows agent install |
| [src/relay/docs/INSTALL.md](src/relay/docs/INSTALL.md) | Relay install and acceptance |
| [src/egress/docs/INSTALL.md](src/egress/docs/INSTALL.md) | Egress install and acceptance |
| [ARCHITECTURE.md](ARCHITECTURE.md) | Components, data flow and device contract |

## Third-party components

Built packages bundle the following components. Full license texts are in each package's `licenses/`,
and provenance plus SHA-256 is recorded in `licenses/BOM.md` (generated from `vendor/SOURCES.json`):

| Component | Version | License |
|---|---|---|
| Xray-core | 26.3.27 | MPL-2.0 |
| curl | 8.21.0 (Linux) / 8.23.0 (Windows) | curl license (MIT-like) |
| jq | 1.7.1 | MIT |
| WinSW | 2.12.0 | MIT |
| GeoIP / GeoSite data | as shipped with Xray-core | governed by their upstream terms |

See [NOTICE](NOTICE).

## License

This repository's own code is released under the **GNU General Public License v3.0**; see
[LICENSE](LICENSE). Third-party components keep their own licenses and are not relicensed by this
repository's GPL-3.0.

## FAQ

**Does an offline device fail the whole round?**
No. Each device is published to and acknowledged independently; offline devices are skipped and the
rest continue.

**What happens when a subscription source is down?**
That source is recorded as failed and the others continue; if every source fails, the round fails
without producing a snapshot.

**Can an upgrade leave a half-installed tree?**
Upgrades stage and verify against the manifest before committing, replay `manifest.before` on failure,
and preserve the scene with a dedicated exit code when the rollback boundary cannot be confirmed.

**Which proxy protocols are supported?**
Xray handles protocols and transports; this project only builds, distributes and applies configuration.
