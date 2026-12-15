package org.egov.pgr.service;

import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import com.fasterxml.jackson.databind.node.ObjectNode;
import org.egov.common.contract.request.RequestInfo;
import org.egov.common.contract.request.Role;
import org.egov.common.contract.request.User;
import org.egov.pgr.service.ChronologyService.ComplaintContext;
import org.egov.pgr.config.PGRConfiguration;
import org.egov.pgr.repository.PGRRepository;
import org.egov.pgr.repository.ServiceRequestRepository;
import org.egov.pgr.util.MDMSUtils;
import org.egov.pgr.web.models.RequestSearchCriteria;
import org.egov.pgr.web.models.Service;
import org.egov.pgr.web.models.ServiceWrapper;
import org.egov.tracer.model.CustomException;
import org.mockito.ArgumentCaptor;
import org.junit.jupiter.api.Test;

import java.util.List;
import java.util.Map;
import java.util.Set;

import static org.junit.jupiter.api.Assertions.assertDoesNotThrow;
import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertTrue;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.mockito.ArgumentMatchers.any;
import static org.mockito.ArgumentMatchers.anyString;
import static org.mockito.ArgumentMatchers.eq;
import static org.mockito.Mockito.mock;
import static org.mockito.Mockito.never;
import static org.mockito.Mockito.times;
import static org.mockito.Mockito.verify;
import static org.mockito.Mockito.when;

/**
 * CRQ v2 AC-03 — the filtering core, fed with a fixture modelled on a real
 * egov-workflow-v2 process/_search payload (captured live: an internal
 * COMMENT, a closing RESOLVE, and the citizen's own APPLY).
 */
class ChronologyServiceTest {

    private static final ObjectMapper M = new ObjectMapper();
    private static final String COMPLAINANT = "citizen-uuid-1";
    private static final String OFFICER = "officer-uuid-9";
    private static final String BID = "PG-PGR-2026-09-08-000001";
    private static final String CHATBOT = "chatbot-svc-uuid";

    private ObjectNode fixture() {
        try {
            return (ObjectNode) M.readTree("""
            {"ResponseInfo":{"status":"successful"},
             "ProcessInstances":[
               {"businessId":"%1$s","action":"RESOLVE",
                "comment":"Resolvido: closing entry - the citizen SHOULD read this",
                "documents":[{"documentType":"PHOTO","fileStoreId":"closing-file-1"}],
                "assigner":{"uuid":"%2$s","name":"Officer Nine","userName":"OFF9","mobileNumber":"840000009","roles":[{"code":"EMPLOYEE"}]},
                "assignes":null,
                "state":{"state":"RESOLVED","applicationStatus":"RESOLVED"},
                "nextActions":[{"action":"RATE","roles":["CITIZEN"]}],
                "auditDetails":{"createdTime":1},"escalated":false},
               {"businessId":"%1$s","action":"COMMENT",
                "comment":"INTERNAL NOTE - the citizen must NEVER read this",
                "documents":[{"documentType":"PHOTO","fileStoreId":"secret-file-7"}],
                "assigner":{"uuid":"%2$s","name":"Officer Nine","userName":"OFF9","mobileNumber":"840000009","roles":[{"code":"EMPLOYEE"}]},
                "assignes":[{"uuid":"%2$s","name":"Officer Nine","mobileNumber":"840000009"}],
                "state":{"state":"PENDING","applicationStatus":"PENDING"},
                "nextActions":[],"auditDetails":{"createdTime":2},"escalated":false},
               {"businessId":"%1$s","action":"APPLY",
                "comment":"my own words",
                "documents":[{"documentType":"PHOTO","fileStoreId":"my-file-2"}],
                "assigner":{"uuid":"%3$s","name":"Maria Cossa","userName":"841234567","mobileNumber":"841234567","roles":[{"code":"CITIZEN"}]},
                "assignes":null,
                "state":{"state":"PENDING","applicationStatus":"PENDING"},
                "nextActions":[],"auditDetails":{"createdTime":3},"escalated":false}
             ]}""".formatted(BID, OFFICER, COMPLAINANT));
        } catch (Exception e) {
            throw new RuntimeException(e);
        }
    }

