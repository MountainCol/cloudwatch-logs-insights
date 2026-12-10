#!/usr/bin/env bash
# Lab 12: create one VPC flow log per trainee web server (instructor step, before class).
#
#   ./create-flow-logs.sh [--trainees t01,t02] [--region eu-west-2] [--interval 60] [--dry-run]
#
# Why the instructor does this: creating a flow log that publishes to CloudWatch Logs needs
# iam:PassRole on LogsLab-VPCFlowLogsRole, and the trainees' sign-in role does not have it.
# Run this with your instructor (admin) credentials, not a trainee role.
#
# Safe to run again: a server that already has a flow log to its log group is skipped.

set -u
set -o pipefail   # so a failed aws call still counts as a failure after the carriage-return filter below
REGION="eu-west-2"; TRAINEES=""; INTERVAL=60; DRY=0
while [ $# -gt 0 ]; do
  case "$1" in
    --trainees) TRAINEES="$2"; shift 2 ;;
    --region) REGION="$2"; shift 2 ;;
    --interval) INTERVAL="$2"; shift 2 ;;
    --dry-run) DRY=1; shift ;;
    *) echo "Unknown option: $1"; exit 2 ;;
  esac
done
case "$INTERVAL" in 60|600) ;; *) echo "--interval must be 60 or 600 (seconds)"; exit 2 ;; esac

# On Windows (Git Bash) the AWS CLI ends lines with a carriage return, which ends up inside variables
# (eni-xxxx\r) and makes the API reject them. Strip it from every result.
q() { aws --region "$REGION" "$@" | tr -d '\r'; }

ROLE_NAME=$(q cloudformation describe-stacks --stack-name LogsLabShared \
  --query "Stacks[0].Outputs[?OutputKey=='FlowLogsRoleName'].OutputValue" --output text 2>/dev/null)
[ -n "$ROLE_NAME" ] && [ "$ROLE_NAME" != "None" ] || { echo "Cannot read stack LogsLabShared in $REGION. Is it deployed?"; exit 1; }
ACCOUNT=$(q sts get-caller-identity --query Account --output text) || exit 1
CALLER=$(q sts get-caller-identity --query Arn --output text)
ROLE_ARN="arn:aws:iam::${ACCOUNT}:role/${ROLE_NAME}"
echo "Signed in as: $CALLER"
case "$CALLER" in *StudentAccessRole*) echo "That looks like the trainee role, which cannot pass the flow-log role. Use your instructor credentials."; exit 1 ;; esac
echo "Flow-log role: $ROLE_ARN"
[ "$DRY" = 1 ] && echo "(dry run: nothing will be created)"
echo

# Trainee, instance ID, network interface ID. The LabName filter keeps other labs' servers out.
LINES=$(q ec2 describe-instances \
  --filters Name=tag:LabName,Values=cloudwatch-logs-insights Name=tag:LabRole,Values=web Name=instance-state-name,Values=running \
  --query "Reservations[].Instances[].[Tags[?Key=='Trainee']|[0].Value,InstanceId,NetworkInterfaces[0].NetworkInterfaceId]" --output text)
[ -n "$LINES" ] || { echo "No running trainee web servers found."; exit 1; }

DONE=0; SKIPPED=0; FAILED=0
while read -r T IID ENI; do
  [ -n "$T" ] || continue
  if [ -n "$TRAINEES" ]; then case ",$TRAINEES," in *",$T,"*) ;; *) continue ;; esac; fi
  G="VPCFlowLogGroup-$T"
  EXISTING=$(q ec2 describe-flow-logs --filter "Name=resource-id,Values=$ENI" "Name=log-group-name,Values=$G" \
    --query 'FlowLogs[].FlowLogId' --output text)
  if [ -n "$EXISTING" ]; then echo "  $T: already has $EXISTING, skipped"; SKIPPED=$((SKIPPED+1)); continue; fi
  if [ "$DRY" = 1 ]; then echo "  $T: would create a flow log on $ENI ($IID) to $G"; continue; fi
  q logs create-log-group --log-group-name "$G" >/dev/null 2>&1   # "already exists" is fine
  q logs put-retention-policy --log-group-name "$G" --retention-in-days 7 >/dev/null 2>&1
  if OUT=$(q ec2 create-flow-logs --resource-type NetworkInterface --resource-ids "$ENI" --traffic-type ALL \
       --log-destination-type cloud-watch-logs --log-group-name "$G" --deliver-logs-permission-arn "$ROLE_ARN" \
       --max-aggregation-interval "$INTERVAL" \
       --tag-specifications "ResourceType=vpc-flow-log,Tags=[{Key=Name,Value=flowlog-$T},{Key=LabName,Value=cloudwatch-logs-insights},{Key=Trainee,Value=$T}]" \
       --query 'FlowLogIds[0]' --output text 2>&1); then
    echo "  $T: created $OUT on $ENI"; DONE=$((DONE+1))
  else
    echo "  $T: FAILED: $OUT"; FAILED=$((FAILED+1))
  fi
done <<EOF
$LINES
EOF

echo
echo "Created: $DONE   Skipped: $SKIPPED   Failed: $FAILED"
echo "Check:   aws --region $REGION ec2 describe-flow-logs --filter Name=tag:LabName,Values=cloudwatch-logs-insights --query \"FlowLogs[].[FlowLogId,ResourceId,FlowLogStatus,LogGroupName]\" --output table"
[ "$FAILED" -eq 0 ]