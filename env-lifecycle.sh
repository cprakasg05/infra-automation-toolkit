#!/bin/bash
# ==========================================
# env-lifecycle.sh
#
# Manages the full lifecycle of non-production / performance-test
# environments: spins them up (half-prod capacity, for load testing)
# or shuts them down to zero afterward.
#
# For each target environment, this script:
#   - Runs an Ansible playbook to start/stop scheduled jobs
#   - Scales Kubernetes deployments up or down
#   - Cleans up Completed/Evicted/Error pods (on shutdown)
#   - Saves deployment replica counts and ASG sizing (on shutdown)
#   - Starts/stops the environment's RDS instance
#   - Resizes the shared EKS node group ASG
#
# Configure ENV_GROUP_MAP and ENV_RDS_MAP in config.env (not committed).
# ==========================================

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [ -f "$SCRIPT_DIR/config.env" ]; then
  source "$SCRIPT_DIR/config.env"
else
  echo "Missing config.env. Copy config.env.example to config.env and fill in your values."
  exit 1
fi

ACTION=$1   # "up" or "down"

if [[ "$ACTION" != "up" && "$ACTION" != "down" ]]; then
  echo "Usage: $0 {up|down}"
  exit 1
fi

# ==========================================
# Collect target environments interactively
# ==========================================
declare -A env_branch_map

echo "=== Enter environment and branch details ==="
echo "Type 'done' when finished."

while true; do
  read -p "Enter environment namespace: " env
  [[ "$env" == "done" ]] && break
  read -p "Enter branch name for $env (default: $DEFAULT_BRANCH): " branch
  branch="${branch:-$DEFAULT_BRANCH}"
  env_branch_map["$env"]="$branch"
done

