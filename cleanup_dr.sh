#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/config.env"

echo "=== Cleaning up DR Drill Resources in $DR_REGION ==="

DR_INSTANCES=$(aws ec2 describe-instances \
    --region "$DR_REGION" \
    --filters "Name=tag:DR-Managed,Values=true" "Name=instance-state-name,Values=running,pending,stopped" \
    --query "Reservations[].Instances[].InstanceId" \
    --output text)

if [[ -n "$DR_INSTANCES" ]]; then
    echo "Terminating DR Instances: $DR_INSTANCES"
    aws ec2 terminate-instances --region "$DR_REGION" --instance-ids $DR_INSTANCES
    aws ec2 wait instance-terminated --region "$DR_REGION" --instance-ids $DR_INSTANCES
fi

DR_AMIS=$(aws ec2 describe-images \
    --region "$DR_REGION" \
    --owners self \
    --filters "Name=tag:DR-Managed,Values=true" \
    --query "Images[].ImageId" \
    --output text)

for ami in $DR_AMIS; do
    echo "Deregistering AMI: $ami"
    aws ec2 deregister-image --region "$DR_REGION" --image-id "$ami"
done

echo "=== DR Drill Cleanup Complete! ==="
