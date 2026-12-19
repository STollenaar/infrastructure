# Non-root Vault access for the discord bots' `terraform/vault` units. Each of
# those units only manages its own vault_aws_secret_backend_role, so each bot
# gets a Vault role whose policy can manage exactly that one AWS role.
#
# Login is AWS IAM auth: the provider signs sts:GetCallerIdentity with the
# operator's AWS credentials (`auth_login_aws`), so no Vault token is stored in
# SSM or in any state. Only user/stollenaar is bound; the CI deploy role is not,
# so GitHub Actions can't log in.

data "aws_caller_identity" "current" {}

locals {
  # bot => the AWS role name its vault unit manages under aws/roles/ (from each
  # bot repo's terraform/iam outputs; must match the live names).
  discordbot_aws_roles = {
    copypastabot  = "CopypastabotRole"
    ollamabot     = "OllamabotRole"
    statisticsbot = "StatisticsbotRole"
    stockbot      = "stockbotRole"
  }

  vault_terraform_operators = [
    "arn:aws:iam::${data.aws_caller_identity.current.account_id}:user/stollenaar",
  ]

  # Must match auth_login_aws in the bot repos' root.hcl.
  aws_auth_sts_region   = "ca-central-1"
  aws_auth_sts_endpoint = "https://sts.ca-central-1.amazonaws.com"
  aws_auth_header_value = "vault.home.spicedelver.me"
}

resource "vault_auth_backend" "aws" {
  type        = "aws"
  path        = "aws"
  description = "AWS IAM auth for Terraform operators"
}

# Vault only forwards the client-signed GetCallerIdentity to STS, so it needs no
# AWS credentials here (resolve_aws_unique_ids = false below avoids IAM lookups).
# The server-ID header stops a signed login being replayed against another Vault.
resource "vault_aws_auth_backend_client" "aws" {
  backend                    = vault_auth_backend.aws.path
  sts_region                 = local.aws_auth_sts_region
  sts_endpoint               = local.aws_auth_sts_endpoint
  iam_server_id_header_value = local.aws_auth_header_value
}

resource "vault_policy" "discordbot_terraform" {
  for_each = local.discordbot_aws_roles
  name     = "terraform-${each.key}"
  policy   = <<-EOT
    # Manage only this bot's AWS secrets-engine role.
    path "${vault_aws_secret_backend.aws_client.path}/roles/${each.value}" {
      capabilities = ["create", "read", "update", "delete"]
    }
  EOT
}

resource "vault_aws_auth_backend_role" "discordbot_terraform" {
  for_each  = local.discordbot_aws_roles
  backend   = vault_auth_backend.aws.path
  role      = "terraform-${each.key}"
  auth_type = "iam"

  bound_iam_principal_arns = local.vault_terraform_operators
  # Match the principal ARN as-is instead of resolving it to a unique ID (which
  # needs iam:GetUser credentials in Vault). Trade-off: a deleted and recreated
  # user with the same name would still match; only account admins can do that.
  resolve_aws_unique_ids = false

  token_policies = [vault_policy.discordbot_terraform[each.key].name]
  token_ttl      = 1800
  token_max_ttl  = 3600
}