    private RequestInfo requester(String type, String uuid, String... roles) {
        User u = User.builder().type(type).uuid(uuid)
                .roles(java.util.Arrays.stream(roles).map(c -> Role.builder().code(c).build()).toList())
                .build();
        RequestInfo ri = new RequestInfo();
        ri.setUserInfo(u);
        return ri;
    }

    private RequestInfo complainant(String name) {
        RequestInfo ri = requester("CITIZEN", COMPLAINANT, "CITIZEN");
        ri.getUserInfo().setName(name);
        return ri;
    }

    /** The fixture with its APPLY step submitted by someone other than the complainant. */
    private ObjectNode filedBy(String uuid, String name, String mobile) {
        ObjectNode root = fixture();
        ((ObjectNode) root.get("ProcessInstances").get(2)).set("assigner", M.createObjectNode()
                .put("uuid", uuid).put("name", name).put("userName", mobile).put("mobileNumber", mobile)
                .set("roles", M.createArrayNode().add(M.createObjectNode().put("code", "EMPLOYEE"))));
        return root;
    }

    private Map<String, ComplaintContext> ctx(boolean confidential) {
        return ctx(confidential, false);
    }

    private Map<String, ComplaintContext> ctx(boolean confidential, boolean viewerAuthorized) {
        return Map.of(BID, new ComplaintContext(COMPLAINANT, confidential, "IGE", viewerAuthorized));
    }

    // ---------- complainant (citizen) view ----------

    @Test
    void complainantSeesStatusOnlyForInternalSteps() {
        ObjectNode root = fixture();
        ChronologyService.filterForRequester(root, requester("CITIZEN", COMPLAINANT, "CITIZEN"), ctx(false));
        JsonNode comment = root.get("ProcessInstances").get(1);
        assertEquals("COMMENT", comment.get("action").asText());
        assertTrue(comment.get("comment").isNull(), "internal comment must be stripped");
        assertTrue(comment.get("documents").isNull(), "internal attachments must be stripped");
        assertTrue(comment.get("assigner").isNull(), "employee identity must be stripped");
        assertTrue(comment.get("assignes").isNull());
        // status survives: the citizen still sees the complaint moved
        assertEquals("PENDING", comment.get("state").get("state").asText());
        assertEquals(2, comment.get("auditDetails").get("createdTime").asInt());
    }

    @Test
    void complainantKeepsTheClosingEntryContentWithoutTheEmployeeIdentity() {
        ObjectNode root = fixture();
        ChronologyService.filterForRequester(root, requester("CITIZEN", COMPLAINANT, "CITIZEN"), ctx(false));
        JsonNode resolve = root.get("ProcessInstances").get(0);
        assertTrue(resolve.get("comment").asText().contains("closing entry"));
        assertEquals("closing-file-1", resolve.get("documents").get(0).get("fileStoreId").asText());
        assertTrue(resolve.get("assigner").isNull(), "closing entry must not name the employee");
        // the citizen's action buttons still work
        assertEquals("RATE", resolve.get("nextActions").get(0).get("action").asText());
    }

    @Test
    void complainantSeesTheRequestForInformationStatusOnly() {
        // igsae CMS workflow: INVESTIGATION --AWAITINGINFORMATION--> INFOFROMCITIZEN.
        // Product decision (issue #94): the officer's request for information
        // is internal like every other employee step. The citizen sees the
        // step and its state (the complaint is waiting on them) but neither
        // the officer's text nor attachments nor identity; the question is
        // relayed out of band and staff record the answer.
        ObjectNode root = fixture();
        ObjectNode question = (ObjectNode) root.get("ProcessInstances").get(1);
        question.put("action", "AWAITINGINFORMATION");
        question.put("comment", "Por favor indique o numero do processo.");
        ((ObjectNode) question.get("state")).put("state", "INFOFROMCITIZEN");
        ChronologyService.filterForRequester(root, requester("CITIZEN", COMPLAINANT, "CITIZEN"), ctx(false));
        JsonNode filtered = root.get("ProcessInstances").get(1);
        assertEquals("AWAITINGINFORMATION", filtered.get("action").asText());
        assertTrue(filtered.get("comment").isNull(), "the officer's question must not reach the citizen payload");
        assertTrue(filtered.get("documents").isNull(), "nor its attachments");
        assertTrue(filtered.get("assigner").isNull(), "nor the employee identity");
        assertTrue(filtered.get("assignes").isNull());
        // the step itself still shows: the citizen sees the complaint is waiting on them
        assertEquals("INFOFROMCITIZEN", filtered.get("state").get("state").asText());
    }

