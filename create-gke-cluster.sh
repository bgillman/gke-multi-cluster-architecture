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

enable_apis() {
    log_info "Enabling required Google Cloud APIs..."
    gcloud services enable \
        container.googleapis.com \
        compute.googleapis.com \
        cloudresourcemanager.googleapis.com \
        monitoring.googleapis.com \
        logging.googleapis.com \
        gkehub.googleapis.com \
        multiclusterservicediscovery.googleapis.com \
        multiclusteringress.googleapis.com \
        trafficdirector.googleapis.com \
        --project="$PROJECT_ID"
    log_success "Required APIs enabled"
}

create_vpc() {
    log_info "Creating VPC network '$VPC_NETWORK_NAME'..."
    if gcloud compute networks describe "$VPC_NETWORK_NAME" \
        --project="$PROJECT_ID" &> /dev/null; then
        log_info "VPC '$VPC_NETWORK_NAME' already exists."
    else
        gcloud compute networks create "$VPC_NETWORK_NAME" \
            --project="$PROJECT_ID" \
            --subnet-mode=custom
        log_success "VPC '$VPC_NETWORK_NAME' created successfully!"
    fi
}

create_subnets() {
    log_info "Creating VPC subnets..."
    for entry in "${SUBNETS[@]}"; do
        IFS='|' read -r subnet_name region primary_cidr <<< "$entry"

        if gcloud compute networks subnets describe "$subnet_name" \
            --project="$PROJECT_ID" --region="$region" &> /dev/null; then
            log_info "Subnet '$subnet_name' already exists in $region."
        else
            log_info "Creating subnet '$subnet_name' in VPC '$VPC_NETWORK_NAME' ($region)..."
            gcloud compute networks subnets create "$subnet_name" \
                --project="$PROJECT_ID" \
                --network="$VPC_NETWORK_NAME" \
                --region="$region" \
                --range="$primary_cidr"
            log_success "Subnet '$subnet_name' created successfully!"
        fi
    done
}

create_cluster() {
    local region=$1
    local zone=$2
    local cluster_suffix=$3
    local subnet_name=$4
    local dataplane_v2_flag=$5

    local cluster_name="gke-${cluster_suffix}"
    local vpc_network="projects/${PROJECT_ID}/global/networks/${VPC_NETWORK_NAME}"
    local vpc_subnet="projects/${PROJECT_ID}/regions/${region}/subnetworks/${subnet_name}"

    log_info "Creating GKE cluster '$cluster_name' in '$region' ($zone)..."

    if gcloud container clusters describe "$cluster_name" \
        --project="$PROJECT_ID" --zone="$zone" &> /dev/null; then
        log_info "Cluster '$cluster_name' already exists."
        return
    fi

    gcloud beta container clusters create "$cluster_name" \
        --project="$PROJECT_ID" \
        --zone="$zone" \
        --node-locations="$zone" \
        --cluster-version="$CLUSTER_VERSION" \
        --release-channel="$RELEASE_CHANNEL" \
        --network="$vpc_network" \
        --subnetwork="$vpc_subnet" \
        --enable-ip-alias \
        --no-enable-intra-node-visibility \
        --default-max-pods-per-node="$MAX_PODS_PER_NODE" \
        --enable-private-nodes \
        --enable-master-authorized-networks \
        --master-authorized-networks="$MASTER_AUTHORIZED_NETWORKS" \
        --no-enable-google-cloud-access \
        --enable-dns-access \
        --enable-ip-access \
        --workload-pool="${PROJECT_ID}.svc.id.goog" \
        --shielded-integrity-monitoring \
        --no-shielded-secure-boot \
        --security-posture=standard \
        --workload-vulnerability-scanning=disabled \
        --binauthz-evaluation-mode=DISABLED \
        "${dataplane_v2_flag}" \
        $(if [ "${dataplane_v2_flag}" == "--enable-dataplane-v2" ]; then echo "--enable-dataplane-v2-metrics --enable-dataplane-v2-flow-observability"; fi) \
        --num-nodes="$NUM_NODES" \
        --machine-type="$MACHINE_TYPE" \
        --disk-type="$DISK_TYPE" \
        --disk-size="$DISK_SIZE" \
        --image-type="$IMAGE_TYPE" \
        --metadata=disable-legacy-endpoints=true \
        --enable-autorepair \
        --enable-autoupgrade \
        --max-surge-upgrade="$MAX_SURGE_UPGRADE" \
        --max-unavailable-upgrade="$MAX_UNAVAILABLE_UPGRADE" \
        --logging=SYSTEM,WORKLOAD \
        --monitoring=SYSTEM,STORAGE,POD,DEPLOYMENT,STATEFULSET,DAEMONSET,HPA,CADVISOR,KUBELET,DCGM \
        --enable-managed-prometheus \
        --addons=HorizontalPodAutoscaling,HttpLoadBalancing,GcePersistentDiskCsiDriver \
        --gateway-api=standard \
        --fleet-project="$PROJECT_ID" \
        --tags="gke-cluster,private-cluster" \
        --labels="environment=lab-test,managed-by=script"

    log_success "Cluster '$cluster_name' created and registered to the fleet successfully!"
}

main() {
    check_prerequisites
    enable_apis

    # Create VPC and all 3 subnets
    create_vpc
    create_subnets

    # Create all 3 GKE clusters
    for entry in "${CLUSTERS[@]}"; do
        IFS='|' read -r region zone cluster_suffix subnet_name dataplane_v2_flag <<< "$entry"
        create_cluster "$region" "$zone" "$cluster_suffix" "$subnet_name" "$dataplane_v2_flag"
    done

    log_success "All GKE clusters created and registered successfully!"
}

main "$@"
