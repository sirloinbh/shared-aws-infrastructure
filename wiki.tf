# The study notes wiki of sirloinbh/develop-skill runs on the app server behind the shared sign-in
# (sirloinbh/develop-skill#103, its docs/wiki-site.md). Only its DNS record is here. The CloudFront site
# with a password that used to serve it was removed in #184.
# The name is not in apps.json, because the wiki is not an app. No AAAA record: the server has only an
# IPv4 address. for_each keeps the address the record has had in the state since #30.
resource "aws_route53_record" "wiki" {
  for_each   = toset(["A"])
  zone_id    = data.aws_route53_zone.root.zone_id
  name       = "wiki.${var.root_domain}"
  type       = each.key
  ttl        = 300
  records    = [aws_lightsail_static_ip.app.ip_address]
  depends_on = [terraform_data.account_guard]
}
