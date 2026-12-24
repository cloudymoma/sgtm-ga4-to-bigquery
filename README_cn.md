## Google Analytics 4 (GA4) 至 BigQuery 代码模板 (Tag Template)

[English](README.md)

这不是 Google 官方支持的产品。


## 概述

本代码仓库包含 GA4 至 BigQuery 的服务端代码模板（Tag Template）以及 BigQuery 中对应数据表的架构（Schema）。该代码模板基于 sGTM 标准的 Event Data API（`getAllEventData()`），能够将服务端 Google 代码管理器（sGTM, Server-Side Google Tag Manager）接收到的 GA4 事件近乎实时地自动写入 BigQuery。每条匹配事件都会作为独立的一行写入 BigQuery，完整支持批量 GA4 事件（无重复写入）、GTM Transformations、Consent Mode v2（意见征求模式 v2）、DMA 信号以及 Google Ads 广告归因等功能。


## 系统架构概览（集中式 GCP 项目架构）

您所有的 sGTM 服务器都以 **Cloud Run** 服务的形式运行在**同一个** GCP 项目中——每个 GTM 服务端容器对应一组 **Tagging Server + 按需缩容至 0 的 Preview Server（`*-preview`）**。所有 Tagging Server 的数据统一写入**一个集中式 BigQuery 项目**，每个容器使用**独立的数据集 (Dataset)**。Cloud Run 项目与 BigQuery 项目可以是同一个项目，也可以是两个不同的项目——下方步骤对两种方案均适用。

这样可以避免"每个 GTM 容器一个 GCP 项目"带来的项目管理难题：统一结算、集中管理、IAM 权限简单清晰。

```
┌──────────────────────────────────────────────────────────────┐
│ 1. 客户端 / 浏览器 / App (gtag.js / GTM Web)                   │
└──────────────────────────────┬───────────────────────────────┘
                               │ HTTPS 请求 (GA4 hits)
                               ▼
┌──────────────────────────────────────────────────────────────┐
│ 2. sGTM GCP 项目（所有 Tagging 与 Preview 服务集中在一个项目）   │
│                                                              │
│    gtm-server-site1 (+ -preview)  ← GTM 容器 1                │
│    gtm-server-site2 (+ -preview)  ← GTM 容器 2                │
│    gtm-server-...   (+ -preview)  ← 每个容器一组服务            │
└──────────────────────────────┬───────────────────────────────┘
                               │ BigQuery Streaming API
                               ▼
┌──────────────────────────────────────────────────────────────┐
│ 3. 集中式 BigQuery 项目（可与上方项目为同一个项目）                │
│                                                              │
│    analytics_site1.events  ← 来自 gtm-server-site1 的数据     │
│    analytics_site2.events  ← 来自 gtm-server-site2 的数据     │
│    （每张表均按天分区并在 4 列上聚簇 Partitioned & Clustered）    │
└──────────────────────────────────────────────────────────────┘
```


## 前置条件与 GCP 权限要求

在开始配置前，请确保您对现有的 Google Cloud 项目具备相应访问权限：

### 1. 用户账号权限
用于部署 Cloud Run 服务以及运行 `deploy.sh` 创建 BigQuery 资源：
* **GCP 项目角色**：在所用项目上具备 **Editor (编辑者)** 或 **Owner (所有者)**（或具体包含 `roles/run.admin`、`roles/iam.serviceAccountUser` 以及 `roles/bigquery.admin` 权限）。

### 2. 服务账号权限（Cloud Run → BigQuery）

为 Cloud Run 服务账号授予写入 BigQuery 的权限。即便 Cloud Run 与 BigQuery 位于同一个 GCP 项目中，自 2024 年 5 月起新建的 GCP 组织默认强制启用 `iam.automaticIamGrantsForDefaultServiceAccounts` 组织策略，因此默认 Compute Engine 服务账号（`<project-number>-compute@developer.gserviceaccount.com`）**不再自动获得** Editor 角色。

