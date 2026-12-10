---
apiVersion: v1alpha1
kind: LinkAliasConfig
name: ethSel0
selector:
  match: glob("{{ .Node.Data.mac }}", mac(link.hardware_addr))
---
apiVersion: v1alpha1
kind: LinkConfig
name: ethSel0
mtu: 1500
addresses:
  - address: {{ .Node.IP }}/24
routes:
  - gateway: 192.168.30.1
  # fluent-bit-talos LoadBalancer IP (the Talos log destination, 11-machine-logging.yaml.tpl).
  # It sits in this subnet but is only announced over BGP, so on-link ARP for it goes
  # unanswered. Cilium normally rewrites it at connect() time, but Talos opens its log sockets
  # at boot, before Cilium runs, and keeps them. Sending via the gateway instead lets the
  # router's BGP route deliver it to a node, where Cilium forwards it to fluent-bit.
  - destination: 192.168.30.131/32
    gateway: 192.168.30.1
