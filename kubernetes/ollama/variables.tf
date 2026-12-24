# ClusterSecretStore for this module's SSM parameters (ssm_broker.tf, group "ollama").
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