请执行一次以下授权（若 Cloud Run 与 BigQuery 共享同一个项目，将前两行设为相同的项目 ID 即可）：

```bash
SGTM_PROJECT_ID="my-sgtm-project"    # <-- 运行 sGTM Cloud Run 服务的项目 ID
BQ_PROJECT_ID="my-bigquery-project"  # <-- 集中式 BigQuery 项目 ID（可与 SGTM_PROJECT_ID 相同）

PROJECT_NUMBER=$(gcloud projects describe "$SGTM_PROJECT_ID" --format="value(projectNumber)")
gcloud projects add-iam-policy-binding "$BQ_PROJECT_ID" \
  --member="serviceAccount:${PROJECT_NUMBER}-compute@developer.gserviceaccount.com" \
  --role="roles/bigquery.dataEditor"
```

> [!NOTE]
> * `BigQuery.insert()` 调用的是 BigQuery Streaming Insert API（`tabledata.insertAll`），仅需 **BigQuery Data Editor (BigQuery 数据编辑者)** (`roles/bigquery.dataEditor`) 角色，无需 `roles/bigquery.jobUser`。重复授予已有角色是安全的无副作用操作。
> * **生产环境最小权限建议**：在多容器共享集中式 BigQuery 项目的场景下，建议为每个 Cloud Run 服务分配独立的自定义服务账号，并在对应**数据集 (Dataset)** 级别授予 `roles/bigquery.dataEditor`，避免单个容器越权访问其他站点数据集。


---


## 详细配置步骤（针对现有项目的手动部署）

### 步骤 1：从 GTM 中获取容器配置字符串 (Container Config)

