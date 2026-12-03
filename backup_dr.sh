#!/bin/bash
set -euo pipefail

source "$(dirname "$0")/config.env"
LOG_FILE="$(dirname "$0")/logs/dr_backup_$(date +%F).log"

log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" | tee -a "$LOG_FILE"
}

log "=== Starting Multi-Instance DR Backup & Replication ==="

# 1. Sabhi running instances ki list nikalna jinpar DR-Enabled=true tag hai
INSTANCE_IDS=$(aws ec2 describe-instances \
    --region "$PRIMARY_REGION" \
    --filters "Name=tag:${TAG_KEY},Values=${TAG_VALUE}" "Name=instance-state-name,Values=running" \
    --query "Reservations[].Instances[].InstanceId" \
    --output text)

if [[ -z "$INSTANCE_IDS" ]]; then
    log "ERROR: Koi bhi running instance nahi mila tag ${TAG_KEY}=${TAG_VALUE} ke saath."
    exit 1
fi

log "Target Instances Found: $INSTANCE_IDS"

declare -A DR_SNAP_MAP

# 2. Har ek instance ke liye loop chalana
for INST_ID in $INSTANCE_IDS; do
    INST_NAME=$(aws ec2 describe-instances \
        --region "$PRIMARY_REGION" \
        --instance-ids "$INST_ID" \
        --query "Reservations[0].Instances[0].Tags[?Key=='Name'].Value | [0]" \
        --output text)
    [[ "$INST_NAME" == "None" || -z "$INST_NAME" ]] && INST_NAME="$INST_ID"

    # Root Device Name (/dev/sda1 ya /dev/xvda) aur Volume ID dynamically fetch karna
    ROOT_DEVICE=$(aws ec2 describe-instances \
        --region "$PRIMARY_REGION" \
        --instance-ids "$INST_ID" \
        --query "Reservations[0].Instances[0].RootDeviceName" \
        --output text)

    VOLUME_ID=$(aws ec2 describe-instances \
        --region "$PRIMARY_REGION" \
        --instance-ids "$INST_ID" \
        --query "Reservations[0].Instances[0].BlockDeviceMappings[?DeviceName=='${ROOT_DEVICE}'].Ebs.VolumeId | [0]" \
        --output text)

    log "[$INST_NAME | $INST_ID] Root Device: $ROOT_DEVICE | Volume: $VOLUME_ID"

    DESC="DR-${INST_NAME}-$(date +%Y%m%d-%H%M)"
    SNAP_ID=$(aws ec2 create-snapshot \
        --region "$PRIMARY_REGION" \
        --volume-id "$VOLUME_ID" \
        --description "$DESC" \
        --tag-specifications "ResourceType=snapshot,Tags=[{Key=Name,Value=$DESC},{Key=SourceInstanceId,Value=$INST_ID},{Key=SourceName,Value=$INST_NAME},{Key=RootDevice,Value=$ROOT_DEVICE},{Key=DR-Managed,Value=true}]" \
        --query "SnapshotId" \
        --output text)

    log "[$INST_NAME] Primary Snapshot created: $SNAP_ID. Waiting..."
    aws ec2 wait snapshot-completed --region "$PRIMARY_REGION" --snapshot-ids "$SNAP_ID"

    # Secondary Region (Singapore) mein metadata tags ke saath copy karna
    DR_SNAP_ID=$(aws ec2 copy-snapshot \
        --region "$DR_REGION" \
        --source-region "$PRIMARY_REGION" \
        --source-snapshot-id "$SNAP_ID" \
        --description "Replica-$DESC" \
        --tag-specifications "ResourceType=snapshot,Tags=[{Key=Name,Value=DR-Replica-$DESC},{Key=SourceInstanceId,Value=$INST_ID},{Key=SourceName,Value=$INST_NAME},{Key=RootDevice,Value=$ROOT_DEVICE},{Key=DR-Ready,Value=true},{Key=DR-Managed,Value=true}]" \
        --query "SnapshotId" \
        --output text)

    log "[$INST_NAME] Replicating to $DR_REGION -> DR Snapshot: $DR_SNAP_ID"
    DR_SNAP_MAP["$INST_NAME"]="$DR_SNAP_ID"
done

# 3. Sabhi DR snapshots ke complete hone ka wait karna
for INST_NAME in "${!DR_SNAP_MAP[@]}"; do
    SNAP="${DR_SNAP_MAP[$INST_NAME]}"
    log "Waiting for $INST_NAME replica ($SNAP) to finish in $DR_REGION..."
    aws ec2 wait snapshot-completed --region "$DR_REGION" --snapshot-ids "$SNAP"
    log "[$INST_NAME] Replication Verified!"
done

log "=== ALL INSTANCES REPLICATED SUCCESSFULLY! ==="
