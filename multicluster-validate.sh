#!/bin/bash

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
BOLD='\033[1m'

PASS=0
FAIL=0
WARN=0

log_header() { echo -e "\n${BOLD}========== $1 ==========${NC}"; }
log_pass()   { echo -e "  ${GREEN}[PASS]${NC} $1"; ((PASS++)); }
log_fail()   { echo -e "  ${RED}[FAIL]${NC} $1"; ((FAIL++)); }
log_warn()   { echo -e "  ${YELLOW}[WARN]${NC} $1"; ((WARN++)); }
log_info()   { echo -e "  ${BLUE}[INFO]${NC} $1"; }

# --- VPC Network ---
validate_vpc() {
    log_header "VPC Network"

    if gcloud compute networks describe "$VPC_NETWORK_NAME" \
        --project="$PROJECT_ID" --format="value(name)" &> /dev/null; then
        log_pass "VPC '$VPC_NETWORK_NAME' exists"
    else
        log_fail "VPC '$VPC_NETWORK_NAME' not found"
        return
    fi

    local subnet_mode
    subnet_mode=$(gcloud compute networks describe "$VPC_NETWORK_NAME" \
        --project="$PROJECT_ID" --format="value(x_gcloud_subnet_mode)" 2>/dev/null)
    if [ "$subnet_mode" == "CUSTOM" ]; then
        log_pass "VPC subnet mode is CUSTOM"
    else
        log_warn "VPC subnet mode is '$subnet_mode' (expected CUSTOM)"
    fi
}

# --- Subnets ---
validate_subnets() {
    log_header "VPC Subnets"

    for entry in "${SUBNETS[@]}"; do
        IFS='|' read -r subnet_name region expected_cidr <<< "$entry"

        if gcloud compute networks subnets describe "$subnet_name" \
            --project="$PROJECT_ID" --region="$region" --format="value(name)" &> /dev/null; then
            log_pass "Subnet '$subnet_name' exists in $region"

            local actual_cidr
            actual_cidr=$(gcloud compute networks subnets describe "$subnet_name" \
                --project="$PROJECT_ID" --region="$region" \
                --format="value(ipCidrRange)" 2>/dev/null)
            if [ "$actual_cidr" == "$expected_cidr" ]; then
                log_pass "Subnet '$subnet_name' CIDR is $actual_cidr"
            else
                log_fail "Subnet '$subnet_name' CIDR is '$actual_cidr' (expected $expected_cidr)"
            fi

            local network
            network=$(gcloud compute networks subnets describe "$subnet_name" \
                --project="$PROJECT_ID" --region="$region" \
                --format="value(network)" 2>/dev/null)
            if echo "$network" | grep -q "$VPC_NETWORK_NAME"; then
                log_pass "Subnet '$subnet_name' is in VPC '$VPC_NETWORK_NAME'"
            else
                log_fail "Subnet '$subnet_name' is in wrong VPC"
            fi
        else
            log_fail "Subnet '$subnet_name' not found in $region"
        fi
    done
}

# --- GKE Clusters ---
validate_clusters() {
    log_header "GKE Clusters"

    for entry in "${CLUSTERS[@]}"; do
        IFS='|' read -r region zone cluster_suffix subnet_name _ <<< "$entry"
        local cluster_name="gke-${cluster_suffix}"

        if gcloud container clusters describe "$cluster_name" \
            --project="$PROJECT_ID" --zone="$zone" --format="value(name)" &> /dev/null; then
            log_pass "Cluster '$cluster_name' exists in $zone"

            local status
            status=$(gcloud container clusters describe "$cluster_name" \
                --project="$PROJECT_ID" --zone="$zone" \
                --format="value(status)" 2>/dev/null)
            if [ "$status" == "RUNNING" ]; then
                log_pass "Cluster '$cluster_name' status: RUNNING"
            else
                log_fail "Cluster '$cluster_name' status: $status (expected RUNNING)"
            fi

            local private_nodes
            private_nodes=$(gcloud container clusters describe "$cluster_name" \
                --project="$PROJECT_ID" --zone="$zone" \
                --format="value(privateClusterConfig.enablePrivateNodes)" 2>/dev/null)
            if [ "$private_nodes" == "True" ]; then
                log_pass "Cluster '$cluster_name' private nodes enabled"
            else
                log_warn "Cluster '$cluster_name' private nodes not enabled"
            fi

            local dataplane
            dataplane=$(gcloud container clusters describe "$cluster_name" \
                --project="$PROJECT_ID" --zone="$zone" \
                --format="value(networkConfig.datapathProvider)" 2>/dev/null)
            if [ "$dataplane" == "ADVANCED_DATAPATH" ]; then
                log_pass "Cluster '$cluster_name' Dataplane V2 (advanced datapath) enabled"
            else
                log_warn "Cluster '$cluster_name' datapath provider: $dataplane"
            fi
        else
            log_fail "Cluster '$cluster_name' not found in $zone"
        fi
    done
}

