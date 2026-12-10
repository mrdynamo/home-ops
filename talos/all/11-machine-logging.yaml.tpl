---
# Talos sends these from the host network, where *.svc.cluster.local does not resolve (the host
# resolver is 1.1.1.1), so they go to the pinned ClusterIP of
# kubernetes/apps/observability/fluent-bit/app/service.yaml. Cilium rewrites the connect() to a
# fluent-bit pod. Use TCP: Talos starts logging at boot, before Cilium runs, and over TCP that
# early connect fails and is retried; a UDP socket would silently stay pointed at nothing.
machine:
  logging:
    destinations:
      - endpoint: "tcp://10.43.0.131:10001/"
        format: "json_lines"
        extraTags:
          node: {{ .Node.Host }}
---
# Kernel log shipping. This is the only kernel log destination: don't add a
# `talos.logging.kernel=` argument to the schematics as well. KmsgLogConfig has no extraTags
# before Talos v1.15, so fluent-bit derives the node from the sender address instead.
apiVersion: v1alpha1
kind: KmsgLogConfig
name: fluent-bit
url: tcp://10.43.0.131:10002/
