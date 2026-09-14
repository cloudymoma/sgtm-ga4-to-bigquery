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

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

while [ -z "$project_id" ]; do
  read -p "Please enter your GCP PROJECT ID: " project_id
  if [ -z "$project_id" ]; then
    echo "ERROR: GCP Project ID cannot be empty. Please try again."
  fi
done

echo "Enabling required APIs."
gcloud services enable bigquery.googleapis.com --async --project="$project_id" || \
    echo "WARNING: Could not enable bigquery.googleapis.com (it may already be enabled). Continuing."

read -p "Please enter BigQuery location/region [default: US]: " location
location=${location:-US}

while [ -z "$dataset_id" ] || [[ "$dataset_id" =~ \  ]]; do
  read -p "Please enter a new BigQuery dataset name (cannot include spaces): " dataset_id
  if [ -z "$dataset_id" ]; then
    echo "ERROR: BigQuery dataset name cannot be empty. Please try again."
  elif [[ "$dataset_id" =~ \  ]]; then
    echo "ERROR: BigQuery dataset name cannot include spaces. Please try again."
  fi
done

echo "~~~~~~~~ Creating BigQuery Dataset ~~~~~~~~~~"
bq show "$project_id:$dataset_id" >/dev/null 2>&1 || bq mk --location="$location" -d "$project_id:$dataset_id"
echo "~~~~~~~~ BigQuery Dataset Created ~~~~~~~~~~"

while [ -z "$table_id" ] || [[ "$table_id" =~ \  ]]; do
  read -p "Please enter a new BigQuery table name (cannot include spaces): " table_id
  if [ -z "$table_id" ]; then
    echo "ERROR: BigQuery table name cannot be empty. Please try again."
  elif [[ "$table_id" =~ \  ]]; then
    echo "ERROR: BigQuery table name cannot include spaces. Please try again."
  fi
done

echo "~~~~~~~~ Creating BigQuery Table ~~~~~~~~~~"
bq mk -t \
    --location="$location" \
    --time_partitioning_field=event_timestamp \
    --time_partitioning_type=DAY \
    --clustering_fields=event_name,ga_session_id \
    --schema="$SCRIPT_DIR/sgtm_ga4_to_bigquery_schema.json" \
    "$project_id:$dataset_id.$table_id"
echo "~~~~~~~~ BigQuery Table Created ~~~~~~~~~~"

echo "***************************
*
* Setup Complete!
*
* The BigQuery table you must use with the server-side Tag Manager
* GA4 to BigQuery tag template has been created.
*
* Use the following settings when setting up the tag:
* - Project ID: $project_id
* - Dataset ID: $dataset_id
* - Table ID: $table_id
* - Location: $location
***************************"
