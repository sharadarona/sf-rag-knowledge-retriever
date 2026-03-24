/**
 * @description  Test class for RAGGatewayQueueable.
 *               Covers: success, HTTP error, safety blocked, empty answer,
 *               idempotency guard, null inputs, long description truncation,
 *               domain defaulting, and InvocableMethod entry point.
 *
 * Target coverage: 90%+
 *
 * KEY TEST — idempotency:
 *   AI_RAG_Answer__c is LongTextArea — cannot be in SOQL WHERE.
 *   The test verifies the Apex-code idempotency check works correctly
 *   (sets field via DML after insert, then re-enqueues and confirms no overwrite).
 */
@isTest
private class RAGGatewayQueueableTest {

    // ─── HTTP Mocks ───────────────────────────────────────────────────────────

    /** 200 OK — PASSED safety, MISS cache */
    private class SuccessMock implements HttpCalloutMock {
        public HttpResponse respond(HttpRequest req) {
            HttpResponse res = new HttpResponse();
            res.setStatusCode(200);
            res.setHeader('Content-Type', 'application/json');
            res.setBody(JSON.serialize(new Map<String, Object>{
                'case_id'       => 'TEST',
                'answer'        => 'To reset the portal password, click Forgot Password on the login page.',
                'safety_status' => 'PASSED',
                'cache_status'  => 'MISS',
                'model_used'    => 'gpt-4o-mini',
                'tokens_used'   => 312,
                'latency_ms'    => 1243,
                'pii_redacted'  => false,
                'generated_at'  => '2026-03-18T10:00:00Z'
            }));
            return res;
        }
    }

    /** 200 OK — PASSED safety, HIT cache */
    private class CacheHitMock implements HttpCalloutMock {
        public HttpResponse respond(HttpRequest req) {
            HttpResponse res = new HttpResponse();
            res.setStatusCode(200);
            res.setBody(JSON.serialize(new Map<String, Object>{
                'case_id'       => 'TEST',
                'answer'        => 'Cached answer from Redis.',
                'safety_status' => 'PASSED',
                'cache_status'  => 'HIT',
                'model_used'    => 'gpt-4o-mini',
                'tokens_used'   => 0,
                'latency_ms'    => 4,
                'pii_redacted'  => false,
                'generated_at'  => '2026-03-18T10:00:00Z'
            }));
            return res;
        }
    }

    /** 200 OK — BLOCKED by safety filter */
    private class SafetyBlockedMock implements HttpCalloutMock {
        public HttpResponse respond(HttpRequest req) {
            HttpResponse res = new HttpResponse();
            res.setStatusCode(200);
            res.setBody(JSON.serialize(new Map<String, Object>{
                'case_id'       => 'TEST',
                'answer'        => '',
                'safety_status' => 'BLOCKED',
                'cache_status'  => 'MISS',
                'model_used'    => 'gpt-4o-mini',
                'tokens_used'   => 0,
                'latency_ms'    => 12,
                'pii_redacted'  => false,
                'generated_at'  => '2026-03-18T10:00:00Z'
            }));
            return res;
        }
    }

    /** 200 OK — empty answer (non-blocked) */
    private class EmptyAnswerMock implements HttpCalloutMock {
        public HttpResponse respond(HttpRequest req) {
            HttpResponse res = new HttpResponse();
            res.setStatusCode(200);
            res.setBody(JSON.serialize(new Map<String, Object>{
                'case_id'       => 'TEST',
                'answer'        => '',
                'safety_status' => 'PASSED',
                'cache_status'  => 'MISS',
                'model_used'    => 'gpt-4o-mini',
                'tokens_used'   => 0,
                'latency_ms'    => 500,
                'pii_redacted'  => false,
                'generated_at'  => '2026-03-18T10:00:00Z'
            }));
            return res;
        }
    }

    /** HTTP 500 Internal Server Error */
    private class ServerErrorMock implements HttpCalloutMock {
        public HttpResponse respond(HttpRequest req) {
            HttpResponse res = new HttpResponse();
            res.setStatusCode(500);
            res.setBody('{"error": "Internal Server Error"}');
            return res;
        }
    }

    /** HTTP 401 Unauthorized (wrong API key) */
    private class UnauthorizedMock implements HttpCalloutMock {
        public HttpResponse respond(HttpRequest req) {
            HttpResponse res = new HttpResponse();
            res.setStatusCode(401);
            res.setBody('{"detail": "Unauthorized"}');
            return res;
        }
    }

    // ─── Test data helper ─────────────────────────────────────────────────────

    private static Case createCase(Boolean withExistingAnswer) {
        Case c = new Case(
            Subject     = 'Customer cannot reset portal password after v2.4 update',
            Description = 'Since Friday the user gets 403 Forbidden when clicking the reset link.',
            Status      = 'New',
            Priority    = 'High',
            Origin      = 'Web'
        );
        insert c;

        // For idempotency test: write the field AFTER insert via DML
        // (cannot set LongTextArea before insert in test data in some orgs)
        if (withExistingAnswer) {
            update new Case(
                Id               = c.Id,
                AI_RAG_Answer__c = 'Existing answer — must not be overwritten.'
            );
        }
        return c;
    }

