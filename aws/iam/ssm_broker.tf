# SSM broker roles: Vault's AWS secrets engine assumes these (vault-setup
# vault_aws_secret_backend_role.ssm_broker) and hands the 1h STS credentials to
# External Secrets, which reads the parameters into Kubernetes Secrets
# (kubernetes/ssm_broker.tf). One role per namespace group, each limited to its
# own parameters. Never grant /vault/* or /iam/vault*: Vault's own credentials
# must not be readable from the cluster.
locals {
  ssm_broker_groups = {
    platform     = ["/github/github_arc", "/github/renovate", "/iam/route53_user/*", "/tailscale/client/*"]
    jellyfin     = ["/jellyfin/*", "/backblaze/*", "/surfshark/*", "/ollama/media_qc_api_key"]
    ollama       = ["/ollama/admin_password", "/ollama/heating_agent_api_key", "/ollama/media_to_text_api_key", "/ollama/postgres/password", "/homeassistant/heating_agent_token"]
    planespotter = ["/planes/*", "/flightaware/*", "/flightradar24/*", "/adsbexchange/*", "/adsbwin/*"]
    games        = ["/diplomacy/*", "/factorio/*"]
  }
}

data "aws_kms_alias" "ssm" {
  name = "alias/aws/ssm"
}

data "aws_iam_policy_document" "ssm_broker" {
  for_each = local.ssm_broker_groups

  statement {
    sid       = "ReadGroupParameters"
    effect    = "Allow"
    actions   = ["ssm:GetParameter", "ssm:GetParameters"]
    resources = [for p in each.value : "arn:aws:ssm:ca-central-1:${data.aws_caller_identity.current.account_id}:parameter${p}"]
  }

  statement {
    sid       = "DecryptViaSSM"
    effect    = "Allow"
    actions   = ["kms:Decrypt"]
    resources = [data.aws_kms_alias.ssm.target_key_arn]
    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["ssm.ca-central-1.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "ssm_broker" {
  for_each = local.ssm_broker_groups

  name               = "ssm-broker-${each.key}"
  path               = "/vault/"
  assume_role_policy = data.aws_iam_policy_document.vault_ecr_assume_role.json # trusts only the vault IAM user
}

resource "aws_iam_role_policy" "ssm_broker" {
  for_each = local.ssm_broker_groups

  name   = "ssm-broker-${each.key}"
  role   = aws_iam_role.ssm_broker[each.key].id
  policy = data.aws_iam_policy_document.ssm_broker[each.key].json
}
