## Google Analytics 4 to BigQuery Tag Template

[简体中文](README_cn.md)

This is not an officially supported Google product.


## Summary

This repository contains the code for the GA4 to BigQuery Tag template and the schema for the corresponding table in BigQuery. The tag template automatically streams GA4 events from Server-Side Google Tag Manager (sGTM) to BigQuery in near real-time using sGTM's Event Data API (`getAllEventData()`). Each event is written as a separate row in BigQuery with full support for batched GA4 hits (without duplicate writes), GTM Transformations, Consent Mode v2, DMA signals, and Google Ads traffic attribution.


## Architecture Overview (Centralized GCP Projects)

All of your sGTM servers run as **Cloud Run** services in **one** GCP project — one Tagging Server + one scale-to-zero Preview Server (`*-preview`) per GTM server container. Every Tagging Server streams its data into **one centralized BigQuery project**, with a **separate dataset per container**. The Cloud Run project and the BigQuery project can be the same project, or two different ones — the steps below work for both setups.

This avoids the classic "one GCP project per GTM container" sprawl: unified billing, one place to look, and simple IAM permissions.

```
┌──────────────────────────────────────────────────────────────┐
│ 1. Web / App Clients (gtag.js / GTM Web)                     │
└──────────────────────────────┬───────────────────────────────┘
                               │ HTTPS (GA4 hits)
                               ▼
┌──────────────────────────────────────────────────────────────┐
│ 2. sGTM GCP Project (ALL tagging & preview servers together) │
│                                                              │
│    gtm-server-site1 (+ -preview)  ← GTM container 1          │
│    gtm-server-site2 (+ -preview)  ← GTM container 2          │
│    gtm-server-...   (+ -preview)  ← one pair per container   │
└──────────────────────────────┬───────────────────────────────┘
                               │ BigQuery Streaming API
                               ▼
┌──────────────────────────────────────────────────────────────┐
│ 3. Centralized BigQuery Project (can be the SAME project)    │
│                                                              │
│    analytics_site1.events  ← data from gtm-server-site1      │
│    analytics_site2.events  ← data from gtm-server-site2      │
│    (each table Partitioned by Day & Clustered on 4 columns)  │
└──────────────────────────────────────────────────────────────┘
```


## Prerequisites & GCP Permissions

Before starting, ensure you have access to your existing Google Cloud Project:

### 1. User Account Permissions
To deploy Cloud Run and create BigQuery resources, your Google account needs:
* **GCP Project Role**: **Editor** or **Owner** on the project(s) you will use (or specifically `roles/run.admin`, `roles/iam.serviceAccountUser`, and `roles/bigquery.admin`).

### 2. Service Account Permissions (Cloud Run → BigQuery)

Grant the Cloud Run service account permission to write to BigQuery. Even when Cloud Run and BigQuery share the same GCP project, organizations created since May 2024 enforce `iam.automaticIamGrantsForDefaultServiceAccounts` by default, so the default Compute Engine service account (`<project-number>-compute@developer.gserviceaccount.com`) does **not** automatically receive the Editor role.

Run this once (if Cloud Run and BigQuery share a single project, set both variables to the same project ID):

```bash
SGTM_PROJECT_ID="my-sgtm-project"    # <-- the project running your sGTM Cloud Run services
BQ_PROJECT_ID="my-bigquery-project"  # <-- the centralized BigQuery project (can equal SGTM_PROJECT_ID)

PROJECT_NUMBER=$(gcloud projects describe "$SGTM_PROJECT_ID" --format="value(projectNumber)")
gcloud projects add-iam-policy-binding "$BQ_PROJECT_ID" \
  --member="serviceAccount:${PROJECT_NUMBER}-compute@developer.gserviceaccount.com" \
  --role="roles/bigquery.dataEditor"
```

> [!NOTE]
> * `BigQuery.insert()` uses the BigQuery Streaming Insert API (`tabledata.insertAll`), which only requires **BigQuery Data Editor** (`roles/bigquery.dataEditor`); `roles/bigquery.jobUser` is not needed. Granting a role the account already holds is a safe no-op.
> * **Least-Privilege Production Tip**: In multi-container centralized BigQuery projects, consider giving each Cloud Run service its own custom service account and granting `roles/bigquery.dataEditor` at the **dataset** level rather than the project level so each container can only write to its own dataset.


---


## Step-by-Step Setup Guide

### Step 1: Get the Container Config String from GTM

