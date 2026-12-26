resource "kubernetes_manifest" "cnpg_cluster" {
  manifest = {
    apiVersion = "postgresql.cnpg.io/v1"
    kind       = "Cluster"
    metadata = {
      name      = "postgres"
      namespace = kubernetes_namespace_v1.jellyfin.id
    }
    spec = {
      instances             = 1
      imageName             = "ghcr.io/cloudnative-pg/postgresql:17"
      primaryUpdateStrategy = "unsupervised"

      superuserSecret = {
        name = kubernetes_manifest.postgres_superuser.manifest.spec.target.name
      }
      enableSuperuserAccess = true
      # enablePodMonitor is deprecated in CNPG and its generated PodMonitor
      # can't carry the `release` label Prometheus selects on, so it was never
      # scraped. kubernetes_manifest.postgres_pod_monitor replaces it.
      monitoring = {
        enablePodMonitor = false
      }
      storage = {
        storageClass = "nfs-csi-main"
        size         = "20Gi"
      }

      # Configure the barman object plugin via the Cluster's plugins array.
      # The operator will load this plugin and use it for WAL archiving/backups.
      backup = {
        retentionPolicy = "7d"
      }
      plugins = [
        {
          name    = "barman-cloud.cloudnative-pg.io"
          enabled = true
          parameters = {
            # bucket            = "stollenaar-discordbots"
            # region            = "ca-east-006"
            # s3ForcePathStyle  = "true"
            # credentialsSecret = kubernetes_manifest.postgres_backup.manifest.spec.target.name
            # endpoint          = "s3.ca-east-006.backblazeb2.com"
            barmanObjectName = "backblaze"
          }
        }
      ]
    }
  }
}

# Synced from SSM by External Secrets (ssm_broker.tf, group "jellyfin").
resource "kubernetes_manifest" "postgres_superuser" {
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "postgres-credentials"
      namespace = kubernetes_namespace_v1.jellyfin.id
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        kind = var.ssm_store.kind
        name = var.ssm_store.name
      }
      target = {
        name           = "postgres-credentials"
        creationPolicy = "Owner"
        template = {
          engineVersion = "v2"
          type          = "Opaque"
          data = {
            password = "{{ .password }}"
            username = "postgres"
          }
        }
      }
      data = [
        {
          secretKey = "password"
          remoteRef = {
            key = "/jellyfin/postgres/password"
          }
        }
      ]
    }
  }
}

# Synced from SSM by External Secrets (ssm_broker.tf, group "jellyfin").
resource "kubernetes_manifest" "postgres_backup" {
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "postgres-backup-credentials"
      namespace = kubernetes_namespace_v1.jellyfin.id
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        kind = var.ssm_store.kind
        name = var.ssm_store.name
      }
      target = {
        name           = "postgres-backup-credentials"
        creationPolicy = "Owner"
        template = {
          engineVersion = "v2"
          type          = "Opaque"
          data = {
            ACCESS_KEY_ID     = "{{ .ACCESS_KEY_ID }}"
            ACCESS_REGION     = "ca-east-006"
            ACCESS_SECRET_KEY = "{{ .ACCESS_SECRET_KEY }}"
          }
        }
      }
      data = [
        {
          secretKey = "ACCESS_KEY_ID"
          remoteRef = {
            key = "/backblaze/access_key_id"
          }
        },
        {
          secretKey = "ACCESS_SECRET_KEY"
          remoteRef = {
            key = "/backblaze/access_secret_key"
          }
        }
      ]
    }
  }
}

resource "kubernetes_manifest" "barman_object_store" {
  manifest = {
    apiVersion = "barmancloud.cnpg.io/v1"
    kind       = "ObjectStore"
    metadata = {
      name      = "backblaze"
      namespace = kubernetes_namespace_v1.jellyfin.id
    }
    spec = {
      retentionPolicy = "7d"
      configuration = {
        endpointURL     = "https://s3.ca-east-006.backblazeb2.com"
        destinationPath = "s3://stollenaar-discordbots/jellyfin/postgres"
        s3Credentials = {
          accessKeyId = {
            name = kubernetes_manifest.postgres_backup.manifest.spec.target.name
            key  = "ACCESS_KEY_ID"
          }
          secretAccessKey = {
            name = kubernetes_manifest.postgres_backup.manifest.spec.target.name
            key  = "ACCESS_SECRET_KEY"
          }
        }
        wal = {
          compression = "gzip"
          maxParallel = 8
        }
      }
    }
  }
}

