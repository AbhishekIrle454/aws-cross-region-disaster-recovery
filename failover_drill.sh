#!/bin/bash
set -euo pipefail

source "$(dirname "$0")/config.env"
LOG_FILE="$(dirname "$0")/logs/dr_failover_$(date +%F).log"
START_TIME=$(date +%s)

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

trap 'send_email "[ALERT] AWS DR Failover Drill FAILED" "Failover failed at $(date). Check logs: $LOG_FILE"' ERR

log "=== INITIATING DISASTER RECOVERY DRILL ==="

SOURCE_INSTANCES=$(aws ec2 describe-snapshots \
    --region "$DR_REGION" \
    --owner-ids self \
    --filters "Name=tag:DR-Ready,Values=true" "Name=status,Values=completed" \
    --query "Snapshots[].Tags[?Key=='SourceInstanceId'].Value[]" \
    --output text | tr '\t' '\n' | sort -u)

if [[ -z "$SOURCE_INSTANCES" ]]; then
    log "ERROR: DR Region mein koi snapshot nahi mila. Pehle ./backup_dr.sh chalayein."
    exit 1
fi

declare -A RECOVERED_IPS
RECOVERY_SUMMARY=""

for SRC_ID in $SOURCE_INSTANCES; do
    LATEST_SNAP=$(aws ec2 describe-snapshots \
        --region "$DR_REGION" \
        --owner-ids self \
        --filters "Name=tag:DR-Ready,Values=true" "Name=tag:SourceInstanceId,Values=${SRC_ID}" "Name=status,Values=completed" \
        --query "Snapshots | sort_by(@, &StartTime) | [-1].SnapshotId" \
        --output text)

    SRC_NAME=$(aws ec2 describe-snapshots \
        --region "$DR_REGION" \
        --snapshot-ids "$LATEST_SNAP" \
        --query "Snapshots[0].Tags[?Key=='SourceName'].Value | [0]" \
        --output text)
    [[ "$SRC_NAME" == "None" || -z "$SRC_NAME" ]] && SRC_NAME="$SRC_ID"

    ROOT_DEV=$(aws ec2 describe-snapshots \
        --region "$DR_REGION" \
        --snapshot-ids "$LATEST_SNAP" \
        --query "Snapshots[0].Tags[?Key=='RootDevice'].Value | [0]" \
        --output text)
    [[ "$ROOT_DEV" == "None" || -z "$ROOT_DEV" ]] && ROOT_DEV="/dev/sda1"

    log "Recovering [$SRC_NAME] | Snapshot: $LATEST_SNAP | RootDevice: $ROOT_DEV"

    AMI_NAME="DR-AMI-${SRC_NAME}-$(date +%Y%m%d-%H%M%S)"
    AMI_ID=$(aws ec2 register-image \
        --region "$DR_REGION" \
        --name "$AMI_NAME" \
        --architecture x86_64 \
        --virtualization-type hvm \
        --root-device-name "$ROOT_DEV" \
        --ena-support \
        --block-device-mappings "DeviceName=${ROOT_DEV},Ebs={SnapshotId=$LATEST_SNAP,VolumeType=gp3,DeleteOnTermination=true}" \
        --query "ImageId" \
        --output text)

    aws ec2 create-tags --region "$DR_REGION" --resources "$AMI_ID" --tags Key=DR-Managed,Value=true

    NEW_INSTANCE_ID=$(aws ec2 run-instances \
        --region "$DR_REGION" \
        --image-id "$AMI_ID" \
        --instance-type "$DR_INSTANCE_TYPE" \
        --key-name "$DR_KEY_NAME" \
        --security-group-ids "$DR_SECURITY_GROUP_ID" \
        --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=DR-Failover-${SRC_NAME}},{Key=DR-Managed,Value=true}]" \
        --query "Instances[0].InstanceId" \
        --output text)

    aws ec2 wait instance-running --region "$DR_REGION" --instance-ids "$NEW_INSTANCE_ID"

    PUBLIC_IP=$(aws ec2 describe-instances \
        --region "$DR_REGION" \
        --instance-ids "$NEW_INSTANCE_ID" \
        --query "Reservations[0].Instances[0].PublicIpAddress" \
        --output text)

    log "[$SRC_NAME] Failover Server UP -> IP: $PUBLIC_IP"
    RECOVERED_IPS["$SRC_NAME"]="$PUBLIC_IP"
    RECOVERY_SUMMARY="${RECOVERY_SUMMARY}\n- ${SRC_NAME}: http://${PUBLIC_IP}"
done

for NAME in "${!RECOVERED_IPS[@]}"; do
    IP="${RECOVERED_IPS[$NAME]}"
    log "Verifying HTTP/Port-22 reachability for [$NAME] at $IP ..."
    for i in {1..12}; do
        if curl -s --max-time 4 "http://$IP" >/dev/null || nc -z -w 3 "$IP" 22 2>/dev/null; then
            log "=== HEALTH CHECK PASSED for [$NAME] at $IP ==="
            break
        fi
        sleep 10
    done
done

END_TIME=$(date +%s)
RTO=$((END_TIME - START_TIME))
log "=== DR DRILL COMPLETE! Total RTO: ${RTO} seconds ==="

EMAIL_BODY=$(printf "AWS Failover Drill Completed.\n\nMeasured RTO: %s seconds\nLive Standby URLs:%b\n\nRun ./cleanup_dr.sh after testing." "$RTO" "$RECOVERY_SUMMARY")
send_email "[SUCCESS] AWS DR Failover Drill Complete (RTO: ${RTO}s)" "$EMAIL_BODY"
