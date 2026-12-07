# life-journal item photos (#145, sirloinbh/life-journal#29).
#
# An item can carry photos. The app stores each one under photos/<key> and reads and deletes it by
# key, like the cert-manager files (cert-manager.tf), the study-log files (files.tf) and the
# money-ledger photos (money-ledger.tf). Versioning keeps a deleted or overwritten photo for
# var.app_file_recovery_days, so a delete in the app can be undone by hand. The DB backup does not
# copy the photos; versioning is their only recovery, as for the other file buckets.
module "life_journal_photos" {
  source = "./modules/private_bucket"
  name   = "sirloinbh-life-journal-photos-${data.aws_caller_identity.current.account_id}"
  tags   = local.tags
  # The Terraform user may only manage this bucket once terraform-state lists it (iam-policies/terraform-state.json).
  depends_on = [terraform_data.account_guard, aws_iam_policy.terraform]
  lifecycle_rule = {
    id                    = "expire-deleted-files"
    noncurrent_days       = var.app_file_recovery_days
    expire_delete_markers = true
  }
}

# Get, put and delete objects under photos/ only, and list the bucket so a missing photo reads as
# NoSuchKey (the app's "not found") instead of AccessDenied. The list has no prefix condition,
# because S3 checks the condition against the request's prefix and a plain HEAD or GET miss has
# none. No bucket settings, so a leaked key cannot turn off versioning or delete earlier versions.
# Its access key is made in the console (docs/operations.md section 10).
resource "aws_iam_user" "life_journal_photos" {
  name                 = "${local.shared_prefix}-life-journal-photos"
  permissions_boundary = local.terraform_server_user_boundary
  tags                 = local.tags
  depends_on           = [terraform_data.account_guard]
}

resource "aws_iam_user_policy" "life_journal_photos" {
  name = "life-journal-photos"
  user = aws_iam_user.life_journal_photos.name
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "Objects"
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
        Resource = "${module.life_journal_photos.arn}/photos/*"
      },
      {
        Sid      = "MissingIsNotFound"
        Effect   = "Allow"
        Action   = "s3:ListBucket"
        Resource = module.life_journal_photos.arn
      },
    ]
  })
}
