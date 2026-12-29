# DNSSEC signing of the root domain's zone (#30, sirloinbh/shared-security#30). Route 53 signs the answers with a
# key signing key that lives in a KMS key in us-east-1 (the only region Route 53 accepts). Signing alone is safe:
# resolvers that do not see a DS record at the registrar treat the zone as unsigned. The chain is closed only when
# the DS record is added at the registrar, which is a user step (docs/operations.md section 25). Do that
# last, and read the section's "undo" first: a wrong DS record makes the whole domain fail to resolve.
data "aws_caller_identity" "dnssec" {
  provider = aws.us_east_1
}

resource "aws_kms_key" "dnssec" {
  provider                 = aws.us_east_1
  description              = "Route 53 DNSSEC key signing key for ${var.root_domain} (#30)"
  customer_master_key_spec = "ECC_NIST_P256"
  key_usage                = "SIGN_VERIFY"
  deletion_window_in_days  = 30
  tags                     = local.tags
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        # The account keeps control of the key policy through IAM; nobody is named here.
        Sid       = "EnableAccountAdministration"
        Effect    = "Allow"
        Principal = { AWS = "arn:aws:iam::${data.aws_caller_identity.dnssec.account_id}:root" }
        Action    = "kms:*"
        Resource  = "*"
      },
      {
        Sid       = "AllowRoute53DnssecToSign"
        Effect    = "Allow"
        Principal = { Service = "dnssec-route53.amazonaws.com" }
        Action    = ["kms:DescribeKey", "kms:GetPublicKey", "kms:Sign"]
        Resource  = "*"
        Condition = {
          StringEquals = { "aws:SourceAccount" = data.aws_caller_identity.dnssec.account_id }
          ArnLike      = { "aws:SourceArn" = "arn:aws:route53:::hostedzone/*" }
        }
      },
      {
        Sid       = "AllowRoute53DnssecToCreateGrant"
        Effect    = "Allow"
        Principal = { Service = "dnssec-route53.amazonaws.com" }
        Action    = "kms:CreateGrant"
        Resource  = "*"
        Condition = {
          Bool         = { "kms:GrantIsForAWSResource" = "true" }
          StringEquals = { "aws:SourceAccount" = data.aws_caller_identity.dnssec.account_id }
        }
      },
    ]
  })
  depends_on = [terraform_data.account_guard, aws_iam_policy.terraform["terraform-route53-dns"]]
  lifecycle {
    # Deleting this key while the DS record exists makes the whole domain fail to resolve (#193, section 25).
    prevent_destroy = true
  }
}

resource "aws_route53_key_signing_key" "root" {
  hosted_zone_id             = data.aws_route53_zone.root.zone_id
  key_management_service_arn = aws_kms_key.dnssec.arn
  name                       = "sirloinbh_ksk"
  status                     = "ACTIVE"
}

resource "aws_route53_hosted_zone_dnssec" "root" {
  hosted_zone_id = aws_route53_key_signing_key.root.hosted_zone_id
  signing_status = "SIGNING"
}

# Signing problems that can stop every name under the domain from resolving once the DS record exists (#210).
# Route 53 sends both metrics to CloudWatch in us-east-1 only, one value every 4 hours, so a problem is mailed
# within hours, not minutes. The mail goes through the us-east-1 topic of the security alerts (security-alerts.tf).
# First steps: docs/operations.md section 25.
locals {
  dnssec_alarms = {
    "internal-failure" = {
      metric      = "DNSSECInternalFailure"
      description = "Route 53 reports an internal DNSSEC failure in the hosted zone."
    }
    "key-needs-action" = {
      metric      = "DNSSECKeySigningKeysNeedingAction"
      description = "A DNSSEC key signing key needs action: Route 53 cannot use its KMS key."
    }
  }
}

resource "aws_cloudwatch_metric_alarm" "dnssec" {
  for_each            = local.dnssec_alarms
  provider            = aws.us_east_1
  alarm_name          = "sirloinbh-dnssec-${each.key}"
  alarm_description   = "${each.value.description} First steps: docs/operations.md section 25."
  namespace           = "AWS/Route53"
  metric_name         = each.value.metric
  dimensions          = { HostedZoneId = data.aws_route53_zone.root.zone_id }
  statistic           = "Sum"
  period              = 14400
  evaluation_periods  = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  threshold           = 1
  # A value that comes a little late must not end the alarm, so a gap keeps the state.
  treat_missing_data = "ignore"
  alarm_actions      = [module.security_alerts_global.topic_arn]
  ok_actions         = [module.security_alerts_global.topic_arn]
  tags               = local.tags
  depends_on         = [terraform_data.account_guard, aws_iam_policy.terraform["terraform-route53-dns"]]
}

output "dnssec_ds_record" {
  description = "The DS record to add at the registrar after the zone is signed (docs/operations.md section 25). Not a secret."
  value       = aws_route53_key_signing_key.root.ds_record
}

output "dnssec_key_tag_and_algorithm" {
  description = "Key tag, algorithm (13 = ECDSAP256SHA256), digest type and digest, for the registrar's form."
  value = {
    key_tag     = aws_route53_key_signing_key.root.key_tag
    algorithm   = aws_route53_key_signing_key.root.signing_algorithm_type
    digest_type = aws_route53_key_signing_key.root.digest_algorithm_type
    digest      = aws_route53_key_signing_key.root.digest_value
    public_key  = aws_route53_key_signing_key.root.public_key
  }
}
