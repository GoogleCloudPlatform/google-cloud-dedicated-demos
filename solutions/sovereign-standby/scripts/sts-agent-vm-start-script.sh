#!/usr/bin/env bash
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
#
# Bootstraps the Storage Transfer Service (STS) agent on the private GCD VM.
#
# The agent joins the agent pool in this universe as the service account of the
# VM, through the metadata server, so it needs no service account key. It reads
# the GCP source bucket through the Cloud Storage XML (S3-compatible) API with
# an HMAC key, routed over HA VPN and Private Service Connect, and writes
# directly to the GCD destination bucket. The HMAC key comes from a private
# bucket in this universe, read as the VM service account.
# Compute Engine runs this script on every boot. When the network is down, a
# reboot keeps the installed tools, the cached agent image, and the credentials
# of the previous boot.

set -Eeuo pipefail
IFS=$'\n\t'

readonly LOG_FILE="/var/log/sts-agent-startup.log"
readonly METADATA_URL="http://metadata.google.internal/computeMetadata/v1/instance/attributes"
readonly TOKEN_URL="http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/token"
readonly CREDS_DIR="/opt/sts-agent"
readonly S3_ENV_FILE="${CREDS_DIR}/s3.env"
readonly AGENT_LOG_DIR="/var/log/sts_agent_logs"
readonly CONTAINER_NAME="sts-agent"
# S3-compatible endpoint of the GCP source bucket. The private DNS zone of this
# VPC resolves it to the GCP Private Service Connect IP behind the HA VPN.
readonly SOURCE_ENDPOINT="storage.googleapis.com"

TMP_DIR=""

# Removes temporary files and reports a failed bootstrap.
cleanup() {
    local -r exit_code="$?"
    if [[ -n ${TMP_DIR} ]]; then
        rm -rf "${TMP_DIR}"
    fi
    if ((exit_code != 0)); then
        echo "=== ERROR: bootstrap failed with exit code ${exit_code} at $(date -u) ==="
    fi
}

# Prints the instance metadata attribute $1 and fails if it is not set.
metadata() {
    local -r key="$1"
    curl -sSf -H 'Metadata-Flavor: Google' "${METADATA_URL}/${key}"
}

# Prints an OAuth access token of the VM service account.
access_token() {
    local response
    response="$(curl -sSf -H 'Metadata-Flavor: Google' "${TOKEN_URL}")" || return 1
    python3 -c 'import json, sys; print(json.load(sys.stdin)["access_token"])' <<<"${response}"
}

# Prints the object $3 of the Cloud Storage bucket $2 in the universe $1, read
# as the VM service account. The retries cover IAM propagation after the apply.
read_object() {
    local -r universe_domain="$1" bucket="$2" object="$3"
    local token
    token="$(access_token)" || return 1
    # Pass the token on stdin, so that it doesn't show in the process list.
    curl -sSf --retry 5 --retry-delay 10 --retry-all-errors -H @- \
        "https://storage.${universe_domain}/storage/v1/b/${bucket}/o/${object}?alt=media" \
        <<<"Authorization: Bearer ${token}"
}

# Succeeds if the KEY=value lines in $2 set a non-empty value for key $1.
has_value() {
    local -r key="$1" content="$2"
    grep -Eq "^${key}=.+" <<<"${content}"
}

# Writes the content $2 to the file $1, readable only by root.
write_secret_file() {
    local -r path="$1" content="$2"
    (
        umask 077
        printf '%s\n' "${content}" >"${path}"
    )
}