    @Test
    void supervisorResolutionStaysStatusOnly_parityWithTheCitizenUi() {
        // Deliberate: the citizen UI has never shown the RESOLVEBYSUPERVISOR
        // comment, so the endpoint strips it too — parity, not a new rule.
        ObjectNode root = fixture();
        ((ObjectNode) root.get("ProcessInstances").get(0)).put("action", "RESOLVEBYSUPERVISOR");
        ChronologyService.filterForRequester(root, requester("CITIZEN", COMPLAINANT, "CITIZEN"), ctx(false));
        JsonNode resolve = root.get("ProcessInstances").get(0);
        assertTrue(resolve.get("comment").isNull());
        assertTrue(resolve.get("assigner").isNull());
    }

    @Test
    void aMissingActionDegradesToStatusOnlyInsteadOf500() {
        // Set.of collections throw on contains(null); a migrated row without an
        // action must degrade to status-only, not NPE the whole chronology.
        ObjectNode root = fixture();
        ((ObjectNode) root.get("ProcessInstances").get(1)).remove("action");
        assertDoesNotThrow(() ->
                ChronologyService.filterForRequester(root, requester("CITIZEN", COMPLAINANT, "CITIZEN"), ctx(false)));
        JsonNode step = root.get("ProcessInstances").get(1);
        assertTrue(step.get("comment").isNull());
        assertTrue(step.get("assigner").isNull());
    }

    @Test
    void complainantsOwnStepStaysWhole() {
        ObjectNode root = fixture();
        ChronologyService.filterForRequester(root, requester("CITIZEN", COMPLAINANT, "CITIZEN"), ctx(false));
        JsonNode apply = root.get("ProcessInstances").get(2);
        assertEquals("my own words", apply.get("comment").asText());
        assertEquals("Maria Cossa", apply.get("assigner").get("name").asText());
    }

    @Test
    void complainantsOwnStepDropsTheOfficerItWasRoutedTo() {
        // Regression (UAT PRD-2026-000001): a citizen's own REOPEN/APPLY names,
        // in assignes, the OFFICER it was routed TO. That is an employee
        // identity and must not reach the citizen even on their own step.
        ObjectNode root = fixture();
        ObjectNode apply = (ObjectNode) root.get("ProcessInstances").get(2);
        apply.set("assignes", M.createArrayNode().add(
                M.createObjectNode().put("uuid", "officer-routed-to").put("name", "MISAU Supervisor 1")));
        ChronologyService.filterForRequester(root, requester("CITIZEN", COMPLAINANT, "CITIZEN"), ctx(false));
        JsonNode own = root.get("ProcessInstances").get(2);
        assertEquals("my own words", own.get("comment").asText(), "own comment stays");
        assertEquals("Maria Cossa", own.get("assigner").get("name").asText(), "the citizen's own identity stays");
        assertTrue(own.get("assignes").isNull(), "but the officer it was routed to must be stripped");
    }

    // #215: the chatbot (and a reception officer) file with their own account, so the workflow
    // records them as the APPLY actor. To the complainant the filing is still their own step.
    @Test
    void complainantSeesAFilingSubmittedForThemAsTheirOwn() {
        ObjectNode root = filedBy(CHATBOT, "WhatsApp Bot", "849999999");
        ChronologyService.filterForRequester(root, complainant("Maria Cossa"), ctx(false));
        JsonNode apply = root.get("ProcessInstances").get(2);
        assertEquals(COMPLAINANT, apply.get("assigner").get("uuid").asText());
        assertEquals("Maria Cossa", apply.get("assigner").get("name").asText());
        assertEquals("my own words", apply.get("comment").asText(), "the filing's description is the citizen's");
        assertEquals("my-file-2", apply.get("documents").get(0).get("fileStoreId").asText());
        assertTrue(apply.get("assignes").isNull());
        String payload = root.toString();
        assertFalse(payload.contains(CHATBOT), "the submitting account's uuid must not reach the citizen");
        assertFalse(payload.contains("WhatsApp Bot"));
        assertFalse(payload.contains("849999999"), "nor its phone");
    }

