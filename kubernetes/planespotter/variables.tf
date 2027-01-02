# ClusterSecretStore for this module's SSM parameters (ssm_broker.tf, group "planespotter").
variable "ssm_store" {
  type = object({
    kind = string
    name = string
  })
}

variable "rtlsdr_adsb_serial" {
  type = string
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
