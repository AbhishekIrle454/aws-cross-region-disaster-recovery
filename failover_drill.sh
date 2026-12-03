#!/bin/bash
set -euo pipefail

source "$(dirname "$0")/config.env"
LOG_FILE="$(dirname "$0")/logs/dr_failover_$(date +%F).log"
START_TIME=$(date +%s)

log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" | tee -a "$LOG_FILE"
}

log "=== INITIATING ONE-CLICK DISASTER RECOVERY DRILL ==="

LATEST_SNAP=$(aws ec2 describe-snapshots \
    --region "$DR_REGION" \
    --owner-ids self \
    --filters "Name=tag:DR-Ready,Values=true" "Name=status,Values=completed" \
    --query "Snapshots | sort_by(@, &StartTime) | [-1].SnapshotId" \
    --output text)

if [[ "$LATEST_SNAP" == "None" || -z "$LATEST_SNAP" ]]; then
    log "ERROR: DR Region mein koi valid snapshot nahi mila. Pehle backup_dr.sh chalayein."
    exit 1
fi

log "Found Latest DR Snapshot in $DR_REGION: $LATEST_SNAP"

AMI_NAME="DR-Recovery-AMI-$(date +%Y%m%d-%H%M%S)"
AMI_ID=$(aws ec2 register-image \
    --region "$DR_REGION" \
    --name "$AMI_NAME" \
    --architecture x86_64 \
    --virtualization-type hvm \
    --root-device-name /dev/sda1 \
    --ena-support \
    --block-device-mappings "DeviceName=/dev/sda1,Ebs={SnapshotId=$LATEST_SNAP,VolumeType=gp3,DeleteOnTermination=true}" \
    --query "ImageId" \
    --output text)

aws ec2 create-tags --region "$DR_REGION" --resources "$AMI_ID" --tags Key=DR-Managed,Value=true
log "Registered Recovery AMI: $AMI_ID"

NEW_INSTANCE_ID=$(aws ec2 run-instances \
    --region "$DR_REGION" \
    --image-id "$AMI_ID" \
    --instance-type "$DR_INSTANCE_TYPE" \
    --key-name "$DR_KEY_NAME" \
    --security-group-ids "$DR_SECURITY_GROUP_ID" \
    --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=DR-Failover-Server},{Key=DR-Managed,Value=true}]" \
    --query "Instances[0].InstanceId" \
    --output text)

log "Launching Failover Instance: $NEW_INSTANCE_ID. Waiting for running state..."
aws ec2 wait instance-running --region "$DR_REGION" --instance-ids "$NEW_INSTANCE_ID"

PUBLIC_IP=$(aws ec2 describe-instances \
    --region "$DR_REGION" \
    --instance-ids "$NEW_INSTANCE_ID" \
    --query "Reservations[0].Instances[0].PublicIpAddress" \
    --output text)

log "Failover Server is UP! Public IP: $PUBLIC_IP"

log "Running HTTP Health Check on http://$PUBLIC_IP ..."
for i in {1..12}; do
    if curl -s --max-time 5 "http://$PUBLIC_IP" | grep -q "Mumbai Production Server"; then
        END_TIME=$(date +%s)
        RTO=$((END_TIME - START_TIME))
        log "=== HEALTH CHECK PASSED! App is live at http://$PUBLIC_IP ==="
        log "=== Measured Recovery Time Objective (RTO): ${RTO} seconds ==="
        exit 0
    fi
    log "Waiting for Nginx service to boot (Attempt $i/12)..."
    sleep 10
done

log "WARNING: Instance running hai par HTTP health check timeout ho gaya."
