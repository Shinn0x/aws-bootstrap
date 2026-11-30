# Terraform state bucket for one environment. Its own state is in it too, under bootstrap/state-bucket/.
resource "aws_s3_bucket" "state" {
  bucket = var.state_bucket_name

  # Holds the environment's state, so never delete it
  lifecycle {
    prevent_destroy = true
  }
}

# Keep old versions of state files
resource "aws_s3_bucket_versioning" "state" {
  bucket = aws_s3_bucket.state.id

  versioning_configuration {
    status = "Enabled"
  }
}

# S3-managed encryption by default
resource "aws_s3_bucket_server_side_encryption_configuration" "state" {
  bucket = aws_s3_bucket.state.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

# No public access
resource "aws_s3_bucket_public_access_block" "state" {
  bucket = aws_s3_bucket.state.id

  block_public_acls       = true
  ignore_public_acls      = true
  block_public_policy     = true
  restrict_public_buckets = true
}

# Bucket owner owns all objects. ACLs off.
resource "aws_s3_bucket_ownership_controls" "state" {
  bucket = aws_s3_bucket.state.id

  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

# Delete old versions after 90 days, but keep the newest 5
resource "aws_s3_bucket_lifecycle_configuration" "state" {
  bucket = aws_s3_bucket.state.id

  # Needs versioning on first
  depends_on = [aws_s3_bucket_versioning.state]

  rule {
    id     = "terraform-state-cleanup"
    status = "Enabled"

    # All objects
    filter {}

    noncurrent_version_expiration {
      noncurrent_days           = 90
      newer_noncurrent_versions = 5
    }

    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }

    expiration {
      expired_object_delete_marker = true
    }
  }
}
