# One SSM reader key per app and shared service (#25, sirloinbh/shared-security#25, threat C1,
# project-standards ADR-0014). The shared reader in secrets.tf can read every app's keys, so one leaked
# key exposed them all. Each user here can read only /sirloinbh/<app>/* and the shared parameters
# its app needs, so a leaked key exposes one app.
#
# Design choice: one IAM user per app (not one user split later). The users are free, the server user
# boundary already allows ssm:GetParameter on /sirloinbh/*, and the key script creates and rotates them one
# at a time. The shared reader stays until every app's deploy uses its own key (docs/operations.md section 22);
# then a small PR deletes secrets.tf.
#
# The shared parameters an app needs (/sirloinbh/shared/<name>) are not known here. Until each app's list
# is filled in `app_secret_shared_names`, every user may read /sirloinbh/shared/*, which is the part of
# the exposure that remains.
locals {
  secret_app_users = toset(local.registry.secretApps)
}

resource "aws_iam_user" "secrets_app" {
  for_each             = local.secret_app_users
  name                 = "${local.shared_prefix}-secrets-${each.key}"
  permissions_boundary = local.terraform_server_user_boundary
  tags                 = merge(local.tags, { App = each.key })
  depends_on           = [terraform_data.account_guard]
}

resource "aws_iam_user_policy" "secrets_app" {
  for_each = local.secret_app_users
  name     = "read-own-app-keys"
  user     = aws_iam_user.secrets_app[each.key].name
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid    = "ReadOwnAppKeys"
      Effect = "Allow"
      Action = "ssm:GetParameter"
      Resource = concat(
        ["${local.parameter_arn_prefix}/${each.key}/*"],
        # An empty list for an app means "all shared parameters" until its names are known.
        length(lookup(var.app_secret_shared_names, each.key, [])) == 0
        ? ["${local.parameter_arn_prefix}/shared/*"]
        : [for n in var.app_secret_shared_names[each.key] : "${local.parameter_arn_prefix}/shared/${n}"],
      )
    }]
  })
}
