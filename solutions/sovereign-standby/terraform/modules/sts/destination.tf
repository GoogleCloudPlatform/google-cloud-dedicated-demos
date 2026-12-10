#
# Copyright 2026 Google LLC
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     https://www.apache.org/licenses/LICENSE-2.0
#
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
#
# =========================================================================
# UNIVERSE B (GCD): STS CONTROL AND DATA PLANE
# The transfer job and agent pool run in GCD. A private VM runs the agent,
# which reads the GCP bucket as an S3-compatible source over HA VPN + PSC and
# writes directly to the destination bucket.
# =========================================================================

locals {
  # S3 connection details written by the GCP apply (see source.tf).
  sts_s3_source_keys = var.enable_sts_destination && fileexists(local.sts_s3_source_keys_path) ? jsondecode(file(local.sts_s3_source_keys_path)) : null
  transfer_job_id    = "${var.prefix}${var.transfer_job_name}"
}

# APIs of the transfer service, its agent coordination channel, and the agent
# service account
resource "google_project_service" "sts_apis" {
  for_each = var.enable_sts_destination ? toset([
    "iam.googleapis.com",
    "pubsub.googleapis.com",
    "storagetransfer.googleapis.com",
  ]) : toset([])
  project            = var.project_id
  service            = each.value
  disable_on_destroy = false
}

# Wait for the APIs to propagate (prevents 403 errors on first use)
resource "time_sleep" "wait_for_sts_apis" {
  count           = var.enable_sts_destination ? 1 : 0
  create_duration = "60s"

  depends_on = [google_project_service.sts_apis]
}

# Destination GCS Bucket
resource "google_storage_bucket" "dest_bucket" {
  count                       = var.enable_sts_destination ? 1 : 0
  name                        = "${var.prefix}${var.dest_bucket_name}"
  location                    = var.dest_bucket_location
  project                     = var.project_id
  force_destroy               = true
  uniform_bucket_level_access = true
}

# Dedicated identity of the transfer agent. The agent VM runs as this service
# account, and the agent authenticates through the metadata server.
resource "google_service_account" "sts_agent" {
  count        = var.enable_sts_destination ? 1 : 0
  account_id   = trimsuffix(substr("${var.prefix}sts-agent", 0, 30), "-")
  display_name = "STS transfer agent"
  project      = var.project_id

  depends_on = [time_sleep.wait_for_sts_apis]
}

# Agent: write objects to the destination bucket
resource "google_storage_bucket_iam_member" "dest_bucket_admin" {
  count  = var.enable_sts_destination ? 1 : 0
  bucket = google_storage_bucket.dest_bucket[0].name
  role   = "roles/storage.objectAdmin"
  member = "serviceAccount:${google_service_account.sts_agent[0].email}"
}

# Agent: use the Pub/Sub, logging, and monitoring channels of the agent pool
resource "google_project_iam_member" "agent_transfer_agent" {
  count   = var.enable_sts_destination ? 1 : 0
  project = var.project_id
  role    = "roles/storagetransfer.transferAgent"
  member  = "serviceAccount:${google_service_account.sts_agent[0].email}"
}

# Google-managed Storage Transfer Service agent of the project
data "google_storage_transfer_project_service_account" "default" {
  count   = var.enable_sts_destination ? 1 : 0
  project = var.project_id

  depends_on = [time_sleep.wait_for_sts_apis]
}

# Service agent: manage the Pub/Sub topics and subscriptions that coordinate agents
resource "google_project_iam_member" "sts_service_agent" {
  count   = var.enable_sts_destination ? 1 : 0
  project = var.project_id
  role    = "roles/storagetransfer.serviceAgent"
  member  = data.google_storage_transfer_project_service_account.default[0].member
}

# Service agent: read bucket metadata and manage objects in the destination bucket
resource "google_storage_bucket_iam_member" "dest_bucket_sts_service_agent" {
  for_each = var.enable_sts_destination ? toset(["roles/storage.objectAdmin", "roles/storage.legacyBucketReader"]) : toset([])
  bucket   = google_storage_bucket.dest_bucket[0].name
  role     = each.value
  member   = data.google_storage_transfer_project_service_account.default[0].member
}

# Storage Transfer Agent Pool
resource "google_storage_transfer_agent_pool" "agent_pool" {
  count        = var.enable_sts_destination ? 1 : 0
  name         = "${var.prefix}${var.agent_pool_name}"
  project      = var.project_id
  display_name = "Federation Demo Agent Pool"

  # The service agent manages the Pub/Sub resources of the pool on create and delete
  depends_on = [
    time_sleep.wait_for_sts_apis,
    google_project_iam_member.sts_service_agent,
  ]
}

