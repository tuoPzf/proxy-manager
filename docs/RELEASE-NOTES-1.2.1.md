# proxy-manager 1.2.1

Self-contained proxy-pool manager: a controller plus Linux, Android and Windows device agents,
with optional relay and egress packages. Six packages, no external runtime dependencies.

## Highlights

- **Same-round scoring**: each device re-measures candidate paths together with the active
  generation's pool members (including unsubscribed ones) in the same round; identical paths are
  measured once. Score is a bounded 0–100 quality score (reliability 60 + latency 25 + throughput
  15), pooled with equal weight per pool. Only a strictly higher candidate is applied; ties or
  lower scores keep the active generation and write a `skipped` receipt with `comparison`.
- **Measurement budget**: per-path network budget capped at **60 s** (per-request caps
  5/10/5/5 s for latency/download/country/site); whole-round budget default **3600 s** with
  **4 shards** (cap 8, never more than the node count), dynamically trimmed to fit the round
  (POSIX floor 5 s, Windows floor 2 s; otherwise the measurement is refused before probing).
- **Snapshot limit**: up to **256** nodes (fresh-install default and schema maximum); an existing
  explicit 128 (or other in-range value) is kept as-is.
- **Publish protocol**: `inbox/bundle-<snapshot>-<attempt>/` with `bundle.json` as the single
  commit marker and per-attempt immutable receipts; `.ready`/`.attempted` are not used.
- **Controller**: receipt polling backs off 1 s → 8 s with jitter; `controller.wait_apply` default
  **4200 s** (3600 s device window + 600 s margin); doctor checks every enabled source's
  `url_file`; distributor bundles `core/compare.jq`; SSH command timeout
  (`transport.ssh.command_timeout`, default 120 s).
- **Upgrade/uninstall**: compatible with 1.1.1 baselines; obsolete 1.1.x health files are removed
  via the package manifest on upgrade. Upgrade order: three device agents first, then controller.
- **Internal cleanup**: removed verified-unused legacy definitions and constants; no behaviour change.

## Packages

| Archive | Role |
|---|---|
| `proxy-distributor-1.2.1.tar.gz` | Controller |
| `proxy-agent-linux-1.2.1.tar.gz` | Linux device agent |
| `proxy-agent-android-1.2.1.tar.gz` | Android device agent |
| `proxy-agent-windows-1.2.1.zip` | Windows device agent |
| `proxy-relay-1.2.1.tar.gz` | Optional landing relay (SS2022, TCP/443 egress only) |
| `proxy-egress-1.2.1.tar.gz` | Optional controller-side subscription egress (loopback SOCKS5) |

All archives are self-contained (Xray-core 26.3.27, jq, curl, WinSW, geo data) and carry their own
`MANIFEST` plus `licenses/` (including generated `BOM.md`).

## Verify

Run `sha256sum -c SHA256SUMS` next to the downloaded archives; each archive also verifies per file
against its internal manifest.

## Verification status

Built and checked in an isolated copy (packaging scans plus offline regression for
common/compare/linux/android/windows/relay/egress), then **deployed and accepted on devices**:
all six components are confirmed at 1.2.1 and the Android device applied the new generation
successfully. The independent [`phone_openssh`](https://github.com/tuoPzf/phone-openssh) 3.1.0 module (private repository; access requires authorization) is installed and accepted (fixes
Android publish-SSH unresponsiveness; maintained in its own repository). Long-term stability and
fault-injection validation were not performed; the Windows suite is structural checks plus jq
runtime cases (no PowerShell runtime). Offline passes do not replace real-device, reboot, GUI or
authenticated-API verification.

## Notes

- No telemetry, no bundled subscription URL, node credentials, keys or hostnames; examples use
  placeholders or documentation address ranges.
- Rebuilding archives locally requires a `vendor/` tree (not published here; see `docs/BUILD.md`).
