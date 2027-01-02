resource "kubernetes_deployment_v1" "jackett" {
  metadata {
    name      = "jackett"
    namespace = kubernetes_namespace_v1.jellyfin.id
    labels = {
      app = "jackett"
    }
  }

  spec {
    replicas = 1

    selector {
      match_labels = {
        app = "jackett"
      }
    }

    template {
      metadata {
        labels = {
          app = "jackett"
        }
      }

      spec {
        container {
          name  = "jackett"
          image = "ghcr.io/linuxserver/jackett:0.24.1519"

          port {
            container_port = 9117
          }

          env_from {
            config_map_ref {
              name = kubernetes_config_map_v1.jackett_env.metadata.0.name
            }
          }

          volume_mount {
            name       = "config"
            mount_path = "/config"
          }
        }

        volume {
          name = "config"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.jackett_config.metadata.0.name
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [spec.0.replicas]
  }
}

resource "kubernetes_config_map_v1" "jackett_env" {
  metadata {
    name      = "jackett-env"
    namespace = kubernetes_namespace_v1.jellyfin.id
  }

  data = {
    PUID = "1000"
    PGID = "1000"
    TZ   = local.timezone
  }
}

resource "kubernetes_persistent_volume_claim_v1" "jackett_config" {
  metadata {
    name      = "jackett-config"
    namespace = kubernetes_namespace_v1.jellyfin.id
  }

  spec {
    storage_class_name = "nfs-csi-main"
    access_modes       = ["ReadWriteOnce"]

    resources {
      requests = {
        storage = "1Gi"
      }
    }
  }
}

resource "kubernetes_service_v1" "jackett" {
  metadata {
    name      = "jackett"
    namespace = kubernetes_namespace_v1.jellyfin.id
  }

  spec {
    selector = {
      app = kubernetes_deployment_v1.jackett.metadata.0.labels.app
    }

    port {
      port = 9117
    }

    type = "ClusterIP"
  }
}

resource "kubernetes_manifest" "jackett_virtualserver" {
  manifest = {
    apiVersion = "k8s.nginx.org/v1"
    kind       = "VirtualServer"
    metadata = {
      name      = "jackett"
      namespace = kubernetes_namespace_v1.jellyfin.id
    }
    spec = {
      ingressClassName = "nginx"
      host             = "jackett.home.spicedelver.me"
      policies         = [var.home_only_policy]
      tls = {
        secret = "jackett-tls"
        "cert-manager" = {
          "cluster-issuer" = "letsencrypt-prod"
        }
        redirect = {
          enable = true
        }
      }
      upstreams = [{
        name    = "jackett"
        service = kubernetes_service_v1.jackett.metadata.0.name
        port    = 9117
      }]
      routes = [{
        path = "/"
        action = {
          pass = "jackett"
        }
      }]
    }
  }
}
