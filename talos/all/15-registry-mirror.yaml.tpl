---
# Spegel mirror for every registry. Talos v1.15 deletes hosts.toml files it did not write on every
# machine config change, so Spegel's init container can no longer add this itself
# (https://togithub.com/spegel-org/spegel/issues/1652). Port = Spegel's registry NodePort.
# Talos renders this to /etc/cri/conf.d/hosts/_default/hosts.toml with pull + resolve and falls
# back to the upstream registry when Spegel doesn't have the image.
apiVersion: v1alpha1
kind: RegistryMirrorConfig
name: "*"
endpoints:
  - url: http://{{ .Node.IP }}:30020