if [ ${#env_branch_map[@]} -eq 0 ]; then
  echo "No environments entered. Exiting."
  exit 1
fi

# ==========================================
# Collect ASG sizing
# ==========================================
if [[ "$ACTION" == "down" ]]; then
  read -p "Enter desired capacity for Auto Scaling Group [default: ${SHUTDOWN_ASG_DESIRED}]: " desired
  read -p "Enter minimum size for Auto Scaling Group [default: ${SHUTDOWN_ASG_MIN}]: " min
  read -p "Enter maximum size for Auto Scaling Group [default: ${SHUTDOWN_ASG_MAX}]: " max
  desired="${desired:-$SHUTDOWN_ASG_DESIRED}"
  min="${min:-$SHUTDOWN_ASG_MIN}"
  max="${max:-$SHUTDOWN_ASG_MAX}"
else
  read -p "Enter desired capacity for Auto Scaling Group [default: ${STARTUP_ASG_DESIRED}]: " desired
  read -p "Enter minimum size for Auto Scaling Group [default: ${STARTUP_ASG_MIN}]: " min
  read -p "Enter maximum size for Auto Scaling Group [default: ${STARTUP_ASG_MAX}]: " max
  desired="${desired:-$STARTUP_ASG_DESIRED}"
  min="${min:-$STARTUP_ASG_MIN}"
  max="${max:-$STARTUP_ASG_MAX}"
fi

echo -e "\nSummary:"
for env in "${!env_branch_map[@]}"; do
  echo "Environment: $env, Branch: ${env_branch_map[$env]}"
done
echo "ASG desired=$desired, min=$min, max=$max"

read -p "Proceed with $ACTION? (yes/no): " confirm
if [[ "$confirm" != "yes" ]]; then
  echo "Aborting."
  exit 0
fi

# ==========================================
# Locate the shared EKS node group ASG
# ==========================================
SCALING_GROUP_NAME=$(aws autoscaling describe-auto-scaling-groups \
  --query "AutoScalingGroups[?starts_with(AutoScalingGroupName, \`${ASG_PREFIX}\`)].AutoScalingGroupName" \
  --output text)

if [ -z "$SCALING_GROUP_NAME" ] || [ "$SCALING_GROUP_NAME" == "None" ]; then
  echo "❌ Error: Could not find an ASG matching prefix '$ASG_PREFIX'."
  exit 1
fi

timestamp=$(date +%d%m%Y_%H%M%S)
backup_dir="/tmp/env_backups_${timestamp}"
mkdir -p "$backup_dir"

# ==========================================
# Per-environment actions
# ==========================================
for env in "${!env_branch_map[@]}"; do
  branch="${env_branch_map[$env]}"

  # Look up which Ansible inventory group this environment belongs to
  group="${ENV_GROUP_MAP[$env]:-}"
  if [[ -z "$group" ]]; then
    echo "⚠️  No inventory group mapping found for '$env' in ENV_GROUP_MAP. Skipping playbook run."
  else
    if [[ "$ACTION" == "down" ]]; then
      playbook="cron-stop.yml"
    else
      playbook="cron-start.yml"
    fi

    echo "Running playbook '$playbook' for $env (branch: $branch, group: $group)"
    export RUN_PLAYBOOK_BRANCH="$branch"
    run-playbook -i "${PLAYBOOK_BASE_PATH}/${group}/${env}" "$playbook"
  fi

  if [[ "$ACTION" == "down" ]]; then
    echo "Saving deployment replica counts for $env"
    kubectl get deployment -n "$env" \
      -o=jsonpath='{range .items[*]}{.metadata.name}{"="}{.spec.replicas}{"\n"}{end}' \
      > "$backup_dir/deployments_${env}_${timestamp}.txt"

    echo "Scaling down all deployments in namespace: $env"
    kubectl scale deployment --all -n "$env" --replicas=0

    echo "--- Cleaning up Completed/Evicted/Error pods in $env ---"
    for state in Completed Evicted Error; do
      pods=$(kubectl get po -n "$env" 2>/dev/null | awk -v s="$state" '$0 ~ s {print $1}')
      if [[ -n "$pods" ]]; then
        kubectl delete po -n "$env" $pods 2>/dev/null
      fi
    done

    echo "--- Final pod status in $env ---"
    kubectl get po -n "$env"

  else
    # Bring the environment back up using its defined replica targets,
    # falling back to a generic default if not specified.
    echo "Scaling up deployments in namespace: $env"
    profile="${ENV_SCALE_PROFILE[$env]:-$DEFAULT_SCALE_PROFILE}"
    # profile format: "deployment1=replicas,deployment2=replicas,..."
    IFS=',' read -ra pairs <<< "$profile"
    for pair in "${pairs[@]}"; do
      dep="${pair%%=*}"
      reps="${pair##*=}"
      kubectl scale --replicas="$reps" "deploy/$dep" -n "$env"
    done
  fi
done

# ==========================================
# Resize the shared EKS node group ASG
# ==========================================
if [[ "$ACTION" == "down" ]]; then
  echo "Saving current ASG sizing..."
  echo -e "${desired}\t${min}\t${max}" > "$backup_dir/asg_size_${timestamp}.txt"
fi

echo "Scaling ASG ($SCALING_GROUP_NAME) to desired=$desired, min=$min, max=$max"
aws autoscaling update-auto-scaling-group \
  --auto-scaling-group-name "$SCALING_GROUP_NAME" \
  --desired-capacity "$desired" \
  --min-size "$min" \
  --max-size "$max"

# ==========================================
# Start/stop RDS instances for targeted environments
# ==========================================
echo -e "\n=== ${ACTION^^} RDS instances for targeted environments ==="
for env in "${!env_branch_map[@]}"; do
  rds_id="${ENV_RDS_MAP[$env]:-}"
  if [[ -n "$rds_id" ]]; then
    if [[ "$ACTION" == "down" ]]; then
      echo "Stopping RDS instance: $rds_id for environment: $env"
      aws rds stop-db-instance --db-instance-identifier "$rds_id" --no-cli-pager --no-cli-auto-prompt
    else
      echo "Starting RDS instance: $rds_id for environment: $env"
      aws rds start-db-instance --db-instance-identifier "$rds_id" --no-cli-pager --no-cli-auto-prompt
    fi
  else
    echo "No RDS mapping found for $env. Skipping."
  fi
done

echo -e "\n=== Final status ==="
kubectl get nodes
kubectl get pods -A

echo -e "\nEnvironments processed (${ACTION}): ${!env_branch_map[@]}"
echo "All tasks completed successfully."
