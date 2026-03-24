/**
 * @description  Queueable Apex that calls the Enterprise RAG AI Gateway.
 *               Triggered by the Case_RAG_Answer_On_Create Record-Triggered Flow
 *               when a new Case is created.
 *
 * ARCHITECTURE:
 *   Record-Triggered Flow (After Insert, Case)
 *       → RAGGatewayQueueable (Queueable + AllowsCallouts)
 *           → Named Credential: RAG_AI_Gateway
 *               → FastAPI AI Gateway (POST /query)
 *                   → LangGraph (Guardrails → Redis Cache → Pinecone → LLM)
 *                       → JSON response { answer, model_used, cache_status, ... }
 *           → Update Case fields (AI_RAG_Answer__c, AI_RAG_Model_Used__c,
 *                                 AI_RAG_Cache_Status__c, AI_RAG_Generated_At__c)
 *
 * CRITICAL RULES APPLIED:
 *   1. AI_RAG_Answer__c is LongTextArea — NEVER used in SOQL WHERE clause.
 *      Salesforce throws "field cannot be filtered" if you put LongTextArea
 *      in a WHERE condition. Idempotency is checked in Apex code AFTER fetch.
 *
 *   2. Only filterable fields (Id, Subject, Description, Status, Priority,
 *      Type, Origin, AI_RAG_Model_Used__c, AI_RAG_Cache_Status__c,
 *      AI_RAG_Generated_At__c) are used in the SELECT WHERE clause.
 *      AI_RAG_Answer__c is selected but ONLY to check its value in Apex.
 *
 *   3. Callouts require Queueable + Database.AllowsCallouts.
 *      Flows cannot make callouts directly — they call this via @InvocableMethod.
 *
 * @author   Your Name
 * @version  2.0  (Enterprise RAG Gateway — Project 2)
 */
public class RAGGatewayQueueable implements Queueable, Database.AllowsCallouts {

    // ─── Constants ────────────────────────────────────────────────────────────
    private static final String NAMED_CREDENTIAL  = 'RAG_AI_Gateway';
    private static final String QUERY_ENDPOINT    = '/query';
    private static final Integer TIMEOUT_MS       = 30000;   // 30 sec
    private static final Integer MAX_DESC_CHARS   = 2000;    // prevent token overflow
    private static final Integer MAX_SUBJECT_CHARS= 255;
    private static final Integer DEFAULT_TOP_K    = 5;

    // ─── Instance variables ───────────────────────────────────────────────────
    private final Id     caseId;
    private final String question;   // explicit question from Flow/caller
    private final String domain;     // billing | technical | general

    // ─── Constructor ──────────────────────────────────────────────────────────
    public RAGGatewayQueueable(Id caseId, String question, String domain) {
        this.caseId   = caseId;
        this.question = question;
        this.domain   = String.isBlank(domain) ? 'technical' : domain.toLowerCase().trim();
    }

    // ─── Execute ──────────────────────────────────────────────────────────────
    public void execute(QueueableContext ctx) {
        Case c = fetchCase(caseId);
        if (c == null) return;

        String payload   = buildPayload(c);
        HttpResponse res = makeCallout(payload);

        if (res == null) return;

        if (res.getStatusCode() == 200) {
            handleSuccessResponse(res.getBody(), caseId);
        } else {
            logError('execute', caseId,
                'Gateway returned HTTP ' + res.getStatusCode()
                + ' — Body: ' + res.getBody().left(300));
        }
    }

