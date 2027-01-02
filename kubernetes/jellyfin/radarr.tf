resource "kubernetes_deployment_v1" "radarr" {
  depends_on = [kubernetes_job_v1.radarr_init]
  metadata {
    name      = "radarr"
    namespace = kubernetes_namespace_v1.jellyfin.id
    labels = {
      "app" = "radarr"
    }
  }

  spec {
    replicas = 1

    selector {
      match_labels = {
        "app" = "radarr"
      }
    }

    template {
      metadata {
        labels = {
          "app" = "radarr"
        }
      }

      spec {
        security_context {
          fs_group = 1000
        }
        init_container {
          name  = "init-config"
          image = "busybox:1.38.0"
          args = [
            "/bin/sh",
            "-c",
            file("${path.module}/conf/copyConfig.sh")
          ]
          env {
            name  = "DESTINATION"
            value = "/config/config.xml"
          }
          env {
            name  = "SOURCE"
            value = "/tmp/config.xml"
          }
          volume_mount {
            name       = "config"
            mount_path = "/tmp/config.xml"
            sub_path   = "config.xml"
          }
          volume_mount {
            name       = "data"
            mount_path = "/config"
          }
        }
        container {
          image = "ghcr.io/linuxserver/radarr:5.28.0"
          name  = "radarr"
          env_from {
            config_map_ref {
              name = kubernetes_config_map_v1.radarr_env.metadata.0.name
            }
          }
          env {
            name = "RADARR__POSTGRES__PASSWORD"
            value_from {
              secret_key_ref {
                name = kubernetes_manifest.postgres_superuser.manifest.spec.target.name
                key  = "password"
              }
            }
          }
          port {
            container_port = 7878
          }
          volume_mount {
            name       = "data"
            mount_path = "/config"
          }
          volume_mount {
            name       = "movies"
            mount_path = "/movies"
          }
          volume_mount {
            name       = "anime"
            mount_path = "/anime"
          }
          volume_mount {
            name       = "import"
            mount_path = "/import"
          }
          volume_mount {
            name       = "downloads"
            mount_path = "/downloads"
          }
        }
        volume {
          name = "config"
          config_map {
            name = kubernetes_config_map_v1.radarr_cm.metadata.0.name
          }
        }
        volume {
          name = "data"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.radarr_data.metadata.0.name
          }
        }
        volume {
          name = "import"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.radarr_import.metadata.0.name
          }
        }
        volume {
          name = "movies"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.jellyfin_movies.metadata.0.name
          }
        }
        volume {
          name = "anime"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.jellyfin_anime_movies.metadata.0.name
          }
        }
        volume {
          name = "downloads"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.downloads.metadata.0.name
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [spec.0.replicas]
  }
}

resource "kubernetes_persistent_volume_claim_v1" "radarr_data" {
  metadata {
    name      = "radarr-data"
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

resource "kubernetes_persistent_volume_claim_v1" "radarr_import" {
  metadata {
    name      = "radarr-import-movies"
    namespace = kubernetes_namespace_v1.jellyfin.id
  }
  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = "nfs-csi-main"
    resources {
      requests = {
        storage = "200Gi"
      }
    }
  }
}

resource "kubernetes_service_v1" "radarr" {
  metadata {
    name      = "radarr"
    namespace = kubernetes_namespace_v1.jellyfin.id
  }
  spec {
    type = "ClusterIP"
    selector = {
      "app" = "radarr"
    }
    port {
      port = 7878
    }
  }
  depends_on = [
    kubernetes_deployment_v1.radarr
  ]
}

resource "kubernetes_config_map_v1" "radarr_env" {
  metadata {
    name      = "radarr-env"
    namespace = kubernetes_namespace_v1.jellyfin.id
  }
  data = {
    "TZ"   = local.timezone
    "PUID" = 1000
    "PGID" = 1000
  }
}

resource "kubernetes_config_map_v1" "radarr_cm" {
  metadata {
    name      = "radarr-config"
    namespace = kubernetes_namespace_v1.jellyfin.id
  }
  data = {
    "config.xml" = templatefile("${path.module}/conf/radarr_config.xml", {
      postgres_host = "postgres-rw.${kubernetes_namespace_v1.jellyfin.id}.svc.cluster.local"
    })
  }
}


resource "kubernetes_job_v1" "radarr_init" {
  depends_on = [kubernetes_manifest.cnpg_cluster]
  metadata {
    name      = "radarr-init"
    namespace = kubernetes_namespace_v1.jellyfin.id
    labels = {
      "app" = "radarr"
    }
  }
  spec {
    template {
      metadata {
        labels = {
          app = "radarr-init"
        }
      }
      spec {
        container {
          name    = "radarr-main"
          image   = "postgres:19.0-bookworm"
          command = ["/bin/sh", "-c"]
          args = [
            "psql -h postgres-rw.${kubernetes_namespace_v1.jellyfin.id}.svc.cluster.local -U postgres postgres -tc \"SELECT 1 FROM pg_database WHERE datname = 'radarr-main'\" | grep -q 1 || createdb -h postgres-rw.${kubernetes_namespace_v1.jellyfin.id}.svc.cluster.local -U postgres radarr-main"
          ]
          env {
            name = "PGPASSWORD"
            value_from {
              secret_key_ref {
                name = kubernetes_manifest.postgres_superuser.manifest.spec.target.name
                key  = "password"
              }
            }
          }
        }
        container {
          name    = "radarr-logs"
          image   = "postgres:19.0-bookworm"
          command = ["/bin/sh", "-c"]
          args = [
            "psql -h postgres-rw.${kubernetes_namespace_v1.jellyfin.id}.svc.cluster.local -U postgres postgres -tc \"SELECT 1 FROM pg_database WHERE datname = 'radarr-logs'\" | grep -q 1 || createdb -h postgres-rw.${kubernetes_namespace_v1.jellyfin.id}.svc.cluster.local -U postgres radarr-logs"
          ]
          env {
            name = "PGPASSWORD"
            value_from {
              secret_key_ref {
                name = kubernetes_manifest.postgres_superuser.manifest.spec.target.name
                key  = "password"
              }
            }
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec.0.template.0.spec.0.container.0.image,
      spec.0.template.0.spec.0.container.1.image
    ]
  }
}


resource "kubernetes_manifest" "radarr_virtualserver" {
  manifest = {
    apiVersion = "k8s.nginx.org/v1"
    kind       = "VirtualServer"
    metadata = {
      name      = "radarr"
      namespace = kubernetes_namespace_v1.jellyfin.id
    }
    spec = {
      ingressClassName = "nginx"
      host             = "radarr.home.spicedelver.me"
      policies         = [var.home_only_policy]
      tls = {
        secret = "radarr-tls"
        "cert-manager" = {
          "cluster-issuer" = "letsencrypt-prod"
        }
        redirect = {
          enable = true
        }
      }
      upstreams = [{
        name    = "radarr"
        service = kubernetes_service_v1.radarr.metadata.0.name
        port    = 7878
      }]
      routes = [{
        path = "/"
        action = {
          pass = "radarr"
        }
      }]
    }
  }
}
