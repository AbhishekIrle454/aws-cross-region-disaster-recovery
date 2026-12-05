#!/bin/bash
set -euo pipefail

source "$(dirname "$0")/config.env"
LOG_FILE="$(dirname "$0")/logs/dr_backup_$(date +%F).log"

log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" | tee -a "$LOG_FILE"
}

send_email() {
    local SUBJECT="$1"
    local BODY="$2"
    if [[ -n "${ALERT_EMAIL:-}" ]] && command -v msmtp >/dev/null 2>&1; then
        printf "To: %s\nSubject: %s\n\n%s\n" "$ALERT_EMAIL" "$SUBJECT" "$BODY" | msmtp "$ALERT_EMAIL" || true
    fi
}

trap 'send_email "[ALERT] AWS DR Backup FAILED" "Backup failed at $(date). Check logs: $LOG_FILE"' ERR

log "=== Starting Multi-Instance DR Backup, Replication & Retention ==="

INSTANCE_IDS=$(aws ec2 describe-instances \
    --region "$PRIMARY_REGION" \
    --filters "Name=tag:${TAG_KEY},Values=${TAG_VALUE}" "Name=instance-state-name,Values=running" \
    --query "Reservations[].Instances[].InstanceId" \
    --output text)

if [[ -z "$INSTANCE_IDS" ]]; then
    log "ERROR: Koi running instance nahi mila."
    exit 1
fi

declare -A DR_SNAP_MAP
SUMMARY_LINES=""
DELETED_COUNT=0

for INST_ID in $INSTANCE_IDS; do
    INST_NAME=$(aws ec2 describe-instances \
        --region "$PRIMARY_REGION" \
        --instance-ids "$INST_ID" \
        --query "Reservations[0].Instances[0].Tags[?Key=='Name'].Value | [0]" \
        --output text)
    [[ "$INST_NAME" == "None" || -z "$INST_NAME" ]] && INST_NAME="$INST_ID"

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

    DESC="DR-${INST_NAME}-$(date +%Y%m%d-%H%M)"
    SNAP_ID=$(aws ec2 create-snapshot \
        --region "$PRIMARY_REGION" \
        --volume-id "$VOLUME_ID" \
        --description "$DESC" \
        --tag-specifications "ResourceType=snapshot,Tags=[{Key=Name,Value=$DESC},{Key=SourceInstanceId,Value=$INST_ID},{Key=SourceName,Value=$INST_NAME},{Key=RootDevice,Value=$ROOT_DEVICE},{Key=DR-Managed,Value=true}]" \
        --query "SnapshotId" \
        --output text)

    log "[$INST_NAME] Primary Snapshot: $SNAP_ID. Waiting..."
    aws ec2 wait snapshot-completed --region "$PRIMARY_REGION" --snapshot-ids "$SNAP_ID"

    DR_SNAP_ID=$(aws ec2 copy-snapshot \
        --region "$DR_REGION" \
        --source-region "$PRIMARY_REGION" \
        --source-snapshot-id "$SNAP_ID" \
        --description "Replica-$DESC" \
        --tag-specifications "ResourceType=snapshot,Tags=[{Key=Name,Value=DR-Replica-$DESC},{Key=SourceInstanceId,Value=$INST_ID},{Key=SourceName,Value=$INST_NAME},{Key=RootDevice,Value=$ROOT_DEVICE},{Key=DR-Ready,Value=true},{Key=DR-Managed,Value=true}]" \
        --query "SnapshotId" \
        --output text)

    log "[$INST_NAME] Replicating to $DR_REGION -> $DR_SNAP_ID"
    DR_SNAP_MAP["$INST_NAME"]="$DR_SNAP_ID"
    SUMMARY_LINES="${SUMMARY_LINES}\n- ${INST_NAME} -> DR Snapshot: ${DR_SNAP_ID}"

    # Purane snapshots delete karna (Sirf latest RETENTION_COUNT rakhna)
    for REG in "$PRIMARY_REGION" "$DR_REGION"; do
        ALL_SNAPS=$(aws ec2 describe-snapshots \
            --region "$REG" \
            --owner-ids self \
            --filters "Name=tag:DR-Managed,Values=true" "Name=tag:SourceInstanceId,Values=${INST_ID}" "Name=status,Values=completed" \
            --query "Snapshots | sort_by(@, &StartTime) | [*].SnapshotId" \
            --output text)

        SNAP_ARRAY=($ALL_SNAPS)
        TOTAL=${#SNAP_ARRAY[@]}

        if (( TOTAL > RETENTION_COUNT )); then
            TO_DELETE=$(( TOTAL - RETENTION_COUNT ))
            for (( i=0; i<TO_DELETE; i++ )); do
                OLD_SNAP="${SNAP_ARRAY[$i]}"
                log "[$INST_NAME] Deleting old snapshot in $REG: $OLD_SNAP"
                aws ec2 delete-snapshot --region "$REG" --snapshot-id "$OLD_SNAP"
                DELETED_COUNT=$((DELETED_COUNT + 1))
            done
        fi
    done
done

for INST_NAME in "${!DR_SNAP_MAP[@]}"; do
    SNAP="${DR_SNAP_MAP[$INST_NAME]}"
    aws ec2 wait snapshot-completed --region "$DR_REGION" --snapshot-ids "$SNAP"
done

log "=== BACKUP, REPLICATION & RETENTION COMPLETE! ==="

EMAIL_BODY=$(printf "AWS DR Backup & Replication Completed.\n\nProtected Instances:%b\n\nRetention Summary:\n- Kept latest %s snapshots per region\n- Deleted %s old snapshot(s)" "$SUMMARY_LINES" "$RETENTION_COUNT" "$DELETED_COUNT")
send_email "[SUCCESS] AWS DR Backup & Retention Report" "$EMAIL_BODY"
