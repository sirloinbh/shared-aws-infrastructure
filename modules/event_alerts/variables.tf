variable "name" {
  description = "Name of the SNS topic. The rules are named <name>-<rule key>."
  type        = string
}

variable "emails" {
  description = "Recipients. Each one confirms the subscription by the AWS email."
  type        = list(string)
}

variable "rules" {
  description = <<-EOT
    Rules by key: a description and an EventBridge event pattern (JSON string). By default the mail
    describes a CloudTrail event (event name, user, source IP). A rule for another kind of event
    gives its own input_paths (name => JSON path) and message (a sentence that uses <name> placeholders).
  EOT
  type = map(object({
    description = string
    pattern     = string
    input_paths = optional(map(string))
    message     = optional(string)
  }))
}

variable "tags" {
  description = "Tags on the topic and the rules."
  type        = map(string)
}
