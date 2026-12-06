#!/usr/bin/env bash
set -euo pipefail

# Creates SES SMTP credentials for the IAM user made by CasemasterEmailStack and stores them in SSM
# (SecureString) as LC_SMTP_USERNAME / LC_SMTP_PASSWORD under /lawconnect/<environment>/. Old access
# keys of the user are deleted first, so running it again rotates the credentials. Nothing secret is
# printed. Redeploy the backend afterwards so it picks up the new values.
#
# Usage:
#   ./scripts/create-ses-smtp-credentials.sh [aws-profile] [environment]

PROFILE="${1:-casemaster-prod}"
ENVIRONMENT="${2:-dev}"
REGION="ap-south-1"
USER_NAME="lawconnect-ses-smtp"
PREFIX="/lawconnect/${ENVIRONMENT}"

aws() { command aws --profile "$PROFILE" --region "$REGION" "$@"; }

for key in $(aws iam list-access-keys --user-name "$USER_NAME" --query 'AccessKeyMetadata[].AccessKeyId' --output text); do
  aws iam delete-access-key --user-name "$USER_NAME" --access-key-id "$key"
  echo "Deleted old access key ${key:0:8}…"
done

# The SMTP password is derived from the secret key (AWS's documented SigV4 algorithm, version 0x04).
aws iam create-access-key --user-name "$USER_NAME" --output json | REGION="$REGION" python3 -c '
import base64, hashlib, hmac, json, os, sys
key = json.load(sys.stdin)["AccessKey"]
sig = ("AWS4" + key["SecretAccessKey"]).encode()
for msg in ("11111111", os.environ["REGION"], "ses", "aws4_request", "SendRawEmail"):
    sig = hmac.new(sig, msg.encode(), hashlib.sha256).digest()
print(key["AccessKeyId"])
print(base64.b64encode(bytes([0x04]) + sig).decode())
' | {
  read -r username
  read -r password
  aws ssm put-parameter --name "${PREFIX}/LC_SMTP_USERNAME" --type SecureString --value "$username" --overwrite >/dev/null
  aws ssm put-parameter --name "${PREFIX}/LC_SMTP_PASSWORD" --type SecureString --value "$password" --overwrite >/dev/null
}
echo "Stored ${PREFIX}/LC_SMTP_USERNAME and ${PREFIX}/LC_SMTP_PASSWORD. Redeploy the backend to use them."
