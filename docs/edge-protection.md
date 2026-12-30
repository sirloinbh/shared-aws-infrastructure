# Edge protection: CloudFront and WAF in front of the server (research, #31)

Decision record for sirloinbh/shared-security#31 (epic #20). Written 2026-12-22. Prices come from the AWS pages linked at the end and change; check them again before acting.

## Question

Port 443 of the Lightsail server is open to everyone (#132), and the only edge protection is the nginx reverse proxy with rate limits on a 2 GB host. Should a CDN with a web application firewall (WAF) go in front, and when?

## Decision

**Stay on nginx only for now. Revisit at the first trigger below. When it fires, put a CloudFront distribution on the CloudFront flat-rate Pro plan in front of 443, and lock the origin to it.**

Reasons: the apps have one owner and no public sign-up yet; every app already checks the shared sign-in before its `/api` routes (section 18 of `operations.md`, sign-in is `shared-auth`); a flood that reaches a 2 GB host costs availability, not data; and the options below add a second TLS and header path that has to be kept right before there is anything to protect.

## Triggers to revisit

Do it when **any** of these happens:

1. Public sign-up opens (more than the owner and a few invited people).
2. An incident: nginx answers 429/503 to real users during a flood, the host's CPU or memory is saturated for more than a few minutes, or the Lightsail transfer alert (3 TB plan) fires.
3. GuardDuty or the nginx logs show scanners or credential stuffing that the rate limits do not stop (the alerts of `operations.md` sections 20 and 23).
4. A paid or personal-data feature goes live on a public route.

## Options compared

| | A. nginx only (today) | B. Lightsail distribution | C. CloudFront + AWS WAF (pay as you go) | D. CloudFront flat-rate plan |
|---|---|---|---|---|
| Absorbs floods | No (the 2 GB host takes them) | Yes, for cacheable and TLS traffic; no WAF | Yes | Yes (DDoS protection included) |
| Blocks common bots and exploits | Only nginx rate limits | No WAF | AWS managed rule groups (core, known bad inputs, IP reputation, bot control extra) | Included WAF rules; bot management from the Business tier |
| Monthly cost at today's traffic | $0 | Small fixed fee plus the plan's transfer (check the Lightsail pricing page) | Web ACL about $5, about $1 per rule group, $0.60 per million requests, plus CloudFront usage (the free allowance of 1 TB and 10 million requests covers one reader); about $8 to $10 with three rule groups | Free plan $0 (1M requests, 100 GB); Pro $15 (10M requests) |
| Cost after sign-up opens (about 1 to 5 million requests a month) | $0 | Unchanged | About $9 to $13 | Pro $15, no overage charges |
| WAF pricing change | n/a | n/a | From 2027-02-01 AWS bills per protected resource (about $7.30 a month) plus requests, so the base cost rises slightly | Not affected (one price) |
| Fits the multi-app, one-domain setup | Yes | One distribution per origin; awkward for 16 names | One distribution, alternate names for every app | One distribution; all names on one plan |
| Extra work | None | Per-app distributions | Terraform for the ACL, rules, logging | Terraform for the distribution and the plan |

Lightsail distributions (B) have no WAF, which is the point of the exercise, so they are dropped. C and D use the same distribution; D is the cheaper and simpler way to get a WAF with a fixed bill, so **D is the recommended form when a trigger fires**. If the account is not eligible for a flat-rate plan (one AWS page says accounts on the AWS Free Tier cannot use them; unconfirmed for the $0 plan tier), use C.

## What changes with CloudFront in front (applies to C and D)

- **Cookies**: the sign-in cookie is set on the root domain (`shared-auth`). The distribution must forward all cookies and the `Set-Cookie` header, with caching off for `/api` and sign-in paths (a managed policy for "no cache, forward everything" does it). A cached `Set-Cookie` would leak one user's session to another, so the default must be "do not cache".
- **Client IP for rate limits**: nginx rate limits and the app logs use `X-Real-IP`. Behind CloudFront every request comes from a CloudFront address, so nginx must read the viewer address from `CloudFront-Viewer-Address` or `X-Forwarded-For`, trusted only when the request comes from CloudFront. If it is not changed, every user shares one rate-limit bucket and the first busy minute locks everyone out. This is a proxy template change in `sirloinbh/project-standards` (`scripts/lib/proxy.mjs`).
- **Certificates**: CloudFront needs its own ACM certificate in us-east-1 for the viewer side (the old CloudFront wiki had one until #184; the CAA record in `dns.tf` must allow `amazon.com` again, and the Terraform user needs CloudFront and ACM rights again, because #187 removed them from its policies and its boundary), and an origin certificate that matches the name it sends. The wildcard certificate that certbot renews with DNS-01 (`dns.tf`) keeps working as the origin certificate, so certbot does not change.
- **Lock the origin**: if the server still answers on its IP, an attacker skips the CDN. The Lightsail firewall takes CIDR lists, not prefix lists, so use one of: a secret header that CloudFront adds and nginx requires (cheapest; rotate it), or the published CloudFront ranges in the firewall (long, changing list). Plan the header check first.
- **DNS**: the app A records (`dns.tf`) would become alias records to the distribution; SSH (22) and HTTP (80) stay on the allow list because they are not served through it.
- **Kakao origin**: the skill webhook must stay reachable by Kakao; see section 26 of `operations.md`. With CloudFront, the route can use 443 and a secret header, which also removes the separate port.
- **Android app and Digital Asset Links**: they work through a distribution unchanged if the `/.well-known` path is passed through uncached.
- **Where WAF logs go**: CloudWatch Logs costs a few cents for this volume; the flat-rate plan includes log ingestion.

## First steps when a trigger fires

1. Open an issue in this repo for the distribution and the plan; do not apply without the owner.
2. Change the proxy first so it understands both direct and CloudFront requests (client IP, trusted proxy list), deploy it, and only then switch DNS.
3. Create the distribution with caching off, the WAF in count mode, and the origin lock header; run for a week and read what the rules would block; then switch the rules to block.
4. Add the distribution and its alarms to `security-alerts.tf` style alerts (blocked requests spike).

## Sources

- [CloudFront flat-rate pricing plans](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/flat-rate-pricing-plan.html) (Free $0, Pro $15, Business $200, Premium $1,000; WAF and DDoS protection included; no overages) and the [announcement](https://aws.amazon.com/about-aws/whats-new/2025/11/aws-flat-rate-pricing-plans).
- [AWS WAF pricing](https://aws.amazon.com/waf/pricing/) (web ACL, rule groups and requests; the per-resource model from 2027-02-01).
- [Lightsail pricing](https://aws.amazon.com/lightsail/pricing) for distributions: I could not confirm a distribution price from the official page, so the table does not give one.