# Storage Transfer Job: S3-compatible source (GCP bucket) to GCS (GCD bucket), on demand
resource "google_storage_transfer_job" "s3_to_gcs_job" {
  count       = var.enable_sts_destination ? 1 : 0
  name        = "transferJobs/${local.transfer_job_id}"
  description = var.transfer_job_name
  project     = var.project_id

  transfer_spec {
    source_agent_pool_name = google_storage_transfer_agent_pool.agent_pool[0].id

    aws_s3_compatible_data_source {
      bucket_name = try(local.sts_s3_source_keys.bucket_name, "")
      endpoint    = try(local.sts_s3_source_keys.endpoint, "")
      region      = try(local.sts_s3_source_keys.region, "")

      s3_metadata {
        auth_method   = "AUTH_METHOD_AWS_SIGNATURE_V4"
        list_api      = "LIST_OBJECTS_V2"
        protocol      = "NETWORK_PROTOCOL_HTTPS"
        request_model = "REQUEST_MODEL_PATH_STYLE"
      }
    }

    gcs_data_sink {
      bucket_name = google_storage_bucket.dest_bucket[0].name
    }
  }

  status = "ENABLED"

  lifecycle {
    precondition {
      condition = alltrue([
        for key in ["bucket_name", "endpoint", "access_key_id", "secret_access_key"] :
        try(length(local.sts_s3_source_keys[key]) > 0, false)
      ])
      error_message = "terraform/envs/gcd/sts-s3-source-keys.json is missing, or its bucket_name, endpoint, access_key_id, or secret_access_key is empty. Apply terraform/envs/gcp before terraform/envs/gcd."
    }
    precondition {
      condition     = can(regex("^[A-Za-z0-9._~-]*[A-Za-z0-9]$", local.transfer_job_id)) && !startswith(local.transfer_job_id, "OPI")
      error_message = "The transfer job name \"${local.transfer_job_id}\" may contain only letters, digits, '-', '.', '_', and '~', must end with a letter or digit, and must not start with OPI (reserved for POSIX transfers)."
    }
  }

  depends_on = [
    google_project_iam_member.sts_service_agent,
    google_storage_bucket_iam_member.dest_bucket_sts_service_agent,
  ]
}

# Private bucket that hands the S3 credentials of the source to the agent VM.
# Instance metadata would expose them to every principal with
# compute.instances.get.
resource "google_storage_bucket" "agent_secrets" {
  count                       = var.enable_sts_destination ? 1 : 0
  name                        = "${var.prefix}sts-agent-secrets"
  location                    = var.dest_bucket_location
  project                     = var.project_id
  force_destroy               = true
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
}

# S3 credentials of the source, as an env file for the agent container
resource "google_storage_bucket_object" "s3_env" {
  count  = var.enable_sts_destination ? 1 : 0
  bucket = google_storage_bucket.agent_secrets[0].name
  name   = "s3.env"
  content = join("\n", [
    "AWS_ACCESS_KEY_ID=${try(local.sts_s3_source_keys.access_key_id, "")}",
    "AWS_SECRET_ACCESS_KEY=${try(local.sts_s3_source_keys.secret_access_key, "")}",
  ])
}

# Agent VM: read the S3 credentials at boot
resource "google_storage_bucket_iam_member" "agent_secrets_reader" {
  count  = var.enable_sts_destination ? 1 : 0
  bucket = google_storage_bucket.agent_secrets[0].name
  role   = "roles/storage.objectViewer"
  member = "serviceAccount:${google_service_account.sts_agent[0].email}"
}

# Agent bootstrap inputs besides the startup script: any change re-creates the
# agent VM, because the startup script reads them only at boot.
resource "terraform_data" "sts_agent_bootstrap" {
  count = var.enable_sts_destination ? 1 : 0
  triggers_replace = [
    var.agent_image,
    var.universe_domain,
    google_storage_transfer_agent_pool.agent_pool[0].name,
    sha256(try(local.sts_s3_source_keys.access_key_id, "")),
  ]
}

# Private STS Agent VM Instance
resource "google_compute_instance" "sts_agent_vm" {
  count        = var.enable_sts_destination ? 1 : 0
  name         = "${var.prefix}${var.sts_agent_vm_name}"
  machine_type = var.vm_machine_type
  zone         = var.zone
  project      = var.project_id

  boot_disk {
    initialize_params {
      image = var.vm_image
    }
  }

  network_interface {
    subnetwork = var.subnet_id
    # Private IP only (no-address)
  }

  # The VM runs as the agent service account. The agent and the startup script
  # authenticate through the metadata server; the IAM roles of the service
  # account limit what they can do.
  service_account {
    email  = google_service_account.sts_agent[0].email
    scopes = ["cloud-platform"]
  }

  # A changed startup script re-creates the VM so that the bootstrap runs again
  metadata_startup_script = file("${path.module}/../../../scripts/sts-agent-vm-start-script.sh")

  metadata = {
    AGENT_IMAGE     = var.agent_image
    AGENT_POOL_NAME = google_storage_transfer_agent_pool.agent_pool[0].name
    PROJECT_ID      = var.project_id
    # Bucket with the S3 credentials of the source, read by the startup script
    SECRETS_BUCKET  = google_storage_bucket.agent_secrets[0].name
    UNIVERSE_DOMAIN = var.universe_domain
  }

  lifecycle {
    replace_triggered_by = [terraform_data.sts_agent_bootstrap[count.index]]
  }

  depends_on = [
    google_project_iam_member.agent_transfer_agent,
    google_storage_bucket_iam_member.agent_secrets_reader,
    google_storage_bucket_iam_member.dest_bucket_admin,
    google_storage_bucket_object.s3_env,
  ]
}
