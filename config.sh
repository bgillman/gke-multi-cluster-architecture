#!/bin/bash

# --- Project ---
if [ -z "$GCP_PROJECT_ID" ]; then
    echo "ERROR: GCP_PROJECT_ID environment variable is not set."
    exit 1
fi
export PROJECT_ID="$GCP_PROJECT_ID"

# --- Single VPC Network (shared across all clusters) ---
export VPC_NETWORK_NAME="vpc-mcg"

# --- Cluster Version ---
export CLUSTER_VERSION="1.35.0-gke.2398000"
export RELEASE_CHANNEL="rapid"

# --- Master Authorized Networks ---
export MASTER_AUTHORIZED_NETWORKS="172.16.1.2/32"

# --- Node Pool Configuration ---
export MACHINE_TYPE="n2-standard-2"
export NUM_NODES="3"
export DISK_SIZE="100"
export DISK_TYPE="pd-balanced"
export IMAGE_TYPE="COS_CONTAINERD"
export MAX_PODS_PER_NODE="110"

# --- Upgrade Strategy ---
export MAX_SURGE_UPGRADE="1"
export MAX_UNAVAILABLE_UPGRADE="0"

# --- Subnet Definitions ---
# All 3 subnets are created by the script inside vpc-mcg
#
# Format: SUBNET_NAME|REGION|PRIMARY_CIDR
# Pod and service ranges use GCP-managed IP address ranges (auto-allocated by GKE)

SUBNETS=(
    "mcg-subnet|us-central1|10.10.0.0/20"
    "mcg-subnet|us-east1|10.20.0.0/20"
    "mcg-subnet|us-west1|10.30.0.0/20"
)

# --- Cluster Definitions ---
# Format: REGION|ZONE|CLUSTER_SUFFIX|SUBNET_NAME|DATAPLANE_V2_FLAG
#
# All clusters use:
#   - Single VPC: vpc-mcg
#   - GCP-managed secondary ranges for pods and services
#   - Private nodes with master authorized networks

CLUSTERS=(
    "us-central1|us-central1-a|central|mcg-subnet|--enable-dataplane-v2"
    "us-east1|us-east1-b|east|mcg-subnet|--enable-dataplane-v2"
    "us-west1|us-west1-a|west|mcg-subnet|--enable-dataplane-v2"
)

# --- Proxy-Only Subnets (required for internal cross-regional gateway) ---
# One per region with GLOBAL_MANAGED_PROXY purpose
# Format: SUBNET_NAME|REGION|CIDR

PROXY_ONLY_SUBNETS=(
    "mcg-central-proxy-only|us-central1|10.128.0.0/23"
    "mcg-east-proxy-only|us-east1|10.129.0.0/23"
    "mcg-west-proxy-only|us-west1|10.130.0.0/23"
)

# --- Multi-cluster Gateway ---
# The config cluster serves as the control plane for multi-cluster gateway
export CONFIG_CLUSTER="gke-central"
export CONFIG_CLUSTER_MEMBERSHIP="projects/${PROJECT_ID}/locations/us-central1/memberships/${CONFIG_CLUSTER}"

# --- Health Check Firewall ---
# Google health check prober source ranges
HEALTH_CHECK_RANGES="130.211.0.0/22,35.191.0.0/16"
