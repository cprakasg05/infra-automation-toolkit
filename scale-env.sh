#!/bin/bash
# ==========================================
# scale-env.sh
# Dynamically scales a production-style AWS + Kubernetes environment
# (RDS, ElastiCache, EKS node groups, and HPAs) between three capacity
# profiles: minimal, half, and prod.
#
# Configure your actual resource identifiers in config.env (not committed).
# See config.env.example for the expected variables.
# ==========================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [ -f "$SCRIPT_DIR/config.env" ]; then
  source "$SCRIPT_DIR/config.env"
else
  echo "Missing config.env. Copy config.env.example to config.env and fill in your values."
  exit 1
fi

# ==========================================
# Capacity Definitions
# ==========================================
# MINIMAL State
MIN_RDS="db.t4g.medium"
MIN_CACHE="cache.t2.medium"
MIN_PHP_CACHE="cache.t2.medium"
MIN_NODES=1
MIN_NODES_MAX=1
MIN_POD_STOREFRONT=1
MIN_POD_RENDERTRON=1
MIN_HPA_NEXT_MIN=1
MIN_HPA_NEXT_MAX=1
MIN_HPA_PHP_MIN=1
MIN_HPA_PHP_MAX=1

# HALF PROD State
HALF_RDS="db.m6g.2xlarge"
HALF_CACHE="cache.r5.2xlarge"
HALF_PHP_CACHE="cache.m5.large"
HALF_NODES=2
HALF_NODES_MAX=4
HALF_POD_STOREFRONT=2
HALF_POD_RENDERTRON=1
HALF_HPA_NEXT_MIN=4
HALF_HPA_NEXT_MAX=15
HALF_HPA_PHP_MIN=2
HALF_HPA_PHP_MAX=4

# PROD State
PROD_RDS="db.m6g.4xlarge"
PROD_CACHE="cache.r5.2xlarge"
PROD_PHP_CACHE="cache.r5.large"
PROD_NODES=3
PROD_NODES_MAX=8
PROD_POD_STOREFRONT=3
PROD_POD_RENDERTRON=1
PROD_HPA_NEXT_MIN=7
PROD_HPA_NEXT_MAX=30
PROD_HPA_PHP_MIN=3
PROD_HPA_PHP_MAX=15

# ==========================================
# Helper Functions
# ==========================================
scale_rds() {
  local target_class=$1
  echo "Checking RDS instance state..."

  local rds_info=$(aws rds describe-db-instances \
    --db-instance-identifier "$RDS_INSTANCE_ID" \
    --query 'DBInstances[0].[DBInstanceClass, DBInstanceStatus]' \
    --output text 2>/dev/null)

  read current_class current_status <<< "$rds_info"

  if [ "$current_status" == "modifying" ]; then
    echo "  ⏳ WARNING: RDS is currently in a 'modifying' state. Skipping API call to prevent errors."
    return 1
  elif [ "$current_class" == "$target_class" ]; then
    echo "  ✅ RDS is already at $target_class. Skipping."
  else
    echo "  🔄 Scaling RDS from $current_class to $target_class..."
    aws rds modify-db-instance \
      --db-instance-identifier "$RDS_INSTANCE_ID" \
      --db-instance-class "$target_class" \
      --apply-immediately > /dev/null
  fi
}

scale_cache() {
  local target_class=$1
  local cluster_id=${2:-$CACHE_CLUSTER_ID}
  echo "Checking ElastiCache instance state for $cluster_id..."

  local cache_info=$(aws elasticache describe-cache-clusters \
    --cache-cluster-id "$cluster_id" \
    --query 'CacheClusters[0].[CacheNodeType, CacheClusterStatus]' \
    --output text 2>/dev/null)

  read current_class current_status <<< "$cache_info"

  if [ "$current_status" == "modifying" ]; then
    echo "  ⏳ WARNING: ElastiCache ($cluster_id) is currently in a 'modifying' state. Skipping API call to prevent errors."
    return 1
  elif [ "$current_class" == "$target_class" ]; then
    echo "  ✅ ElastiCache ($cluster_id) is already at $target_class. Skipping."
  else
    echo "  🔄 Scaling ElastiCache ($cluster_id) from $current_class to $target_class..."
    aws elasticache modify-cache-cluster \
      --cache-cluster-id "$cluster_id" \
      --cache-node-type "$target_class" \
      --apply-immediately > /dev/null
  fi
}

