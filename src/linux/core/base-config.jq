# Immutable base Xray configuration for the Linux package (v1.1 stage B).
#
# Invoked with ``jq -n -f core/base-config.jq``: it takes no input and prints one
# complete base document. core/build.jq consumes this object as its main input
# and merges the managed pools, device inbounds, owner rules and DNS fragment
# onto it to produce a full config. Everything here is an *owner* object: it
# carries no reserved pm-* tag and no managed balancer, so build.jq's unmanage()
# keeps it verbatim.
#
# The base holds only what the device itself owns and never changes with a
# snapshot: log policy, a loopback "direct" outbound to keep an Xray config
# structurally complete before the first apply, and empty routing containers
# that build.jq appends to. A real device entry supplies the listening inbounds
# (in devices.json), so the base intentionally has none.
{
  log: {
    loglevel: "warning",
    access: "none",
    error: ""
  },
  inbounds: [],
  outbounds: [
    { tag: "direct", protocol: "freedom", settings: {} },
    { tag: "block", protocol: "blackhole", settings: {} }
  ],
  routing: {
    domainStrategy: "AsIs",
    rules: [],
    balancers: []
  }
}
