# GuardDuty (#27, sirloinbh/shared-security#27). It reads CloudTrail management events, DNS logs and VPC flow
# logs that AWS collects itself, and flags a key used from an unusual place, unusual API calls and known bad
# addresses. Findings of severity 4 or more reach the owner through security-alerts.tf (rule `guardduty-finding`).
# Free for 30 days, then about a few USD a month for this account (docs/operations.md section 23).
resource "aws_guardduty_detector" "this" {
  enable = true
  # The default is the fastest delivery that is not billed per event: every 15 minutes is the update of findings.
  finding_publishing_frequency = "FIFTEEN_MINUTES"
  tags                         = local.tags
  depends_on = [
    terraform_data.account_guard,
    aws_iam_user_policy_attachment.terraform["terraform-guardrails"],
  ]
}

# The paid add-ons stay off until the trial shows a need. A detector made through the API can have some of
# them on by default, so each one is written down as DISABLED.
resource "aws_guardduty_detector_feature" "off" {
  for_each    = toset(["S3_DATA_EVENTS", "EKS_AUDIT_LOGS", "EBS_MALWARE_PROTECTION", "RDS_LOGIN_EVENTS", "LAMBDA_NETWORK_LOGS", "RUNTIME_MONITORING"])
  detector_id = aws_guardduty_detector.this.id
  name        = each.key
  status      = "DISABLED"
}
