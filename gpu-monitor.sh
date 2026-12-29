#!/bin/bash

# Set AWS region and instance type
AWS_REGION="eu-west-1"
INSTANCE_TYPE="g4dn.xlarge"

# Function to handle Ctrl + C
cleanup() {
    echo -e "\nDetected Ctrl + C. Exiting session..."
    exit 0
}
trap cleanup SIGINT  # Trap Ctrl + C and call cleanup()

# The instance to use: the first argument, or GPU_INSTANCE_ID. Only needed
# when more than one instance of the type is running.
WANTED_ID="${1:-$GPU_INSTANCE_ID}"

# Find the running GPU instances of the specified type
FOUND=$(aws ec2 describe-instances --region "$AWS_REGION" \
  --filters "Name=instance-type,Values=$INSTANCE_TYPE" "Name=instance-state-name,Values=running" \
  --query "Reservations[].Instances[].InstanceId" --output text)
# Split on spaces, tabs and newlines. Instance ids contain none of these.
INSTANCE_IDS=($FOUND)

list_ids() {
  printf '  %s\n' "${INSTANCE_IDS[@]}"
}

# Check if an instance was found
if [ ${#INSTANCE_IDS[@]} -eq 0 ]; then
  echo "No GPU instance of type $INSTANCE_TYPE found!"
  exit 1
fi

INSTANCE_ID=""
if [ -n "$WANTED_ID" ]; then
  for id in "${INSTANCE_IDS[@]}"; do
    if [ "$id" = "$WANTED_ID" ]; then
      INSTANCE_ID="$id"
    fi
  done
  if [ -z "$INSTANCE_ID" ]; then
    echo "$WANTED_ID is not a running $INSTANCE_TYPE instance. Running:"
    list_ids
    exit 1
  fi
elif [ ${#INSTANCE_IDS[@]} -eq 1 ]; then
  INSTANCE_ID="${INSTANCE_IDS[0]}"
else
  echo "More than one $INSTANCE_TYPE instance is running:"
  list_ids
  echo "Pass one as the first argument or set GPU_INSTANCE_ID."
  exit 1
fi

echo "Starting session on GPU instance ($INSTANCE_TYPE): $INSTANCE_ID"

# Start the SSM session and run 'watch nvidia-smi' every second
aws ssm start-session --target "$INSTANCE_ID" --region "$AWS_REGION" --document-name AWS-StartInteractiveCommand --parameters 'command=["watch -n 1 nvidia-smi"]'
