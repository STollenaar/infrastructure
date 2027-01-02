
resource "kubernetes_deployment_v1" "qbittorrent" {
  metadata {
    name      = "qbittorrent"
    namespace = kubernetes_namespace_v1.jellyfin.id
    labels = {
      "app" = "qbittorrent"
    }
  }

  spec {
    replicas = 1

    selector {
      match_labels = {
        "app" = "qbittorrent"
      }
    }

    template {
      metadata {
        labels = {
          "app" = "qbittorrent"
        }
      }

      spec {
        security_context {
          fs_group = 1000
        }
        # init_container {
        #   name  = "init-qbittorrent"
        #   image = "busybox:1.37.0"
        #   args = [
        #     "/bin/sh",
        #     "-c",
        #     file("${path.module}/conf/copyConfig.sh")
        #   ]
        #   env {
        #     name  = "DESTINATION"
        #     value = "/config/qBittorrent/qBittorrent.conf"
        #   }
        #   env {
        #     name  = "SOURCE"
        #     value = "/tmp/qBittorrent.conf"
        #   }

        #   volume_mount {
        #     name       = "qbit-data"
        #     mount_path = "/config"
        #   }

        #   volume_mount {
        #     name       = "config"
        #     mount_path = "/tmp/qBittorrent.conf"
        #     sub_path   = "qBittorrent.conf"
        #   }
        # }
        container {
          image = "ghcr.io/qdm12/gluetun:v3.41"
          name  = "gluetun"
          env_from {
            config_map_ref {
              name = kubernetes_config_map_v1.qbittorrent_env.metadata.0.name
            }
          }
          env {
            name  = "VPN_SERVICE_PROVIDER"
            value = "surfshark"
          }
          env_from {
            secret_ref {
              name = kubernetes_manifest.surfshark.manifest.spec.target.name
            }
          }
          env {
            name  = "DNS_ADDRESS"
            value = "194.169.169.169"
          }
          env {
            name  = "WIREGUARD_ADDRESSES"
            value = "10.14.0.2/16"
          }
          env {
            name  = "VPN_TYPE"
            value = "openvpn"
          }
          env {
            name  = "SERVER_COUNTRIES"
            value = "Canada"
          }
          port {
            container_port = 8000
            name           = "gluetunui"
          }
          port {
            container_port = 8388
            name           = "shadowsocks"
          }
          security_context {
            capabilities {
              add = ["NET_ADMIN"]
            }
          }
          resources {
            limits = {
              "devic.es/tun" = "1"
            }
          }
        }
        container {
          image = "ghcr.io/linuxserver/qbittorrent:5.1.4"
          name  = "qbittorrent"
          env_from {
            config_map_ref {
              name = kubernetes_config_map_v1.qbittorrent_env.metadata.0.name
            }
          }
          port {
            container_port = 8080
            name           = "qbittorrent"
          }
          volume_mount {
            name       = "downloads"
            mount_path = "/downloads"
          }
          volume_mount {
            name       = "qbit-data"
            mount_path = "/config"
          }
        }
        volume {
          name = "config"
          config_map {
            name = kubernetes_config_map_v1.qbittorrent_cm.metadata.0.name
            items {
              key  = "qBittorrent.conf"
              path = "qBittorrent.conf"
            }
          }
        }
        volume {
          name = "downloads"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.downloads.metadata.0.name
          }
        }
        volume {
          name = "qbit-data"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.qbit_data.metadata.0.name
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [spec.0.replicas]
  }
}

resource "kubernetes_service_v1" "qbittorrent" {
  metadata {
    name      = "qbittorrent"
    namespace = kubernetes_namespace_v1.jellyfin.id
  }
  spec {
    type = "ClusterIP"
    selector = {
      "app" = "qbittorrent"
    }
    port {
      name        = "qbittorrent"
      port        = 8080
      target_port = "qbittorrent"
    }
    port {
      name        = "gluetunui"
      port        = 8000
      target_port = "gluetunui"
    }
  }
  depends_on = [
    kubernetes_deployment_v1.qbittorrent
  ]
}

resource "kubernetes_config_map_v1" "qbittorrent_env" {
  metadata {
    name      = "qbittorrent-env"
    namespace = kubernetes_namespace_v1.jellyfin.id
  }
  data = {
    "PUID"                 = 1000
    "PGID"                 = 1000
    "TZ"                   = local.timezone
    "FLOOD_AUTH"           = "true"
    "FIREWALL_INPUT_PORTS" = "8080,8000"
  }
}

resource "kubernetes_config_map_v1" "qbittorrent_cm" {
  metadata {
    name      = "qbittorrent-config"
    namespace = kubernetes_namespace_v1.jellyfin.id
  }
  data = {
    "qBittorrent.conf" = file("${path.module}/conf/qbittorrent.conf")
  }
}

resource "kubernetes_persistent_volume_claim_v1" "qbit_data" {
  metadata {
    name      = "qbit-config"
    namespace = kubernetes_namespace_v1.jellyfin.id
  }
  spec {
    storage_class_name = "nfs-csi-main"
    access_modes       = ["ReadWriteOnce"]
    resources {
      requests = {
        storage = "2Gi"
      }
    }
  }
}

resource "kubernetes_manifest" "qbittorrent_virtualserver" {
  manifest = {
    apiVersion = "k8s.nginx.org/v1"
    kind       = "VirtualServer"
    metadata = {
      name      = "qbittorrent"
      namespace = kubernetes_namespace_v1.jellyfin.id
    }
    spec = {
      ingressClassName = "nginx"
      host             = "qbittorrent.home.spicedelver.me"
      policies         = [var.home_only_policy]
      tls = {
        secret = "qbittorrent-tls"
        "cert-manager" = {
          "cluster-issuer" = "letsencrypt-prod"
        }
        redirect = {
          enable = true
        }
      }
      upstreams = [{
        name    = "qbittorrent"
        service = kubernetes_service_v1.qbittorrent.metadata.0.name
        port    = 8080
      }]
      routes = [{
        path = "/"
        action = {
          pass = "qbittorrent"
        }
      }]
    }
  }
}

# Synced from SSM by External Secrets (ssm_broker.tf, group "jellyfin").
resource "kubernetes_manifest" "surfshark" {
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "surfshark-openvpn"
      namespace = kubernetes_namespace_v1.jellyfin.id
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        kind = var.ssm_store.kind
        name = var.ssm_store.name
      }
      target = {
        name           = "surfshark-openvpn"
        creationPolicy = "Owner"
        template = {
          engineVersion = "v2"
          type          = "Opaque"
          data = {
            OPENVPN_PASSWORD      = "{{ .OPENVPN_PASSWORD }}"
            OPENVPN_USER          = "{{ .OPENVPN_USER }}"
            WIREGUARD_PRIVATE_KEY = "{{ .WIREGUARD_PRIVATE_KEY }}"
            WIREGUARD_PUBLIC      = "{{ .WIREGUARD_PUBLIC }}"
          }
        }
      }
      data = [
        {
          secretKey = "OPENVPN_PASSWORD"
          remoteRef = {
            key = "/surfshark/openvpn/password"
          }
        },
        {
          secretKey = "OPENVPN_USER"
          remoteRef = {
            key = "/surfshark/openvpn/user"
          }
        },
        {
          secretKey = "WIREGUARD_PRIVATE_KEY"
          remoteRef = {
            key = "/surfshark/wireguard/private_key"
          }
        },
        {
          secretKey = "WIREGUARD_PUBLIC"
          remoteRef = {
            key = "/surfshark/wireguard/public_key"
          }
        }
      ]
    }
  }
}
