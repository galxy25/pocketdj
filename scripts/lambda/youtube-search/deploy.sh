#!/usr/bin/env bash
# Deploy the PocketDJ youtube-search Lambda (YouTube search + catalog matching, shared S3 cache, behind an
# API Gateway HTTP API). Re-runnable: every step is create-or-update. Design: docs/design/youtube-source.md.
#
#   POCKETDJ_ENV=green AWS_PROFILE=llc scripts/lambda/youtube-search/deploy.sh   (green is default)
#
# YouTube Data API key (YT_API_KEY): $YOUTUBE_API_KEY wins (set or rotate), else the value already on the
# function is kept. With no key the function still deploys and answers 503 {fallback:"web"}, so the apps
# use YouTube's own search page until a key is added. The key never goes into an app or the repo.
# DAILY_UNIT_BUDGET (default 9000) and DEVICE_DAILY_SEARCHES (default 40) are kept across redeploys.
# Afterwards the base URL is written into config/endpoints.<env>.json as optional `youtubeSearchBase`.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/../../lib/aws-env.sh"
export AWS_PROFILE="${AWS_PROFILE:-$PDJ_PROFILE}"
REGION="$PDJ_REGION"; ACCT="$PDJ_ACCOUNT"
FN="pocketdj-youtube-search"; ROLE="pocketdj-youtube-search-role"; API_NAME="pocketdj-youtube-search"
BUCKET="pocketdj-youtube-cache-${ACCT}"
LAMBDA_ARN="arn:aws:lambda:${REGION}:${ACCT}:function:${FN}"
SELF="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$SELF/../../.." && pwd)"
say(){ echo "[deploy-youtube-search] $*"; }

# 1) private cache bucket; search results expire after 31 days (YouTube's 30-day limit), budgets after 7.
if ! aws s3api head-bucket --bucket "$BUCKET" --region "$REGION" >/dev/null 2>&1; then
  say "creating private bucket $BUCKET"
  aws s3api create-bucket --bucket "$BUCKET" --region "$REGION" \
    --create-bucket-configuration "LocationConstraint=$REGION" >/dev/null
fi
aws s3api put-public-access-block --bucket "$BUCKET" --region "$REGION" \
  --public-access-block-configuration BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true >/dev/null
aws s3api put-bucket-encryption --bucket "$BUCKET" --region "$REGION" \
  --server-side-encryption-configuration '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}' >/dev/null
aws s3api put-bucket-lifecycle-configuration --bucket "$BUCKET" --region "$REGION" --lifecycle-configuration \
  '{"Rules":[{"ID":"search-30d","Status":"Enabled","Filter":{"Prefix":"search/"},"Expiration":{"Days":31}},
             {"ID":"budget-7d","Status":"Enabled","Filter":{"Prefix":"budget/"},"Expiration":{"Days":7}}]}' >/dev/null

# 2) execution role: logs + read/write ONLY this bucket's objects.
if ! aws iam get-role --role-name "$ROLE" >/dev/null 2>&1; then
  say "creating role $ROLE"
  aws iam create-role --role-name "$ROLE" \
    --assume-role-policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"lambda.amazonaws.com"},"Action":"sts:AssumeRole"}]}' >/dev/null
  aws iam attach-role-policy --role-name "$ROLE" --policy-arn arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole >/dev/null
  say "waiting for role to propagate…"; sleep 12
