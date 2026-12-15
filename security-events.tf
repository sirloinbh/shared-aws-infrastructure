# Security events that survive a server compromise (#159, sirloinbh/project-standards#1608, ADR-0033 section 3).
#
# shared-security exports its event log here once a day (shared-security docs/events-export.md). The
# bucket has an object lock, so a version cannot be deleted or overwritten for var.security_events_lock_days
# even by someone who holds the server's key. The server's key can only add objects under events/;
# a second user can read them, and its key stays on the owner's PC (for the restore test), never on the server.
# Both access keys are made in the console (docs/operations.md section 19), so no secret enters the Terraform state.
module "security_events" {
  source = "./modules/private_bucket"
  name   = "sirloinbh-security-events-${data.aws_caller_identity.current.account_id}"
  tags   = local.tags
  # The Terraform user may only manage this bucket once terraform-state lists it (iam-policies/terraform-state.json).
  depends_on       = [terraform_data.account_guard, aws_iam_policy.terraform]
  object_lock_days = var.security_events_lock_days
  lifecycle_rule = {
    id              = "expire-old-events"
    expiration_days = var.security_events_keep_days
    noncurrent_days = var.security_events_keep_days
  }
}

# Put only, and only under events/: no get, list, delete, retention or bypass action.
resource "aws_iam_user" "security_events_uploader" {
  name                 = "${local.shared_prefix}-security-events-uploader"
  permissions_boundary = local.terraform_server_user_boundary
  tags                 = local.tags
  depends_on           = [terraform_data.account_guard]
}

resource "aws_iam_user_policy" "security_events_uploader" {
  name = "put-security-events"
  user = aws_iam_user.security_events_uploader.name
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid      = "PutOnly"
      Effect   = "Allow"
      Action   = "s3:PutObject"
      Resource = "${module.security_events.arn}/events/*"
    }]
  })
}

# Read only. Its key is for the owner's PC (restore test, breach review) and must never be put on the server.
resource "aws_iam_user" "security_events_reader" {
  name                 = "${local.shared_prefix}-security-events-reader"
  permissions_boundary = local.terraform_server_user_boundary
  tags                 = local.tags
  depends_on           = [terraform_data.account_guard]
}

resource "aws_iam_user_policy" "security_events_reader" {
  name = "read-security-events"
  user = aws_iam_user.security_events_reader.name
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "ReadEvents"
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:GetObjectVersion"]
        Resource = "${module.security_events.arn}/events/*"
      },
      {
        Sid      = "ListEvents"
        Effect   = "Allow"
        Action   = ["s3:ListBucket", "s3:ListBucketVersions"]
        Resource = module.security_events.arn
      },
    ]
  })
}
