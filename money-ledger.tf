# money-ledger receipt photo bucket (sirloinbh/money-ledger#300).
#
# Private, one server key, like the study-log files (files.tf). The Kakao skill door that #118 added
# here was removed and destroyed (#141): Kakao moves to mock-trading, which gets its own route later (#140).

# --- 1. Receipt photos ---------------------------------------------------------------------------
# The app stores each photo under a key it chooses and reads and deletes it by key. The backup (#298)
# reads the same files with the same key. Versioning keeps a deleted or overwritten photo for
# var.app_file_recovery_days, as for the study-log files.
module "money_ledger_photos" {
  source     = "./modules/private_bucket"
  name       = "sirloinbh-money-ledger-photos-${data.aws_caller_identity.current.account_id}"
  tags       = local.tags
  depends_on = [terraform_data.account_guard]
  lifecycle_rule = {
    id                    = "expire-deleted-photos"
    noncurrent_days       = var.app_file_recovery_days
    expire_delete_markers = true
  }
}

# Get, put and delete photos, and list keys so a missing photo reads as NoSuchKey (not found)
# instead of AccessDenied. No bucket settings, so a leaked key cannot turn off versioning or delete
# earlier versions. Its access key is made in the console (docs/operations.md section 10).
resource "aws_iam_user" "money_ledger_photos" {
  name                 = "${local.shared_prefix}-money-ledger-photos"
  permissions_boundary = local.terraform_server_user_boundary
  tags                 = local.tags
  depends_on           = [terraform_data.account_guard]
}

resource "aws_iam_user_policy" "money_ledger_photos" {
  name = "money-ledger-photos"
  user = aws_iam_user.money_ledger_photos.name
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "Objects"
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
        Resource = "${module.money_ledger_photos.arn}/*"
      },
      {
        Sid      = "MissingIsNotFound"
        Effect   = "Allow"
        Action   = "s3:ListBucket"
        Resource = module.money_ledger_photos.arn
      },
    ]
  })
}
