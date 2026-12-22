# A server key works only from the server (#24, sirloinbh/shared-security#24, threat C1).
# The server users' access keys are long-lived and sit in server files. Each user below gets a second
# inline policy that denies every call whose source address is not the server's static IP, so a leaked
# key is useless from anywhere else. An explicit Deny wins over every Allow, so no Allow elsewhere
# needs to change.
#  - Calls an AWS service makes for the key (aws:ViaAWSService), such as SSM decrypting a SecureString,
#    are not denied; their source address is the service's, not the caller's.
#  - Left out on purpose: security-events-reader, whose key lives on the owner's PC (security-events.tf),
#    and the PC's personal profile and the Terraform user, which are not server users.
#  - If the static IP changes (it is replaced only by editing main.tf), the next apply updates these
#    policies; until then the server's keys fail with AccessDenied. See docs/operations.md section 21.
locals {
  server_ip_locked_users = merge(
    # The per-app SSM readers (secrets-per-app.tf).
    { for app, user in aws_iam_user.secrets_app : "secrets_app_${app}" => user.name },
    {
      backup_uploader          = aws_iam_user.backup_uploader.name
      certbot                  = aws_iam_user.certbot.name
      cert_manager_files       = aws_iam_user.cert_manager_files.name
      life_journal_photos      = aws_iam_user.life_journal_photos.name
      money_ledger_photos      = aws_iam_user.money_ledger_photos.name
      secrets_reader           = aws_iam_user.secrets_reader.name
      security_events_uploader = aws_iam_user.security_events_uploader.name
      study_log_files          = aws_iam_user.study_log_files.name
      study_log_mail           = aws_iam_user.study_log_mail.name
      uptime_alerts            = aws_iam_user.uptime_alerts.name
    },
  )
}

resource "aws_iam_user_policy" "server_ip_only" {
  for_each = local.server_ip_locked_users
  name     = "deny-outside-server-ip"
  user     = each.value
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid      = "DenyOutsideServerIp"
      Effect   = "Deny"
      Action   = "*"
      Resource = "*"
      Condition = {
        NotIpAddress = { "aws:SourceIp" = ["${aws_lightsail_static_ip.app.ip_address}/32"] }
        # IfExists: a call with no source address (made by a service for the key) is not a call from elsewhere.
        BoolIfExists = { "aws:ViaAWSService" = "false" }
      }
    }]
  })
}
