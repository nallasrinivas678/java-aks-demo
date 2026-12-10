# ---------------------------------------------------------------------------
# GitHub Actions -> AWS without stored keys (OIDC federation).
#
# How it works: each workflow run asks GitHub for a short-lived signed JWT.
# The `sub` claim says exactly who is asking, e.g.
#   repo:OWNER/REPO:pull_request
#   repo:OWNER/REPO:ref:refs/heads/main
#   repo:OWNER/REPO:environment:production
# AWS STS verifies the signature against this OIDC provider, and each role's
# trust policy only accepts the `sub` values listed below. The result is
# temporary credentials (about 1h), so there is nothing long-lived to leak.
# ---------------------------------------------------------------------------

resource "aws_iam_openid_connect_provider" "github" {
  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
}

locals {
  repo = "repo:${var.github_repository}"

  # role name => list of OIDC subjects allowed to assume it
  ci_roles = {
    # Read-only: `terraform plan` on PRs and the nightly drift check on main.
    "gh-terraform-plan" = ["${local.repo}:pull_request", "${local.repo}:ref:refs/heads/main"]
    # Admin: `terraform apply`, only from jobs in the `production-infra`
    # GitHub Environment (which requires a human approval).
    "gh-terraform-apply" = ["${local.repo}:environment:production-infra"]
    # Build/push images from main, deploy from the `production` Environment.
    "gh-deploy" = ["${local.repo}:ref:refs/heads/main", "${local.repo}:environment:production"]
    # DR drills (switchover/failover), only from the `dr-drill` Environment.
    "gh-dr" = ["${local.repo}:environment:dr-drill"]
  }
}

data "aws_iam_policy_document" "github_trust" {
  for_each = local.ci_roles

  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = each.value
    }
  }
}

resource "aws_iam_role" "ci" {
  for_each = local.ci_roles

  name                 = "${var.project}-${each.key}"
  assume_role_policy   = data.aws_iam_policy_document.github_trust[each.key].json
  max_session_duration = 3600
}

# --- terraform plan: read everything, write only the state lock files --------

resource "aws_iam_role_policy_attachment" "plan_readonly" {
  role       = aws_iam_role.ci["gh-terraform-plan"].name
  policy_arn = "arn:aws:iam::aws:policy/ReadOnlyAccess"
}

data "aws_iam_policy_document" "plan_extra" {
  statement {
    sid       = "StateLockFiles"
    actions   = ["s3:PutObject", "s3:DeleteObject"]
    resources = ["${aws_s3_bucket.state.arn}/*.tflock"]
  }
  # The primary-region stack reads the DB password through an *ephemeral*
  # resource (never stored in state), which runs during plan as well.
  statement {
    sid       = "ReadDbSecret"
    actions   = ["secretsmanager:GetSecretValue"]
    resources = ["arn:aws:secretsmanager:*:${local.account_id}:secret:${var.project}/*"]
  }
}

resource "aws_iam_role_policy" "plan_extra" {
  role   = aws_iam_role.ci["gh-terraform-plan"].id
  policy = data.aws_iam_policy_document.plan_extra.json
}

# --- terraform apply ----------------------------------------------------------
# AdministratorAccess keeps the POC simple. In production you would scope this
# down (or use permission boundaries) and say so in the interview.
resource "aws_iam_role_policy_attachment" "apply_admin" {
  role       = aws_iam_role.ci["gh-terraform-apply"].name
  policy_arn = "arn:aws:iam::aws:policy/AdministratorAccess"
}

# --- deploy: push images, find clusters, read the infra->app contract --------

data "aws_iam_policy_document" "deploy" {
  statement {
    sid       = "EcrLogin"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }
  statement {
    sid = "EcrPush"
    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:BatchGetImage",
      "ecr:CompleteLayerUpload",
      "ecr:DescribeImages",
      "ecr:DescribeRepositories",
      "ecr:InitiateLayerUpload",
      "ecr:PutImage",
      "ecr:UploadLayerPart",
    ]
    resources = ["arn:aws:ecr:${var.primary_region}:${local.account_id}:repository/${var.project}"]
  }
  statement {
    sid       = "FindClusters"
    actions   = ["eks:DescribeCluster"]
    resources = ["arn:aws:eks:*:${local.account_id}:cluster/${var.project}-*"]
  }
  statement {
    sid       = "ReadInfraOutputs"
    actions   = ["ssm:GetParameter", "ssm:GetParameters", "ssm:GetParametersByPath"]
    resources = ["arn:aws:ssm:*:${local.account_id}:parameter/${var.project}/*"]
  }
  statement {
    sid       = "FindDbWriterEndpoint"
    actions   = ["rds:DescribeGlobalClusters"]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "deploy" {
  role   = aws_iam_role.ci["gh-deploy"].id
  policy = data.aws_iam_policy_document.deploy.json
}

# --- DR drill: move the Aurora writer, scale the app, read health checks -----

data "aws_iam_policy_document" "dr" {
  statement {
    sid = "AuroraGlobal"
    actions = [
      "rds:DescribeGlobalClusters",
      "rds:DescribeDBClusters",
      "rds:SwitchoverGlobalCluster",
      "rds:FailoverGlobalCluster",
    ]
    resources = ["*"]
  }
  statement {
    sid       = "FindClusters"
    actions   = ["eks:DescribeCluster"]
    resources = ["arn:aws:eks:*:${local.account_id}:cluster/${var.project}-*"]
  }
  statement {
    sid       = "HealthChecks"
    actions   = ["route53:GetHealthCheckStatus", "route53:ListHealthChecks"]
    resources = ["*"]
  }
  statement {
    sid       = "ReadInfraOutputs"
    actions   = ["ssm:GetParameter", "ssm:GetParametersByPath"]
    resources = ["arn:aws:ssm:*:${local.account_id}:parameter/${var.project}/*"]
  }
}

resource "aws_iam_role_policy" "dr" {
  role   = aws_iam_role.ci["gh-dr"].id
  policy = data.aws_iam_policy_document.dr.json
}
