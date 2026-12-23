# One throw-away Xray probe for a single snapshot node.
#
# jq -c -e --argjson i INDEX --argjson port PORT --arg secret SECRET
#    --slurpfile dns dns.json -f measure-probe.jq snapshot.json
#
# The node's own outbound is the only route, reached through a private SOCKS
# inbound bound to 127.0.0.1 on a port the caller proved free. The inbound is
# password protected so another local listener can never be mistaken for ours,
# and UDP is off: every probe is a plain TCP request through this outbound.
# A device DNS override is applied only when the device entry carries one, the
# same rule the POSIX sampler uses. Logging is off; nothing is written to the
# device's service configuration or ports.
.nodes[$i] as $node
| {log: {loglevel: "none"},
   inbounds: [{
       listen: "127.0.0.1",
       port: $port,
       protocol: "socks",
       tag: "measure-in",
       settings: {
           auth: "password",
           accounts: [{user: "sample", pass: $secret}],
           udp: false
       }
   }],
   outbounds: (if $node.landing != null then [$node.landing, $node.outbound] else [$node.outbound] end)}
+ (($node.probe_dns // $dns[0]) | if . == {} then {} else {dns: .} end)