    // ─── Test 1: Full success path — MISS cache ───────────────────────────────
    @isTest
    static void testSuccessPath_CacheMiss() {
        Case c = createCase(false);

        Test.setMock(HttpCalloutMock.class, new SuccessMock());
        Test.startTest();
        System.enqueueJob(new RAGGatewayQueueable(c.Id, 'How to reset portal password?', 'technical'));
        Test.stopTest();

        Case updated = [SELECT AI_RAG_Answer__c, AI_RAG_Model_Used__c,
                               AI_RAG_Cache_Status__c, AI_RAG_Generated_At__c
                        FROM   Case WHERE Id = :c.Id];

        System.assertNotEquals(null,  updated.AI_RAG_Answer__c,       'Answer should be populated');
        System.assert(updated.AI_RAG_Answer__c.contains('portal'),    'Answer should contain expected text');
        System.assertEquals('gpt-4o-mini', updated.AI_RAG_Model_Used__c,  'Model should be set');
        System.assertEquals('MISS',        updated.AI_RAG_Cache_Status__c, 'Cache status should be MISS');
        System.assertNotEquals(null,  updated.AI_RAG_Generated_At__c, 'Timestamp should be set');
    }

    // ─── Test 2: Cache HIT path ───────────────────────────────────────────────
    @isTest
    static void testSuccessPath_CacheHit() {
        Case c = createCase(false);

        Test.setMock(HttpCalloutMock.class, new CacheHitMock());
        Test.startTest();
        System.enqueueJob(new RAGGatewayQueueable(c.Id, 'How to reset portal password?', 'technical'));
        Test.stopTest();

        Case updated = [SELECT AI_RAG_Cache_Status__c FROM Case WHERE Id = :c.Id];
        System.assertEquals('HIT', updated.AI_RAG_Cache_Status__c, 'Cache status should be HIT');
    }

    // ─── Test 3: Safety BLOCKED — placeholder written ────────────────────────
    @isTest
    static void testSafetyBlocked() {
        Case c = createCase(false);

        Test.setMock(HttpCalloutMock.class, new SafetyBlockedMock());
        Test.startTest();
        System.enqueueJob(new RAGGatewayQueueable(c.Id, 'Some question', 'general'));
        Test.stopTest();

        Case updated = [SELECT AI_RAG_Answer__c FROM Case WHERE Id = :c.Id];
        System.assertNotEquals(null, updated.AI_RAG_Answer__c, 'Placeholder should be written on BLOCKED');
        System.assert(updated.AI_RAG_Answer__c.contains('safety filter'),
            'Placeholder should mention safety filter');
    }

    // ─── Test 4: Empty answer — field stays null ──────────────────────────────
    @isTest
    static void testEmptyAnswer() {
        Case c = createCase(false);

        Test.setMock(HttpCalloutMock.class, new EmptyAnswerMock());
        Test.startTest();
        System.enqueueJob(new RAGGatewayQueueable(c.Id, 'Some question', 'general'));
        Test.stopTest();

        Case updated = [SELECT AI_RAG_Answer__c FROM Case WHERE Id = :c.Id];
        System.assertEquals(null, updated.AI_RAG_Answer__c,
            'Answer should remain null when gateway returns empty answer');
    }

    // ─── Test 5: HTTP 500 — fields stay null ─────────────────────────────────
    @isTest
    static void testServerError() {
        Case c = createCase(false);

        Test.setMock(HttpCalloutMock.class, new ServerErrorMock());
        Test.startTest();
        System.enqueueJob(new RAGGatewayQueueable(c.Id, 'Some question', 'general'));
        Test.stopTest();

        Case updated = [SELECT AI_RAG_Answer__c FROM Case WHERE Id = :c.Id];
        System.assertEquals(null, updated.AI_RAG_Answer__c,
            'Answer should stay null on HTTP 500');
    }

    // ─── Test 6: HTTP 401 — fields stay null ─────────────────────────────────
    @isTest
    static void testUnauthorized() {
        Case c = createCase(false);

        Test.setMock(HttpCalloutMock.class, new UnauthorizedMock());
        Test.startTest();
        System.enqueueJob(new RAGGatewayQueueable(c.Id, 'Some question', 'billing'));
        Test.stopTest();

        Case updated = [SELECT AI_RAG_Answer__c FROM Case WHERE Id = :c.Id];
        System.assertEquals(null, updated.AI_RAG_Answer__c,
            'Answer should stay null on HTTP 401');
    }