    // ─── Step 1: Fetch Case ───────────────────────────────────────────────────
    /**
     * IMPORTANT — Field selection rules:
     *
     * SELECTED but NOT filtered: AI_RAG_Answer__c
     *   This is a LongTextArea. We CAN include it in SELECT (to read its value)
     *   but we CANNOT use it in WHERE (Salesforce throws "field cannot be filtered").
     *   The idempotency check is done in Apex code below: String.isNotBlank(c.AI_RAG_Answer__c)
     *
     * All other fields used in WHERE (Id) are standard filterable fields.
     *
     * Fields NOT in SELECT:
     *   AI_RAG_Model_Used__c, AI_RAG_Cache_Status__c — Text fields, filterable,
     *   but we do not need them here. They are only written (not read) by this class.
     */
    private Case fetchCase(Id caseId) {
        List<Case> cases = [
            SELECT Id,
                   Subject,
                   Description,
                   Status,
                   Priority,
                   Type,
                   Origin,
                   Account.Name,
                   Contact.Name,
                   AI_RAG_Answer__c          // LongTextArea — selected to check value,
                                             // NOT used in WHERE clause
            FROM   Case
            WHERE  Id = :caseId             // Id is always filterable
            LIMIT  1
        ];

        if (cases.isEmpty()) {
            logError('fetchCase', caseId, 'Case record not found.');
            return null;
        }

        Case c = cases[0];

        // ── Idempotency guard (in Apex code, NOT in SOQL) ──────────────────────
        // AI_RAG_Answer__c is LongTextArea — cannot be used in WHERE.
        // We fetch the record first, then check the field value here.
        // If answer already exists, skip — prevents duplicate LLM calls.
        if (String.isNotBlank(c.AI_RAG_Answer__c)) {
            logError('fetchCase', caseId,
                'Skipped — AI_RAG_Answer__c already populated. Idempotency guard triggered.');
            return null;
        }

        return c;
    }

    // ─── Step 2: Build JSON payload ───────────────────────────────────────────
    private String buildPayload(Case c) {
        // Use explicit question if provided; fall back to Case Subject
        String q = String.isNotBlank(question)
            ? question.left(MAX_SUBJECT_CHARS)
            : truncate(c.Subject, MAX_SUBJECT_CHARS);

        // Truncate description to avoid LLM token overflow
        String ctx = truncate(c.Description, MAX_DESC_CHARS);

        Map<String, Object> payload = new Map<String, Object>{
            'case_id'      => (String) caseId,
            'question'     => q,
            'domain'       => domain,
            'context'      => ctx,
            'top_k'        => DEFAULT_TOP_K,
            'status'       => c.Status,
            'priority'     => c.Priority,
            'case_type'    => c.Type,
            'origin'       => c.Origin,
            'account_name' => (c.Account != null ? c.Account.Name : ''),
            'contact_name' => (c.Contact != null ? c.Contact.Name : '')
        };

        return JSON.serialize(payload);
    }

    // ─── Step 3: HTTP Callout to RAG Gateway ──────────────────────────────────
    private HttpResponse makeCallout(String body) {
        try {
            HttpRequest req = new HttpRequest();
            req.setEndpoint('callout:' + NAMED_CREDENTIAL + QUERY_ENDPOINT);
            req.setMethod('POST');
            req.setHeader('Content-Type', 'application/json');
            req.setHeader('Accept', 'application/json');
            req.setTimeout(TIMEOUT_MS);
            req.setBody(body);

            HttpResponse res = new Http().send(req);
            logDebug('makeCallout', caseId,
                'HTTP ' + res.getStatusCode() + ' received from gateway.');
            return res;

        } catch (CalloutException e) {
            logError('makeCallout', caseId,
                'Callout exception: ' + e.getMessage());
            return null;
        }
    }

