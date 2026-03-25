# sf-rag-knowledge-retriever

This repo contains first part(Salesforce side) of project2-rag-knowledge-retriever.
When a Case is created in Salesforce.Salesforce fetches grounded answer from the knowledge base
with help of backed systems and updates the relevent fields on Case.

---

## What This Package Contains

| # | File | Type | Purpose |
|---|------|------|---------|
| 1 | `AI_RAG_Answer__c.field-meta.xml` | Custom Field (LongTextArea 32768) | Stores the AI-generated RAG answer |
| 2 | `AI_RAG_Model_Used__c.field-meta.xml` | Custom Field (Text 100) | LLM model name (e.g. gpt-4o-mini) |
| 3 | `AI_RAG_Cache_Status__c.field-meta.xml` | Custom Field (Text 10) | HIT or MISS from Redis cache |
| 4 | `AI_RAG_Generated_At__c.field-meta.xml` | Custom Field (DateTime) | Timestamp of answer generation |
| 5 | `RAGGatewayQueueable.cls` | Apex Class | Queueable callout to RAG Gateway |
| 6 | `RAGGatewayQueueableTest.cls` | Apex Test Class | 13 tests, 90%+ coverage |
| 7 | `Case_RAG_Answer_On_Create.flow-meta.xml` | Record-Triggered Flow | Fires on Case creation → calls Apex |
| 8 | `RAG_AI_Gateway.namedCredential-meta.xml` | Named Credential | Secure URL for FastAPI server |
| 9 | `RAG_AI_Answer_Access.permissionset-meta.xml` | Permission Set | Read access to 4 AI fields |
| 10 | `package.xml` | Manifest | Full component list for deployment |
| 11 | `deploy.sh` | Shell Script | Ordered one-command deployment |

---

## SFDX Folder Structure

```
sf-rag-knowledge-retriever/
├── manifest/
│   └── package.xml
└── force-app/
    └── main/
        └── default/
            ├── classes/
            │   ├── RAGGatewayQueueable.cls
            │   ├── RAGGatewayQueueable.cls-meta.xml
            │   ├── RAGGatewayQueueableTest.cls
            │   └── RAGGatewayQueueableTest.cls-meta.xml
            ├── flows/
            │   └── Case_RAG_Answer_On_Create.flow-meta.xml
            ├── objects/
            │   └── Case/
            │       ├── Case.object-meta.xml
            │       └── fields/
            │           ├── AI_RAG_Answer__c.field-meta.xml
            │           ├── AI_RAG_Model_Used__c.field-meta.xml
            │           ├── AI_RAG_Cache_Status__c.field-meta.xml
            │           └── AI_RAG_Generated_At__c.field-meta.xml
            ├── namedCredentials/
            │   └── RAG_AI_Gateway.namedCredential-meta.xml
            └── permissionsets/
                └── RAG_AI_Answer_Access.permissionset-meta.xml
```

---

## Custom Fields — Complete Details

### AI_RAG_Answer__c
- **Type:** Long Text Area
- **Length:** 32,768 characters
- **Visible Lines:** 8
- **Purpose:** The AI-generated answer from the RAG pipeline, grounded in your knowledge base
- **Written by:** `RAGGatewayQueueable.writeCaseFields()`
- **CRITICAL:** This is a LongTextArea field. It **CANNOT** be used in a SOQL WHERE clause. The idempotency check (`String.isNotBlank(c.AI_RAG_Answer__c)`) is done in Apex code after fetching the record — never in SQL.

### AI_RAG_Model_Used__c
- **Type:** Text
- **Length:** 100
- **Example values:** `gpt-4o-mini`, `gpt-4o`
- **Purpose:** Cost tracking and model audit. Filterable — can be used in SOQL WHERE.

### AI_RAG_Cache_Status__c
- **Type:** Text
- **Length:** 10
- **Values:** `HIT` (Redis cache — sub-5ms) or `MISS` (full LLM call — ~1-3s)
- **Purpose:** Performance monitoring and cache effectiveness reporting.

### AI_RAG_Generated_At__c
- **Type:** DateTime
- **Purpose:** Audit trail. Tells you if the AI answer was generated before or after the latest case update.

---

## Key Design Decision: Why AI_RAG_Answer__c is NOT in the SOQL WHERE

This is the most important technical point in this package.

**The rule:** Salesforce **does not allow** LongTextArea, Rich Text Area, or Encrypted fields in SOQL `WHERE` clauses. If you write:

```sql
WHERE AI_RAG_Answer__c = null   -- ❌ ERROR: "field cannot be filtered"
```

Salesforce throws: `field 'AI_RAG_Answer__c' can not be filtered in a query call`

**The fix in RAGGatewayQueueable.cls:**

```apex
// ✅ CORRECT: fetch by Id only, check field value in Apex
List<Case> cases = [
    SELECT Id, Subject, Description, ..., AI_RAG_Answer__c
    FROM   Case
    WHERE  Id = :caseId    // Id is always filterable
    LIMIT  1
];

// Idempotency check in Apex code — NOT in SOQL
if (String.isNotBlank(cases[0].AI_RAG_Answer__c)) {
    return null;  // already answered — skip
}
```

The field IS selected (so we can read its value) — but is NOT used in WHERE.

---

