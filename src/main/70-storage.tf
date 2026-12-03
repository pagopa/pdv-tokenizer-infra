locals {
  openapidocs_bucket_name = format("%s%sapis", var.app_name, var.env_short)
}


# S3 bucket for website.
resource "aws_s3_bucket" "openapidocs" {
  bucket        = local.openapidocs_bucket_name
  force_destroy = true
}

resource "aws_s3_bucket_ownership_controls" "openapidocs" {
  bucket = aws_s3_bucket.openapidocs.id
  rule {
    object_ownership = "BucketOwnerPreferred"
  }
}

resource "aws_s3_bucket_acl" "openapidocs" {
  depends_on = [aws_s3_bucket_ownership_controls.openapidocs]
  bucket     = aws_s3_bucket.openapidocs.id
  acl        = "private"
}

resource "aws_s3_bucket_policy" "openapidocs" {
  bucket = aws_s3_bucket.openapidocs.id
  policy = templatefile("./templates/s3_policy.tpl.json", {
    bucket_name = local.openapidocs_bucket_name
    account_id  = data.aws_caller_identity.current.id
  })
}

resource "aws_s3_bucket" "backup_test" {
  count = var.backup_test_bucket == null ? 0 : 1

  bucket_prefix = var.backup_test_bucket.name_prefix
  force_destroy = var.backup_test_bucket.force_destroy

  tags = merge(
    { Name = "${local.project}-backup-test" },
    local.token_backup_protected_tags,
    local.token_backup_continuous_tags,
  )
}

resource "aws_s3_bucket_public_access_block" "backup_test" {
  count = var.backup_test_bucket == null ? 0 : 1

  bucket                  = aws_s3_bucket.backup_test[0].id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "backup_test" {
  count = var.backup_test_bucket == null ? 0 : 1

  bucket = aws_s3_bucket.backup_test[0].id

  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_versioning" "backup_test" {
  count = var.backup_test_bucket == null ? 0 : 1

  bucket = aws_s3_bucket.backup_test[0].id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "backup_test" {
  count = var.backup_test_bucket == null ? 0 : 1

  bucket = aws_s3_bucket.backup_test[0].id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_notification" "backup_test" {
  count = var.backup_test_bucket == null ? 0 : 1

  bucket      = aws_s3_bucket.backup_test[0].id
  eventbridge = true
}

resource "aws_s3_bucket_policy" "backup_test" {
  count = var.backup_test_bucket == null ? 0 : 1

  bucket = aws_s3_bucket.backup_test[0].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "DenyInsecureTransport"
      Effect    = "Deny"
      Principal = "*"
      Action    = "s3:*"
      Resource = [
        aws_s3_bucket.backup_test[0].arn,
        "${aws_s3_bucket.backup_test[0].arn}/*",
      ]
      Condition = {
        Bool = {
          "aws:SecureTransport" = "false"
        }
      }
    }]
  })
}

resource "aws_s3_object" "backup_test_probe" {
  count = var.backup_test_bucket == null ? 0 : 1

  bucket       = aws_s3_bucket.backup_test[0].id
  key          = var.backup_test_bucket.probe_key
  content      = var.backup_test_bucket.probe_content
  content_type = "text/plain"

  depends_on = [
    aws_s3_bucket_public_access_block.backup_test,
    aws_s3_bucket_ownership_controls.backup_test,
    aws_s3_bucket_versioning.backup_test,
    aws_s3_bucket_server_side_encryption_configuration.backup_test,
    aws_s3_bucket_policy.backup_test,
  ]
}