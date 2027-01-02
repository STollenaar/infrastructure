resource "kubernetes_config_map_v1" "litellm_config" {
  metadata {
    name      = "litellm-config"
    namespace = kubernetes_namespace_v1.ollama.id
    labels = {
      app = "litellm"
    }
  }
  data = {
    "config.yaml" = file("${path.module}/conf/litellm/config.yaml")
  }
}

resource "kubernetes_deployment_v1" "litellm" {
  metadata {
    name      = "litellm"
    namespace = kubernetes_namespace_v1.ollama.id
    labels = {
      app = "litellm"
    }
  }

  spec {
    replicas = 1

    selector {
      match_labels = {
        app = "litellm"
      }
    }

    template {
      metadata {
        labels = {
          app = "litellm"
        }
        annotations = {
          "checksum/config" = sha256(kubernetes_config_map_v1.litellm_config.data["config.yaml"])
        }
      }

      spec {
        init_container {
          name    = "create-db"
          image   = "postgres:19.0-bookworm"
          command = ["/bin/sh", "-c"]
          args = [
            "psql -h postgres-rw.${kubernetes_namespace_v1.ollama.id}.svc.cluster.local -U postgres postgres -tc \"SELECT 1 FROM pg_database WHERE datname = 'litellm'\" | grep -q 1 || createdb -h postgres-rw.${kubernetes_namespace_v1.ollama.id}.svc.cluster.local -U postgres litellm"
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
          name  = "litellm"
          image = "ghcr.io/berriai/litellm:main-stable"
          args  = ["--config", "/app/config.yaml", "--port", "4000"]

          port {
            container_port = 4000
          }

          # llama-swap's OpenAI-compatible endpoint. The /v1 suffix matters: LiteLLM's
          # openai provider appends /chat/completions to api_base.
          env {
            name  = "LLAMA_SWAP_BASE_URL"
            value = "http://${kubernetes_service_v1.llama_swap.metadata.0.name}.${kubernetes_namespace_v1.ollama.id}.svc.cluster.local:8080/v1"
          }
          # Left in place so conf/litellm/config.yaml can be pointed back at ollama
          # by swapping the api_base references, without redeploying litellm.
          env {
            name  = "OLLAMA_BASE_URL"
            value = "http://${kubernetes_service_v1.ollama.metadata.0.name}.${kubernetes_namespace_v1.ollama.id}.svc.cluster.local:11434"
          }
          env {
            name = "LITELLM_MASTER_KEY"
            value_from {
              secret_key_ref {
                name = kubernetes_manifest.litellm_credentials.manifest.spec.target.name
                key  = "password"
              }
            }
          }
          env {
            name = "PGPASSWORD"
            value_from {
              secret_key_ref {
                name = kubernetes_manifest.postgres_superuser.manifest.spec.target.name
                key  = "password"
              }
            }
          }
          env {
            name  = "DATABASE_URL"
            value = "postgresql://postgres:$(PGPASSWORD)@postgres-rw.${kubernetes_namespace_v1.ollama.id}.svc.cluster.local:5432/litellm"
          }
          env {
            name  = "STORE_MODEL_IN_DB"
            value = "True"
          }

          resources {
            requests = {
              cpu    = "50m"
              memory = "256Mi"
            }
            limits = {
              memory = "3Gi"
            }
          }

          volume_mount {
            name       = "litellm-config"
            mount_path = "/app/config.yaml"
            sub_path   = "config.yaml"
          }
        }

        volume {
          name = "litellm-config"

          config_map {
            name = kubernetes_config_map_v1.litellm_config.metadata.0.name
          }
        }
      }
    }
  }
}

resource "kubernetes_service_v1" "litellm" {
  metadata {
    name      = "litellm-service"
    namespace = kubernetes_namespace_v1.ollama.id
    labels = {
      app = "litellm"
    }
  }

  spec {
    selector = {
      app = "litellm"
    }

    port {
      protocol    = "TCP"
      port        = 4000 # Cluster-IP port
      target_port = 4000 # Container port
    }
  }
}

resource "kubernetes_manifest" "litellm_virtualserver" {
  manifest = {
    apiVersion = "k8s.nginx.org/v1"
    kind       = "VirtualServer"
    metadata = {
      name      = "litellm"
      namespace = kubernetes_namespace_v1.ollama.id
    }
    spec = {
      ingressClassName = "nginx"
      host             = "llm.home.spicedelver.me"
      policies         = [var.home_only_policy]
      tls = {
        secret = "ollama-tls"
        "cert-manager" = {
          "cluster-issuer" = "letsencrypt-prod"
        }
        redirect = {
          enable = true
        }
      }
      upstreams = [{
        name    = "litellm"
        service = kubernetes_service_v1.litellm.metadata.0.name
        port    = 4000
        # nginx's 60s default cut requests off mid-generation with a 504: the 27B
        # runs at ~8 tok/s on Vulkan and thinks before answering, so a reply can
        # take minutes.
        "read-timeout" = "600s"
        "send-timeout" = "600s"
        # Pass streamed tokens straight through instead of collecting them first.
        buffering = false
        # nginx's 1m default rejected PDF uploads from the playground with a 413:
        # files are sent base64-encoded inside the JSON body (+33%), so an 8.9 MB
        # PDF arrived as 11.8 MB.
        "client-max-body-size" = "100m"
      }]
      routes = [{
        path = "/"
        action = {
          pass = "litellm"
        }
      }]
    }
  }
}

# Synced from SSM by External Secrets (ssm_broker.tf, group "ollama").
resource "kubernetes_manifest" "litellm_credentials" {
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "litellm-credentials"
      namespace = kubernetes_namespace_v1.ollama.id
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        kind = var.ssm_store.kind
        name = var.ssm_store.name
      }
      target = {
        name           = "litellm-credentials"
        creationPolicy = "Owner"
        template = {
          engineVersion = "v2"
          type          = "kubernetes.io/basic-auth"
          data = {
            password = "{{ .password }}"
          }
        }
      }
      data = [
        {
          secretKey = "password"
          remoteRef = {
            key = "/ollama/admin_password"
          }
        }
      ]
    }
  }
}
