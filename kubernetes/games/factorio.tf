resource "kubernetes_namespace_v1" "factorio" {
  metadata {
    name = "factorio"
  }
}

resource "helm_release" "factorio" {
  name      = "factorio"
  namespace = kubernetes_namespace_v1.factorio.id

  repository = "https://sqljames.github.io/factorio-server-charts"
  chart      = "factorio-server-charts"
  version    = "2.5.2"

  max_history = 5

  values = [templatefile("${path.module}/conf/factorio-values.yaml", {
    server_password = random_password.server_password.result
    account_secret  = kubernetes_manifest.factorio_secret.manifest.spec.target.name
  })]
}

resource "random_password" "server_password" {
  length = 10
}

resource "aws_ssm_parameter" "factorio_server_password" {
  name  = "/factorio/server_password"
  type  = "SecureString"
  value = random_password.server_password.result
}

# factorio.com login for the chart (account.accountSecret), synced from SSM by
# External Secrets (ssm_broker.tf). The chart reads /account/username and
# /account/token.
resource "kubernetes_manifest" "factorio_secret" {
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "factorio"
      namespace = kubernetes_namespace_v1.factorio.id
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        kind = var.ssm_store.kind
        name = var.ssm_store.name
      }
      target = {
        name           = "factorio"
        creationPolicy = "Owner"
      }
      data = [
        {
          secretKey = "username"
          remoteRef = {
            key = "/factorio/username"
          }
        },
        {
          secretKey = "token"
          remoteRef = {
            key = "/factorio/token"
          }
        }
      ]
    }
  }
}
