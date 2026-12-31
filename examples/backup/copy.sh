#!/bin/sh
# Copies every version of one bucket into the bucket of the same name in a second store, oldest first, with its type, metadata, retention
# date and legal hold. Run it in a pod that both stores admit (networkPolicy), with the AWS command line. Settings: BUCKET, SRC_URL,
# SRC_ID, SRC_KEY, DST_URL, DST_ID, DST_KEY. For buckets with fewer than 1,000 versions. Run it once, into an empty bucket: a second run
# adds every version again. Every version needs a retention date; it stops at the first one without.
side() { case $1 in src) export AWS_ACCESS_KEY_ID=$SRC_ID AWS_SECRET_ACCESS_KEY=$SRC_KEY AWS_ENDPOINT_URL_S3=$SRC_URL;; dst) export AWS_ACCESS_KEY_ID=$DST_ID AWS_SECRET_ACCESS_KEY=$DST_KEY AWS_ENDPOINT_URL_S3=$DST_URL;; esac; }
side src; n=0; b=${BUCKET:?}
aws s3api list-object-versions --bucket $b --query 'sort_by(Versions,&LastModified)[].[Key,VersionId]' --output text > /tmp/todo || exit 1
tab=$(printf '\t')
while IFS="$tab" read -r k v; do
  side src
  t=$(aws s3api get-object --bucket $b --key "$k" --version-id "$v" /tmp/c --query ContentType --output text </dev/null) || exit 1
  aws s3api head-object --bucket $b --key "$k" --version-id "$v" --query 'Metadata || `{}`' --output json > /tmp/meta </dev/null || exit 1
  [ -s /tmp/meta ] || echo '{}' > /tmp/meta # the AWS command prints nothing for an empty answer
  r=$(aws s3api get-object-retention --bucket $b --key "$k" --version-id "$v" --query 'Retention.[Mode,RetainUntilDate]' --output text </dev/null) || exit 1
  h=$(aws s3api get-object-legal-hold --bucket $b --key "$k" --version-id "$v" --query LegalHold.Status --output text 2>/dev/null </dev/null); [ "$h" = ON ] || h=OFF
  set -- $r; side dst
  aws s3api put-object --bucket $b --key "$k" --body /tmp/c --content-type "$t" --metadata file:///tmp/meta --object-lock-mode "$1" --object-lock-retain-until-date "$2" --object-lock-legal-hold-status $h >/dev/null </dev/null || exit 1
  n=$((n+1)); sleep 1
done < /tmp/todo
echo "copied $n"