    // ─── Step 4: Handle 200 response ──────────────────────────────────────────
    /**
     * Expected gateway JSON response structure:
     * {
     *   "case_id"       : "500Hs00001XyZaABC",
     *   "answer"        : "To reset the portal password...",
     *   "safety_status" : "PASSED" | "BLOCKED",
     *   "cache_status"  : "HIT" | "MISS",
     *   "model_used"    : "gpt-4o-mini",
     *   "tokens_used"   : 312,
     *   "latency_ms"    : 1847,
     *   "pii_redacted"  : false,
     *   "generated_at"  : "2026-03-18T10:30:00+00:00"
     * }
     */
    private void handleSuccessResponse(String responseBody, Id caseId) {
        try {
            Map<String, Object> data =
                (Map<String, Object>) JSON.deserializeUntyped(responseBody);

            String answer       = (String)  data.get('answer');
            String safetyStatus = (String)  data.get('safety_status');
            String cacheStatus  = (String)  data.get('cache_status');
            String modelUsed    = (String)  data.get('model_used');
            Object tokensObj    =           data.get('tokens_used');
            Object latencyObj   =           data.get('latency_ms');

            // Guard: empty answer
            if (String.isBlank(answer)) {
                logError('handleSuccessResponse', caseId,
                    'Gateway returned empty answer field.');
                return;
            }

            // Safety blocked — write placeholder so agent knows AI was attempted
            if ('BLOCKED' == safetyStatus) {
                logError('handleSuccessResponse', caseId,
                    'Gateway safety filter blocked the response.');
                answer = '[AI answer unavailable — query blocked by safety filter. '
                       + 'Please review case details manually or escalate to a specialist.]';
            }

            // Write all 4 fields
            writeCaseFields(caseId, answer, modelUsed, cacheStatus);

        } catch (Exception e) {
            logError('handleSuccessResponse', caseId,
                'JSON parse error: ' + e.getMessage()
                + ' | Body snippet: ' + responseBody.left(200));
        }
    }

    // ─── Step 5: DML update ───────────────────────────────────────────────────
    /**
     * Writes all 4 RAG fields in a single DML operation.
     * NOTE: AI_RAG_Answer__c is a LongTextArea — we can WRITE to it here,
     * we just cannot use it in SOQL WHERE clauses.
     */
    private void writeCaseFields(
        Id     caseId,
        String answer,
        String modelUsed,
        String cacheStatus
    ) {
        try {
            update new Case(
                Id                    = caseId,
                AI_RAG_Answer__c      = answer,          // LongTextArea — write is fine
                AI_RAG_Model_Used__c  = modelUsed,
                AI_RAG_Cache_Status__c= cacheStatus,
                AI_RAG_Generated_At__c= System.now()
            );
            logDebug('writeCaseFields', caseId,
                'Case updated successfully. Cache: ' + cacheStatus
                + ' | Model: ' + modelUsed);
        } catch (DmlException e) {
            logError('writeCaseFields', caseId,
                'DML update failed: ' + e.getMessage());
        }
    }

    // ─── Helpers ──────────────────────────────────────────────────────────────
    private String truncate(String val, Integer maxLen) {
        if (String.isBlank(val)) return '';
        return val.length() > maxLen
            ? val.substring(0, maxLen) + '...[truncated]'
            : val;
    }

    private void logError(String method, Id recordId, String msg) {
        System.debug(LoggingLevel.ERROR,
            '[RAGGateway][' + method + '] CaseId=' + recordId + ' | ' + msg);
    }

    private void logDebug(String method, Id recordId, String msg) {
        System.debug(LoggingLevel.DEBUG,
            '[RAGGateway][' + method + '] CaseId=' + recordId + ' | ' + msg);
    }

    // ─── @InvocableMethod — called from Flow or Agentforce Action ─────────────
    @InvocableMethod(
        label       = 'Query Enterprise RAG Knowledge Base'
        description = 'Enqueues an async callout to the RAG AI Gateway (LangGraph + Pinecone + Redis + OpenAI). Answer is written back to Case.AI_RAG_Answer__c.'
    )
    public static void queryRAG(List<RAGInput> inputs) {
        for (RAGInput inp : inputs) {
            if (inp.caseId == null) continue;
            if (String.isBlank(inp.question)) continue;
            System.enqueueJob(new RAGGatewayQueueable(
                inp.caseId,
                inp.question,
                inp.domain
            ));
        }
    }

    // ─── Inner class: InvocableMethod input ───────────────────────────────────
    public class RAGInput {
        @InvocableVariable(
            label       = 'Case Record ID'
            description = 'The Salesforce Case ID (15 or 18 character)'
            required    = true
        )
        public Id caseId;

        @InvocableVariable(
            label       = 'Question'
            description = 'The question to send to the RAG knowledge base. If blank, Case Subject is used.'
            required    = true
        )
        public String question;

        @InvocableVariable(
            label       = 'Knowledge Domain'
            description = 'Pinecone namespace to search: billing | technical | general. Defaults to general.'
            required    = false
        )
        public String domain;
    }
}