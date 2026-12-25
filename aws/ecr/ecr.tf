locals {
  registries = [
    "byparr-proxy",
    "discordbots",
    "diplomacy",
    "renovate",
    "external-ip",
    "familytree",
    "stable-diffusion",
    "pennymoon",
    "factorio-archipelago",
    # ollama/ollama + mesa-vulkan-drivers; the official image ships the Vulkan
    # loader but no ICD, so it cannot see an Intel GPU.
    "ollama-intel"
  ]
}

resource "aws_ecr_repository" "registries" {
  for_each = toset(local.registries)
  name     = each.key

  image_scanning_configuration {
    scan_on_push = true
  }
}

resource "aws_ecr_lifecycle_policy" "remove_untagged" {
  for_each   = aws_ecr_repository.registries
  repository = each.key
  policy     = data.aws_ecr_lifecycle_policy_document.remove_untagged.json
}

data "aws_ecr_lifecycle_policy_document" "remove_untagged" {
  rule {
    priority    = 1
    description = "Remove Untagged images"

    selection {
      tag_status   = "untagged"
      count_type   = "sinceImagePushed"
      count_number = 1
      count_unit   = "days"
    }
    action {
      type = "expire"
    }
  }
}
