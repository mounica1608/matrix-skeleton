#!/bin/bash
# One-off: apply the memory fixes from lib/ec2/assets/user-data.sh to an
# instance that was launched before them. user-data only runs on first boot,
# so an existing instance never picks those changes up on its own.
#
# Run ON the instance as root (SSM Session Manager: `sudo bash`):
#   sudo bash ec2-memory-hotfix.sh
#
# Safe to re-run. Brief app downtime (~30s) while app/celery-worker restart.
set -euo pipefail

APP_DIR="/opt/casemaster"
cd "$APP_DIR"

echo "=== Before"
free -h
docker stats --no-stream --format '{{.Name}}\t{{.MemUsage}}'
dmesg -T | grep -iE 'killed process|out of memory' | tail -5 || true

# --- 1. Swap ------------------------------------------------------------------
if [[ ! -f /swapfile ]]; then
  echo "=== Adding 4G swap"
  fallocate -l 4G /swapfile
  chmod 600 /swapfile
  mkswap /swapfile
  echo '/swapfile none swap defaults 0 0' >> /etc/fstab
fi
swapon -a
sysctl -w vm.swappiness=10
echo 'vm.swappiness=10' > /etc/sysctl.d/99-swappiness.conf

# --- 2. Memory limits, Celery child recycling, no --reload --------------------
# docker compose merges docker-compose.override.yml automatically, and both
# the CodeDeploy ApplicationStart hook and casemaster.service run compose from
# this directory, so this survives deploys and reboots without editing the
# generated docker-compose.yml.
echo "=== Writing docker-compose.override.yml"
cat > docker-compose.override.yml <<'OVERRIDE'
services:
  app:
    command: ["uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8000"]
    mem_limit: 2g
  celery-worker:
    command: ["celery", "-A", "app.main:celery", "worker", "--loglevel=info", "--concurrency=2", "--max-tasks-per-child=50", "--max-memory-per-child=1200000"]
    mem_limit: 5g
OVERRIDE

# --- 3. Restart app + worker: frees whatever they've leaked so far -------------
echo "=== Recreating app and celery-worker"
docker compose up -d --force-recreate app celery-worker

# --- 4. Reclaim disk from old images / stopped containers / build cache -------
echo "=== Pruning unused docker data"
docker system prune -af

# --- 5. CloudWatch agent (metrics only flow once the instance role has
# CloudWatchAgentServerPolicy — added in ec2-stack.ts, or attach it by hand).
if ! systemctl is-active --quiet amazon-cloudwatch-agent; then
  echo "=== Installing CloudWatch agent"
  dnf install -y amazon-cloudwatch-agent
  cat > /opt/aws/amazon-cloudwatch-agent/etc/casemaster.json <<'CWAGENT'
{
  "metrics": {
    "namespace": "CWAgent",
    "append_dimensions": { "InstanceId": "${aws:InstanceId}" },
    "aggregation_dimensions": [["InstanceId"]],
    "metrics_collected": {
      "mem": { "measurement": ["mem_used_percent"], "metrics_collection_interval": 60 },
      "swap": { "measurement": ["swap_used_percent"], "metrics_collection_interval": 60 },
      "disk": { "measurement": ["used_percent"], "resources": ["/"], "metrics_collection_interval": 300 }
    }
  }
}
CWAGENT
  /opt/aws/amazon-cloudwatch-agent/bin/amazon-cloudwatch-agent-ctl \
    -a fetch-config -m ec2 -s -c file:/opt/aws/amazon-cloudwatch-agent/etc/casemaster.json
fi

echo "=== Waiting for app health"
for i in $(seq 1 24); do
  if docker exec casemaster-app-1 curl -sSf -o /dev/null http://localhost:8000/health; then
    echo "App healthy."; break
  fi
  sleep 5
done

echo "=== After"
free -h
df -h /
docker stats --no-stream --format '{{.Name}}\t{{.MemUsage}}\t{{.MemPerc}}'
