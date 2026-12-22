# One SNS topic with email subscriptions, and EventBridge rules that publish matching events to it (#26).
# EventBridge reaches an SNS topic only in the same region, so call this module once per region
# (providers = { aws = aws.<region> }). The mail is a short sentence made by an input transformer,
# not the raw event JSON.
terraform {
  required_providers {
    aws = { source = "hashicorp/aws" }
  }
}

data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

resource "aws_sns_topic" "this" {
  name = var.name
  tags = var.tags
}

resource "aws_sns_topic_subscription" "email" {
  for_each  = toset(var.emails)
  topic_arn = aws_sns_topic.this.arn
  protocol  = "email"
  endpoint  = each.value
}

# The first statement is the default policy of a new topic (the account's own principals keep their
# rights); the second lets only this account's rules of this module publish.
resource "aws_sns_topic_policy" "this" {
  arn = aws_sns_topic.this.arn
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "AccountOwner"
        Effect    = "Allow"
        Principal = { AWS = "*" }
        Action = [
          "sns:GetTopicAttributes", "sns:SetTopicAttributes", "sns:AddPermission", "sns:RemovePermission",
          "sns:DeleteTopic", "sns:Subscribe", "sns:ListSubscriptionsByTopic", "sns:Publish",
        ]
        Resource  = aws_sns_topic.this.arn
        Condition = { StringEquals = { "AWS:SourceOwner" = data.aws_caller_identity.current.account_id } }
      },
      {
        Sid       = "EventBridgeRules"
        Effect    = "Allow"
        Principal = { Service = "events.amazonaws.com" }
        Action    = "sns:Publish"
        Resource  = aws_sns_topic.this.arn
        Condition = {
          ArnLike = { "aws:SourceArn" = "arn:aws:events:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:rule/${var.name}-*" }
        }
      },
    ]
  })
}

resource "aws_cloudwatch_event_rule" "this" {
  for_each      = var.rules
  name          = "${var.name}-${each.key}"
  description   = each.value.description
  event_pattern = each.value.pattern
  tags          = var.tags
}

resource "aws_cloudwatch_event_target" "this" {
  for_each = var.rules
  rule     = aws_cloudwatch_event_rule.this[each.key].name
  arn      = aws_sns_topic.this.arn
  input_transformer {
    input_paths = coalesce(each.value.input_paths, {
      event  = "$.detail.eventName"
      type   = "$.detail.userIdentity.type"
      who    = "$.detail.userIdentity.arn"
      ip     = "$.detail.sourceIPAddress"
      time   = "$.time"
      region = "$.region"
      id     = "$.detail.eventID"
    })
    # The text is the whole mail body. Fields the event lacks come out empty.
    input_template = "\"${each.key}: ${coalesce(each.value.message, "<event> by <who> (<type>) from <ip> at <time> in <region>. Event ID <id>.")} ${each.value.description} First steps: docs/operations.md section 20.\""
  }
  depends_on = [aws_sns_topic_policy.this]
}

output "topic_arn" {
  description = "The SNS topic that receives the alerts."
  value       = aws_sns_topic.this.arn
}
