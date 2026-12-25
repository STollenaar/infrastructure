# The two roles GitHub Actions assumes via OIDC, and who may assume them.
# Both were created in the console and are imported here.
#   github-actions         builds and pushes images (GitHub-hosted runners)
#   github-actions-deploy  applies the deploy units (in-cluster ARC runners)
import {
  to = aws_iam_role.github_actions["github-actions"]
  id = "github-actions"
}

import {
  to = aws_iam_role.github_actions["github-actions-deploy"]
  id = "github-actions-deploy"
}

locals {
  github_actions_roles = {
    "github-actions"        = "github actions access role"
    "github-actions-deploy" = ""
  }

  github_actions_subjects = [
    "repo:STollenaar/cmstate-injector-operator:*",
    "repo:STollenaar/statisticsBot:*",
    "repo:STollenaar/CopypastaBotV2:*",
    "repo:STollenaar/OllamaBot:*",
    "repo:STollenaar/StockBot:*",
    "repo:STollenaar/PennyMoon:*",
    # Repos created after 2026-07-15 get a subject with the owner and repo IDs.
    # 7480822 is STollenaar's ID; `*` stands for the repo ID. Main branch only.
    "repo:STollenaar@7480822/familytree@*:ref:refs/heads/main",
  ]
}

data "aws_iam_policy_document" "github_actions_trust" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = ["arn:aws:iam::${data.aws_caller_identity.current.account_id}:oidc-provider/token.actions.githubusercontent.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }
    condition {
      test     = "StringLike"
      variable = "token.actions.githubusercontent.com:sub"
      values   = local.github_actions_subjects
    }
  }
}

resource "aws_iam_role" "github_actions" {
  for_each           = local.github_actions_roles
  name               = each.key
  description        = each.value
  assume_role_policy = data.aws_iam_policy_document.github_actions_trust.json

  # Every repo's CI depends on these.
  lifecycle {
    prevent_destroy = true
  }
}

# Lets role/github-actions push the familytree images and record the deployed
# ones. Its other inline policies (ecr-access, ssm-agents-image) are still
# console-managed and not touched by this.
data "aws_iam_policy_document" "github_actions_familytree" {
  statement {
    sid = "PushImages"
    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:BatchGetImage",
      "ecr:CompleteLayerUpload",
      "ecr:GetDownloadUrlForLayer",
      "ecr:InitiateLayerUpload",
      "ecr:PutImage",
      "ecr:UploadLayerPart",
    ]
    resources = ["arn:aws:ecr:ca-central-1:${data.aws_caller_identity.current.account_id}:repository/familytree"]
  }

  statement {
    sid     = "RecordImageTags"
    actions = ["ssm:PutParameter"]
    resources = [
      "arn:aws:ssm:ca-central-1:${data.aws_caller_identity.current.account_id}:parameter/familytree/backend_image",
      "arn:aws:ssm:ca-central-1:${data.aws_caller_identity.current.account_id}:parameter/familytree/frontend_image",
    ]
  }
}

resource "aws_iam_role_policy" "github_actions_familytree" {
  name   = "familytree"
  role   = aws_iam_role.github_actions["github-actions"].name
  policy = data.aws_iam_policy_document.github_actions_familytree.json
}
