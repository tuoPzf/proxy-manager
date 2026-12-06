# Device-local probe plan, extracted and validated from the snapshot's rules.
#
# jq -c -e -f measure-plan.jq rules.json
#
# The same four probe settings the POSIX sampler (core/sample.sh) reads, plus
# one entry per enabled pool: name, site URL, required attempts (all of
# protected_rounds when empty_policy is "block", one otherwise) and the accepted
# HTTP codes. Everything is validated here, before a single probe runs, so a
# malformed rule document is a measurement failure and never a half-run.
def url: test("^https://[^[:space:][:cntrl:]]+$");
def int: . >= 1 and . <= 2147483647 and floor == .;

(if ([.probe.latency_url, .probe.download_url, .probe.country_url,
      (.pools[]? | .site.url)] | all(.[]; url))
    and ([.probe.download_bytes, .probe.download_rounds, .probe.protected_rounds]
         | all(.[]; int))
 then .
 else error("invalid-probe-settings") end)
| (.probe.protected_rounds | floor) as $rounds
| {
    latency_url: .probe.latency_url,
    download_url: .probe.download_url,
    download_bytes: (.probe.download_bytes | floor),
    download_rounds: (.probe.download_rounds | floor),
    country_url: .probe.country_url,
    sites: [.pools[]? | select(.enabled != false)
            | {
                name: .name,
                url: .site.url,
                required: (if .empty_policy == "block" then $rounds else 1 end),
                codes: (.site.codes | map(floor | tostring))
            }]
  }