# Installs the missing tools and Docker. Reboots skip apt-get, so that a Cloud
# NAT or mirror outage doesn't stop an agent that is already provisioned.
install_tools() {
    echo "=== [1/4] Installing missing tools and Docker over Cloud NAT ==="
    local -a packages=()
    command -v curl >/dev/null 2>&1 || packages+=(curl)
    command -v dig >/dev/null 2>&1 || packages+=(dnsutils)
    command -v python3 >/dev/null 2>&1 || packages+=(python3)
    [[ -f /etc/ssl/certs/ca-certificates.crt ]] || packages+=(ca-certificates)
    if ((${#packages[@]} > 0)); then
        export DEBIAN_FRONTEND=noninteractive
        apt-get update -y
        apt-get install -y --no-install-recommends "${packages[@]}"
    else
        echo "All tools are installed; skipping apt-get."
    fi
    if ! command -v docker >/dev/null 2>&1; then
        TMP_DIR="$(mktemp -d)"
        curl -fsSL https://get.docker.com -o "${TMP_DIR}/get-docker.sh"
        sh "${TMP_DIR}/get-docker.sh"
    fi
    systemctl enable docker --now
}

# Writes the S3 credentials of the source from the bucket $2 in the universe $1
# to S3_ENV_FILE. If the bucket can't be read, keeps the file of the previous
# boot.
write_s3_credentials() {
    local -r universe_domain="$1" bucket="$2"
    echo "=== [2/4] Reading the S3 source credentials from gs://${bucket} ==="
    local s3_creds
    if ! s3_creds="$(read_object "${universe_domain}" "${bucket}" s3.env)"; then
        if [[ -s ${S3_ENV_FILE} ]]; then
            echo "WARNING: cannot read gs://${bucket};" \
                "reusing the credentials of the previous boot."
            return 0
        fi
        echo "FATAL: cannot read the S3 source credentials from gs://${bucket}."
        return 1
    fi
    if ! has_value AWS_ACCESS_KEY_ID "${s3_creds}" || ! has_value AWS_SECRET_ACCESS_KEY "${s3_creds}"; then
        echo "FATAL: gs://${bucket}/s3.env is incomplete." \
            "Apply terraform/envs/gcp before terraform/envs/gcd."
        return 1
    fi
    install -d -m 0700 "${CREDS_DIR}"
    write_secret_file "${S3_ENV_FILE}" "${s3_creds}"
}

check_source_route() {
    echo "=== [3/4] Resolving the S3-compatible source ${SOURCE_ENDPOINT} ==="
    # Expect the PSC IP (for example 10.100.100.1). Reading the source needs the
    # HA VPN; registering the agent in this universe does not.
    dig +short "${SOURCE_ENDPOINT}" || true
}

run_agent() {
    local -r image="$1" project_id="$2" agent_pool="$3" universe_domain="$4"
    echo "=== [4/4] Starting the STS agent container from ${image} ==="
    mkdir -p "${AGENT_LOG_DIR}"
    # Pull before removing the old container: if the registry or Cloud NAT is
    # unavailable on reboot, the cached image still starts the agent.
    if ! docker pull "${image}"; then
        if ! docker image inspect "${image}" >/dev/null 2>&1; then
            echo "FATAL: cannot pull ${image}, and no cached copy exists."
            return 1
        fi
        echo "WARNING: cannot pull ${image}; starting the cached copy."
    fi
    docker rm -f "${CONTAINER_NAME}" >/dev/null 2>&1 || true
    # The agent authenticates as the VM service account through the metadata
    # server. --universe-domain points it at the STS, Pub/Sub, and Cloud Storage
    # endpoints of this universe and at its agent binary bucket.
    docker run -d \
        --name "${CONTAINER_NAME}" \
        --restart=always \
        --network host \
        --ulimit memlock=64000000 \
        --env-file "${S3_ENV_FILE}" \
        -v "${AGENT_LOG_DIR}:/agent_logs" \
        "${image}" \
        --project-id="${project_id}" \
        --agent-pool="${agent_pool}" \
        --hostname="$(hostname)" \
        --universe-domain="${universe_domain}" \
        --log-dir=/agent_logs \
        --alsologtostderr \
        --v=2
}

main() {
    mkdir -p "$(dirname "${LOG_FILE}")"
    touch "${LOG_FILE}"
    chmod 644 "${LOG_FILE}"
    # Mirror all output to the log file and the serial console.
    exec > >(tee -a "${LOG_FILE}") 2>&1
    trap cleanup EXIT
    trap 'echo "=== ERROR: command failed on line ${LINENO} ==="' ERR
    echo "=== [Bootstrap started at $(date -u)] ==="

    local image project_id agent_pool universe_domain secrets_bucket
    image="$(metadata AGENT_IMAGE)"
    project_id="$(metadata PROJECT_ID)"
    agent_pool="$(metadata AGENT_POOL_NAME)"
    universe_domain="$(metadata UNIVERSE_DOMAIN)"
    secrets_bucket="$(metadata SECRETS_BUCKET)"
    echo "Configuration: PROJECT_ID=${project_id}, AGENT_POOL_NAME=${agent_pool}," \
        "UNIVERSE_DOMAIN=${universe_domain}, SECRETS_BUCKET=${secrets_bucket}," \
        "AGENT_IMAGE=${image}"

    install_tools
    write_s3_credentials "${universe_domain}" "${secrets_bucket}"
    check_source_route
    run_agent "${image}" "${project_id}" "${agent_pool}" "${universe_domain}"
    echo "=== [Bootstrap completed at $(date -u)] ==="
}

main "$@"