# --- Fleet Memberships ---
validate_fleet() {
    log_header "Fleet Memberships"

    for entry in "${CLUSTERS[@]}"; do
        IFS='|' read -r region _ cluster_suffix _ _ <<< "$entry"
        local cluster_name="gke-${cluster_suffix}"
        local membership="projects/${PROJECT_ID}/locations/${region}/memberships/${cluster_name}"

        if gcloud container fleet memberships describe "$cluster_name" \
            --project="$PROJECT_ID" --location="$region" --format="value(name)" &> /dev/null; then
            log_pass "Fleet membership '$cluster_name' registered in $region"
        else
            log_fail "Fleet membership '$cluster_name' not found in $region"
        fi
    done
}

# --- Multi-cluster Services ---
validate_mcs() {
    log_header "Multi-cluster Services"

    local mcs_state
    mcs_state=$(gcloud container fleet multi-cluster-services describe \
        --project="$PROJECT_ID" --format="value(state.state.code)" 2>/dev/null)
    if [ -n "$mcs_state" ]; then
        log_pass "Multi-cluster Services feature is enabled (state: $mcs_state)"
    else
        log_fail "Multi-cluster Services feature not enabled or not found"
    fi
}

# --- Multi-cluster Gateway ---
validate_mc_gateway() {
    log_header "Multi-cluster Gateway"

    if gcloud container fleet ingress describe --project="$PROJECT_ID" &> /dev/null; then
        log_pass "Multi-cluster Gateway feature is enabled"

        local config_membership
        config_membership=$(gcloud container fleet ingress describe \
            --project="$PROJECT_ID" \
            --format="value(spec.multiclusteringress.configMembership)" 2>/dev/null)
        if [ "$config_membership" == "$CONFIG_CLUSTER_MEMBERSHIP" ]; then
            log_pass "Config cluster is '${CONFIG_CLUSTER}' (correct)"
        else
            log_fail "Config cluster membership is '$config_membership' (expected $CONFIG_CLUSTER_MEMBERSHIP)"
        fi
    else
        log_fail "Multi-cluster Gateway feature not enabled"
    fi
}

# --- IAM Bindings ---
validate_iam() {
    log_header "IAM Bindings"

    local PROJECT_NUMBER
    PROJECT_NUMBER=$(gcloud projects describe "${PROJECT_ID}" \
        --format="value(projectNumber)" 2>/dev/null)

    # MCS importer - compute.networkViewer
    local mcs_member="${PROJECT_ID}.svc.id.goog[gke-mcs/gke-mcs-importer]"
    local policy
    policy=$(gcloud projects get-iam-policy "${PROJECT_ID}" \
        --flatten="bindings[].members" \
        --filter="bindings.role=roles/compute.networkViewer AND bindings.members:${mcs_member}" \
        --format="value(bindings.members)" 2>/dev/null)
    if [ -n "$policy" ]; then
        log_pass "MCS importer has roles/compute.networkViewer"
    else
        log_fail "MCS importer missing roles/compute.networkViewer"
    fi

    # Gateway controller - container.admin
    local gw_sa="service-${PROJECT_NUMBER}@gcp-sa-multiclusteringress.iam.gserviceaccount.com"
    policy=$(gcloud projects get-iam-policy "${PROJECT_ID}" \
        --flatten="bindings[].members" \
        --filter="bindings.role=roles/container.admin AND bindings.members:${gw_sa}" \
        --format="value(bindings.members)" 2>/dev/null)
    if [ -n "$policy" ]; then
        log_pass "Gateway controller (${gw_sa}) has roles/container.admin"
    else
        log_fail "Gateway controller missing roles/container.admin"
    fi
}

