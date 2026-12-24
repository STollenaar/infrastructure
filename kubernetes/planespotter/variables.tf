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