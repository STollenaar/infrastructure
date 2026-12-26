# Synced from SSM by External Secrets (ssm_broker.tf, group "ollama").
resource "kubernetes_manifest" "postgres_superuser" {
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "postgres-credentials"
      namespace = kubernetes_namespace_v1.ollama.id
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
          type          = "kubernetes.io/basic-auth"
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
            key = "/ollama/postgres/password"
          }
        }
      ]
    }
  }
}

resource "kubernetes_manifest" "cnpg_cluster" {
  manifest = {
    apiVersion = "postgresql.cnpg.io/v1"
    kind       = "Cluster"
    metadata = {
      name      = "postgres"
      namespace = kubernetes_namespace_v1.ollama.id
    }
    spec = {
      instances             = 1
      imageName             = "ghcr.io/cloudnative-pg/postgresql:17"
      primaryUpdateStrategy = "unsupervised"

      superuserSecret = {
        name = kubernetes_manifest.postgres_superuser.manifest.spec.target.name
      }
      enableSuperuserAccess = true

      # Local storage rather than nfs-csi-main: the NFS share squashes the
      # postgres uid (26) to the anonymous uid (0), so initdb can never own its
      # PGDATA directory. Local hostpath has no such squash, and avoids running
      # PostgreSQL on NFS (an anti-pattern). The PV is pinned to its node.
      storage = {
        storageClass = "openebs-hostpath"
        size         = "5Gi"
      }
    }
  }
}

# Ingress allow-list for the CNPG instance pods. Anything not listed here
# (other namespaces, unrelated pods in this namespace) can no longer reach
# 5432. Kubelet probes come from the host and are always allowed by Cilium.
resource "kubernetes_network_policy_v1" "postgres" {
  metadata {
    name      = "postgres-ingress"
    namespace = kubernetes_namespace_v1.ollama.id
  }

  spec {
    pod_selector {
      match_labels = {
        "cnpg.io/cluster" = "postgres"
        "cnpg.io/podRole" = "instance"
      }
    }
    policy_types = ["Ingress"]

    # LiteLLM (including its create-db init container).
    ingress {
      from {
        pod_selector {
          match_labels = {
            app = "litellm"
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

    # CNPG operator polls the instance manager status endpoint.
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
  }
}
