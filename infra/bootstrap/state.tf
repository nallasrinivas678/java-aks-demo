# ---------------------------------------------------------------------------
# Terraform state bucket (primary region) + a replica in the secondary region.
#
# Why a replica? Every stack's state lives here. If the primary region is down
# you still need to run `terraform apply` for the secondary region, so a copy of
# the state must exist outside the primary region. In a DR event you re-run
# `terraform init -reconfigure -backend-config=...` pointing at the replica.
# ---------------------------------------------------------------------------

resource "aws_s3_bucket" "state" {
  bucket = "${var.project}-tfstate-${local.account_id}"
}

resource "aws_s3_bucket" "state_replica" {
  provider = aws.secondary
  bucket   = "${var.project}-tfstate-${local.account_id}-replica"
}

# Versioning: every state write is kept, so a corrupted/deleted state can be
# recovered. It is also required for replication and for S3 native locking.
resource "aws_s3_bucket_versioning" "state" {
  bucket = aws_s3_bucket.state.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_versioning" "state_replica" {
  provider = aws.secondary
  bucket   = aws_s3_bucket.state_replica.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "state" {
  bucket = aws_s3_bucket.state.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "state_replica" {
  provider = aws.secondary
  bucket   = aws_s3_bucket.state_replica.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_public_access_block" "state" {
  bucket                  = aws_s3_bucket.state.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_public_access_block" "state_replica" {
  provider                = aws.secondary
  bucket                  = aws_s3_bucket.state_replica.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# Deny any non-TLS access to the state (it can contain sensitive values).
data "aws_iam_policy_document" "state_tls_only" {
  for_each = {
    primary = aws_s3_bucket.state.arn
    replica = aws_s3_bucket.state_replica.arn
  }

  statement {
    sid       = "DenyInsecureTransport"
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = [each.value, "${each.value}/*"]
    principals {
      type        = "*"
      identifiers = ["*"]
    }
    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_s3_bucket_policy" "state" {
  bucket = aws_s3_bucket.state.id
  policy = data.aws_iam_policy_document.state_tls_only["primary"].json
}

resource "aws_s3_bucket_policy" "state_replica" {
  provider = aws.secondary
  bucket   = aws_s3_bucket.state_replica.id
  policy   = data.aws_iam_policy_document.state_tls_only["replica"].json
}

# --- Cross-region replication ------------------------------------------------

data "aws_iam_policy_document" "replication_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["s3.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "state_replication" {
  name               = "${var.project}-tfstate-replication"
  assume_role_policy = data.aws_iam_policy_document.replication_assume.json
}

data "aws_iam_policy_document" "replication" {
  statement {
    actions   = ["s3:GetReplicationConfiguration", "s3:ListBucket"]
    resources = [aws_s3_bucket.state.arn]
  }
  statement {
    actions = [
      "s3:GetObjectVersionForReplication",
      "s3:GetObjectVersionAcl",
      "s3:GetObjectVersionTagging",
    ]
    resources = ["${aws_s3_bucket.state.arn}/*"]
  }
  statement {
    actions   = ["s3:ReplicateObject", "s3:ReplicateDelete", "s3:ReplicateTags"]
    resources = ["${aws_s3_bucket.state_replica.arn}/*"]
  }
}

resource "aws_iam_role_policy" "state_replication" {
  role   = aws_iam_role.state_replication.id
  policy = data.aws_iam_policy_document.replication.json
}

resource "aws_s3_bucket_replication_configuration" "state" {
  # Replication can only be configured once versioning is on for both buckets.
  depends_on = [aws_s3_bucket_versioning.state, aws_s3_bucket_versioning.state_replica]

  bucket = aws_s3_bucket.state.id
  role   = aws_iam_role.state_replication.arn

  rule {
    id     = "replicate-state"
    status = "Enabled"

    filter {}

    delete_marker_replication {
      status = "Enabled"
    }

    destination {
      bucket        = aws_s3_bucket.state_replica.arn
      storage_class = "STANDARD"
    }
  }
}
