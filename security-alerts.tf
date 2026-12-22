# Email alerts for the account events that matter most when a key leaks (#26, sirloinbh/shared-security#26).
# CloudTrail (cloudtrail.tf) records the events; EventBridge rules match them and an SNS topic emails the owner.
# EventBridge reaches an SNS topic only in the same region, so there are two copies of the topic and rules:
#   us-east-1: where AWS delivers global events (console sign-in, IAM) and where an attacker can also call CloudTrail.
#   var.region: where the trail, its bucket and the server live. CloudTrail changes are matched in both regions.
# Runbook, test and what each alert means: docs/operations.md section 20.
locals {
  security_alert_emails = length(var.security_alert_emails) > 0 ? var.security_alert_emails : local.uptime_emails

  # CloudTrail calls that blind or weaken the audit trail. In every region, because a multi-region trail can be
  # stopped from any region.
  trail_tamper_rules = {
    "trail-tamper" = {
      description = "The audit trail was stopped, deleted or changed (StopLogging, DeleteTrail, UpdateTrail, PutEventSelectors)."
      pattern = jsonencode({
        source        = ["aws.cloudtrail"]
        "detail-type" = ["AWS API Call via CloudTrail"]
        detail = {
          eventSource = ["cloudtrail.amazonaws.com"]
          eventName   = ["StopLogging", "DeleteTrail", "UpdateTrail", "PutEventSelectors"]
        }
      })
    }
  }

  # IAM and sign-in events come from the global endpoint and arrive in us-east-1 only.
  security_alert_rules_global = merge(local.trail_tamper_rules, {
    "root-signin" = {
      description = "The root user signed in to the console."
      pattern = jsonencode({
        "detail-type" = ["AWS Console Sign In via CloudTrail"]
        detail = {
          eventName    = ["ConsoleLogin"]
          userIdentity = { type = ["Root"] }
        }
      })
    }
    "signin-without-mfa" = {
      description = "Someone signed in to the console without MFA."
      pattern = jsonencode({
        "detail-type" = ["AWS Console Sign In via CloudTrail"]
        detail = {
          eventName           = ["ConsoleLogin"]
          additionalEventData = { MFAUsed = ["No"] }
          responseElements    = { ConsoleLogin = ["Success"] }
        }
      })
    }
    "access-key-or-user" = {
      description = "An access key or an IAM user was created."
      pattern = jsonencode({
        source        = ["aws.iam"]
        "detail-type" = ["AWS API Call via CloudTrail"]
        detail = {
          eventSource = ["iam.amazonaws.com"]
          eventName   = ["CreateAccessKey", "CreateUser", "CreateLoginProfile", "UpdateLoginProfile"]
        }
      })
    }
    "iam-policy-change" = {
      description = "An IAM policy was attached, written, created or changed, or a permissions boundary was removed."
      pattern = jsonencode({
        source        = ["aws.iam"]
        "detail-type" = ["AWS API Call via CloudTrail"]
        detail = {
          eventSource = ["iam.amazonaws.com"]
          eventName = [
            "AttachUserPolicy", "AttachRolePolicy", "AttachGroupPolicy",
            "PutUserPolicy", "PutRolePolicy", "PutGroupPolicy",
            "CreatePolicy", "CreatePolicyVersion", "SetDefaultPolicyVersion",
            "DeleteUserPermissionsBoundary", "DeleteRolePermissionsBoundary",
            "UpdateAssumeRolePolicy",
          ]
        }
      })
    }
  })

  # The trail bucket lives in var.region, so changes to its policy and lifecycle are matched there.
  security_alert_rules_regional = merge(local.trail_tamper_rules, {
    # GuardDuty (guardduty.tf) and Access Analyzer (access-analyzer.tf) findings, in var.region (#27).
    "guardduty-finding" = {
      description = "GuardDuty found something of severity 4 (medium) or higher."
      pattern = jsonencode({
        source        = ["aws.guardduty"]
        "detail-type" = ["GuardDuty Finding"]
        detail        = { severity = [{ numeric = [">=", 4] }] }
      })
      input_paths = {
        title    = "$.detail.title"
        type     = "$.detail.type"
        severity = "$.detail.severity"
        time     = "$.time"
        region   = "$.region"
        id       = "$.detail.id"
      }
      message = "<title> (<type>, severity <severity>) at <time> in <region>. Finding ID <id>."
    }
    "access-analyzer-finding" = {
      description = "A resource became reachable from outside the account, or an access finding changed."
      pattern = jsonencode({
        source        = ["aws.access-analyzer"]
        "detail-type" = ["Access Analyzer Finding"]
        detail        = { status = ["ACTIVE"] }
      })
      input_paths = {
        resource = "$.detail.resource"
        rtype    = "$.detail.resourceType"
        public   = "$.detail.isPublic"
        who      = "$.detail.principal"
        time     = "$.time"
        id       = "$.detail.id"
      }
      message = "<rtype> <resource> is reachable from outside the account (public: <public>, principal: <who>) at <time>. Finding ID <id>."
    }
    "trail-bucket-change" = {
      description = "The policy or lifecycle of the audit trail bucket was changed or deleted."
      pattern = jsonencode({
        source        = ["aws.s3"]
        "detail-type" = ["AWS API Call via CloudTrail"]
        detail = {
          eventSource       = ["s3.amazonaws.com"]
          eventName         = ["PutBucketPolicy", "DeleteBucketPolicy", "PutBucketLifecycle", "DeleteBucketLifecycle", "DeleteBucket"]
          requestParameters = { bucketName = [local.cloudtrail_log_bucket] }
        }
      })
    }
  })
}

# The Terraform user may manage these only after terraform-guardrails (events, SNS in every region) is applied.
module "security_alerts_global" {
  source    = "./modules/event_alerts"
  providers = { aws = aws.us_east_1 }
  name      = "sirloinbh-security"
  emails    = local.security_alert_emails
  rules     = local.security_alert_rules_global
  tags      = local.tags
  depends_on = [
    terraform_data.account_guard,
    aws_iam_user_policy_attachment.terraform["terraform-guardrails"],
  ]
}

module "security_alerts_regional" {
  source    = "./modules/event_alerts"
  providers = { aws = aws }
  name      = "sirloinbh-security"
  emails    = local.security_alert_emails
  rules     = local.security_alert_rules_regional
  tags      = local.tags
  depends_on = [
    terraform_data.account_guard,
    aws_iam_user_policy_attachment.terraform["terraform-guardrails"],
  ]
}

output "security_alert_topics" {
  description = "The SNS topics of the security alerts (us-east-1 and the main region). Each recipient confirms two subscriptions."
  value = {
    global   = module.security_alerts_global.topic_arn
    regional = module.security_alerts_regional.topic_arn
  }
}
