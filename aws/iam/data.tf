data "aws_ssm_parameter" "vault_client_id" {
  name = "/vault/serviceprincipals/talos/client_id"
}

data "aws_ssm_parameter" "vault_client_secret" {
  name = "/vault/serviceprincipals/talos/client_secret"
}

data "aws_caller_identity" "current" {}

# The Vault auto-unseal key lives in the kubernetes unit (kubernetes/vault.tf);
# looked up by alias so this unit doesn't depend on that unit's state.
data "aws_kms_alias" "vault" {
  name = "alias/vault-kms-unseal-key"
}

data "aws_route53_zone" "main" {
  name = "spicedelver.me"
}

## VAULT UNSEAL USER ##
data "aws_iam_policy_document" "hashicorp_vault_unseal_document" {
  statement {
    sid    = "VaultKMSUnseal"
    effect = "Allow"
    actions = [
      "kms:Encrypt",
      "kms:Decrypt",
      "kms:DescribeKey",
    ]
    resources = [data.aws_kms_alias.vault.target_key_arn]
  }
}

## VAULT USER ###
data "aws_iam_policy_document" "hashicorp_vault_document" {
  statement {
    sid    = "VaultUserMgmt"
    effect = "Allow"
    # Own keys only (Vault's aws rotate-root). `user/vault-*` also matched the
    # vault-unseal user, letting this user mint keys for it and so gain its KMS access.
    resources = [aws_iam_user.vault_user.arn]
    actions = [
      #   "iam:AttachUserPolicy",
      "iam:CreateAccessKey",
      #   "iam:CreateUser",
      "iam:DeleteAccessKey",
      #   "iam:DeleteUser",
      #   "iam:DeleteUserPolicy",
      #   "iam:DetachUserPolicy",
      "iam:ListAccessKeys",
      "iam:ListAttachedUserPolicies",
      "iam:ListGroupsForUser",
      "iam:ListUserPolicies",
      #   "iam:PutUserPolicy",
      #   "iam:RemoveUserFromGroup"
    ]
  }
  statement {
    sid    = "VaultRoleAssume"
    effect = "Allow"
    # Roles defined in this repo. Roles from other repos (the bot roles,
    # pennymoonRole, talos-k8s) name this user in their trust policy, which is
    # sufficient on its own within the same account, so they need no entry here.
    resources = [
      aws_iam_role.vault_ecr.arn,
      aws_iam_role.extenral_dns_role.arn,
    ]
    actions = ["sts:AssumeRole"]
  }
  #   statement {
  #     sid    = "VaultKMSUnseal"
  #     effect = "Allow"
  #     actions = [
  #       "kms:Encrypt",
  #       "kms:Decrypt",
  #       "kms:DescribeKey",
  #     ]
  #     resources = ["*"]
  #   }
}


## TALOS K8S ROLE

data "aws_iam_policy_document" "vault_ecr_assume_role" {
  statement {
    effect = "Allow"
    actions = [
      "sts:AssumeRole"
    ]
    principals {
      type        = "AWS"
      identifiers = [aws_iam_user.vault_user.arn]
    }
  }
}

data "aws_iam_policy_document" "vault_ecr_role_policy" {
  statement {
    effect = "Allow"
    actions = [
      "ecr:GetDownloadUrlForLayer",
      "ecr:BatchGetImage",
      "ecr:DescribeImages",
      "ecr:DescribeRepositories",
      "ecr:ListImages"
    ]
    resources = [
      "arn:aws:ecr:*:${data.aws_caller_identity.current.account_id}:repository/*"
    ]
  }
  statement {
    effect = "Allow"
    actions = [
      "ecr:DescribeRegistry",
      "ecr:GetAuthorizationToken"
    ]
    resources = [
      "*"
    ]
  }
}

data "aws_iam_policy_document" "server_assume_role" {
  statement {
    principals {
      identifiers = [aws_iam_user.vault_user.arn]
      type        = "AWS"
    }
    actions = ["sts:AssumeRole"]
  }
}

## External DNS ##

data "aws_iam_policy_document" "extenral_dns_role_policy" {
  statement {
    effect = "Allow"

    actions = [
      "route53:ChangeResourceRecordSets",
    ]

    resources = [
      data.aws_route53_zone.main.arn,
    ]

    condition {
      test     = "ForAllValues:StringLike"
      variable = "route53:ChangeResourceRecordSetsNormalizedRecordNames"
      values = [
        "jellyfin.spicedelver.me",
        "a-jellyfin.spicedelver.me",
        "jellyswarrm.spicedelver.me",
        "a-jellyswarrm.spicedelver.me",
        "jellyseerr.spicedelver.me",
        "a-jellyseerr.spicedelver.me",
        "assistant.spicedelver.me",
        "a-assistant.spicedelver.me"
      ]
    }

    condition {
      test     = "ForAllValues:StringLike"
      variable = "route53:ChangeResourceRecordSetsActions"
      values   = ["CREATE", "UPSERT", "DELETE"]
    }

    condition {
      test     = "ForAllValues:StringLike"
      variable = "route53:ChangeResourceRecordSetsRecordTypes"
      values   = ["A", "AAAA", "MX", "TXT"]
    }
  }

  statement {
    effect = "Allow"

    actions = [
      "route53:ListHostedZones",
      "route53:ListResourceRecordSets",
      "route53:ListTagsForResources",
    ]

    resources = ["*"]
  }
}
