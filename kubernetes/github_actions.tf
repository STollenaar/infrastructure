locals {
  github_arc_version = "0.13.0"
}

resource "kubernetes_namespace_v1" "github_actions_runner" {
  metadata {
    name = "github-arc"

    labels = {
      "cmstate.spicedelver.me" = "opt-out"
      # Runners use containerMode "kubernetes" (no dind), so nothing here needs
      # privileged. baseline still allows the root runner image; restricted
      # would need runAsNonRoot/seccomp on the listener and runner pods.
      "pod-security.kubernetes.io/enforce" = "baseline"
      "pod-security.kubernetes.io/audit"   = "baseline"
      "pod-security.kubernetes.io/warn"    = "baseline"
    }
  }
}

# Synced from SSM by External Secrets (ssm_broker.tf, group "platform").
resource "kubernetes_manifest" "controller_manager" {
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "controller-manager"
      namespace = kubernetes_namespace_v1.github_actions_runner.id
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        kind = kubernetes_manifest.ssm_store["platform"].manifest.kind
        name = kubernetes_manifest.ssm_store["platform"].manifest.metadata.name
      }
      target = {
        name           = "controller-manager"
        creationPolicy = "Owner"
        template = {
          engineVersion = "v2"
          type          = "Opaque"
          data = {
            github_token = "{{ .github_token }}"
          }
        }
      }
      data = [
        {
          secretKey = "github_token"
          remoteRef = {
            key = "/github/github_arc"
          }
        }
      ]
    }
  }
}

resource "helm_release" "github_arc" {
  name        = "github-arc"
  namespace   = kubernetes_namespace_v1.github_actions_runner.id
  repository  = "oci://ghcr.io/actions/actions-runner-controller-charts"
  chart       = "gha-runner-scale-set-controller"
  version     = local.github_arc_version
  max_history = 5
  values      = []
  set = [
    {
      name  = "resources.requests.memory"
      value = "40Mi"
    },
    {
      name  = "resources.limits.memory"
      value = "80Mi"
    },

    {
      name  = "resources.requests.cpu"
      value = "10m"
    },
  ]
}
