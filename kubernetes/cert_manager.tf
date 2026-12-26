resource "kubernetes_namespace_v1" "cert_manager" {
  metadata {
    name = "cert-manager"
    labels = {
      "cmstate.spicedelver.me" = "opt-out"
    }
  }
}

resource "helm_release" "cert_manager" {
  name        = "cert-manager"
  chart       = "cert-manager"
  version     = "v1.22.0"
  repository  = "https://charts.jetstack.io"
  namespace   = kubernetes_namespace_v1.cert_manager.id
  wait        = false
  max_history = 5
  values = [templatefile("${path.module}/conf/cert-manager-values.yaml", {
  })]

}


resource "kubernetes_manifest" "vault_cluster_issuer" {
  depends_on = [helm_release.cert_manager]
  manifest = {
    apiVersion = "cert-manager.io/v1"
    kind       = "ClusterIssuer"
    metadata = {
      name = "vault-issuer"
    }
    spec = {
      vault = {
        path   = "pki_int/sign/cert-manager"
        server = "https://vault.vault.svc.cluster.local:8200"
        # Internal CA (kubernetes/vault_tls.tf); the secret lives in cert-manager's
        # cluster resource namespace, which is where this reference is resolved.
        caBundleSecretRef = {
          name = local.vault_ca_secret
          key  = "ca.crt"
        }
        auth = {
          kubernetes = {
            role      = "cert-manager"
            mountPath = "/v1/auth/kubernetes"
            serviceAccountRef = {
              name = "cert-manager"
            }
          }
        }
      }
    }
  }
}

# Synced from SSM by External Secrets (ssm_broker.tf, group "platform").
resource "kubernetes_manifest" "route53_credentials_secret" {
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "route53-credentials-secret"
      namespace = kubernetes_namespace_v1.cert_manager.id
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        kind = kubernetes_manifest.ssm_store["platform"].manifest.kind
        name = kubernetes_manifest.ssm_store["platform"].manifest.metadata.name
      }
      target = {
        name           = "route53-credentials-secret"
        creationPolicy = "Owner"
        template = {
          engineVersion = "v2"
          type          = "Opaque"
          data = {
            "access-key-id"     = "{{ .access_key_id }}"
            "secret-access-key" = "{{ .secret_access_key }}"
          }
        }
      }
      data = [
        {
          secretKey = "access_key_id"
          remoteRef = {
            key = "/iam/route53_user/access_key"
          }
        },
        {
          secretKey = "secret_access_key"
          remoteRef = {
            key = "/iam/route53_user/secret_access_key"
          }
        }
      ]
    }
  }
}

resource "kubernetes_manifest" "letsencrypt_cluster_issuer" {
  manifest = {
    "apiVersion" = "cert-manager.io/v1"
    "kind"       = "ClusterIssuer"
    "metadata" = {
      "name" = "letsencrypt-prod"
    }
    "spec" = {
      "acme" = {
        "email"  = "stephen@tollenaar.com"
        "server" = "https://acme-v02.api.letsencrypt.org/directory"
        "privateKeySecretRef" = {
          "name" = "letsencrypt-prod"
        }
        "solvers" = [{
          "dns01" = {
            "route53" = {
              "region" = "ca-central-1"
              "accessKeyIDSecretRef" = {
                "name" = kubernetes_manifest.route53_credentials_secret.manifest.spec.target.name
                "key"  = "access-key-id"
              }
              "secretAccessKeySecretRef" = {
                "name" = kubernetes_manifest.route53_credentials_secret.manifest.spec.target.name
                "key"  = "secret-access-key"
              }
            }
          }
        }]
      }
    }
  }
}

resource "kubernetes_role_v1" "cert_manager_tokenrequest" {
  metadata {
    name      = "cert-manager-tokenrequest"
    namespace = kubernetes_namespace_v1.cert_manager.id
  }
  rule {
    api_groups     = [""]
    resources      = ["serviceaccounts/token"]
    resource_names = ["cert-manager"]
    verbs          = ["create"]
  }
}

resource "kubernetes_role_binding_v1" "cert_manager_tokenrequest" {
  metadata {
    name      = "cert-manager-tokenrequest"
    namespace = kubernetes_namespace_v1.cert_manager.id
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role_v1.cert_manager_tokenrequest.metadata.0.name
  }
  subject {
    kind      = "ServiceAccount"
    name      = "cert-manager"
    namespace = kubernetes_namespace_v1.cert_manager.id
  }
}