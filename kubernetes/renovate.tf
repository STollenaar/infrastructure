resource "kubernetes_namespace_v1" "renovate" {
  metadata {
    name = "renovate"
  }
}
resource "kubernetes_config_map_v1" "renovate_config" {
  metadata {
    name      = "renovate-config"
    namespace = kubernetes_namespace_v1.renovate.id
  }

  data = {
    "config.json" = jsonencode({
      repositories = [
        "STollenaar/infrastructure",
        "STollenaar/statisticsbot",
      ]
      dryRun = "full"
    })
  }
}

# Synced from SSM by External Secrets (ssm_broker.tf, group "platform").
resource "kubernetes_manifest" "github_renovate_token" {
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "renovate"
      namespace = kubernetes_namespace_v1.renovate.id
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        kind = kubernetes_manifest.ssm_store["platform"].manifest.kind
        name = kubernetes_manifest.ssm_store["platform"].manifest.metadata.name
      }
      target = {
        name           = "renovate"
        creationPolicy = "Owner"
        template = {
          engineVersion = "v2"
          type          = "Opaque"
          data = {
            RENOVATE_TOKEN = "{{ .RENOVATE_TOKEN }}"
          }
        }
      }
      data = [
        {
          secretKey = "RENOVATE_TOKEN"
          remoteRef = {
            key = "/github/renovate"
          }
        }
      ]
    }
  }
}

resource "kubernetes_cron_job_v1" "renovate_bot" {
  metadata {
    name      = "renovate-bot"
    namespace = kubernetes_namespace_v1.renovate.id
  }

  spec {
    schedule           = "30 4 * * 4"
    concurrency_policy = "Forbid"
    suspend            = false

    job_template {
      metadata {
        labels = {
          app = "renovate"
        }
      }
      spec {
        template {
          metadata {
            labels = {
              app = "renovate"
            }
          }
          spec {
            restart_policy = "Never"
            image_pull_secrets {
              name = kubernetes_manifest.renovate_external_secret.manifest.spec.target.name
            }

            container {
              name              = "renovate-bot"
              image             = "${data.terraform_remote_state.ecr.outputs.renovate_repo.repository_url}:latest"
              image_pull_policy = "Always"

              env {
                name  = "RENOVATE_PLATFORM"
                value = "github"
              }
              env_from {
                secret_ref {
                  name = kubernetes_manifest.github_renovate_token.manifest.spec.target.name
                }
              }
              env {
                name  = "RENOVATE_AUTODISCOVER"
                value = "false"
              }

              env {
                name  = "RENOVATE_BASE_DIR"
                value = "/tmp/renovate/"
              }

              env {
                name  = "RENOVATE_CONFIG_FILE"
                value = "/opt/renovate/config.json"
              }

              env {
                name  = "LOG_LEVEL"
                value = "debug"
              }

              volume_mount {
                name       = "config-volume"
                mount_path = "/opt/renovate/"
              }

              volume_mount {
                name       = "work-volume"
                mount_path = "/tmp/renovate/"
              }
            }

            volume {
              name = "config-volume"

              config_map {
                name = kubernetes_config_map_v1.renovate_config.metadata[0].name
              }
            }

            volume {
              name = "work-volume"
              empty_dir {}
            }
          }
        }
      }
    }
  }
}

resource "kubernetes_manifest" "renovate_external_secret" {
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "ecr-auth"
      namespace = kubernetes_namespace_v1.renovate.id
    }
    spec = {
      secretStoreRef = {
        name = kubernetes_manifest.vault_backend.manifest.metadata.name
        kind = kubernetes_manifest.vault_backend.manifest.kind
      }
      target = {
        name = "regcred"
        template = {
          type          = "kubernetes.io/dockerconfigjson"
          mergePolicy   = "Replace"
          engineVersion = "v2"
        }
      }
      data = [
        {
          secretKey = ".dockerconfigjson"
          remoteRef = {
            key      = "ecr-auth"
            property = ".dockerconfigjson"
          }
        }
      ]
    }
  }
}
