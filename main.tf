# Workout Memo first deployment (#73): one Lightsail instance running Docker Compose
# (web, API, PostgreSQL), HTTPS behind the shared sign-in (#132), with daily snapshots and a
# monthly cost alert. Runbook: docs/deployment.md.
locals {
  tags = { Project = var.project }
  # Server identities every app on the server shares (#7, #8) are not named after one app
  # (project-standards ADR-0010, #266).
  shared_prefix = "sirloinbh-apps"
}

data "aws_caller_identity" "current" {}

# Stops a plan or apply made with the wrong (e.g. company) credentials.
resource "terraform_data" "account_guard" {
  input = data.aws_caller_identity.current.account_id
  lifecycle {
    precondition {
      condition     = data.aws_caller_identity.current.account_id == var.expected_account_id
      error_message = "The current AWS credentials belong to an account other than expected_account_id. Check aws_profile."
    }
  }
}

resource "aws_lightsail_key_pair" "deploy" {
  name       = "${var.project}-deploy"
  public_key = file(pathexpand(var.ssh_public_key_path))
  depends_on = [terraform_data.account_guard]
  lifecycle {
    # Each PC has its own key file (docs/operations.md section 1-3). The registered key is only used when an
    # instance is first built, so another PC's file must not replace it (#193).
    ignore_changes = [public_key]
  }
}

resource "aws_lightsail_instance" "app" {
  name              = var.instance_name
  availability_zone = "${var.region}a"
  blueprint_id      = "ubuntu_24_04"
  bundle_id         = var.bundle_id
  key_pair_name     = aws_lightsail_key_pair.deploy.name
  ip_address_type   = "ipv4"
  # Host baseline only; the snapshot is the recovery path for the whole server (#64).
  user_data = file("${path.module}/user-data.sh")
  add_on {
    type          = "AutoSnapshot"
    snapshot_time = var.snapshot_time_utc
    status        = "Enabled"
  }
  tags = local.tags
  lifecycle {
    # user_data only runs at first boot; changing it would replace the instance and its data.
    ignore_changes = [user_data]
    # Holds every app and database. A plan that would replace it stops with an error (#193);
    # to resize or recover, see docs/operations.md sections 11 and 13.
    prevent_destroy = true
  }
}

resource "aws_lightsail_static_ip" "app" {
  name       = "${var.project}-ip"
  depends_on = [terraform_data.account_guard]
  lifecycle {
    # A new static IP is a new public address (#193).
    prevent_destroy = true
  }
}

resource "aws_lightsail_static_ip_attachment" "app" {
  static_ip_name = aws_lightsail_static_ip.app.name
  instance_name  = aws_lightsail_instance.app.name
}

# Replaces the default firewall: SSH and HTTP only from the allow list, HTTPS from everyone.
# 443 is the app subdomains through the server nginx (#33). It is open to everyone (#132, user
# decision 2026-11-28): every app on the proxy checks the shared sign-in before its /api routes,
# and the Android app and Google's Digital Asset Links check must reach it from any network.
# The certificate uses DNS validation and 80 only redirects, so 80 stays on the allow list.
# Browser SSH in the Lightsail console adds cidr_list_aliases to 22, and the next plan replaces
# this resource; remove them as in docs/operations.md section 6 (#43).
resource "aws_lightsail_instance_public_ports" "app" {
  instance_name = aws_lightsail_instance.app.name
  port_info {
    protocol  = "tcp"
    from_port = 22
    to_port   = 22
    cidrs     = var.allowed_cidrs
  }
  port_info {
    protocol  = "tcp"
    from_port = 80
    to_port   = 80
    cidrs     = var.allowed_cidrs
  }
  port_info {
    protocol  = "tcp"
    from_port = 443
    to_port   = 443
    cidrs     = ["0.0.0.0/0"]
  }
}

# An alert, not a spending cap. Covers the whole (personal) account.
resource "aws_budgets_budget" "monthly" {
  name         = "${var.project}-monthly"
  budget_type  = "COST"
  limit_amount = tostring(var.monthly_budget_usd)
  limit_unit   = "USD"
  time_unit    = "MONTHLY"
  dynamic "notification" {
    for_each = [
      { threshold = 50, type = "ACTUAL" },
      { threshold = 80, type = "ACTUAL" },
      { threshold = 100, type = "FORECASTED" },
    ]
    content {
      comparison_operator        = "GREATER_THAN"
      threshold                  = notification.value.threshold
      threshold_type             = "PERCENTAGE"
      notification_type          = notification.value.type
      subscriber_email_addresses = var.budget_emails
    }
  }
  depends_on = [terraform_data.account_guard]
}
