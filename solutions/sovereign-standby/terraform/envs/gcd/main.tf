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
locals {
  config = yamldecode(file("${path.module}/defaults.yaml"))
}

provider "google" {
  universe_domain = local.config.general.universe_domain
  project         = local.config.general.project_id
  # Charge API quota to the deployment project instead of the project tied to
  # the workforce-identity credentials. User-quota APIs such as Storage Transfer
  # reject calls when they aren't enabled in that other project.
  user_project_override = true
  billing_project       = local.config.general.project_id
}

module "core" {
  source = "../../modules/core"
  config = local.config
}
