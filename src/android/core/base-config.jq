# Immutable base Xray configuration for the Android package (v1.1 stage B).
#
# Invoked with
#   jq -n --arg log DIR --argjson socks P --argjson http P \
#         --argjson health P --argjson tproxy P -f core/base-config.jq
# and prints one complete base document. core/build.jq consumes this object as
# its main input and merges the managed pools, device inbounds, owner rules and
# DNS fragment onto it.
#
# The base owns only what does not change with a snapshot: log paths, the two
# loopback proxies the apps use, the reserved health socks inbound and the two
# transparent inbounds (v4 loopback and v6 loopback). build.jq removes the
# reserved pm-health-socks tag and re-adds its own, so the device entry never
# needs to carry it.
#
# A transparent inbound binds 127.0.0.1 (v4) or ::1 (v6): the capture plane
# redirects to the loopback alias, so the listener address is the loopback
# address for its family. (The earlier skeleton interpolated an undefined jq
# function `host` here, which made `jq -n -f` fail before anything could be
# generated.)
def sniff: {enabled: true, destOverride: ["http", "tls", "quic"]};
def tproxy_in($tag; $host): {
  tag: $tag,
  listen: $host,
  port: $tproxy,
  protocol: "dokodemo-door",
  settings: {network: "tcp,udp", followRedirect: true},
  sniffing: sniff,
  streamSettings: {sockopt: {tproxy: "tproxy"}}
};
{
  log: {
    loglevel: "warning",
    error: ($log + "/error.log"),
    access: ($log + "/access.log")
  },
  dns: {servers: [], hosts: {}},
  inbounds: [
    {tag: "socks", listen: "127.0.0.1", port: $socks, protocol: "socks",
     settings: {auth: "noauth", udp: true}, sniffing: sniff},
    {tag: "http", listen: "127.0.0.1", port: $http, protocol: "http"},
    {tag: "pm-health-socks", listen: "127.0.0.1", port: $health,
     protocol: "socks", settings: {auth: "noauth", udp: false}},
    tproxy_in("transparent-v4"; "127.0.0.1"),
    tproxy_in("transparent-v6"; "::1")
  ],
  outbounds: [
    {tag: "direct", protocol: "freedom", settings: {}},
    {tag: "blocked", protocol: "blackhole", settings: {}},
    {tag: "dns-out", protocol: "dns", settings: {}}
  ],
  routing: {rules: [], balancers: []}
}
