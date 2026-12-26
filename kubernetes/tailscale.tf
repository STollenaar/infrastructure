resource "kubernetes_namespace_v1" "tailscale" {
  metadata {
    name = "tailscale"
    # Only the operator (with its in-process API server proxy) runs here, and
    # it passes baseline. Tailscale Ingress/LoadBalancer/Connector/ProxyGroup
    # proxies are created in this namespace with a privileged sysctl init
    # container: if you add one, go back to "privileged" for enforce.
    labels = {
      "pod-security.kubernetes.io/enforce" = "baseline"
      "pod-security.kubernetes.io/audit"   = "baseline"
      "pod-security.kubernetes.io/warn"    = "baseline"
    }
  }
}

resource "helm_release" "tailscale" {
  depends_on  = [kubernetes_manifest.tailscale]
  name        = "tailscale"
  version     = "1.106.6"
  namespace   = kubernetes_namespace_v1.tailscale.id
  chart       = "tailscale-operator"
  repository  = "https://pkgs.tailscale.com/helmcharts"
  max_history = 5
  values      = [file("${path.module}/conf/tailscale-values.yaml")]
}

## For syncing secrets from hcp vault secrets:
resource "kubernetes_secret_v1" "vault_tailscale_auth" {
  metadata {
    name      = "vault-tailscale-auth"
    namespace = kubernetes_namespace_v1.tailscale.id
  }
  data = {
    clientID     = data.aws_ssm_parameter.vault_client_id.value
    clientSecret = data.aws_ssm_parameter.vault_client_secret.value
  }
}

# Synced from SSM by External Secrets (ssm_broker.tf, group "platform").
resource "kubernetes_manifest" "tailscale" {
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "operator-oauth"
      namespace = kubernetes_namespace_v1.tailscale.id
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        kind = kubernetes_manifest.ssm_store["platform"].manifest.kind
        name = kubernetes_manifest.ssm_store["platform"].manifest.metadata.name
      }
      target = {
        name           = "operator-oauth"
        creationPolicy = "Owner"
        template = {
          engineVersion = "v2"
          type          = "Opaque"
          data = {
            client_id     = "{{ .client_id }}"
            client_secret = "{{ .client_secret }}"
          }
        }
      }
      data = [
        {
          secretKey = "client_id"
          remoteRef = {
            key = "/tailscale/client/id"
          }
        },
        {
          secretKey = "client_secret"
          remoteRef = {
            key = "/tailscale/client/secret"
          }
        }
      ]
    }
  }
}

# cluster-admin for the tailnet identity the Tailscale API server proxy
# (apiServerProxyConfig.mode = "true") impersonates. The login itself is kept in
# SSM so it isn't published in this public repo.
resource "kubernetes_cluster_role_binding_v1" "tailscale_auth_binding" {
  metadata {
    name = "tailscale-cluster-admin"
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = "cluster-admin"
  }
  subject {
    api_group = "rbac.authorization.k8s.io"
    kind      = "User"
    name      = data.aws_ssm_parameter.tailscale_cluster_admin_user.value
  }

  # The name change forces a replacement: create the new binding first so
  # access through the proxy never drops.
  lifecycle {
    create_before_destroy = true
  }
}