    @Test
    void aFilingByAReceptionOfficerCarriesOnlyTheComplainantsIdentity() {
        ObjectNode root = filedBy("reception-uuid-4", "Reception Officer Four", "840000004");
        ChronologyService.filterForRequester(root, complainant("Maria Cossa"), ctx(true));
        JsonNode assigner = root.get("ProcessInstances").get(2).get("assigner");
        assertEquals(COMPLAINANT, assigner.get("uuid").asText());
        assertEquals("Maria Cossa", assigner.get("name").asText(), "the complainant sees their own identity, confidential or not");
        assertFalse(assigner.has("mobileNumber"));
        assertFalse(assigner.has("userName"));
        assertFalse(root.toString().contains("Reception Officer Four"));
    }

    @Test
    void onlyTheFilingIsTreatedAsTheComplainants() {
        // Another step an officer performs is still internal: no content, no identity.
        ObjectNode root = filedBy(CHATBOT, "WhatsApp Bot", "849999999");
        ((ObjectNode) root.get("ProcessInstances").get(2)).put("action", "ASSIGN");
        ChronologyService.filterForRequester(root, complainant("Maria Cossa"), ctx(false));
        JsonNode step = root.get("ProcessInstances").get(2);
        assertTrue(step.get("assigner").isNull());
        assertTrue(step.get("comment").isNull());
        assertTrue(step.get("documents").isNull());
    }

    @Test
    void employeeStillSeesWhoSubmittedTheFiling() {
        ObjectNode root = filedBy(CHATBOT, "WhatsApp Bot", "849999999");
        String before = root.toString();
        ChronologyService.filterForRequester(root, requester("EMPLOYEE", OFFICER, "EMPLOYEE"), ctx(false));
        assertEquals(before, root.toString(), "the employee chronology is unchanged");

        // Confidential: the submitter is not the complainant, so nothing on that step is masked.
        ObjectNode confidential = filedBy(CHATBOT, "WhatsApp Bot", "849999999");
        ChronologyService.filterForRequester(confidential, requester("EMPLOYEE", OFFICER, "EMPLOYEE"), ctx(true));
        JsonNode assigner = confidential.get("ProcessInstances").get(2).get("assigner");
        assertEquals(CHATBOT, assigner.get("uuid").asText());
        assertEquals("WhatsApp Bot", assigner.get("name").asText());
    }

    @Test
    void anotherCitizenGetsNothing() {
        ObjectNode root = fixture();
        ChronologyService.filterForRequester(root, requester("CITIZEN", "someone-else", "CITIZEN"), ctx(false));
        assertEquals(0, root.get("ProcessInstances").size());
    }

    // ---------- employee view ----------

    @Test
    void employeeKeepsEverythingOnANonConfidentialComplaint() {
        ObjectNode root = fixture();
        ChronologyService.filterForRequester(root, requester("EMPLOYEE", OFFICER, "EMPLOYEE"), ctx(false));
        JsonNode comment = root.get("ProcessInstances").get(1);
        assertTrue(comment.get("comment").asText().contains("INTERNAL NOTE"));
        assertEquals("Officer Nine", comment.get("assigner").get("name").asText());
        JsonNode apply = root.get("ProcessInstances").get(2);
        assertEquals("Maria Cossa", apply.get("assigner").get("name").asText());
    }

    @Test
    void employeeSeesComplainantMaskedOnAConfidentialComplaint() {
        ObjectNode root = fixture();
        ChronologyService.filterForRequester(root, requester("EMPLOYEE", OFFICER, "EMPLOYEE"), ctx(true));
        JsonNode apply = root.get("ProcessInstances").get(2);
        assertEquals("****", apply.get("assigner").get("name").asText());
        assertEquals("****", apply.get("assigner").get("mobileNumber").asText());
        // uuid survives (opaque; the frontend matches on it)
        assertEquals(COMPLAINANT, apply.get("assigner").get("uuid").asText());
        // employee identities untouched
        assertEquals("Officer Nine", root.get("ProcessInstances").get(1).get("assigner").get("name").asText());
    }

