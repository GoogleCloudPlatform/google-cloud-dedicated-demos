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
# UNIVERSE A (GCP): S3-COMPATIBLE SOURCE
# The GCD agent reads this bucket through the Cloud Storage XML API, the
# S3-compatible endpoint storage.googleapis.com, with a read-only HMAC key.
# =========================================================================

locals {
  # S3 connection details of the source bucket, including its HMAC key. The GCP
  # (source) apply writes this file and the GCD (destination) apply reads it.
  sts_s3_source_keys_path = "${path.module}/../../envs/gcd/sts-s3-source-keys.json"
}

# Source GCS Bucket
resource "google_storage_bucket" "source_bucket" {
  count                       = var.enable_sts_source ? 1 : 0
  name                        = "${var.prefix}${var.source_bucket_name}"
  location                    = "europe-west3" # Universe A GCS default location
  project                     = var.project_id
  uniform_bucket_level_access = true
  force_destroy               = true
}

# API of the reader service account below
resource "google_project_service" "source_iam_api" {
  count              = var.enable_sts_source ? 1 : 0
  project            = var.project_id
  service            = "iam.googleapis.com"
  disable_on_destroy = false
}

# Wait for the API to propagate (prevents 403 errors on first use)
resource "time_sleep" "wait_for_source_iam_api" {
  count           = var.enable_sts_source ? 1 : 0
  create_duration = "60s"

  depends_on = [google_project_service.source_iam_api]
}

# Service account that owns the HMAC key used by the GCD agent
resource "google_service_account" "sts_agent_reader" {
  count        = var.enable_sts_source ? 1 : 0
  account_id   = trimsuffix(substr("${var.prefix}sts-agent-reader", 0, 30), "-")
  display_name = "STS agent reader for the S3-compatible source"
  project      = var.project_id

  depends_on = [time_sleep.wait_for_source_iam_api]
}

# Read objects in the source bucket (S3 GetObject and ListObjectsV2)
resource "google_storage_bucket_iam_member" "source_bucket_viewer" {
  count  = var.enable_sts_source ? 1 : 0
  bucket = google_storage_bucket.source_bucket[0].name
  role   = "roles/storage.objectViewer"
  member = "serviceAccount:${google_service_account.sts_agent_reader[0].email}"
}

# Read bucket metadata (storage.buckets.get) for S3 bucket-level requests
resource "google_storage_bucket_iam_member" "source_bucket_reader" {
  count  = var.enable_sts_source ? 1 : 0
  bucket = google_storage_bucket.source_bucket[0].name
  role   = "roles/storage.legacyBucketReader"
  member = "serviceAccount:${google_service_account.sts_agent_reader[0].email}"
}

# HMAC key: the S3 access key ID and secret that the agent signs requests with
resource "google_storage_hmac_key" "sts_agent_reader" {
  count                 = var.enable_sts_source ? 1 : 0
  project               = var.project_id
  service_account_email = google_service_account.sts_agent_reader[0].email
}

# Hand the S3 connection details over to the Universe B (GCD) workspace
resource "local_sensitive_file" "sts_s3_source_keys_file" {
  count           = var.enable_sts_source ? 1 : 0
  filename        = local.sts_s3_source_keys_path
  file_permission = "0600"
  content = jsonencode({
    endpoint          = "storage.${var.universe_domain}"
    region            = "auto"
    bucket_name       = google_storage_bucket.source_bucket[0].name
    access_key_id     = google_storage_hmac_key.sts_agent_reader[0].access_id
    secret_access_key = google_storage_hmac_key.sts_agent_reader[0].secret
  })
}
