# cert-manager course certificate files (#136, sirloinbh/cert-manager#238).
#
# A course certificate can carry one PNG, JPEG or PDF. The app stores each file under a key it
# chooses and reads and deletes it by key, like the study-log files (files.tf) and the money-ledger
# photos (money-ledger.tf). Versioning keeps a deleted or overwritten file for
# var.app_file_recovery_days, so a delete in the app can be undone by hand. The DB backup does not
# copy the files; versioning is their only recovery, as for the other two buckets.
module "cert_manager_files" {
  source = "./modules/private_bucket"
  name   = "sirloinbh-cert-manager-files-${data.aws_caller_identity.current.account_id}"
  tags   = local.tags
  # The Terraform user may only manage this bucket once terraform-state lists it (iam-policies/terraform-state.json).
  depends_on = [terraform_data.account_guard, aws_iam_policy.terraform]
  lifecycle_rule = {
    id                    = "expire-deleted-files"
    noncurrent_days       = var.app_file_recovery_days
    expire_delete_markers = true
  }
}

# Get, put and delete files, and list keys so a missing file reads as NoSuchKey (the app's "not
# found", cert-manager backend/src/storage-s3.ts) instead of AccessDenied. No bucket settings, so a
# leaked key cannot turn off versioning or delete earlier versions. Its access key is made in the
# console (docs/operations.md section 10).
resource "aws_iam_user" "cert_manager_files" {
  name                 = "${local.shared_prefix}-cert-manager-files"
  permissions_boundary = local.terraform_server_user_boundary
  tags                 = local.tags
  depends_on           = [terraform_data.account_guard]
}

resource "aws_iam_user_policy" "cert_manager_files" {
  name = "cert-manager-files"
  user = aws_iam_user.cert_manager_files.name
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "Objects"
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
        Resource = "${module.cert_manager_files.arn}/*"
      },
      {
        Sid      = "MissingIsNotFound"
        Effect   = "Allow"
        Action   = "s3:ListBucket"
        Resource = module.cert_manager_files.arn
      },
    ]
  })
}
