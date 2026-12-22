variable "name" {
  description = "Name of the SNS topic. The rules are named <name>-<rule key>."
  type        = string
}

variable "emails" {
  description = "Recipients. Each one confirms the subscription by the AWS email."
  type        = list(string)
}

variable "rules" {
  description = "Rules by key: a description and an EventBridge event pattern (JSON string)."
  type = map(object({
    description = string
    pattern     = string
  }))
}

variable "tags" {
  description = "Tags on the topic and the rules."
  type        = map(string)
}
