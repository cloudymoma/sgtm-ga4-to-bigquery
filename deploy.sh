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

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

project_id=""
while [ -z "$project_id" ]; do
  read -p "Please enter your GCP PROJECT ID: " project_id
  if [ -z "$project_id" ]; then
    echo "ERROR: GCP Project ID cannot be empty. Please try again."
  fi
done

echo "Enabling required APIs."
gcloud services enable bigquery.googleapis.com --project="$project_id"

read -p "Please enter BigQuery location/region [default: US]: " location
location=${location:-US}

dataset_id=""
while [[ ! "$dataset_id" =~ ^[A-Za-z0-9_]+$ ]]; do
  read -p "Please enter a BigQuery dataset name (letters, numbers, and underscores only): " dataset_id
  if [ -z "$dataset_id" ]; then
    echo "ERROR: BigQuery dataset name cannot be empty. Please try again."
  elif [[ ! "$dataset_id" =~ ^[A-Za-z0-9_]+$ ]]; then
    echo "ERROR: BigQuery dataset name may only contain letters, numbers, and underscores. Please try again."
  fi
done

echo "~~~~~~~~ Ensuring BigQuery Dataset ~~~~~~~~~~"
bq mk --force --location="$location" -d "$project_id:$dataset_id"
echo "~~~~~~~~ BigQuery Dataset Ready ~~~~~~~~~~"

table_id=""
while [[ ! "$table_id" =~ ^[A-Za-z0-9_]+$ ]]; do
  read -p "Please enter a BigQuery table name (letters, numbers, and underscores only): " table_id
  if [ -z "$table_id" ]; then
    echo "ERROR: BigQuery table name cannot be empty. Please try again."
  elif [[ ! "$table_id" =~ ^[A-Za-z0-9_]+$ ]]; then
    echo "ERROR: BigQuery table name may only contain letters, numbers, and underscores. Please try again."
  fi
done

echo "~~~~~~~~ Ensuring BigQuery Table & Schema ~~~~~~~~~~"
bq mk --force -t \
    --time_partitioning_field=event_timestamp \
    --time_partitioning_type=DAY \
    --clustering_fields=event_name,ga_session_id \
    --schema="$SCRIPT_DIR/sgtm_ga4_to_bigquery_schema.json" \
    "$project_id:$dataset_id.$table_id"
bq update --schema "$SCRIPT_DIR/sgtm_ga4_to_bigquery_schema.json" "$project_id:$dataset_id.$table_id"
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