# --- Proxy-Only Subnets ---
validate_proxy_only_subnets() {
    log_header "Proxy-Only Subnets"

    for entry in "${PROXY_ONLY_SUBNETS[@]}"; do
        IFS='|' read -r subnet_name region expected_cidr <<< "$entry"

        if gcloud compute networks subnets describe "$subnet_name" \
            --project="$PROJECT_ID" --region="$region" --format="value(name)" &> /dev/null; then
            log_pass "Proxy-only subnet '$subnet_name' exists in $region"

            local purpose
            purpose=$(gcloud compute networks subnets describe "$subnet_name" \
                --project="$PROJECT_ID" --region="$region" \
                --format="value(purpose)" 2>/dev/null)
            if [ "$purpose" == "GLOBAL_MANAGED_PROXY" ]; then
                log_pass "Subnet '$subnet_name' purpose is GLOBAL_MANAGED_PROXY"
            else
                log_fail "Subnet '$subnet_name' purpose is '$purpose' (expected GLOBAL_MANAGED_PROXY)"
            fi

            local role
            role=$(gcloud compute networks subnets describe "$subnet_name" \
                --project="$PROJECT_ID" --region="$region" \
                --format="value(role)" 2>/dev/null)
            if [ "$role" == "ACTIVE" ]; then
                log_pass "Subnet '$subnet_name' role is ACTIVE"
            else
                log_fail "Subnet '$subnet_name' role is '$role' (expected ACTIVE)"
            fi
        else
            log_fail "Proxy-only subnet '$subnet_name' not found in $region"
        fi
    done
}

# --- Health Check Firewall ---
validate_health_check_firewall() {
    log_header "Health Check Firewall"

    local FW_RULE_NAME="vpc-mcg-allow-health-checks"

    if gcloud compute firewall-rules describe "$FW_RULE_NAME" \
        --project="$PROJECT_ID" --format="value(name)" &> /dev/null; then
        log_pass "Firewall rule '$FW_RULE_NAME' exists"

        local direction
        direction=$(gcloud compute firewall-rules describe "$FW_RULE_NAME" \
            --project="$PROJECT_ID" --format="value(direction)" 2>/dev/null)
        if [ "$direction" == "INGRESS" ]; then
            log_pass "Firewall rule direction is INGRESS"
        else
            log_fail "Firewall rule direction is '$direction' (expected INGRESS)"
        fi

        local network
        network=$(gcloud compute firewall-rules describe "$FW_RULE_NAME" \
            --project="$PROJECT_ID" --format="value(network)" 2>/dev/null)
        if echo "$network" | grep -q "$VPC_NETWORK_NAME"; then
            log_pass "Firewall rule is on VPC '$VPC_NETWORK_NAME'"
        else
            log_fail "Firewall rule is on wrong VPC"
        fi
    else
        log_fail "Firewall rule '$FW_RULE_NAME' not found"
    fi
}

# --- Summary ---
print_summary() {
    log_header "Validation Summary"
    echo -e "  ${GREEN}Passed: ${PASS}${NC}"
    echo -e "  ${RED}Failed: ${FAIL}${NC}"
    echo -e "  ${YELLOW}Warnings: ${WARN}${NC}"
    echo ""
    if [ "$FAIL" -eq 0 ]; then
        echo -e "  ${GREEN}${BOLD}All validations passed!${NC}"
    else
        echo -e "  ${RED}${BOLD}${FAIL} validation(s) failed — review the output above.${NC}"
    fi
}

main() {
    echo -e "${BOLD}Multi-cluster Environment Validation${NC}"
    echo -e "Project: ${PROJECT_ID}"

    validate_vpc
    validate_subnets
    validate_proxy_only_subnets
    validate_clusters
    validate_fleet
    validate_mcs
    validate_mc_gateway
    validate_iam
    validate_health_check_firewall
    print_summary

    [ "$FAIL" -eq 0 ]
}

main
