variable "name" {
  description = "The bucket name."
  type        = string
}

variable "tags" {
  description = "Tags on the bucket."
  type        = map(string)
}

variable "versioning" {
  description = "Keep earlier versions of overwritten and deleted objects."
  type        = bool
  default     = true
}

variable "lifecycle_rule" {
  description = <<-EOT
    The bucket's one lifecycle rule. expiration_days expires current objects,
    expire_delete_markers removes delete markers that have no versions left, noncurrent_days
    and newer_noncurrent_versions expire earlier versions. Leave a field unset to omit it.
  EOT
  type = object({
    id                        = string
    expiration_days           = optional(number)
    expire_delete_markers     = optional(bool, false)
    noncurrent_days           = optional(number)
    newer_noncurrent_versions = optional(number)
  })
}

variable "policy_statements" {
  description = "Extra bucket policy statements, placed before the HTTPS-only deny."
  # Statements differ in shape (Principal, Condition), so a list type would not unify them.
  type    = any
  default = []
}

variable "object_lock_days" {
  description = "Object lock: every new object version is kept for this many days and cannot be deleted or overwritten before (mode: object_lock_mode). Needs versioning. Unset: no lock."
  type        = number
  default     = null
  validation {
    condition     = var.object_lock_days == null || var.versioning
    error_message = "object_lock_days needs versioning = true."
  }
}

variable "object_lock_mode" {
  description = "GOVERNANCE: an identity with s3:BypassGovernanceRetention can still delete early. COMPLIANCE: nobody can, not even the root user, until the retention ends, and the mode and days of a locked version cannot be shortened."
  type        = string
  default     = "GOVERNANCE"
  validation {
    condition     = contains(["GOVERNANCE", "COMPLIANCE"], var.object_lock_mode)
    error_message = "object_lock_mode is GOVERNANCE or COMPLIANCE."
  }
}

variable "object_lock_on_existing" {
  description = "true when the bucket already exists without a lock. The lock is then switched on through the configuration alone: the bucket's own object_lock_enabled is ForceNew, so setting it would replace the bucket and its backups."
  type        = bool
  default     = false
}
