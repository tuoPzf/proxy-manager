# Assemble the measurement array in snapshot order.
#
# jq -n -c -e --slurpfile tags tags.json --slurpfile rows rows.ndjson
#    --slurpfile defaults default-sites.json
#    --argjson shard_i 0 --argjson shard_k 1
#    -f measure-fill.jq
#
# Every node of the given snapshot appears exactly once. A node the probe could
# not reach (the run stops at the first failure, but the fill order also covers
# a future partial run) gets the same ineligible defaults the POSIX sampler
# writes: no rtt/speed, zero reliability, not eligible, every pool unreachable.
#
# shard_i/shard_k map a shard's local slots back to their original global
# snapshot indices (core/sample.sh --shard I/K): slot S is node I + S*K. The
# rows are keyed by that global index, the published array stays in the order
# the shard's copy holds them (which is ascending global index). K=1 with I=0 is
# the identity mapping, so an unsharded run publishes exactly what it did
# before.
($rows | from_entries) as $by_index | $defaults[0] as $s |
{measured: false, probe_addr: null, country: "", ip: "", rtt: null, speed: null, latency_successes: 0,
 download_successes: 0, reliability: 0, eligible: false,
 sites: ($s | map_values(.ok)), http: ($s | map_values(.code)),
 site_attempts: ($s | map_values(.attempts)),
 site_successes: ($s | map_values(.successes))} as $unmeasured |
$tags[0] | to_entries
| map(.key as $slot
      | {tag: .value} + ($by_index[(($shard_i + ($slot * $shard_k)) | tostring)] // $unmeasured))