1. Open [Google Tag Manager](https://tagmanager.google.com/).
2. Create a new container (or open an existing one), and choose **Server** as the target platform.
3. In the setup dialog, choose **Manually provision tagging server**.
4. Copy your **Container Config** string (a long string starting with `aWQ9...`).


### Step 2: Deploy Cloud Run into Your Existing GCP Project

Open **Google Cloud Shell** (click the `>_` icon in the top-right corner of the [Google Cloud Console](https://console.cloud.google.com/)).

Following the official Google Tag Manager Server-side Cloud Run manual setup architecture, deploy a **Preview Server** (strictly `--max-instances=1` for GTM Preview/Debug mode) and a **Tagging Server** (`--no-cpu-throttling`, `--timeout=60`, `--update-env-vars`, linked via `PREVIEW_SERVER_URL`).

Edit the first 4 lines below, then copy & paste the whole block to deploy:

```bash
PROJECT_ID="my-sgtm-project"     # <-- your GCP project ID (hosts ALL your sGTM servers)
SERVICE_NAME="gtm-server-site1"  # <-- pick a unique name for THIS GTM container
REGION="us-central1"             # <-- closest Cloud Run region (e.g. europe-west1, asia-northeast1)
CONTAINER_CONFIG="aWQ9..."       # <-- the Container Config string from Step 1

gcloud config set project "$PROJECT_ID"
gcloud services enable run.googleapis.com --project="$PROJECT_ID"

# 1. Deploy the Preview Server (max-instances MUST be 1 for GTM Preview mode)
gcloud run deploy "${SERVICE_NAME}-preview" \
  --image="gcr.io/cloud-tagging-10302018/gtm-cloud-image:stable" \
  --region="$REGION" \
  --update-env-vars="RUN_AS_PREVIEW_SERVER=true,CONTAINER_CONFIG=$CONTAINER_CONFIG" \
  --cpu=1 \
  --memory=512Mi \
  --min-instances=0 \
  --max-instances=1 \
  --timeout=60 \
  --no-cpu-throttling \
  --allow-unauthenticated

PREVIEW_URL=$(gcloud run services describe "${SERVICE_NAME}-preview" \
  --region="$REGION" --format="value(status.url)")

# 2. Deploy the Production Tagging Server (use --min-instances=2 for production HA; 1 for low-traffic/dev)
gcloud run deploy "$SERVICE_NAME" \
  --image="gcr.io/cloud-tagging-10302018/gtm-cloud-image:stable" \
  --region="$REGION" \
  --update-env-vars="PREVIEW_SERVER_URL=$PREVIEW_URL,CONTAINER_CONFIG=$CONTAINER_CONFIG" \
  --cpu=1 \
  --memory=512Mi \
  --min-instances=2 \
  --max-instances=10 \
  --timeout=60 \
  --no-cpu-throttling \
  --allow-unauthenticated
```

> [!TIP]
> * **Have more than one GTM container?** Run the same block again with a different `SERVICE_NAME` and that container's own `CONTAINER_CONFIG`. All services live side by side in the same GCP project.
> * **Verify health**: Open `https://<your-tagging-service-url>/healthy` in your browser (or `curl`) — it should return `200 OK` (`ok`).
> * **Keep the sGTM image up to date**: Re-run the `gcloud run deploy` commands above periodically to pull the latest `gcr.io/cloud-tagging-10302018/gtm-cloud-image:stable` security and runtime updates (`--update-env-vars` preserves existing environment variables). Never allocate more than `1` vCPU per instance (sGTM is single-process Node.js).
> * **Production custom domain & logging cost**: Map your tagging server to a first-party subdomain or same-origin path (e.g. `example.com/analytics`) to preserve first-party cookies. For high-volume containers (>1M requests/month), add a Cloud Logging exclusion filter `NOT LOG_ID("run.googleapis.com/requests")` to avoid high request-logging charges.

Once the command finishes, Cloud Run will output your Tagging Server **Service URL** (e.g., `https://gtm-server-xxxxxx-uc.a.run.app`).

**Connect URL back to GTM**:
1. In Google Tag Manager, navigate to **Admin** → **Container Settings**.
2. Under **Server container URLs**, click **Add URL** and paste your Cloud Run Service URL.
3. Click **Save**.


### Step 3: Create or Upgrade the BigQuery Dataset & Table

In the same **Google Cloud Shell**, run the automated setup script:

```bash
rm -rf sgtm-ga4-to-bigquery && git clone https://github.com/cloudymoma/sgtm-ga4-to-bigquery.git && cd sgtm-ga4-to-bigquery && bash deploy.sh
```

The script will:
1. Prompt for your **GCP Project ID**.
2. Enable the BigQuery API (`bigquery.googleapis.com`) in that project.
3. Prompt for your **BigQuery Location/Region** (e.g. `US`, `EU`, `asia-northeast1`, default: `US`).
4. Prompt for your **Dataset ID** (e.g. `analytics_site1`) and **Table ID** (e.g. `events`).
5. For a **new table**, optionally prompt whether to enable `--require_partition_filter` on `event_timestamp` (`[y/N]`), then create the dataset and table partitioned daily on `event_timestamp` and clustered on `event_name`, `measurement_id`, `ga_session_id`, and `client_id`. For an **existing table**, skip table recreation and safely append only missing nullable columns to the end of the live schema.

> [!IMPORTANT]
> **Upgrading an Existing Deployment**:
> * Because `BigQuery.insert` runs with `ignoreUnknownValues: true`, newly added columns (such as `dma_cps`) will be silently ignored by BigQuery unless your existing table's schema is updated. BigQuery rejects `bq update --schema` with `Precondition Failed` if new columns appear in the middle of the schema array; always re-run `bash deploy.sh` so the script fetches your live schema, appends only missing nullable columns to the end of existing top-level and `RECORD` arrays (preserving column order and custom columns), and applies the update cleanly.
> * Tables created prior to commit `fe3e9ec` use ingestion-time partitioning (`_PARTITIONTIME`), whereas newly created tables partition on `event_timestamp`. BigQuery does not allow changing partitioning on an existing table in place, so filter on `_PARTITIONTIME` for older tables and `event_timestamp` for newer tables.

> [!TIP]
> * When asked for the **GCP Project ID**, enter your **centralized BigQuery project** ID — it can be the same project you deployed Cloud Run into in Step 2, or a different one (see [Prerequisites](#prerequisites--gcp-permissions) for the one-time permission setup in that case).
> * **Have more than one GTM container?** Run `bash deploy.sh` once per container and give each its own **Dataset ID** (e.g. `analytics_site1`, `analytics_site2`). All datasets live together in the same BigQuery project.


### Step 4: Import & Configure the Tag Template in sGTM

1. **Import the Template**:
	* Download [`template.tpl`](template.tpl) from this repository to your computer.
	* Open your GTM Server Container workspace at [tagmanager.google.com](https://tagmanager.google.com/).
	* Navigate to **Templates** in the left sidebar.
	* Under **Tag Templates**, click **New**.
	* Click the three dots menu (overflow menu) in the upper-right corner and select **Import**.
	* Select `template.tpl` and click **Save**.
	* *(Optional Security Hardening)*: The template uses least-privilege `read_event_data` (instead of raw HTTP `read_request`) and checks `queryPermission('access_bigquery', ...)` before writing. In the template's **Permissions** tab, you may restrict `Accesses BigQuery` from `*` to your specific Project, Dataset, and Table IDs.

2. **Create the Tag**:
	* Navigate to **Tags** and click **New**.
	* Click **Tag Configuration** and select **GA4 to BigQuery** (under *Custom*).
	* Fill in the configuration fields:
		* **Cloud Project ID**: The BigQuery project ID you entered in Step 3.
		* **BigQuery Dataset ID**: The dataset ID created in Step 3 (each GTM container uses its own dataset).
		* **BigQuery Table ID**: The table ID created in Step 3.
		* **Measurement ID**: Enter `*` to match all measurement IDs, or specify your stream ID (e.g. `G-XXXXXXXXXX`).
		* **Write IP Address**: Check this box if you want to capture the client IP address in BigQuery.

3. **Set the Trigger**:
	* Click on **Triggering**.
	* Select or create a **Custom** trigger set to fire on **Some Events** where `Client Name` **equals** `GA4` (recommended so only GA4 events are streamed), or **All Events** if you want all Common Event Data clients written to BigQuery.
	* Name and save the trigger.

4. **Publish**:
	* Save the tag.
	* Click **Submit** in the upper-right corner and **Publish** the container version.


---


## Reliability & Monitoring

* **At-Most-Once Delivery**: Server-side Tag Manager does not automatically retry failed `BigQuery.insert` calls. If BigQuery rejects an insert, that event is dropped and the tag logs an error line to Cloud Logging:
  `GA4 to BigQuery: BigQuery insertion failed: ...`
  (If `Accesses BigQuery` template permissions are restricted and do not match the configured table, the tag logs `GA4 to BigQuery: BigQuery write permission denied for configured table.` and fails gracefully.)
* **Recommended Alerting**: Create a **Log-based Metric** and **Alerting Policy** in Google Cloud Monitoring on your sGTM Cloud Run service with the log filter (`logToConsole` emits to `stdout`):
  ```text
  resource.type="cloud_run_revision"
  logName=~"stdout"
  textPayload:"GA4 to BigQuery: BigQuery insertion failed"
  ```
* **Common Rejection Reasons**: To prevent user PII (`ip_address`, `user_id`, `client_id`) from leaking into Cloud Logging, the tag logs only the sanitized error reason array (e.g. `["invalid"]`). In sGTM's `BigQuery.insert` API, non-row errors reject as `[{"reason": "..."}]` and per-row errors reject as `[{"errors": [{"reason": "..."}], "row": {...}}]` (no `message` field is exposed):
  * `accessDenied`: The Cloud Run service account is missing `roles/bigquery.dataEditor` on the dataset/project.
  * `notFound`: The configured `projectId`, `datasetId`, or `tableId` does not exist.
  * `invalid`: Schema mismatch (for example, a column was changed to a non-matching type in BigQuery).
  * `stopped`: Row was not inserted because another row in the same request was invalid (applicable if customized to insert multi-row batches with `skipInvalidRows: false`).


---


## Tag Fields Reference

*   **Measurement ID**
    *   Enter either the measurement ID for the hits you want written to BigQuery (e.g. `G-XXXXXXXXXX`), or enter `*` to match all measurement IDs. The field defaults to `*`.
*   **Write IP Address**
    *   Check the box (or provide a variable that resolves to `true` or `false`) to include the client IP address from Event Data (`ip_override`, populated automatically by the GA4 Client and compatible with GTM Transformations such as IP redaction/anonymization).
*   **BigQuery Settings**
    *   Enter the Google Cloud Project ID, BigQuery Dataset ID, and BigQuery Table ID in their respective fields.


## Data Collected & Schema Details

The tag captures:
*   Standard GA4 Event & protocol metadata (`event_name`, `event_timestamp`, `measurement_id`, `client_id`, `user_id`, `ga_session_id`, `ga_session_number`, `session_engagement`, `engagement_time_msec`, `request_count`, `protocol_version`, `gtm_version`, `page_location`, `page_hostname`, `page_path`, `page_title`, `page_referrer`, `page_encoding`, `ir`, `language`, `screen_resolution`, `currency`, `value`, plus mobile app fields `firebase_app_id`, `app_instance_id`, `app_version`, `app_name`, `app_installer_id`)
*   Traffic & Campaign attribution (`gclid`, `dclid`, `gbraid`, `wbraid`, `gclsrc`, `_gl`, `gad_source`, `source`, `medium`, `campaign`, `term`, `content`, `creative_format`, `marketing_tactic`, `source_platform`, `campaign_id` — mapped from GA4/Ads event parameters with automatic URL query fallback from `page_location`, along with `page_hostname` and `page_path`)
*   Consent states: Consent Mode v1 (`gcs`), Consent Mode v2 (`gcd`), Digital Markets Act (`dma`, `dma_cps`), and Non-Personalized Ads (`npa`)
*   Custom event parameters (`event_params` array of key-value records including `string_value`, `int_value`, and `float_value`)
*   Custom user properties (`user_properties` array of key-value records including `string_value`, `int_value`, and `float_value`)
*   Ecommerce items array (`items`)

### Data Not Collected
*   Structured PII (`user_data`) and User-Agent Client Hints (`client_hints`) are intentionally excluded from the BigQuery payload by default
*   Geographic information derived server-side (country, region, city) unless forwarded in custom parameters
*   Google Signals data
*   Dimensions that rely on server-side parsing of the user agent string (raw `user_agent` string is collected)


---


## Advanced: Enriching Event Data (Real-Time ETL vs. ELT)

If you want to enrich incoming GA4 event data with your own database or CRM records (e.g., looking up a user's VIP tier, customer lifetime value, or account type by `user_id`), there are two architectural patterns:

### Option A: Real-Time In-Flight ETL (Server-Side GTM Enrichment)
Enrich data **inside the sGTM container** before streaming it to BigQuery.

* **How it works**: When an event arrives, sGTM queries an external data source via built-in APIs, appends the retrieved fields to `event_params` or `user_properties`, and inserts the enriched row into BigQuery.
  * **Option A1 (Firestore API — Recommended for Key-Value Lookups)**: Uses sGTM's native `Firestore.read()` API for fast key-value lookups. Requires Firestore in **Native mode**; the lookup can read from the same GCP project or a different one (via the `projectId` option).
  * **Option A2 (`sendHttpRequest` API — For SQL / REST APIs)**: Queries a Cloud Function, Cloud Run microservice, or REST API connected to your Cloud SQL/PostgreSQL/CRM database.
* **When to use**: When downstream real-time marketing tags (e.g. Google Ads Conversion Adjustments, Meta Conversions API) *also* require the enriched user data in-flight.

> [!IMPORTANT]
> Tags in sGTM run independently and cannot see each other's data. Enriching **inside this BigQuery tag** (as in the example below) only enriches the BigQuery row. To make the looked-up value available to *other* tags (Meta CAPI, Google Ads), perform the lookup in a custom **variable** template instead — server-side variables may return a Promise, and every tag that references the variable receives the resolved value — or use GTM **Transformations** to augment the event for selected tags. Note that sandboxed promises time out after 5 seconds.

```javascript
// Example: real-time REST API enrichment inside a custom sGTM tag template.
// (cleanRow, connectionInfo, options and data come from the surrounding tag code;
//  add the "Sends HTTP Requests" permission for https://api.example.com/* in the template.)
const sendHttpRequest = require('sendHttpRequest');
const encodeUriComponent = require('encodeUriComponent');
const makeString = require('makeString');
const JSON = require('JSON');
const BigQuery = require('BigQuery');

const insertEvent = () => BigQuery.insert(connectionInfo, [cleanRow], options)
  .then(() => data.gtmOnSuccess(), () => data.gtmOnFailure());

if (!cleanRow.user_id) {
  insertEvent();
} else {
  const apiUrl = 'https://api.example.com/crm/user?id=' + encodeUriComponent(cleanRow.user_id);

  sendHttpRequest(apiUrl, { method: 'GET', timeout: 1500 })
    .then((response) => {
      if (response && response.statusCode === 200) {
        const crmData = JSON.parse(response.body);
        if (crmData && crmData.vip_tier !== undefined && crmData.vip_tier !== null) {
          cleanRow.user_properties.push({
            key: 'vip_tier',
            value: { string_value: makeString(crmData.vip_tier) }
          });
        }
      }
    }, () => {
      // Ignore enrichment timeout/network errors so the raw GA4 event is still written
    })
    .then(insertEvent);
}
```

---

### Option B: Downstream ELT (Post-Ingestion Join in BigQuery — Recommended for Analytics)
Stream raw data to BigQuery immediately with zero latency, and enrich downstream via SQL transformations.

* **How it works**: sGTM writes raw event hits into BigQuery with zero latency and zero external dependency risk. A synchronized CRM/User table (e.g. `crm.users`) is maintained in BigQuery. A BigQuery SQL View, Scheduled Query, or dbt model performs a `LEFT JOIN` on `user_id`.
* **When to use**: When enriched data is primarily needed for reporting, BI dashboards (Looker, Looker Studio), machine learning, or analytics models.

```sql
-- Example: BigQuery SQL View for downstream ELT enrichment
CREATE OR REPLACE VIEW `my-bigquery-project.analytics_site1.enriched_events` AS
SELECT
  e.*,
  u.vip_tier,
  u.registration_date,
  u.lifetime_value
FROM `my-bigquery-project.analytics_site1.events` e
LEFT JOIN `my-bigquery-project.crm.users` u
  ON e.user_id = u.user_id;
```

---

### Comparison: Real-Time ETL vs. ELT

| Feature | Real-Time In-Flight ETL (Option A) | Downstream ELT in BigQuery (Option B) |
| :--- | :--- | :--- |
| **Enrichment Point** | Inside sGTM container before BigQuery write | Inside BigQuery via SQL View / dbt |
| **Tagging Server Latency** | Adds 5–50ms network lookup time | **0ms (Immediate streaming write)** |
| **Failure / Timeout Risk** | External API outage may delay or fail tag | **Zero risk to live tagging ingestion** |
| **Downstream Ad Tags** | Shareable with Meta/Google Ads tags **only when the lookup runs in a shared variable or Transformation** | Available only inside BigQuery / BI tools |
| **Best For** | Real-time conversion modeling & ad signals | BI reporting, dashboards, and ML analytics |
