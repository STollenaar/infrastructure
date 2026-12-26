# SSM broker: ExternalSecrets read SSM parameters with short-lived AWS
# credentials that Vault issues. SSM stays the source of truth, Vault only
# brokers access, and no secret value passes through Terraform state.
#
#   VaultDynamicSecret vault/ssm-broker-<group>     Vault aws/creds/ssm-broker-<group> (assumed_role, 1h)
#   ExternalSecret     vault/ssm-broker-<group>     refreshes Secret vault/ssm-broker-<group> every 30m
#   ClusterSecretStore aws-ssm-<group>              ParameterStore with those credentials, usable only
#                                                   from the group's namespaces
#
# IAM roles: aws/iam/ssm_broker.tf. Vault roles: vault-setup/ssm_broker.tf.
# Keep the groups in step across the three units.
locals {
  ssm_broker_namespaces = {
    platform     = ["github-arc", "renovate", "cert-manager", "tailscale"]
    jellyfin     = ["jellyfin"]
    ollama       = ["ollama"]
    planespotter = ["planespotter"]
    games        = ["diplomacy", "factorio"]
  }
}

resource "kubernetes_manifest" "ssm_broker_generator" {
  for_each = local.ssm_broker_namespaces

  manifest = {
    apiVersion = "generators.external-secrets.io/v1alpha1"
    kind       = "VaultDynamicSecret"
    metadata = {
      name      = "ssm-broker-${each.key}"
      namespace = kubernetes_namespace_v1.vault.id
    }
    spec = {
      path       = "/aws/creds/ssm-broker-${each.key}"
      method     = "GET"
      resultType = "Data"
      provider = {
        server = "https://vault.${kubernetes_namespace_v1.vault.id}.svc.cluster.local:8200"
        caProvider = {
          type      = "Secret"
          name      = local.vault_tls_secret
          namespace = kubernetes_namespace_v1.vault.id
          key       = "ca.crt"
        }
        auth = {
          kubernetes = {
            mountPath = "kubernetes"
            role      = "external-secrets"
          }
        }
      }
    }
  }
}

resource "kubernetes_manifest" "ssm_broker_creds" {
  for_each = local.ssm_broker_namespaces

  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "ssm-broker-${each.key}"
      namespace = kubernetes_namespace_v1.vault.id
    }
    spec = {
      refreshInterval = "30m" # STS credentials last 1h (vault-setup default_sts_ttl)
      target = {
        name = "ssm-broker-${each.key}"
      }
      dataFrom = [
        {
          sourceRef = {
            generatorRef = {
              apiVersion = kubernetes_manifest.ssm_broker_generator[each.key].manifest.apiVersion
              kind       = kubernetes_manifest.ssm_broker_generator[each.key].manifest.kind
              name       = kubernetes_manifest.ssm_broker_generator[each.key].manifest.metadata.name
            }
          }
        }
      ]
    }
  }
}

resource "kubernetes_manifest" "ssm_store" {
  for_each = local.ssm_broker_namespaces

  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ClusterSecretStore"
    metadata = {
      name = "aws-ssm-${each.key}"
    }
    spec = {
      conditions = [
        {
          namespaces = each.value
        }
      ]
      provider = {
        aws = {
          service = "ParameterStore"
          region  = "ca-central-1"
          auth = {
            secretRef = {
              accessKeyIDSecretRef = {
                name      = kubernetes_manifest.ssm_broker_creds[each.key].manifest.spec.target.name
                namespace = kubernetes_namespace_v1.vault.id
                key       = "access_key"
              }
              secretAccessKeySecretRef = {
                name      = kubernetes_manifest.ssm_broker_creds[each.key].manifest.spec.target.name
                namespace = kubernetes_namespace_v1.vault.id
                key       = "secret_key"
              }
              sessionTokenSecretRef = {
                name      = kubernetes_manifest.ssm_broker_creds[each.key].manifest.spec.target.name
                namespace = kubernetes_namespace_v1.vault.id
                key       = "security_token"
              }
            }
          }
        }
      }
    }
  }
}
