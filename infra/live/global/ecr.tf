# One repository in the primary region; images are replicated to the secondary
# region automatically, so the secondary EKS cluster pulls from its own region
# (it keeps working if the primary region is down).

resource "aws_ecr_repository" "app" {
  name = var.project

  # Tags are commit SHAs and can never be overwritten: what was tested is what runs.
  image_tag_mutability = "IMMUTABLE"

  image_scanning_configuration {
    scan_on_push = true
  }

  # POC: allow destroy even if images exist.
  force_delete = true
}

locals {
  ecr_lifecycle_policy = jsonencode({
    rules = [{
      rulePriority = 1
      description  = "Keep the last 30 images"
      selection = {
        tagStatus   = "any"
        countType   = "imageCountMoreThan"
        countNumber = 30
      }
      action = { type = "expire" }
    }]
  })
}

resource "aws_ecr_lifecycle_policy" "app" {
  repository = aws_ecr_repository.app.name
  policy     = local.ecr_lifecycle_policy
}

# Registry-level rule: replicate repositories starting with the project name.
resource "aws_ecr_replication_configuration" "this" {
  replication_configuration {
    rule {
      destination {
        region      = var.secondary_region
        registry_id = data.aws_caller_identity.current.account_id
      }
      repository_filter {
        filter      = var.project
        filter_type = "PREFIX_MATCH"
      }
    }
  }
}

# Replication creates the repository in the secondary region on first push.
# This template gives that replica the same settings as the source repo.
resource "aws_ecr_repository_creation_template" "replica" {
  provider = aws.secondary

  prefix               = var.project
  description          = "Settings for repositories created by cross-region replication"
  applied_for          = ["REPLICATION"]
  image_tag_mutability = "IMMUTABLE"
  lifecycle_policy     = local.ecr_lifecycle_policy
}
