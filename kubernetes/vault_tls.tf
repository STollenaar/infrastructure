# TLS for the Vault listener (was tls_disable = 1, plaintext inside the cluster).
#
# A dedicated internal CA, not Vault's own PKI: Vault can't issue the
# certificate it needs in order to start. cert-manager generates every private
# key in-cluster, so no key material ends up in Terraform state; Terraform only
# reads the public CA certificate (data.kubernetes_secret_v1.vault_ca) and hands
# it to the clients: the agent injector, the cert-manager Vault issuer and the
# External Secrets store.
#
# One apply is enough: the Certificates wait for Ready, and the CA data source
# is read after them. helm_release.vault has a precondition that fails the
# apply if the CA is somehow still missing.

locals {
  vault_tls_secret = "vault-server-tls"
  vault_ca_secret  = "vault-ca"
  # Where the chart mounts server.extraVolumes of type secret.
  vault_tls_dir = "/vault/userconfig/${local.vault_tls_secret}"
}

resource "kubernetes_manifest" "vault_ca_selfsigned" {
  depends_on = [helm_release.cert_manager]
  manifest = {
    apiVersion = "cert-manager.io/v1"
    kind       = "ClusterIssuer"
    metadata   = { name = "vault-ca-selfsigned" }
    spec       = { selfSigned = {} }
  }
}

# The CA lives in cert-manager's cluster resource namespace, where a CA
# ClusterIssuer and the Vault issuer's caBundleSecretRef look for secrets.
resource "kubernetes_manifest" "vault_ca" {
  manifest = {
    apiVersion = "cert-manager.io/v1"
    kind       = "Certificate"
    metadata = {
      name      = local.vault_ca_secret
      namespace = "cert-manager"
    }
    spec = {
      isCA        = true
      commonName  = "vault-internal-ca"
      secretName  = local.vault_ca_secret
      duration    = "87600h" # 10y; rotating it means updating every client's CA
      renewBefore = "720h"
      privateKey  = { algorithm = "ECDSA", size = 256 }
      issuerRef   = { kind = "ClusterIssuer", name = kubernetes_manifest.vault_ca_selfsigned.manifest.metadata.name }
    }
  }
  # Wait until cert-manager has issued the secret, so anything reading it in the
  # same apply finds it.
  wait {
    condition {
      type   = "Ready"
      status = "True"
    }
  }
  timeouts {
    create = "5m"
  }
}

resource "kubernetes_manifest" "vault_internal_ca" {
  manifest = {
    apiVersion = "cert-manager.io/v1"
    kind       = "ClusterIssuer"
    metadata   = { name = "vault-internal-ca" }
    spec       = { ca = { secretName = local.vault_ca_secret } }
  }
}

# Vault only re-reads its certificate on SIGHUP or restart, and the StatefulSet
# is OnDelete, so keep the leaf long-lived: a renewal (30 days before expiry)
# must be followed by a vault-0 restart within those 30 days.
resource "kubernetes_manifest" "vault_server_tls" {
  manifest = {
    apiVersion = "cert-manager.io/v1"
    kind       = "Certificate"
    metadata = {
      name      = local.vault_tls_secret
      namespace = kubernetes_namespace_v1.vault.id
    }
    spec = {
      secretName  = local.vault_tls_secret
      commonName  = "vault.${kubernetes_namespace_v1.vault.id}.svc"
      duration    = "43800h" # 5y
      renewBefore = "720h"
      privateKey  = { algorithm = "ECDSA", size = 256, rotationPolicy = "Always" }
      usages      = ["server auth", "digital signature", "key encipherment"]
      dnsNames = [
        "vault",
        "vault.${kubernetes_namespace_v1.vault.id}",
        "vault.${kubernetes_namespace_v1.vault.id}.svc",
        "vault.${kubernetes_namespace_v1.vault.id}.svc.cluster.local",
        "vault-internal",
        "*.vault-internal",
        "*.vault-internal.${kubernetes_namespace_v1.vault.id}.svc.cluster.local",
      ]
      ipAddresses = ["127.0.0.1"]
      issuerRef   = { kind = "ClusterIssuer", name = kubernetes_manifest.vault_internal_ca.manifest.metadata.name }
    }
  }
  # Wait until cert-manager has issued the secret, so anything reading it in the
  # same apply finds it.
  wait {
    condition {
      type   = "Ready"
      status = "True"
    }
  }
  timeouts {
    create = "5m"
  }
}

# Public CA certificate only.
data "kubernetes_secret_v1" "vault_ca" {
  metadata {
    name      = local.vault_ca_secret
    namespace = "cert-manager"
  }
  depends_on = [kubernetes_manifest.vault_ca]
}

locals {
  vault_ca_pem = try(data.kubernetes_secret_v1.vault_ca.data["ca.crt"], "")
}
