# ClusterSecretStore for this module's SSM parameters (ssm_broker.tf, group "jellyfin").
variable "ssm_store" {
  type = object({
    kind = string
    name = string
  })
}

variable "vault_backend" {
  type = object({
    name = string
    kind = string
  })
}

# Policy that keeps a site off the internet (../ingress.tf); goes on every .home host.
variable "home_only_policy" {
  type = object({
    name      = string
    namespace = string
  })
}