scale_both_caches() {
  local next_class=$1
  local php_class=$2
  scale_cache "$next_class" "$CACHE_CLUSTER_ID"
  scale_cache "$php_class" "$PHP_CACHE_CLUSTER_ID"
}

scale_asg() {
  local desired=$1
  local max=$2

  echo "Locating Auto Scaling Group with prefix: $ASG_PREFIX..."
  SCALING_GROUP_NAME=$(aws autoscaling describe-auto-scaling-groups \
    --query "AutoScalingGroups[?starts_with(AutoScalingGroupName, '${ASG_PREFIX}')].AutoScalingGroupName" \
    --output text)

  if [ -z "$SCALING_GROUP_NAME" ] || [ "$SCALING_GROUP_NAME" == "None" ]; then
    echo "  ❌ Error: Could not find an ASG matching the prefix."
    return 1
  fi

  echo "Scaling ASG ($SCALING_GROUP_NAME) to desired=$desired, min=$desired, max=$max..."
  aws autoscaling update-auto-scaling-group \
    --auto-scaling-group-name "$SCALING_GROUP_NAME" \
    --desired-capacity "$desired" \
    --min-size "$desired" \
    --max-size "$max"
}

scale_k8s() {
  local sf=$1
  local ren=$2
  local nxt_min=$3
  local nxt_max=$4
  local php_min=$5
  local php_max=$6

  echo "Validating HPAs exist..."

  if ! kubectl get hpa "$DEP_NEXT" -n "$K8S_NAMESPACE" > /dev/null 2>&1; then
    echo "  ⚠️ Next HPA missing! Recreating from $NEXT_HPA_YAML..."
    kubectl apply -f "$NEXT_HPA_YAML"
    sleep 2
  fi

  if ! kubectl get hpa "$DEP_PHPFPM" -n "$K8S_NAMESPACE" > /dev/null 2>&1; then
    echo "  ⚠️ PHPFPM HPA missing! Recreating from $PHP_HPA_YAML..."
    kubectl apply -f "$PHP_HPA_YAML"
    sleep 2
  fi

  echo "Patching HPAs to force scale for Next and PHP-FPM..."
  kubectl patch hpa "$DEP_NEXT" -n "$K8S_NAMESPACE" -p '{"spec":{"minReplicas": '$nxt_min', "maxReplicas": '$nxt_max'}}' 2>/dev/null
  kubectl patch hpa "$DEP_PHPFPM" -n "$K8S_NAMESPACE" -p '{"spec":{"minReplicas": '$php_min', "maxReplicas": '$php_max'}}' 2>/dev/null

  echo "Scaling static deployments..."
  kubectl scale deployment "$DEP_STOREFRONT" --replicas=$sf -n "$K8S_NAMESPACE"
  kubectl scale deployment "$DEP_RENDERTRON" --replicas=$ren -n "$K8S_NAMESPACE"
}

# ==========================================
# Execution Logic
# ==========================================
STATE=$1

if [ -z "$STATE" ]; then
  echo "Usage: $0 {minimal|half|prod|status}"
  exit 1
fi

