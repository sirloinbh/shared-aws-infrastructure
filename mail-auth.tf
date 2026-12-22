# SPF and DMARC for the root domain (#30, sirloinbh/shared-security#30): nobody but the listed senders can send mail
# that claims to be from daysofme.com. No mail is sent from the domain today: study-log sends through SES
# from the one verified address study_log_mail_address (mail.tf), which must be on ANOTHER domain, because an
# address identity does not align with this domain's SPF or DKIM, so DMARC p=reject would drop its mail.
# The precondition below stops the plan if that address is on this domain. When apps start sending from the
# domain, make the domain an SES identity (DKIM) first, then relax these records: docs/operations.md section 25.
locals {
  mail_address_domain = lower(element(split("@", var.study_log_mail_address), 1))
  mail_from_this_zone = local.mail_address_domain == lower(var.root_domain) || endswith(local.mail_address_domain, ".${lower(var.root_domain)}")
}

# allow_overwrite stays false on purpose: if the zone already has a TXT record at the apex (a site verification, say),
# the apply fails instead of replacing it. Merge the values by hand then (docs/operations.md section 25).
resource "aws_route53_record" "spf" {
  zone_id         = data.aws_route53_zone.root.zone_id
  name            = var.root_domain
  type            = "TXT"
  ttl             = 300
  records         = ["v=spf1 -all"]
  allow_overwrite = false
  depends_on      = [terraform_data.account_guard]

  lifecycle {
    precondition {
      condition     = !local.mail_from_this_zone
      error_message = "study_log_mail_address is on ${var.root_domain}: SPF -all and DMARC p=reject would block its mail. Use an address on another domain, or make the domain an SES identity with DKIM first (docs/operations.md section 25)."
    }
  }
}

# p=reject: a message that fails both SPF and DKIM alignment is refused by the receiver. Strict alignment, and
# the subdomains follow the same policy. No rua report address, so no mail address is kept in the code.
resource "aws_route53_record" "dmarc" {
  zone_id         = data.aws_route53_zone.root.zone_id
  name            = "_dmarc.${var.root_domain}"
  type            = "TXT"
  ttl             = 300
  records         = ["v=DMARC1; p=reject; adkim=s; aspf=s"]
  allow_overwrite = false
  depends_on      = [terraform_data.account_guard, aws_route53_record.spf]
}
