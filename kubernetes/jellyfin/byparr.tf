
resource "kubernetes_deployment_v1" "byparr" {
  metadata {
    name      = "byparr"
    namespace = kubernetes_namespace_v1.jellyfin.id
    labels = {
      "app" = "byparr"
    }
  }

  spec {
    replicas = 1

    selector {
      match_labels = {
        "app" = "byparr"
      }
    }

    template {
      metadata {
        labels = {
          "app" = "byparr"
        }
      }

      spec {
        security_context {
          fs_group = 1000
        }
        image_pull_secrets {
          name = kubernetes_manifest.jellyfin_external_secret.manifest.spec.target.name
        }
        container {
          image = "ghcr.io/thephaseless/byparr:cb2a862386e92f141e8aa3b58f8532ef2fc36ed0-amd64"
          name  = "byparr"
          port {
            container_port = 8191
            name           = "byparr"
          }
          resources {
            limits = {
              "memory" = "4Gi"
            }
          }
        }
        container {
          image = "405934267152.dkr.ecr.ca-central-1.amazonaws.com/byparr-proxy:0.0.1"
          name  = "byparr-proxy"
          port {
            container_port = 8889
            name           = "byparr-proxy"
          }
          env {
            name  = "UPSTREAM"
            value = "https://1337x.to"
          }
          env {
            name  = "BYPARR"
            value = "http://localhost:8191/v1"
          }
          env {
            name  = "TIMEOUT_MS"
            value = 120000
          }
          env {
            name  = "PORT"
            value = 8889
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [spec.0.replicas]
  }
}

resource "kubernetes_service_v1" "byparr" {
  metadata {
    name      = "byparr"
    namespace = kubernetes_namespace_v1.jellyfin.id
  }
  spec {
    type = "ClusterIP"
    selector = {
      "app" = "byparr"
    }
    port {
      name        = "byparr"
      port        = 8191
      target_port = "byparr"
    }
    port {
      name        = "byparr-proxy"
      port        = 8889
      target_port = "byparr-proxy"
    }
  }
  depends_on = [
    kubernetes_deployment_v1.byparr
  ]
}
