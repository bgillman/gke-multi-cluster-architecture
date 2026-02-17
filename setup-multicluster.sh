#!/bin/bash

set -e
set -u

if [ ! -f "config.sh" ]; then
    echo "ERROR: Configuration file 'config.sh' not found."
    exit 1
fi

source config.sh

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

log_info() { echo -e "${BLUE}[INFO]${NC} $1"; }
log_success() { echo -e "${GREEN}[SUCCESS]${NC} $1"; }
log_warning() { echo -e "${YELLOW}[WARNING]${NC} $1"; }
log_error() { echo -e "${RED}[ERROR]${NC} $1"; }

check_prerequisites() {
    log_info "Checking prerequisites..."
    if ! command -v gcloud &> /dev/null; then
        log_error "gcloud CLI is not installed."
        exit 1
    fi
    if ! gcloud auth list --filter=status:ACTIVE --format="value(account)" &> /dev/null; then
        log_error "Not authenticated with gcloud."
        exit 1
    fi
    log_success "Prerequisites check passed"
}

# --- Step 1: Enable required APIs ---
enable_apis() {
    log_info "Enabling required APIs for multi-cluster services and gateway..."
    gcloud services enable \
        dns.googleapis.com \
        multiclusterservicediscovery.googleapis.com \
        multiclusteringress.googleapis.com \
        trafficdirector.googleapis.com \
        --project="${PROJECT_ID}"
    log_success "Required APIs enabled"
}

# --- Step 2: Enable Multi-cluster Services on the fleet ---
enable_mcs() {
    log_info "Enabling Multi-cluster Services on the fleet..."
    gcloud container fleet multi-cluster-services enable \
        --project "${PROJECT_ID}"
    log_success "Multi-cluster Services enabled"

    log_info "Verifying Multi-cluster Services status..."
    gcloud container fleet multi-cluster-services describe \
        --project "${PROJECT_ID}"
}

# --- Step 3: Grant IAM permissions ---
grant_iam() {
    local PROJECT_NUMBER
    PROJECT_NUMBER=$(gcloud projects describe "${PROJECT_ID}" \
        --format="value(projectNumber)")

    # MCS importer: needs network viewer to resolve ServiceImports across clusters
    log_info "Granting compute.networkViewer to MCS importer..."
    gcloud projects add-iam-policy-binding "${PROJECT_ID}" \
        --member="serviceAccount:${PROJECT_ID}.svc.id.goog[gke-mcs/gke-mcs-importer]" \
        --role="roles/compute.networkViewer" \
        --project="${PROJECT_ID}"
    log_success "IAM role granted to MCS importer."

    # Multi-cluster gateway controller: needs container admin to manage resources across clusters
    log_info "Granting container.admin to multi-cluster gateway controller..."
    gcloud projects add-iam-policy-binding "${PROJECT_ID}" \
        --member="serviceAccount:service-${PROJECT_NUMBER}@gcp-sa-multiclusteringress.iam.gserviceaccount.com" \
        --role="roles/container.admin" \
        --project="${PROJECT_ID}"
    log_success "IAM role granted to multi-cluster gateway controller."
}

# --- Step 4: Enable Multi-cluster Gateway on the fleet ---
enable_mc_gateway() {
    log_info "Configuring Multi-cluster Gateway on the fleet..."
    log_info "Config cluster: ${CONFIG_CLUSTER_MEMBERSHIP}"

    if gcloud container fleet ingress describe --project="${PROJECT_ID}" &> /dev/null; then
        log_info "Multi-cluster Gateway already enabled, updating config membership..."
        gcloud container fleet ingress update \
            --config-membership="${CONFIG_CLUSTER_MEMBERSHIP}" \
            --project="${PROJECT_ID}"
        log_success "Multi-cluster Gateway config membership updated."
    else
        log_info "Enabling Multi-cluster Gateway..."
        gcloud container fleet ingress enable \
            --config-membership="${CONFIG_CLUSTER_MEMBERSHIP}" \
            --project="${PROJECT_ID}"
        log_success "Multi-cluster Gateway enabled."
    fi

    log_info "Verifying Multi-cluster Gateway status..."
    gcloud container fleet ingress describe --project="${PROJECT_ID}"
}

# --- Step 5: Create proxy-only subnets for internal cross-regional gateway ---
create_proxy_only_subnets() {
    log_info "Creating proxy-only subnets for internal cross-regional gateway..."

    for entry in "${PROXY_ONLY_SUBNETS[@]}"; do
        IFS='|' read -r subnet_name region cidr <<< "$entry"

        if gcloud compute networks subnets describe "$subnet_name" \
            --project="$PROJECT_ID" --region="$region" &> /dev/null; then
            log_info "Proxy-only subnet '$subnet_name' already exists in $region."
        else
            log_info "Creating proxy-only subnet '$subnet_name' in $region..."
            gcloud compute networks subnets create "$subnet_name" \
                --project="$PROJECT_ID" \
                --network="$VPC_NETWORK_NAME" \
                --region="$region" \
                --range="$cidr" \
                --purpose=GLOBAL_MANAGED_PROXY \
                --role=ACTIVE
            log_success "Proxy-only subnet '$subnet_name' created in $region."
        fi
    done
}

# --- Step 6: Create firewall rule for health checks ---
create_health_check_firewall() {
    local FW_RULE_NAME="vpc-mcg-allow-health-checks"

    log_info "Creating firewall rule for Google health check probes..."

    if gcloud compute firewall-rules describe "$FW_RULE_NAME" \
        --project="$PROJECT_ID" &> /dev/null; then
        log_info "Firewall rule '$FW_RULE_NAME' already exists."
    else
        gcloud compute firewall-rules create "$FW_RULE_NAME" \
            --project="$PROJECT_ID" \
            --network="$VPC_NETWORK_NAME" \
            --action=ALLOW \
            --direction=INGRESS \
            --rules=tcp \
            --source-ranges="${HEALTH_CHECK_RANGES}" \
            --target-tags="gke-cluster"
        log_success "Firewall rule '$FW_RULE_NAME' created."
    fi
}

main() {
    check_prerequisites
    enable_apis
    enable_mcs
    grant_iam
    enable_mc_gateway
    create_proxy_only_subnets
    create_health_check_firewall

    log_success "Multi-cluster setup complete!"
    log_info "Fleet MCS and Gateway are enabled with '${CONFIG_CLUSTER}' as the config cluster."
    log_info "Proxy-only subnets and health check firewall rule are in place."
}

main "$@"
