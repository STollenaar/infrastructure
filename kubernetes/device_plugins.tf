locals {
  # Serials written to each dongle's EEPROM so the device plugin can tell them
  # apart. Factory RTL-SDRs all ship as "00000001", which is why these have to
  # be set by hand before either resource advertises anything.
  #   rtl_eeprom -d <index> -s <serial>
  rtlsdr_meter_serial = "METER001"
  rtlsdr_adsb_serial  = "ADSB0001"
}

resource "kubernetes_daemon_set_v1" "generic_device_plugin" {
  metadata {
    name      = "generic-device-plugin"
    namespace = "kube-system"
    labels = {
      "app.kubernetes.io/name" = "generic-device-plugin"
    }
  }

  spec {
    selector {
      match_labels = {
        "app.kubernetes.io/name" = "generic-device-plugin"
      }
    }

    template {
      metadata {
        labels = {
          "app.kubernetes.io/name" = "generic-device-plugin"
        }
      }

      spec {
        priority_class_name = "system-node-critical"

        toleration {
          operator = "Exists"
          effect   = "NoExecute"
        }

        toleration {
          operator = "Exists"
          effect   = "NoSchedule"
        }

        container {
          name = "generic-device-plugin"
          # Upstream publishes commit-SHA tags only and `latest` moves. Pinned to the
          # build that was running on 2026-12-18, plus its index digest.
          image = "squat/generic-device-plugin:0ae0011@sha256:6fd8023741b24c0302a97153605ff77f4d55535a4b5a8b0c8502b208e8310525"

          args = [
            "--device",
            <<-EOT
            name: tun
            groups:
              - count: 1000
                paths:
                  - path: /dev/net/tun
            EOT
            ,
            "--device",
            <<-EOT
            name: zigbee
            groups:
              - count: 1
                paths:
                  - path: /dev/serial/by-id/usb-SONOFF_SONOFF_Dongle_Plus_MG24_5890910df69aef11ac9db89061ce3355-if00-port0
                    mountPath: /dev/ttyUSB0
            EOT
            ,
            "--device",
            <<-EOT
            name: rtlsdr-meter
            groups:
              - count: 1
                usb:
                  - vendor: "0bda"
                    product: "2838"
                    serial: "${local.rtlsdr_meter_serial}"
            EOT
            ,
            "--device",
            <<-EOT
            name: rtlsdr-adsb
            groups:
              - count: 1
                usb:
                  - vendor: "0bda"
                    product: "2838"
                    serial: "${local.rtlsdr_adsb_serial}"
            EOT
          ]

          resources {
            requests = {
              cpu    = "50m"
              memory = "10Mi"
            }

            limits = {
              cpu    = "50m"
              memory = "20Mi"
            }
          }

          port {
            container_port = 8080
            name           = "http"
          }

          security_context {
            privileged = true
          }

          volume_mount {
            name       = "device-plugin"
            mount_path = "/var/lib/kubelet/device-plugins"
          }

          volume_mount {
            name       = "dev"
            mount_path = "/dev"
          }
        }

        volume {
          name = "device-plugin"
          host_path {
            path = "/var/lib/kubelet/device-plugins"
          }
        }

        volume {
          name = "dev"
          host_path {
            path = "/dev"
          }
        }
      }
    }
    strategy {
      type = "RollingUpdate"
    }
  }
}
