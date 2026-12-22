# IAM Access Analyzer, external access (#27, sirloinbh/shared-security#27): flags a bucket, role, key or
# other resource that becomes reachable from outside the account. Free. Findings reach the owner through
# security-alerts.tf (rule `access-analyzer-finding`). Findings are per region: this one watches var.region,
# where the buckets are; IAM roles are reported in every region.
resource "aws_accessanalyzer_analyzer" "account" {
  analyzer_name = "sirloinbh-account"
  type          = "ACCOUNT"
  tags          = local.tags
  depends_on = [
    terraform_data.account_guard,
    aws_iam_user_policy_attachment.terraform["terraform-guardrails"],
  ]
}