fi
aws iam put-role-policy --role-name "$ROLE" --policy-name "youtube-cache-access" --policy-document \
  "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Allow\",\"Action\":[\"s3:GetObject\",\"s3:PutObject\"],\"Resource\":\"arn:aws:s3:::${BUCKET}/*\"},
     {\"Effect\":\"Allow\",\"Action\":\"s3:ListBucket\",\"Resource\":\"arn:aws:s3:::${BUCKET}\"}]}" >/dev/null
ROLE_ARN="arn:aws:iam::${ACCT}:role/${ROLE}"

# 3) key + budgets (keep what the function already has unless overridden).
FN_EXISTS=0
aws lambda get-function --function-name "$FN" --region "$REGION" >/dev/null 2>&1 && FN_EXISTS=1
getenvvar(){ [ "$FN_EXISTS" = 1 ] || return 0; v="$(aws lambda get-function-configuration --function-name "$FN" --region "$REGION" \
  --query "Environment.Variables.$1" --output text)"; [ "$v" = "None" ] && v=""; printf %s "$v"; }
KEY="${YOUTUBE_API_KEY:-$(getenvvar YT_API_KEY)}"
BUDGET="${DAILY_UNIT_BUDGET:-$(getenvvar DAILY_UNIT_BUDGET)}"; BUDGET="${BUDGET:-9000}"
PERDEV="${DEVICE_DAILY_SEARCHES:-$(getenvvar DEVICE_DAILY_SEARCHES)}"; PERDEV="${PERDEV:-40}"
if [ -n "$KEY" ]; then say "API key set (sha256 $(printf %s "$KEY" | shasum -a 256 | cut -c1-12)…)"; else say "no API key yet: the function answers fallback:web"; fi

# 4) package + create/update (index.mjs only; @aws-sdk v3 is in the runtime).
ZIP="$(mktemp -d)/fn.zip"; ( cd "$SELF" && zip -q "$ZIP" index.mjs )
ENVVARS="Variables={CACHE_BUCKET=$BUCKET,YT_API_KEY=$KEY,DAILY_UNIT_BUDGET=$BUDGET,DEVICE_DAILY_SEARCHES=$PERDEV}"
if [ "$FN_EXISTS" = 1 ]; then
  say "updating function"
  aws lambda update-function-code --function-name "$FN" --zip-file "fileb://$ZIP" --region "$REGION" >/dev/null
  aws lambda wait function-updated --function-name "$FN" --region "$REGION"
  aws lambda update-function-configuration --function-name "$FN" --region "$REGION" \
    --timeout 20 --memory-size 256 --environment "$ENVVARS" >/dev/null
  aws lambda wait function-updated --function-name "$FN" --region "$REGION"
else
  say "creating function $FN"
  aws lambda create-function --function-name "$FN" --runtime nodejs20.x --role "$ROLE_ARN" \
    --handler index.handler --timeout 20 --memory-size 256 --environment "$ENVVARS" \
    --zip-file "fileb://$ZIP" --region "$REGION" >/dev/null
  aws lambda wait function-active --function-name "$FN" --region "$REGION"
fi

# 5) HTTP API ($default catch-all -> Lambda; the handler dispatches on rawPath).
API_ID="$(aws apigatewayv2 get-apis --region "$REGION" --query "Items[?Name=='${API_NAME}'].ApiId | [0]" --output text 2>/dev/null)"
if [ "$API_ID" = "None" ] || [ -z "$API_ID" ]; then
  say "creating HTTP API $API_NAME -> $FN"
  API_ID="$(aws apigatewayv2 create-api --name "$API_NAME" --protocol-type HTTP --target "$LAMBDA_ARN" --region "$REGION" --query ApiId --output text)"
fi
aws lambda add-permission --function-name "$FN" --statement-id apigw-invoke --action lambda:InvokeFunction \
  --principal apigateway.amazonaws.com --source-arn "arn:aws:execute-api:${REGION}:${ACCT}:${API_ID}/*" --region "$REGION" >/dev/null 2>&1 || true
API_URL="https://${API_ID}.execute-api.${REGION}.amazonaws.com"

# 6) publish the optional endpoint key and re-validate with the PWA validator.
CFG="$ROOT/config/endpoints.${PDJ_ENV}.json"
if [ -f "$CFG" ]; then
  CFG="$CFG" URL="$API_URL" node -e '
    const fs=require("fs");const p=process.env.CFG;const d=JSON.parse(fs.readFileSync(p,"utf8"));
    d.endpoints.youtubeSearchBase=process.env.URL;fs.writeFileSync(p,JSON.stringify(d,null,2)+"\n");'
  say "wrote youtubeSearchBase into $CFG"
  ( cd "$ROOT" && npx --no-install tsx scripts/validate-endpoints.ts "$CFG" ) || { say "ERROR: validate-endpoints failed"; exit 1; }
fi
say "done. Endpoint: $API_URL   verify: curl -s $API_URL/health"
say "then: run scripts/deploy.sh for the PWA so the published endpoint doc carries youtubeSearchBase."