## Step-by-Step Deployment

### Prerequisites

```bash
# Install Salesforce CLI
# https://developer.salesforce.com/tools/salesforcecli

# Verify installation
sf --version

# Authenticate to your org
sf org login web --alias myorg --instance-url https://login.salesforce.com
# For sandbox: --instance-url https://test.salesforce.com
```

### Step 1: Update Named Credential URL

Before deploying, open this file:
```
force-app/main/default/namedCredentials/RAG_AI_Gateway.namedCredential-meta.xml
```

Change:
```xml
<endpoint>https://your-app.onrender.com</endpoint>
```

To your actual FastAPI server URL:
- ngrok (local dev): `https://xxxx.ngrok-free.app`
- Render.com: `https://your-app-name.onrender.com`
- Railway: `https://your-app-name.up.railway.app`

### Step 2: Deploy everything (one command)

```bash
chmod +x deploy.sh
./deploy.sh myorg
```

### Step 3: Or deploy component by component

```bash
# Fields first (Apex references these)
sf project deploy start --source-dir force-app/main/default/objects --target-org myorg

# Apex classes (Flow references the InvocableMethod)
sf project deploy start --source-dir force-app/main/default/classes --target-org myorg

# Named Credential
sf project deploy start --source-dir force-app/main/default/namedCredentials --target-org myorg

# Permission Set
sf project deploy start --source-dir force-app/main/default/permissionsets --target-org myorg

# Flow (last — references Apex class)
sf project deploy start --source-dir force-app/main/default/flows --target-org myorg
```

### Step 4: Or deploy full package using manifest

```bash
sf project deploy start --manifest manifest/package.xml --target-org myorg --wait 20
```

---

## After Deployment — Manual Steps

### 1. Add API Key to Named Credential
```
Setup → Security → Named Credentials → RAG AI Gateway → Edit
Custom Headers → New:
  Name  : X-API-Key
  Value : (your GATEWAY_API_KEY from Python .env file)
```

### 2. Assign Permission Set to users
```
Setup → Users → [User Name] → Permission Set Assignments → Edit
Move "RAG AI Answer Access" to Enabled → Save
```
Assign to: all support agents and team leads.

### 3. Add fields to Case Page Layout
```
Setup → Object Manager → Case → Page Layouts → [Layout] → Edit
```
- Create new section: **AI RAG Insights**
- Layout: 1 Column
- Drag in all 4 fields:
  - AI RAG Answer
  - AI RAG Model Used
  - AI RAG Cache Status
  - AI RAG Generated At
- Double-click each → check **Read Only**
- Save

### 4. Run Tests
```bash
sf apex run test \
  --class-names RAGGatewayQueueableTest \
  --target-org myorg \
  --result-format human \
  --wait 10
```
Expected: 13 tests passed, 90%+ coverage.

### 5. End-to-End Test
1. Start your FastAPI RAG Gateway server
2. Verify Named Credential URL and X-API-Key header are correct
3. Create a new Case with Subject: "Customer cannot log in to portal"
4. Wait 5–10 seconds and refresh the Case
5. The **AI RAG Answer** field should show a grounded answer from your knowledge base
6. **AI RAG Cache Status** = MISS (first time)
7. Create another Case with the same Subject → Cache Status = HIT, answer is instant

---

## Flow Architecture

```
Case Created (After Insert)
        │
        │ entry condition:
        │ AI_RAG_Answer__c IS NULL
        ▼
Assign_Inputs_to_Collection
  (sets caseId, question=Subject, domain=general)
        │
        ▼
Call_RAG_Gateway_Queueable
  (InvocableMethod → System.enqueueJob())
        │
        ├── Fault → Handle_Flow_Fault (case save never blocked)
        │
        ▼
[ASYNC — after transaction commits]
RAGGatewayQueueable.execute()
  1. fetchCase(caseId)
     - SELECT without AI_RAG_Answer__c in WHERE
     - Idempotency check in Apex: String.isNotBlank(c.AI_RAG_Answer__c)
  2. buildPayload(c)
     - JSON: case_id, question, domain, context, top_k
  3. makeCallout()
     - POST callout:RAG_AI_Gateway/query
  4. handleSuccessResponse()
     - Parse JSON: answer, safety_status, cache_status, model_used
  5. writeCaseFields()
     - update Case: AI_RAG_Answer__c, AI_RAG_Model_Used__c,
                    AI_RAG_Cache_Status__c, AI_RAG_Generated_At__c
```

---

## Troubleshooting

| Error | Cause | Fix |
|---|---|---|
| `field 'AI_RAG_Answer__c' can not be filtered` | Old code uses LongTextArea in WHERE | Use the corrected RAGGatewayQueueable.cls — idempotency is in Apex code |
| `Variable does not exist: AI_RAG_Answer__c` | Fields deployed after Apex | Always deploy Fields before Apex classes |
| `The action RAGGatewayQueueable doesn't exist` | Apex not deployed before Flow | Deploy Apex before Flow |
| `Unauthorized: Invalid API key` | X-API-Key header not set | Add header manually in Named Credential after deploy |
| Case created but field blank after 30s | Queueable job failed | Check Setup → Apex Jobs for error details |
| `Unable to connect to endpoint` | Named Credential URL wrong | Update URL to your running FastAPI server |