    @Test
    void confidentialViewerSeesEverythingInClear() {
        ObjectNode root = fixture();
        ChronologyService.filterForRequester(root,
                requester("EMPLOYEE", OFFICER, "EMPLOYEE", "CONFIDENTIAL_COMPLAINT_VIEWER"), ctx(true, true));
        assertEquals("Maria Cossa", root.get("ProcessInstances").get(2).get("assigner").get("name").asText());
    }

    @Test
    void viewerAuthorizationIsPerComplaintNotGlobal() {
        // One request spanning two confidential complaints of different
        // templates: authorization for the first must not unlock the second.
        ObjectNode root = fixture();
        String otherBid = "PG-PGR-2026-09-08-000002";
        ((ObjectNode) root.get("ProcessInstances").get(1)).put("businessId", otherBid);
        Map<String, ComplaintContext> contexts = Map.of(
                BID, new ComplaintContext(COMPLAINANT, true, "IGE", true),
                otherBid, new ComplaintContext(OFFICER, true, "IGSAE", false));
        ChronologyService.filterForRequester(root, requester("EMPLOYEE", "emp-3", "EMPLOYEE"), contexts);
        // authorized template: complainant stays clear
        assertEquals("Maria Cossa", root.get("ProcessInstances").get(2).get("assigner").get("name").asText());
        // unauthorized template: its complainant (the actor on that step) is masked
        assertEquals("****", root.get("ProcessInstances").get(1).get("assigner").get("name").asText());
    }

    // ---------- internal & anonymous ----------

    @Test
    void internalCallerIsUntouchedPassthrough() {
        ObjectNode root = fixture();
        String before = root.toString();
        ChronologyService.filterForRequester(root,
                requester("EMPLOYEE", "svc", "INTERNAL_MICROSERVICE_ROLE"), ctx(true));
        assertEquals(before, root.toString());
    }

    @Test
    void missingUserInfoGetsNothing() {
        // The gateway strips client-supplied userInfo from token-less requests
        // and (audit mode) still forwards them. Absent identity is ANONYMOUS —
        // least privilege, never the internal passthrough.
        ObjectNode root = fixture();
        ChronologyService.filterForRequester(root, new RequestInfo(), ctx(true));
        assertEquals(0, root.get("ProcessInstances").size(),
                "an anonymous caller must receive an empty chronology");
    }

    @Test
    void nullRequestInfoGetsNothing() {
        ObjectNode root = fixture();
        ChronologyService.filterForRequester(root, null, ctx(true));
        assertEquals(0, root.get("ProcessInstances").size());
    }

    @Test
    void payloadShapeIsPreservedForEmployees() {
        ObjectNode root = fixture();
        String before = root.toString();
        ChronologyService.filterForRequester(root, requester("EMPLOYEE", OFFICER, "EMPLOYEE"), ctx(false));
        assertEquals(before, root.toString(), "non-confidential employee payload must be byte-identical");
        assertFalse(root.toString().isEmpty());
    }

    // ── search(): request validation, workflow call, response bookkeeping ────

    private ServiceRequestRepository wf;
    private PGRRepository pgr;
    private ComplaintAccessService access;

    private ChronologyService serviceWithMocks(Object wfResult) {
        wf = mock(ServiceRequestRepository.class);
        pgr = mock(PGRRepository.class);
        PGRConfiguration config = mock(PGRConfiguration.class);
        when(config.getWfHost()).thenReturn("http://egov-workflow-v2:8080");
        when(config.getWfProcessInstanceSearchPath()).thenReturn("/egov-workflow-v2/egov-wf/process/_search");
        when(wf.fetchResult(any(StringBuilder.class), any())).thenReturn(wfResult);
        access = mock(ComplaintAccessService.class);
        return new ChronologyService(wf, pgr, config, mock(MDMSUtils.class), M, access);
    }

    @Test
    void anonymousCallerGetsAnEmptyResponseWithoutAnyWorkflowCall() {
        ChronologyService svc = serviceWithMocks(null);
        ObjectNode out = (ObjectNode) svc.search(new RequestInfo(), "nb", List.of(BID), true);
        assertEquals(0, out.get("ProcessInstances").size());
        assertEquals(0, out.get("totalCount").asInt());
        verify(wf, never()).fetchResult(any(StringBuilder.class), any());
    }