1. 打开 [Google Tag Manager 控制台](https://tagmanager.google.com/)。
2. 创建一个新容器（或打开现有容器），目标平台选择 **Server (服务端)**。
3. 在弹出的初始配置窗口中，选择 **Manually provision tagging server (手动配置代码植入服务器)**。
4. 复制页面上显示的 **Container Config（容器配置字符串）**（一长串以 `aWQ9...` 开头的 Base64 字符串）。


### 步骤 2：在现有 GCP 项目中部署 Cloud Run 服务

在您的 GCP 控制台中打开 **Google Cloud Shell**（点击控制台右上角的 `>_` 终端图标）。

遵循 Google 官方 sGTM Cloud Run 手动部署规范，需要分别部署 **预览服务器 (Preview Server)**（严格限制 `--max-instances=1` 以保障 GTM Preview 调试模式正常工作）和 **代码植入服务器 (Tagging Server)**（启用 `--no-cpu-throttling`、`--timeout=60`、`--update-env-vars`，并通过 `PREVIEW_SERVER_URL` 关联预览服务器）。

修改下方前 4 行后，将整段复制粘贴运行即可完成部署：

```bash
PROJECT_ID="my-sgtm-project"     # <-- 您的 GCP 项目 ID（集中承载所有 sGTM 服务器）
SERVICE_NAME="gtm-server-site1"  # <-- 为当前这个 GTM 容器取一个唯一的服务名称
REGION="us-central1"             # <-- 选择离用户最近的 Cloud Run 区域（如 europe-west1、asia-northeast1）
CONTAINER_CONFIG="aWQ9..."       # <-- 步骤 1 中复制的容器配置字符串

gcloud config set project "$PROJECT_ID"
gcloud services enable run.googleapis.com --project="$PROJECT_ID"

# 1. 部署预览服务器（Preview Server 必须严格保持 --max-instances=1）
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

# 2. 部署生产代码植入服务器（生产高可用建议 --min-instances=2；测试/低流量可设为 1）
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
> * **有多个 GTM 容器？** 换一个 `SERVICE_NAME`，填入对应容器自己的 `CONTAINER_CONFIG`，再运行一遍同样的命令块即可。所有服务都并存于同一个 GCP 项目中。
> * **健康检查验证**：访问 `https://<您的 Tagging Service URL>/healthy`（或使用 `curl`），正常应返回 `200 OK`（内容为 `ok`）。
> * **定期升级 sGTM 镜像**：定期重新运行上述 `gcloud run deploy` 命令即可拉取最新的 `gcr.io/cloud-tagging-10302018/gtm-cloud-image:stable` 安全与运行时更新（`--update-env-vars` 会保留已有环境变量）。单实例请勿配置超过 `1` vCPU（sGTM 为单进程 Node.js，多核会影响自动扩缩容）。
> * **自定义域名与日志成本优化**：生产环境建议将服务绑定至一方子域名或同源路径（如 `example.com/analytics`）以保障一方 Cookie 有效性。月请求量超过 100 万的高流量容器，建议在 Cloud Logging 中配置排除过滤规则 `NOT LOG_ID("run.googleapis.com/requests")` 以避免高额请求日志费用。

部署完成后，Cloud Run 终端将输出分配给 Tagging Server 的 **Service URL**（例如 `https://gtm-server-xxxxxx-uc.a.run.app`）。

**将该 URL 绑定回 GTM**：
1. 回到 Google Tag Manager 控制台，进入 **管理 (Admin)** → **容器设置 (Container Settings)**。
2. 在 **服务端容器网址 (Server container URLs)** 下，点击 **添加网址 (Add URL)** 并粘贴刚才的 Cloud Run URL。
3. 点击 **保存 (Save)**。


### 步骤 3：创建或升级 BigQuery 数据集与数据表

在同一个 **Google Cloud Shell** 终端中，运行自动化部署脚本：

```bash
rm -rf sgtm-ga4-to-bigquery && git clone https://github.com/cloudymoma/sgtm-ga4-to-bigquery.git && cd sgtm-ga4-to-bigquery && bash deploy.sh
```

该脚本将自动执行以下操作：
1. 提示输入您的 **GCP 项目 ID (Project ID)**。
2. 在该项目中启用 BigQuery API (`bigquery.googleapis.com`)。
3. 提示选择 **BigQuery 区域/位置 (Location/Region)**（例如 `US`、`EU`、`asia-northeast1`，默认 `US`）。
4. 提示输入 **数据集 ID (Dataset ID)**（例如 `analytics_site1`）与 **数据表 ID (Table ID)**（例如 `events`）。
5. 对于**新建数据表**，可选提示是否对 `event_timestamp` 启用 `--require_partition_filter`（`[y/N]`），随后创建按 `event_timestamp` 按天分区并在 `event_name`、`measurement_id`、`ga_session_id` 和 `client_id` 上聚簇的数据表；对于**已存在数据表**，跳过建表并无损将缺失的可空列追加至实时 Schema 末尾。

> [!IMPORTANT]
> **升级现有部署环境**：
> * 由于 `BigQuery.insert` 启用了 `ignoreUnknownValues: true`，若未同步更新现有数据表的 Schema，模板新增的字段（如 `dma_cps`）会被 BigQuery 静默忽略。由于 BigQuery 不允许直接通过 `bq update --schema` 在 Schema 数组中间位置插入新列（会报 `Precondition Failed`），每当您升级 `template.tpl` 时，请直接重新运行 `bash deploy.sh`——脚本会自动拉取实时表 Schema，将缺失的可空列安全追加至顶层与 `RECORD` 数组末尾（完整保留原有列顺序与自定义列）。
> * 在提交 `fe3e9ec` 之前创建的数据表采用摄入时间分区（`_PARTITIONTIME`），而新创建的数据表按 `event_timestamp` 列分区。BigQuery 不支持就地修改现有表的分区方式，因此旧表查询请使用 `_PARTITIONTIME` 过滤分区，新表请使用 `event_timestamp`。

> [!TIP]
> * 当脚本询问 **GCP 项目 ID** 时，请输入您的**集中式 BigQuery 项目** ID——它可以与步骤 2 中部署 Cloud Run 的项目相同，也可以是另一个项目（若为不同项目，请先完成前置条件中的一次性授权）。
> * **有多个 GTM 容器？** 为每个容器各运行一次 `bash deploy.sh`，并为其分配独立的**数据集 ID**（例如 `analytics_site1`、`analytics_site2`）。所有数据集集中存放在同一个 BigQuery 项目中。


### 步骤 4：在 sGTM 中导入并配置代码模板

1. **导入模板**：
	* 从本仓库下载 [`template.tpl`](template.tpl) 文件到本地计算机。
	* 在 [tagmanager.google.com](https://tagmanager.google.com/) 中打开您的 GTM 服务端容器。
	* 点击左侧导航栏的 **模板 (Templates)**。
	* 在 **代码模板 (Tag Templates)** 区域点击 **新建 (New)**。
	* 点击右上角的三个点菜单（更多操作），选择 **导入 (Import)**。
	* 选择本地的 `template.tpl` 文件并点击 **保存 (Save)**。
	* *（可选安全加固）*：模板采用最小权限的 `read_event_data`（替代原始 HTTP `read_request`），并在写入前调用 `queryPermission('access_bigquery', ...)` 校验权限。您可以在模板的 **权限 (Permissions)** 标签页中，将 `Accesses BigQuery` 从 `*` 收窄至指定的 Project、Dataset 与 Table ID。

2. **创建代码 (Tag)**：
	* 进入 **代码 (Tags)** 并点击 **新建 (New)**。
	* 点击 **代码配置 (Tag Configuration)**，在“自定义 (Custom)”分类下选择 **GA4 to BigQuery**。
	* 填写必要参数：
		* **Cloud Project ID**：步骤 3 中输入的 BigQuery 项目 ID。
		* **BigQuery Dataset ID**：步骤 3 中创建的数据集 ID（每个 GTM 容器使用自己独立的数据集）。
		* **BigQuery Table ID**：步骤 3 中创建的数据表 ID。
		* **Measurement ID**：输入 `*` 匹配所有衡量 ID，或指定特定数据流 ID（例如 `G-XXXXXXXXXX`）。
		* **Write IP Address**：如需记录用户客户端 IP，请勾选此项。

3. **设置触发条件 (Trigger)**：
	* 点击 **触发条件 (Triggering)**。
	* 选择或新建一个 **自定义 (Custom)** 触发器，推荐设置为 **部分事件 (Some Events)**：`Client Name` **等于** `GA4`（仅写入 GA4 事件）；若希望将所有产出 Common Event Data 的客户端事件一并写入，可设为 **所有事件 (All Events)**。
	* 命名并保存触发器。

4. **发布容器**：
	* 保存该代码 (Tag)。
	* 点击右上角的 **提交 (Submit)** 并 **发布 (Publish)** 容器版本。


---


## 可靠性与监控告警 (Reliability & Monitoring)

* **至多一次投递 (At-Most-Once Delivery)**：服务端 GTM 不会自动重试失败的 `BigQuery.insert` 请求。一旦某次插入被 BigQuery 拒绝，该事件将被丢弃，且模板会向 Cloud Logging 输出一条错误日志：
  `GA4 to BigQuery: BigQuery insertion failed: ...`
  （若在模板权限中收窄了 `Accesses BigQuery` 且与配置的目标表不匹配，模板会记录 `GA4 to BigQuery: BigQuery write permission denied for configured table.` 并安全失败。）
* **推荐配置告警**：在 Google Cloud Monitoring 中针对运行 sGTM 的 Cloud Run 服务创建**基于日志的指标 (Log-based Metric)** 并配置告警策略（`logToConsole` 输出至 `stdout`）：
  ```text
  resource.type="cloud_run_revision"
  logName=~"stdout"
  textPayload:"GA4 to BigQuery: BigQuery insertion failed"
  ```
* **常见拒绝原因 (`reason`)**：为避免用户 PII（`ip_address`、`user_id`、`client_id`）泄露至 Cloud Logging，模板仅记录脱敏后的错误原因数组（例如 `["invalid"]`）。在 sGTM `BigQuery.insert` API 中，请求级错误返回 `[{"reason": "..."}]`，行级错误返回 `[{"errors": [{"reason": "..."}], "row": {...}}]`（不暴露 `message` 字段）：
  * `accessDenied`：Cloud Run 服务账号缺少目标数据集/项目上的 `roles/bigquery.dataEditor` 权限。
  * `notFound`：配置的 `projectId`、`datasetId` 或 `tableId` 不存在。
  * `invalid`：Schema 类型不匹配（例如手动修改了 BigQuery 表列类型导致不兼容）。
  * `stopped`：同一请求中的另一行数据无效导致该行未被尝试插入（适用于自行扩展为单次多行写入且 `skipInvalidRows: false` 的场景）。


---


## 模板字段说明

*   **Measurement ID（衡量 ID）**
    *   输入需要写入 BigQuery 的数据流衡量 ID（例如 `G-XXXXXXXXXX`），或者输入 `*` 匹配所有衡量 ID。默认值为 `*`。
*   **Write IP Address（写入 IP 地址）**
    *   勾选该选项（或传入解析为 `true`/`false` 的变量），从 Event Data 中读取 `ip_override` 字段（由 GA4 Client 自动填充，并完整兼容 GTM Transformations 中的 IP 脱敏/匿名化规则）记录到 BigQuery 中。
*   **BigQuery Settings（BigQuery 设置）**
    *   在对应输入框中分别填入 Google Cloud 项目 ID (Project ID)、BigQuery 数据集 ID (Dataset ID) 以及 BigQuery 数据表 ID (Table ID)。


## 采集的数据与 Schema 详情

该模板采集以下数据：
*   标准 GA4 事件与协议元数据 (`event_name`, `event_timestamp`, `measurement_id`, `client_id`, `user_id`, `ga_session_id`, `ga_session_number`, `session_engagement`, `engagement_time_msec`, `request_count`, `protocol_version`, `gtm_version`, `page_location`, `page_hostname`, `page_path`, `page_title`, `page_referrer`, `page_encoding`, `ir`, `language`, `screen_resolution`, `currency`, `value`，以及移动应用字段 `firebase_app_id`, `app_instance_id`, `app_version`, `app_name`, `app_installer_id`)
*   流量与广告系列归因 (`gclid`, `dclid`, `gbraid`, `wbraid`, `gclsrc`, `_gl`, `gad_source`, `source`, `medium`, `campaign`, `term`, `content`, `creative_format`, `marketing_tactic`, `source_platform`, `campaign_id` —— 从 GA4/Ads 事件参数自动映射，并支持从 `page_location` URL 自动补全缺失的着陆页归因参数以及 `page_hostname` / `page_path`)
*   用户授权同意状态 (Consent States)：Consent Mode v1 (`gcs`)、Consent Mode v2 (`gcd`)、数字市场法案 (`dma`, `dma_cps`) 以及非个性化广告 (`npa`)
*   自定义事件参数 (`event_params` 键值对数组，包含 `string_value`, `int_value`, `float_value`)
*   自定义用户属性 (`user_properties` 键值对数组，包含 `string_value`, `int_value`, `float_value`)
*   电子商务商品数组 (`items`)

### 未采集的数据
*   默认刻意排除结构化 PII (`user_data`) 与 User-Agent Client Hints (`client_hints`)，避免将非 Schema 敏感数据发送至 BigQuery
*   服务端推导的地理位置信息（国家/地区、省份、城市），除非在自定义参数中显式传递
*   Google Signals 数据
*   依赖于服务端解析 User-Agent 字符串的维度（会完整采集原始 `user_agent` 字符串）


---


## 进阶指南：数据富化与增强（实时 ETL 与 ELT 方案）

若您希望在数据入库前后，结合自有业务数据库或 CRM 系统对 GA4 事件进行增强（例如根据 `user_id` 查询用户的 VIP 等级、历史累计消费金额或所属客户群体），有两种成熟的架构方案可供选择：

### 方案 A：实时管道内 ETL（服务端 GTM 实时增强）
在数据流式写入 BigQuery **之前**，在 sGTM 容器内部完成数据查询与拼装。

* **运作机制**：当事件到达 sGTM 时，代码模板通过内置 API 查询外部数据源，将查询到的字段追加到 `event_params` 或 `user_properties` 中，再一并写入 BigQuery。
  * **子方案 A1（Firestore API —— 键值查询推荐）**：使用 sGTM 内置的 `Firestore.read()` API 进行快速键值查询。要求 Firestore 为 **Native 模式**；既可读取同一 GCP 项目，也可通过 `projectId` 选项跨项目读取。
  * **子方案 A2（`sendHttpRequest` API —— 适用于 SQL / REST API）**：请求连接至 Cloud SQL/PostgreSQL/CRM 的 Cloud Function 或 REST API 微服务。
* **适用场景**：当**下游实时营销代码**（如 Google Ads 转化调整、Meta Conversions API）也需要在请求生命周期内**立即使用**富化后的用户数据时。

> [!IMPORTANT]
> sGTM 中的各个代码 (Tag) 相互独立运行，无法读取彼此的数据。如下方示例所示，**在本 BigQuery 代码内部**做富化，只会富化写入 BigQuery 的数据行。若希望其他代码（Meta CAPI、Google Ads）也能使用查询结果，应改为在自定义**变量 (Variable)** 模板中执行查询——服务端变量可以返回 Promise，所有引用该变量的代码都会获得解析后的值——或使用 GTM 的**转换 (Transformations)** 功能为指定代码增强事件数据。另请注意：沙盒化 Promise 超过 5 秒未完成会自动超时。

```javascript
// 示例：在自定义 sGTM 代码模板内部使用 REST API 进行实时数据富化。
// （cleanRow、connectionInfo、options 与 data 均来自模板中已有的上下文代码；
//  若采用此示例，请在模板权限中添加针对 https://api.example.com/* 的「发送 HTTP 请求」权限。）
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
      // 忽略富化请求超时或网络异常，降级写入原始 GA4 事件避免数据丢失
    })
    .then(insertEvent);
}
```

---

### 方案 B：下游 ELT 模式（BigQuery 库内关联增强 —— 分析场景推荐）
原始事件以零延迟直接写入 BigQuery，后续在数仓内部通过 SQL 进行关联转换。

* **运作机制**：sGTM 仅负责最快速地将原始事件写入 BigQuery，保证服务端零延迟、零外部依赖风险。BigQuery 中维护一张定期同步的 CRM/用户维表（如 `crm.users`）。通过 BigQuery 视图（View）、定时查询（Scheduled Query）或 dbt 模型通过 `user_id` 进行 `LEFT JOIN`。
* **适用场景**：数据富化主要用于 BI 报表（Looker / Looker Studio）、数据分析看板、机器学习与深度建模分析。

```sql
-- 示例：使用 BigQuery SQL 视图实现下游 ELT 数据增强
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

### 方案对比：实时 ETL 与下游 ELT

| 特性对比 | 方案 A：实时 ETL (sGTM 容器内) | 方案 B：下游 ELT (BigQuery 数仓内) |
| :--- | :--- | :--- |
| **数据增强位置** | sGTM 容器内部（BigQuery 写入前） | BigQuery 数据库内部（SQL 视图 / dbt） |
| **对服务端延迟影响** | 增加 5–50ms 网络查询耗时 | **0ms（最快速度流式写入）** |
| **故障 / 超时风险** | 外部 API 偶发故障可能影响代码执行 | **对线上实时数据流零干扰** |
| **下游广告代码共享** | **仅当查询在共享变量或 Transformations 中执行时**，Meta CAPI / Google Ads 才能共享富化数据 | 仅在 BigQuery / BI 报表内可用 |
| **最佳应用场景** | 实时广告竞价优化、实时受众同步 | 深度 BI 报表、业务分析看板、数据建模 |
