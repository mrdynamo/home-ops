---
machine:
  kubelet:
    image: ghcr.io/siderolabs/kubelet:{{ .KubernetesVersion }}
    defaultRuntimeSeccompProfileEnabled: true
    disableManifestsDirectory: true
    extraConfig:
      featureGates:
        ResourceHealthStatus: true
        DRAExtendedResource: true
      serializeImagePulls: false
      # Images share the EPHEMERAL partition with Longhorn, which stops placing replicas at 80% used
      # (storageMinimalAvailablePercentage: "20"). The kubelet defaults (GC from 85%, no age limit)
      # never collect below that line, so images grew until the workers' Longhorn disks went
      # unschedulable. GC from 70% down to 60%, and drop images left unused for 14 days.
      imageGCHighThresholdPercent: 70
      imageGCLowThresholdPercent: 60
      imageMaximumGCAge: 336h
    nodeIP:
      validSubnets:
        - 192.168.30.0/24