    @Test
    void idsThatCouldSmuggleQueryParametersAreRejected() {
        ChronologyService svc = serviceWithMocks(null);
        RequestInfo citizen = requester("CITIZEN", COMPLAINANT, "CITIZEN");
        CustomException ex = assertThrows(CustomException.class,
                () -> svc.search(citizen, "nb", List.of("PGR-1&businessIds=PGR-2"), true));
        assertEquals("CHRONOLOGY_INVALID_REQUEST", ex.getCode());
        assertThrows(CustomException.class, () -> svc.search(citizen, "nb;drop", List.of(BID), true));
        verify(wf, never()).fetchResult(any(StringBuilder.class), any());
    }

    @Test
    void workflowCallIsBuiltAsEncodedQueryParameters() {
        ChronologyService svc = serviceWithMocks(fixture());
        when(pgr.getServiceWrappers(any(RequestSearchCriteria.class))).thenReturn(List.of());
        svc.search(requester("EMPLOYEE", OFFICER, "EMPLOYEE"), "nb", List.of(BID, "PG-PGR-2026-09-08-000002"), true);
        ArgumentCaptor<StringBuilder> url = ArgumentCaptor.forClass(StringBuilder.class);
        verify(wf).fetchResult(url.capture(), any());
        String u = url.getValue().toString();
        assertTrue(u.startsWith("http://egov-workflow-v2:8080/egov-workflow-v2/egov-wf/process/_search?"), u);
        assertTrue(u.contains("tenantId=nb") && u.contains("history=true"), u);
        // the comma list is what the workflow API expects (RFC 3986 allows it in a query);
        // what must never pass through raw is a second parameter — rejected earlier by validation
        assertTrue(u.contains("businessIds=" + BID + ",PG-PGR-2026-09-08-000002"), u);
        assertEquals(1, u.split("businessIds=").length - 1, "exactly one businessIds parameter: " + u);
    }

    @Test
    void workflowOutageIsAnExplicitError() {
        ChronologyService svc = serviceWithMocks(null);
        CustomException ex = assertThrows(CustomException.class,
                () -> svc.search(requester("EMPLOYEE", OFFICER, "EMPLOYEE"), "nb", List.of(BID), false));
        assertEquals("CHRONOLOGY_WORKFLOW_UNAVAILABLE", ex.getCode());
    }

    @Test
    void withAuthorizationOnAnEmployeeNeverReceivesInstancesWithoutAComplaintBehindThem() {
        ObjectNode wfRoot = fixture();
        wfRoot.put("totalCount", wfRoot.get("ProcessInstances").size());
        ChronologyService svc = serviceWithMocks(wfRoot);
        when(access.isEnabled()).thenReturn(true);
        when(pgr.getServiceWrappers(any(RequestSearchCriteria.class))).thenReturn(List.of()); // no PGR row for BID
        ObjectNode out = (ObjectNode) svc.search(requester("EMPLOYEE", OFFICER, "EMPLOYEE"), "nb", List.of(BID), true);
        assertEquals(0, out.get("ProcessInstances").size());
        assertEquals(0, out.get("totalCount").asInt());
    }

    @Test
    void withAuthorizationOffAnUnmatchedInstanceStillReachesTheEmployee() {
        // Flag off must behave as before #2846: a state vs city tenant mismatch between the
        // workflow and the PGR lookup must not blank an inbox row or a timeline.
        ObjectNode wfRoot = fixture();
        int steps = wfRoot.get("ProcessInstances").size();
        ChronologyService svc = serviceWithMocks(wfRoot);
        when(access.isEnabled()).thenReturn(false);
        when(pgr.getServiceWrappers(any(RequestSearchCriteria.class))).thenReturn(List.of());
        ObjectNode out = (ObjectNode) svc.search(requester("EMPLOYEE", OFFICER, "EMPLOYEE"), "nb", List.of(BID), true);
        assertEquals(steps, out.get("ProcessInstances").size());
    }