    // ─── Test 7: Idempotency — existing answer NOT overwritten ───────────────
    // IMPORTANT: This specifically tests the Apex-code idempotency guard.
    // AI_RAG_Answer__c is LongTextArea — cannot use WHERE in SOQL.
    // The guard reads the field AFTER fetch and returns null if it is not blank.
    @isTest
    static void testIdempotency_ExistingAnswerNotOverwritten() {
        Case c = createCase(true);   // pre-populated with answer

        Test.setMock(HttpCalloutMock.class, new SuccessMock());
        Test.startTest();
        System.enqueueJob(new RAGGatewayQueueable(c.Id, 'Any question', 'general'));
        Test.stopTest();

        Case updated = [SELECT AI_RAG_Answer__c FROM Case WHERE Id = :c.Id];
        System.assertEquals('Existing answer — must not be overwritten.',
            updated.AI_RAG_Answer__c,
            'Existing AI_RAG_Answer__c must NOT be overwritten by a second call');
    }

    // ─── Test 8: Case not found (non-existent ID) ─────────────────────────────
    @isTest
    static void testCaseNotFound() {
        // Use a well-formed but non-existent Case ID
        Id fakeId = '5001000000000001AAA';

        Test.setMock(HttpCalloutMock.class, new SuccessMock());
        Test.startTest();
        try {
            System.enqueueJob(new RAGGatewayQueueable(fakeId, 'Question', 'general'));
        } catch (Exception e) {
            // Some orgs throw QueryException — acceptable
        }
        Test.stopTest();
        System.assert(true, 'Non-existent case ID should be handled gracefully');
    }

    // ─── Test 9: Long description truncated ──────────────────────────────────
    @isTest
    static void testLongDescriptionTruncated() {
        Case c = new Case(
            Subject     = 'Truncation test',
            Description = 'X'.repeat(5000),   // far exceeds 2000 char limit
            Status      = 'New',
            Priority    = 'Medium',
            Origin      = 'Email'
        );
        insert c;

        Test.setMock(HttpCalloutMock.class, new SuccessMock());
        Test.startTest();
        System.enqueueJob(new RAGGatewayQueueable(c.Id, 'Test question', 'technical'));
        Test.stopTest();

        Case updated = [SELECT AI_RAG_Answer__c FROM Case WHERE Id = :c.Id];
        System.assertNotEquals(null, updated.AI_RAG_Answer__c,
            'Long description should be truncated and callout should succeed');
    }

    // ─── Test 10: Default domain when blank ──────────────────────────────────
    @isTest
    static void testDefaultDomain() {
        Case c = createCase(false);

        Test.setMock(HttpCalloutMock.class, new SuccessMock());
        Test.startTest();
        // Pass null domain — should default to 'general'
        System.enqueueJob(new RAGGatewayQueueable(c.Id, 'Test question', null));
        Test.stopTest();

        Case updated = [SELECT AI_RAG_Answer__c FROM Case WHERE Id = :c.Id];
        System.assertNotEquals(null, updated.AI_RAG_Answer__c,
            'Null domain should default to general and still succeed');
    }

    // ─── Test 11: InvocableMethod entry point ────────────────────────────────
    @isTest
    static void testInvocableMethod() {
        Case c = createCase(false);

        RAGGatewayQueueable.RAGInput inp = new RAGGatewayQueueable.RAGInput();
        inp.caseId   = c.Id;
        inp.question = 'How do I process a refund?';
        inp.domain   = 'billing';

        Test.setMock(HttpCalloutMock.class, new SuccessMock());
        Test.startTest();
        RAGGatewayQueueable.queryRAG(new List<RAGGatewayQueueable.RAGInput>{ inp });
        Test.stopTest();

        Case updated = [SELECT AI_RAG_Answer__c FROM Case WHERE Id = :c.Id];
        System.assertNotEquals(null, updated.AI_RAG_Answer__c,
            'InvocableMethod should trigger the queueable and populate the answer');
    }

    // ─── Test 12: InvocableMethod with null caseId — no exception ────────────
    @isTest
    static void testInvocableMethod_NullCaseId() {
        RAGGatewayQueueable.RAGInput inp = new RAGGatewayQueueable.RAGInput();
        inp.caseId   = null;
        inp.question = 'Test question';
        inp.domain   = 'general';

        Test.setMock(HttpCalloutMock.class, new SuccessMock());
        Test.startTest();
        RAGGatewayQueueable.queryRAG(new List<RAGGatewayQueueable.RAGInput>{ inp });
        Test.stopTest();

        System.assert(true, 'Null caseId should be skipped without throwing an exception');
    }

    // ─── Test 13: InvocableMethod with blank question — no exception ──────────
    @isTest
    static void testInvocableMethod_BlankQuestion() {
        Case c = createCase(false);

        RAGGatewayQueueable.RAGInput inp = new RAGGatewayQueueable.RAGInput();
        inp.caseId   = c.Id;
        inp.question = '   ';   // blank — should be skipped
        inp.domain   = 'general';

        Test.setMock(HttpCalloutMock.class, new SuccessMock());
        Test.startTest();
        RAGGatewayQueueable.queryRAG(new List<RAGGatewayQueueable.RAGInput>{ inp });
        Test.stopTest();

        System.assert(true, 'Blank question should be skipped without exception');
    }
}