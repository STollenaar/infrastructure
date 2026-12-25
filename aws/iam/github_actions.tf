# Inline policy of the GitHub Actions deploy role (role/github-actions-deploy),
# assumed via OIDC by the bot repos' `deploy-*` jobs on the in-cluster ARC
# runners. The role itself and its trust policy are in github_actions_roles.tf.
#
# It used to allow ssm:GetParameter* on `*` and s3:GetObject on the whole state
# bucket, so any bot workflow could read /vault/root (directly, or from the
# vault-setup / bot vault states that hold it as a data source).
import {
  to = aws_iam_role_policy.github_actions_deploy
  id = "github-actions-deploy:github-actions"
}

locals {
  state_bucket_arn = "arn:aws:s3:::stollenaar-terraform-states"
}

data "aws_iam_policy_document" "github_actions_deploy" {
  # The deploy units' own state (kubernetes_<bot>, kubernetes_pennymoon_*).
  statement {
    sid     = "OwnState"
    actions = ["s3:GetObject", "s3:PutObject"]
    resources = [
      "${local.state_bucket_arn}/discordbots/*/kubernetes_*/terraform.tfstate",
      "${local.state_bucket_arn}/familytree/familytree/kubernetes_familytree_*/terraform.tfstate",
      "${local.state_bucket_arn}/pennymoon/pennymoon/kubernetes_pennymoon_*/terraform.tfstate",
    ]
  }

  # S3 lockfiles of the familytree units (use_lockfile); the lock is deleted
  # after each run. familytree/familytree/kubernetes is left out on purpose:
  # that state can hold the LiteLLM key and is only applied from a workstation.
  statement {
    sid     = "FamilytreeStateLock"
    actions = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
    resources = [
      "${local.state_bucket_arn}/familytree/familytree/kubernetes_familytree_*/terraform.tfstate.tflock",
    ]
  }

  # terraform_remote_state reads made by those units.
  statement {
    sid     = "RemoteStateRead"
    actions = ["s3:GetObject"]
    resources = [
      "${local.state_bucket_arn}/discordbots/*/iam/terraform.tfstate",
      "${local.state_bucket_arn}/discordbots/*/kubernetes/terraform.tfstate",
      "${local.state_bucket_arn}/pennymoon/pennymoon/iam/terraform.tfstate",
      "${local.state_bucket_arn}/pennymoon/pennymoon/kubernetes/terraform.tfstate",
      "${local.state_bucket_arn}/infrastructure/aws/ecr/terraform.tfstate",
      "${local.state_bucket_arn}/infrastructure/kubernetes/terraform.tfstate",
    ]
  }

  statement {
    sid       = "StateList"
    actions   = ["s3:ListBucket"]
    resources = [local.state_bucket_arn]
  }

  # Last-known-good image fallback of the PennyMoon backend and both familytree
  # units (kubernetes_*/main.tf). Written by role/github-actions.
  statement {
    sid     = "ImageTagRead"
    actions = ["ssm:GetParameter"]
    resources = [
      "arn:aws:ssm:ca-central-1:${data.aws_caller_identity.current.account_id}:parameter/familytree/*_image",
      "arn:aws:ssm:ca-central-1:${data.aws_caller_identity.current.account_id}:parameter/pennymoon/*_image",
    ]
  }

  # Break-glass material stays readable by the admin user only, even if the
  # allows above are widened later.
  statement {
    sid     = "DenyVaultParameters"
    effect  = "Deny"
    actions = ["ssm:GetParameter", "ssm:GetParameters", "ssm:GetParameterHistory"]
    resources = [
      "arn:aws:ssm:ca-central-1:${data.aws_caller_identity.current.account_id}:parameter/vault",
      "arn:aws:ssm:ca-central-1:${data.aws_caller_identity.current.account_id}:parameter/vault/*",
    ]
  }
  statement {
    sid     = "DenyStateWithVaultRoot"
    effect  = "Deny"
    actions = ["s3:GetObject"]
    resources = [
      "${local.state_bucket_arn}/infrastructure/vault-setup/*",
      "${local.state_bucket_arn}/discordbots/*/vault/*",
      "${local.state_bucket_arn}/pennymoon/*/vault/*",
    ]
  }
}

resource "aws_iam_role_policy" "github_actions_deploy" {
  name   = "github-actions"
  role   = "github-actions-deploy"
  policy = data.aws_iam_policy_document.github_actions_deploy.json
}
