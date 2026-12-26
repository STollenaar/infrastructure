resource "kubernetes_namespace_v1" "cnpg_system" {
  metadata {
    name = "cnpg-system"
  }
}

resource "helm_release" "cloudnativepg" {
  name      = "cnpg"
  namespace = kubernetes_namespace_v1.cnpg_system.metadata.0.name

  repository = "https://cloudnative-pg.github.io/charts"
  chart      = "cloudnative-pg"
  version    = "0.30.0"

  max_history = 5

  set = [
    {
      name  = "resources.requests.cpu"
      value = "10m"
    },
    {
      name  = "resources.requests.memory"
      value = "64Mi"
    },
    {
      name  = "resources.limits.memory"
      value = "192Mi"
    },
  ]
}

resource "helm_release" "barman_cloud" {
  name      = "plugin-barman-cloud"
  namespace = kubernetes_namespace_v1.cnpg_system.metadata.0.name

  repository = "https://cloudnative-pg.github.io/charts"
  chart      = "plugin-barman-cloud"
  version    = "0.9.0"

  max_history = 5
}