    @Test
    void realTenantCodesAreAcceptedAndHistoryIsNotCutAtTheWorkflowDefaultPage() {
        ChronologyService svc = serviceWithMocks(fixture());
        when(pgr.getServiceWrappers(any(RequestSearchCriteria.class))).thenReturn(List.of());
        for (String tenant : List.of("mz", "mz.ige", "mz.cabo-delgado", "mz.Maputo", "mz.cidade_de_maputo"))
            svc.search(requester("EMPLOYEE", OFFICER, "EMPLOYEE"), tenant, List.of(BID), true);
        ArgumentCaptor<StringBuilder> url = ArgumentCaptor.forClass(StringBuilder.class);
        verify(wf, times(5)).fetchResult(url.capture(), any());
        for (StringBuilder u : url.getAllValues())
            assertTrue(u.toString().contains("limit=" + EscalationService.PROCESS_HISTORY_LIMIT), u.toString());
    }

    @Test
    void totalCountFollowsWhatTheComplainantIsLeftWith() {
        ObjectNode root = fixture();
        root.put("totalCount", 42);
        ChronologyService.filterForRequester(root, requester("CITIZEN", "someone-else", "CITIZEN"),
                Map.of(BID, new ComplaintContext(COMPLAINANT, false, null, false)));
        assertEquals(0, root.get("ProcessInstances").size());
        assertEquals(0, root.get("totalCount").asInt());
    }

    // ── record-level authorization flag (#2846): employee scope ─────────────

    private static final String STRANGER = "officer-uuid-other-department";

    private ChronologyService employeeScopeService(boolean flagOn, Set<String> visible) {
        ObjectNode wfRoot = fixture();
        wfRoot.put("totalCount", wfRoot.get("ProcessInstances").size());
        ChronologyService svc = serviceWithMocks(wfRoot);
        Service complaint = Service.builder().serviceRequestId(BID).accountId(COMPLAINANT).tenantId("nb").build();
        when(pgr.getServiceWrappers(any(RequestSearchCriteria.class)))
                .thenReturn(List.of(ServiceWrapper.builder().service(complaint).build()));
        when(access.isEnabled()).thenReturn(flagOn);
        when(access.visibleServiceRequestIds(any(RequestInfo.class), eq("nb"), any())).thenReturn(visible);
        return svc;
    }

    @Test
    void flagOnEmployeeOutsideScopeAndNotAssignedGetsNothing() {
        ChronologyService svc = employeeScopeService(true, Set.of());
        ObjectNode out = (ObjectNode) svc.search(requester("EMPLOYEE", STRANGER, "EMPLOYEE", "PGR_LME"), "nb", List.of(BID), true);
        assertEquals(0, out.get("ProcessInstances").size());
        assertEquals(0, out.get("totalCount").asInt(), "the count must not reveal the complaint exists");
    }

    @Test
    void flagOnEmployeeInsideScopeReadsTheFullHistory() {
        ChronologyService svc = employeeScopeService(true, Set.of(BID));
        ObjectNode out = (ObjectNode) svc.search(requester("EMPLOYEE", STRANGER, "EMPLOYEE", "PGR_LME"), "nb", List.of(BID), true);
        assertEquals(3, out.get("ProcessInstances").size());
    }

    @Test
    void flagOnAssignedOfficerReadsTheHistoryEvenOutsideTheirScope() {
        // Escalation can route a complaint to a supervisor in another department.
        ChronologyService svc = employeeScopeService(true, Set.of());
        ObjectNode out = (ObjectNode) svc.search(requester("EMPLOYEE", OFFICER, "EMPLOYEE", "PGR_LME"), "nb", List.of(BID), true);
        assertEquals(3, out.get("ProcessInstances").size());
    }

    @Test
    void flagOffLeavesEmployeesUnscopedAndSkipsTheScopeLookup() {
        ChronologyService svc = employeeScopeService(false, Set.of());
        ObjectNode out = (ObjectNode) svc.search(requester("EMPLOYEE", STRANGER, "EMPLOYEE", "PGR_LME"), "nb", List.of(BID), true);
        assertEquals(3, out.get("ProcessInstances").size());
        verify(access, never()).visibleServiceRequestIds(any(), anyString(), any());
    }

    @Test
    void flagOnDoesNotWidenACitizensView() {
        ChronologyService svc = employeeScopeService(true, Set.of(BID));
        ObjectNode out = (ObjectNode) svc.search(requester("CITIZEN", "someone-else", "CITIZEN"), "nb", List.of(BID), true);
        assertEquals(0, out.get("ProcessInstances").size());
        verify(access, never()).visibleServiceRequestIds(any(), anyString(), any());
    }
}
