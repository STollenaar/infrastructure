# One Vault AWS role per SSM broker group (aws/iam/ssm_broker.tf). External
# Secrets reads aws/creds/ssm-broker-<group> through a VaultDynamicSecret
# generator (kubernetes/ssm_broker.tf) to get 1h STS credentials for that
# group's ClusterSecretStore.
resource "vault_aws_secret_backend_role" "ssm_broker" {
  for_each = data.terraform_remote_state.iam_state.outputs.ssm_broker_roles

  backend         = vault_aws_secret_backend.aws_client.path
  name            = each.value.name
  credential_type = "assumed_role"
  role_arns       = [each.value.arn]
  default_sts_ttl = 3600
  max_sts_ttl     = 3600
}
