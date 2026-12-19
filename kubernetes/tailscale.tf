resource "kubernetes_namespace" "tailscale" {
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
  depends_on  = [kubernetes_secret.tailscale]
  name        = "tailscale"
  version     = "1.106.6"
  namespace   = kubernetes_namespace.tailscale.id
  chart       = "tailscale-operator"
  repository  = "https://pkgs.tailscale.com/helmcharts"
  max_history = 5
  values      = [file("${path.module}/conf/tailscale-values.yaml")]
}

## For syncing secrets from hcp vault secrets:
resource "kubernetes_secret" "vault_tailscale_auth" {
  metadata {
    name      = "vault-tailscale-auth"
    namespace = kubernetes_namespace.tailscale.id
  }
  data = {
    clientID     = data.aws_ssm_parameter.vault_client_id.value
    clientSecret = data.aws_ssm_parameter.vault_client_secret.value
  }
}

resource "kubernetes_secret" "tailscale" {
  metadata {
    name      = "operator-oauth"
    namespace = kubernetes_namespace.tailscale.id
  }
  data = {
    client_id     = data.aws_ssm_parameter.tailscale_client_id.value
    client_secret = data.aws_ssm_parameter.tailscale_client_secret.value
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
