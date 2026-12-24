#!/bin/bash
###########################################################################
#
#  Copyright 2026 Google LLC
#
#  Licensed under the Apache License, Version 2.0 (the "License");
#  you may not use this file except in compliance with the License.
#  You may obtain a copy of the License at
#
#      https://www.apache.org/licenses/LICENSE-2.0
#
#  Unless required by applicable law or agreed to in writing, software
#  distributed under the License is distributed on an "AS IS" BASIS,
#  WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
#  See the License for the specific language governing permissions and
#  limitations under the License.
#
###########################################################################

set -euo pipefail

for cmd in gcloud bq python3; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "ERROR: Required command '$cmd' is not installed or not in PATH." >&2
    exit 1
  fi
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCHEMA_FILE="$SCRIPT_DIR/sgtm_ga4_to_bigquery_schema.json"

if [ ! -f "$SCHEMA_FILE" ]; then
  echo "ERROR: Schema file not found at $SCHEMA_FILE" >&2
  exit 1
fi

project_id=""
while [[ ! "$project_id" =~ ^[a-z][-a-z0-9]{4,28}[a-z0-9]$ ]]; do
  read -r -p "Please enter your GCP PROJECT ID: " project_id
  if [[ ! "$project_id" =~ ^[a-z][-a-z0-9]{4,28}[a-z0-9]$ ]]; then
    echo "ERROR: Invalid GCP Project ID (must be 6-30 lowercase letters, digits, or hyphens, starting with a letter and not ending with a hyphen)."
  fi
done

echo "Enabling required APIs."
gcloud services enable bigquery.googleapis.com --project="$project_id"

location=""
while true; do
  read -r -p "Please enter BigQuery location/region [default: US]: " location
  location="${location:-US}"
  if [[ "$location" =~ ^[A-Za-z0-9-]+$ ]]; then
    break
  fi
  echo "ERROR: Invalid BigQuery location/region (letters, digits, and hyphens only)."
done

dataset_id=""
while [[ ! "$dataset_id" =~ ^[A-Za-z0-9_]+$ ]]; do
  read -r -p "Please enter a BigQuery dataset name (letters, numbers, and underscores only): " dataset_id
  if [ -z "$dataset_id" ]; then
    echo "ERROR: BigQuery dataset name cannot be empty. Please try again."
  elif [[ ! "$dataset_id" =~ ^[A-Za-z0-9_]+$ ]]; then
    echo "ERROR: BigQuery dataset name may only contain letters, numbers, and underscores. Please try again."
  fi
done

echo "~~~~~~~~ Ensuring BigQuery Dataset ~~~~~~~~~~"
bq --project_id="$project_id" mk --force --data_location="$location" -d "$project_id:$dataset_id"
echo "~~~~~~~~ BigQuery Dataset Ready ~~~~~~~~~~"

table_id=""
while [[ ! "$table_id" =~ ^[A-Za-z0-9_]+$ ]]; do
  read -r -p "Please enter a BigQuery table name (letters, numbers, and underscores only): " table_id
  if [ -z "$table_id" ]; then
    echo "ERROR: BigQuery table name cannot be empty. Please try again."
  elif [[ ! "$table_id" =~ ^[A-Za-z0-9_]+$ ]]; then
    echo "ERROR: BigQuery table name may only contain letters, numbers, and underscores. Please try again."
  fi
done

echo "~~~~~~~~ Ensuring BigQuery Table & Schema ~~~~~~~~~~"
live_schema=""
if ! live_schema="$(bq --project_id="$project_id" show --schema --format=json "$project_id:$dataset_id.$table_id" 2>/dev/null)"; then
  read -r -p "Require partition filter on event_timestamp for queries? (Recommended for large tables) [y/N]: " require_partition_filter
  create_args=(
    --project_id="$project_id"
    mk -t
    --time_partitioning_field=event_timestamp
    --time_partitioning_type=DAY
    "--clustering_fields=event_name,measurement_id,ga_session_id,client_id"
    --schema="$SCHEMA_FILE"
  )
  if [[ "${require_partition_filter:-n}" =~ ^[Yy]$ ]]; then
    create_args+=(--require_partition_filter=true)
  fi
  bq "${create_args[@]}" "$project_id:$dataset_id.$table_id"
else
  # Preserve existing column order and any custom columns; append only missing
  # nullable columns at the end of top-level and RECORD arrays so BigQuery
  # accepts in-place schema evolution without Precondition Failed errors.
  merged_schema="$(mktemp)"
  trap 'rm -f "$merged_schema"' EXIT

  merge_status="$(
    python3 -c '
import json, sys

live = json.load(sys.stdin)
with open(sys.argv[1], "r", encoding="utf-8") as f:
    desired = json.load(f)

added = []

def merge_fields(cur, target, prefix=""):
    by_name = {field["name"]: field for field in cur}
    for field in target:
        name = field["name"]
        path = f"{prefix}.{name}" if prefix else name
        if name not in by_name:
            cur.append(field)
            by_name[name] = field
            added.append(path)
        elif field.get("type") == "RECORD" and "fields" in field:
            existing = by_name[name]
            if existing.get("type") == "RECORD":
                merge_fields(existing.setdefault("fields", []), field["fields"], path)

merge_fields(live, desired)
with open(sys.argv[2], "w", encoding="utf-8") as out:
    json.dump(live, out, indent=2)

if added:
    print("CHANGED:" + ",".join(added))
else:
    print("UNCHANGED")
' "$SCHEMA_FILE" "$merged_schema" <<< "$live_schema"
  )"

  if [[ "$merge_status" == CHANGED:* ]]; then
    added_cols="${merge_status#CHANGED:}"
    echo "Adding missing schema columns: $added_cols"
    bq --project_id="$project_id" update --schema "$merged_schema" "$project_id:$dataset_id.$table_id"
  else
    echo "Existing table schema already contains all required columns; no schema update needed."
  fi
fi
echo "~~~~~~~~ BigQuery Table & Schema Ready ~~~~~~~~~~"

echo "***************************
*
* Setup Complete!
*
* The BigQuery table and schema for the server-side Tag Manager
* GA4 to BigQuery tag template are ready.
*
* Use the following settings when setting up the tag:
* - Project ID: $project_id
* - Dataset ID: $dataset_id
* - Table ID: $table_id
***************************"