resource "kubernetes_manifest" "postgres_daily_full_backup" {
  manifest = {
    apiVersion = "postgresql.cnpg.io/v1"
    kind       = "ScheduledBackup"
    metadata = {
      name      = "postgres-daily-full"
      namespace = kubernetes_namespace_v1.jellyfin.id
    }
    spec = {
      schedule = "0 0 0 * * *" # seconds minutes hours day month weekday -> daily at 03:00
      cluster = {
        name = "postgres"
      }
      method = "plugin"
      pluginConfiguration = {
        name = "barman-cloud.cloudnative-pg.io"
        # parameters = {
        # Plugin-specific overrides can be provided here if needed.
        # }
      }
      immediate = false
      suspend   = false
    }
  }
}

# Ingress allow-list for the CNPG instance pods. Anything not listed here
# (other namespaces, unrelated pods in this namespace) can no longer reach
# 5432. Kubelet probes come from the host and are always allowed by Cilium.
resource "kubernetes_network_policy_v1" "postgres" {
  metadata {
    name      = "postgres-ingress"
    namespace = kubernetes_namespace_v1.jellyfin.id
  }

  spec {
    pod_selector {
      match_labels = {
        "cnpg.io/cluster" = "postgres"
        "cnpg.io/podRole" = "instance"
      }
    }
    policy_types = ["Ingress"]

    # Apps and their database bootstrap jobs.
    ingress {
      from {
        pod_selector {
          match_expressions {
            key      = "app"
            operator = "In"
            values = [
              "bazarr", "bazarr-init",
              "media-qc",
              "prowlarr", "prowlarr-init",
              "radarr", "radarr-init",
              "sonarr", "sonarr-init",
            ]
          }
        }
      }
      ports {
        port     = "5432"
        protocol = "TCP"
      }
    }

    # Instance-to-instance (replication / status) if the cluster is scaled up.
    ingress {
      from {
        pod_selector {
          match_labels = {
            "cnpg.io/cluster" = "postgres"
          }
        }
      }
      ports {
        port     = "5432"
        protocol = "TCP"
      }
      ports {
        port     = "8000"
        protocol = "TCP"
      }
    }

    # CNPG operator polls the instance manager status endpoint and triggers backups.
    ingress {
      from {
        namespace_selector {
          match_labels = {
            "kubernetes.io/metadata.name" = "cnpg-system"
          }
        }
        pod_selector {
          match_labels = {
            "app.kubernetes.io/name" = "cloudnative-pg"
          }
        }
      }
      ports {
        port     = "8000"
        protocol = "TCP"
      }
    }

    # Metrics exporter, scraped via kubernetes_manifest.postgres_pod_monitor.
    ingress {
      from {
        namespace_selector {
          match_labels = {
            "kubernetes.io/metadata.name" = "monitoring"
          }
        }
        pod_selector {
          match_labels = {
            "app.kubernetes.io/name" = "prometheus"
          }
        }
      }
      ports {
        port     = "9187"
        protocol = "TCP"
      }
    }
  }
}

# Scrape the CNPG metrics exporter (port `metrics`, 9187). The `release` label
# is what the kube-prometheus-stack Prometheus selects PodMonitors on.
resource "kubernetes_manifest" "postgres_pod_monitor" {
  manifest = {
    apiVersion = "monitoring.coreos.com/v1"
    kind       = "PodMonitor"
    metadata = {
      name      = "postgres-metrics"
      namespace = kubernetes_namespace_v1.jellyfin.id
      labels = {
        release           = "prometheus-operator"
        "cnpg.io/cluster" = "postgres"
      }
    }
    spec = {
      selector = {
        matchLabels = {
          "cnpg.io/cluster" = "postgres"
          "cnpg.io/podRole" = "instance"
        }
      }
      podMetricsEndpoints = [
        {
          port = "metrics"
        }
      ]
    }
  }

  depends_on = [kubernetes_manifest.cnpg_cluster]
}
