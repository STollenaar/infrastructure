# ClusterSecretStore for this module's SSM parameters (ssm_broker.tf, group "games").
variable "ssm_store" {
  type = object({
    kind = string
    name = string
  })
}

variable "vault_backend" {
  type = object({
    kind = string
    name = string
  })
}

variable "ecr_repositories" {
  type = object({
    diplomacy_repo            = string
    factorio_archipelago_repo = string
  })
}

# Policy that keeps a site off the internet (../ingress.tf); goes on every .home host.
variable "home_only_policy" {
  type = object({
    name      = string
    namespace = string
  })
}