case "$STATE" in
  minimal)
    echo "====================================="
    echo "⬇️  SCALING DOWN TO MINIMAL CAPACITY"
    echo "====================================="
    scale_k8s $MIN_POD_STOREFRONT $MIN_POD_RENDERTRON $MIN_HPA_NEXT_MIN $MIN_HPA_NEXT_MAX $MIN_HPA_PHP_MIN $MIN_HPA_PHP_MAX
    scale_asg $MIN_NODES $MIN_NODES_MAX
    scale_rds "$MIN_RDS"
    scale_both_caches "$MIN_CACHE" "$MIN_PHP_CACHE"
    echo "Done. Environment scaling initiated. Run './scale-env.sh status' to monitor."
    ;;

  half)
    echo "====================================="
    echo "▶️  SCALING TO HALF PROD CAPACITY"
    echo "====================================="
    scale_rds "$HALF_RDS"
    scale_both_caches "$HALF_CACHE" "$HALF_PHP_CACHE"
    scale_asg $HALF_NODES $HALF_NODES_MAX
    scale_k8s $HALF_POD_STOREFRONT $HALF_POD_RENDERTRON $HALF_HPA_NEXT_MIN $HALF_HPA_NEXT_MAX $HALF_HPA_PHP_MIN $HALF_HPA_PHP_MAX
    echo "Done. Environment scaling initiated. Run './scale-env.sh status' to monitor."
    ;;

  prod)
    echo "====================================="
    echo "⬆️  SCALING UP TO PROD CAPACITY"
    echo "====================================="
    scale_rds "$PROD_RDS"
    scale_both_caches "$PROD_CACHE" "$PROD_PHP_CACHE"
    scale_asg $PROD_NODES $PROD_NODES_MAX
    scale_k8s $PROD_POD_STOREFRONT $PROD_POD_RENDERTRON $PROD_HPA_NEXT_MIN $PROD_HPA_NEXT_MAX $PROD_HPA_PHP_MIN $PROD_HPA_PHP_MAX
    echo "Done. Environment restoring to full Prod limits. Run './scale-env.sh status' to monitor."
    ;;

  status)
    while true; do
      clear
      echo "====================================="
      echo "🔍 ENVIRONMENT STATUS REPORT"
      echo "====================================="

      echo -e "\n--- Kubernetes Nodes ---"
      kubectl get nodes

      echo -e "\n--- Auto Scaling Group ---"
      SCALING_GROUP_NAME=$(aws autoscaling describe-auto-scaling-groups \
        --query "AutoScalingGroups[?starts_with(AutoScalingGroupName, '${ASG_PREFIX}')].AutoScalingGroupName" \
        --output text 2>/dev/null)

      if [ -n "$SCALING_GROUP_NAME" ] && [ "$SCALING_GROUP_NAME" != "None" ]; then
        ASG_INFO=$(aws autoscaling describe-auto-scaling-groups \
          --auto-scaling-group-names "$SCALING_GROUP_NAME" \
          --query "AutoScalingGroups[0].[DesiredCapacity, MinSize, MaxSize]" \
          --output text 2>/dev/null)
        read ASG_DESIRED ASG_MIN ASG_MAX <<< "$ASG_INFO"
        echo "Name: $SCALING_GROUP_NAME"
        echo "Capacity: Desired=$ASG_DESIRED | Min=$ASG_MIN | Max=$ASG_MAX"
      else
        echo "ASG: Not found using prefix '$ASG_PREFIX'"
      fi

      echo -e "\n--- Kubernetes Pods ($K8S_NAMESPACE) ---"
      kubectl get pods -n "$K8S_NAMESPACE"

      CURRENT_SF_PODS=$(kubectl get deployment "$DEP_STOREFRONT" -n "$K8S_NAMESPACE" -o=jsonpath='{.spec.replicas}' 2>/dev/null)
      NEXT_HPA_MAX=$(kubectl get hpa "$DEP_NEXT" -n "$K8S_NAMESPACE" -o=jsonpath='{.spec.maxReplicas}' 2>/dev/null)
      PHP_HPA_MAX=$(kubectl get hpa "$DEP_PHPFPM" -n "$K8S_NAMESPACE" -o=jsonpath='{.spec.maxReplicas}' 2>/dev/null)

      echo -e "\n--- Databases ---"
      RDS_INFO=$(aws rds describe-db-instances \
        --db-instance-identifier "$RDS_INSTANCE_ID" \
        --query 'DBInstances[0].[DBInstanceClass, DBInstanceStatus]' \
        --output text 2>/dev/null)
      read RDS_CLASS RDS_STATE <<< "$RDS_INFO"
      echo "RDS ($RDS_INSTANCE_ID): ${RDS_CLASS:-Unknown} (State: ${RDS_STATE:-Unknown})"

      CURRENT_CACHE=$(aws elasticache describe-cache-clusters \
        --cache-cluster-id "$CACHE_CLUSTER_ID" \
        --query 'CacheClusters[0].[CacheNodeType, CacheClusterStatus]' \
        --output text 2>/dev/null)
      read CACHE_CLASS CACHE_STATE <<< "$CURRENT_CACHE"
      echo "ElastiCache-Next ($CACHE_CLUSTER_ID): ${CACHE_CLASS:-Unknown} (State: ${CACHE_STATE:-Unknown})"

      CURRENT_PHP_CACHE=$(aws elasticache describe-cache-clusters \
        --cache-cluster-id "$PHP_CACHE_CLUSTER_ID" \
        --query 'CacheClusters[0].[CacheNodeType, CacheClusterStatus]' \
        --output text 2>/dev/null)
      read PHP_CACHE_CLASS PHP_CACHE_STATE <<< "$CURRENT_PHP_CACHE"
      echo "ElastiCache-PHP ($PHP_CACHE_CLUSTER_ID): ${PHP_CACHE_CLASS:-Unknown} (State: ${PHP_CACHE_STATE:-Unknown})"

      echo -e "\n====================================="
      echo "📊 OVERALL ENVIRONMENT STATE"
      echo "====================================="

      ASG_DESIRED=${ASG_DESIRED:-0}
      CURRENT_SF_PODS=${CURRENT_SF_PODS:-0}
      NEXT_HPA_MAX=${NEXT_HPA_MAX:-0}
      PHP_HPA_MAX=${PHP_HPA_MAX:-0}

      if [ "$RDS_CLASS" == "$MIN_RDS" ] && [ "$CACHE_CLASS" == "$MIN_CACHE" ] && [ "$PHP_CACHE_CLASS" == "$MIN_CACHE" ] && [ "$ASG_DESIRED" == "$MIN_NODES" ] && [ "$CURRENT_SF_PODS" == "$MIN_POD_STOREFRONT" ] && [ "$NEXT_HPA_MAX" == "$MIN_HPA_NEXT_MAX" ] && [ "$PHP_HPA_MAX" == "$MIN_HPA_PHP_MAX" ]; then
        echo "   🟢 STATE: MINIMAL CAPACITY"
      elif [ "$RDS_CLASS" == "$HALF_RDS" ] && [ "$CACHE_CLASS" == "$HALF_CACHE" ] && [ "$PHP_CACHE_CLASS" == "$HALF_CACHE" ] && [ "$ASG_DESIRED" == "$HALF_NODES" ] && [ "$CURRENT_SF_PODS" == "$HALF_POD_STOREFRONT" ] && [ "$NEXT_HPA_MAX" == "$HALF_HPA_NEXT_MAX" ] && [ "$PHP_HPA_MAX" == "$HALF_HPA_PHP_MAX" ]; then
        echo "   🟡 STATE: HALF PROD CAPACITY"
      elif [ "$RDS_CLASS" == "$PROD_RDS" ] && [ "$CACHE_CLASS" == "$PROD_CACHE" ] && [ "$PHP_CACHE_CLASS" == "$PROD_CACHE" ] && [ "$ASG_DESIRED" == "$PROD_NODES" ] && [ "$CURRENT_SF_PODS" == "$PROD_POD_STOREFRONT" ] && [ "$NEXT_HPA_MAX" == "$PROD_HPA_NEXT_MAX" ] && [ "$PHP_HPA_MAX" == "$PROD_HPA_PHP_MAX" ]; then
        echo "   🔵 STATE: FULL PROD CAPACITY"
      else
        echo "   🟠 STATE: MIXED / TRANSITIONING"
        echo "   (Metrics do not match a single predefined profile.)"
      fi
      echo "====================================="

      if [[ "$RDS_STATE" != "modifying" && "$CACHE_STATE" != "modifying" && "$PHP_CACHE_STATE" != "modifying" ]]; then
         echo -e "\n✅ Stable state reached. Exiting monitoring mode."
         break
      fi

      echo -e "\n⏳ AWS resources still modifying... refreshing in 20s. (Press Ctrl+C to exit)"
      sleep 20
    done
    ;;

  *)
    echo "Invalid argument. Please use 'minimal', 'half', 'prod', or 'status'."
    exit 1
    ;;
esac
