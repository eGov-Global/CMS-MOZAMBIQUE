package org.egov.pgr.service;

import com.fasterxml.jackson.databind.ObjectMapper;
import org.egov.common.contract.request.RequestInfo;
import org.egov.common.contract.request.Role;
import org.egov.common.contract.request.User;
import org.egov.pgr.config.PGRConfiguration;
import org.egov.pgr.repository.ServiceRequestRepository;
import org.egov.pgr.util.Principals;
import org.egov.pgr.web.models.AuditDetails;
import org.egov.pgr.web.models.Service;
import org.egov.pgr.web.models.ServiceRequest;
import org.egov.pgr.web.models.Workflow;
import org.egov.pgr.web.models.workflow.Action;
import org.egov.pgr.web.models.workflow.BusinessService;
import org.egov.pgr.web.models.workflow.ProcessInstance;
import org.egov.pgr.web.models.workflow.State;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;

import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.stream.Collectors;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertTrue;
import static org.mockito.ArgumentMatchers.any;
import static org.mockito.Mockito.mock;
import static org.mockito.Mockito.never;
import static org.mockito.Mockito.verify;
import static org.mockito.Mockito.when;

class CitizenActionAssigneeServiceTest {

    private static final String ROLES = "REOPEN:CMS_SUPERVISOR,RATE:CMS_CASE_MANAGER";

    private PGRConfiguration config;
    private ServiceRequestRepository repository;
    private Principals principals;
    private WorkflowService workflowService;
    private CitizenActionAssigneeService service;
    private final ObjectMapper mapper = new ObjectMapper();

    @BeforeEach
    void setUp() {
        config = mock(PGRConfiguration.class);
        when(config.getCitizenActionAssigneeRoles()).thenReturn(ROLES);
        workflowService = mock(WorkflowService.class);
        when(workflowService.getBusinessService(any())).thenReturn(definition(true));
        when(workflowService.getprocessInstanceSearchURL(any(), any()))
                .thenAnswer(i -> new StringBuilder("http://wf/process/_search?tenantId=" + i.getArgument(0) + "&businessIds=" + i.getArgument(1)));
        repository = mock(ServiceRequestRepository.class);
        principals = mock(Principals.class);
        service = new CitizenActionAssigneeService(config, workflowService, repository, principals, mapper);
    }

    private static User person(String uuid, String... roles) {
        User u = new User();
        u.setUuid(uuid);
        u.setRoles(Arrays.stream(roles).map(code -> { Role r = new Role(); r.setCode(code); return r; }).collect(Collectors.toList()));
        return u;
    }

    private static ProcessInstance step(long at, String action, User assigner, User... assignes) {
        ProcessInstance pi = new ProcessInstance();
        pi.setAction(action);
        pi.setAssigner(assigner);
        pi.setAssignes(assignes.length == 0 ? null : new ArrayList<>(Arrays.asList(assignes)));
        AuditDetails a = new AuditDetails();
        a.setLastModifiedTime(at);
        pi.setAuditDetails(a);
        return pi;
    }

    private static State state(String uuid, String name, boolean terminal, Action... actions) {
        State st = new State();
        st.setUuid(uuid);
        st.setState(name);
        st.setIsTerminateState(terminal);
        st.setActions(actions.length == 0 ? null : new ArrayList<>(Arrays.asList(actions)));
        return st;
    }

    private static Action action(String name, String nextStateUuid) {
        Action a = new Action();
        a.setAction(name);
        a.setNextState(nextStateUuid);
        return a;
    }

    /** RESOLVED/REJECTED --REOPEN--> PENDINGFORASSIGNMENT; --RATE--> a closed state, terminal or not. */
    private static BusinessService definition(boolean rateIsTerminal) {
        BusinessService d = new BusinessService();
        d.setStates(new ArrayList<>(List.of(
                state("s-pfa", "PENDINGFORASSIGNMENT", false),
                state("s-res", "RESOLVED", false, action("REOPEN", "s-pfa"), action("RATE", "s-car")),
                state("s-rej", "REJECTED", false, action("REOPEN", "s-pfa"), action("RATE", "s-carej")),
                state("s-car", "CLOSEDAFTERRESOLUTION", rateIsTerminal),
                state("s-carej", "CLOSEDAFTERREJECTION", rateIsTerminal))));
        return d;
    }

    private static Service stored(String status) {
        Service s = new Service();
        s.setServiceRequestId("PRD-2026-000031");
        s.setTenantId("mz");
        s.setApplicationStatus(status);
        return s;
    }

    private void historyIs(ProcessInstance... steps) {
        Map<String, Object> body = new HashMap<>();
        body.put("ProcessInstances", Arrays.asList(steps));
        when(repository.fetchResult(any(), any())).thenReturn(mapper.convertValue(body, Map.class));
    }

    private static ServiceRequest request(String action, List<String> clientAssignes) {
        Service s = new Service();
        s.setServiceRequestId("PRD-2026-000031");
        s.setTenantId("mz");
        Workflow w = new Workflow();
        w.setAction(action);
        w.setAssignes(clientAssignes);
        return ServiceRequest.builder().requestInfo(new RequestInfo()).service(s).workflow(w).build();
    }

    private static final User CITIZEN = person("citizen-1", "CITIZEN");
    private static final User SCREENING = person("tri-1", "CMS_SCREENING_OFFICER");
    private static final User SUPERVISOR_OLD = person("sup-old", "CMS_SUPERVISOR");
    private static final User SUPERVISOR_NEW = person("sup-new", "CMS_SUPERVISOR");
    private static final User CASE_MANAGER = person("ges-1", "CMS_CASE_MANAGER");

    @Test
    void citizenReopenGoesToTheLatestSupervisor() {
        when(principals.isPureCitizen(any())).thenReturn(true);
        historyIs(step(1, "APPLY", CITIZEN), step(2, "ASSIGN", SCREENING, SUPERVISOR_OLD),
                step(3, "REASSIGN", SUPERVISOR_OLD, SUPERVISOR_NEW), step(4, "ASSIGN", SUPERVISOR_NEW, CASE_MANAGER),
                step(5, "RESOLVE", CASE_MANAGER));
        ServiceRequest r = request("REOPEN", null);
        service.assign(r, stored("RESOLVED"));
        assertEquals(List.of("sup-new"), r.getWorkflow().getAssignes());
    }

    @Test
    void aRatingThatClosesTheComplaintGetsNoAssignee() {
        // egov-workflow-v2 refuses an assignee on a transition into a terminal state.
        when(principals.isPureCitizen(any())).thenReturn(true);
        historyIs(step(1, "APPLY", CITIZEN), step(4, "ASSIGN", SUPERVISOR_NEW, CASE_MANAGER), step(5, "RESOLVE", CASE_MANAGER));
        ServiceRequest r = request("RATE", new ArrayList<>(List.of("ges-1")));
        service.assign(r, stored("RESOLVED"));
        assertTrue(r.getWorkflow().getAssignes().isEmpty());
        verify(repository, never()).fetchResult(any(), any());
    }

    @Test
    void aRatingIntoANonTerminalStateGoesToTheCaseManagerEvenWhenTheHistoryArrivesUnordered() {
        when(workflowService.getBusinessService(any())).thenReturn(definition(false));
        when(principals.isPureCitizen(any())).thenReturn(true);
        historyIs(step(5, "RESOLVE", CASE_MANAGER), step(1, "APPLY", CITIZEN), step(4, "ASSIGN", SUPERVISOR_NEW, CASE_MANAGER));
        ServiceRequest r = request("rate", null);
        service.assign(r, stored("RESOLVED"));
        assertEquals(List.of("ges-1"), r.getWorkflow().getAssignes());
    }

    @Test
    void anUnreadableWorkflowDefinitionMeansNoAssignee() {
        when(workflowService.getBusinessService(any())).thenThrow(new RuntimeException("workflow down"));
        when(principals.isPureCitizen(any())).thenReturn(true);
        ServiceRequest r = request("REOPEN", new ArrayList<>(List.of("client-value")));
        service.assign(r, stored("RESOLVED"));
        assertTrue(r.getWorkflow().getAssignes().isEmpty());
    }

    @Test
    void reopenFromAStateWhereTheWorkflowHasNoSuchActionGetsNoAssignee() {
        when(principals.isPureCitizen(any())).thenReturn(true);
        ServiceRequest r = request("REOPEN", null);
        service.assign(r, stored("PENDINGFORASSIGNMENT"));
        assertTrue(r.getWorkflow().getAssignes().isEmpty());
    }

    @Test
    void aRoleSeenOnlyAsAnActorIsStillFound() {
        when(principals.isPureCitizen(any())).thenReturn(true);
        historyIs(step(1, "APPLY", CITIZEN), step(2, "REJECT", SUPERVISOR_OLD));
        ServiceRequest r = request("REOPEN", null);
        service.assign(r, stored("REJECTED"));
        assertEquals(List.of("sup-old"), r.getWorkflow().getAssignes());
    }

    @Test
    void aComplaintNoSupervisorEverHandledGetsNoAssignee() {
        when(principals.isPureCitizen(any())).thenReturn(true);
        historyIs(step(1, "APPLY", CITIZEN), step(2, "REJECT", SCREENING));
        ServiceRequest r = request("REOPEN", null);
        service.assign(r, stored("REJECTED"));
        assertTrue(r.getWorkflow().getAssignes().isEmpty());
    }

    @Test
    void aCitizenCannotChooseWhereTheirReopenGoes() {
        when(principals.isPureCitizen(any())).thenReturn(true);
        historyIs(step(1, "APPLY", CITIZEN), step(2, "ASSIGN", SCREENING, SUPERVISOR_OLD));
        ServiceRequest r = request("REOPEN", new ArrayList<>(List.of("any-officer-the-citizen-picked")));
        service.assign(r, stored("RESOLVED"));
        assertEquals(List.of("sup-old"), r.getWorkflow().getAssignes());
    }

    @Test
    void anUnreadableHistoryMeansNoAssigneeNotAFailure() {
        when(principals.isPureCitizen(any())).thenReturn(true);
        when(repository.fetchResult(any(), any())).thenThrow(new RuntimeException("workflow down"));
        ServiceRequest r = request("REOPEN", new ArrayList<>(List.of("client-value")));
        service.assign(r, stored("RESOLVED"));
        assertTrue(r.getWorkflow().getAssignes().isEmpty());
    }

    @Test
    void employeesAndUnconfiguredActionsAreLeftAlone() {
        when(principals.isPureCitizen(any())).thenReturn(false);
        ServiceRequest employeeReopen = request("REOPEN", new ArrayList<>(List.of("chosen-by-employee")));
        service.assign(employeeReopen, stored("RESOLVED"));
        assertEquals(List.of("chosen-by-employee"), employeeReopen.getWorkflow().getAssignes());

        when(principals.isPureCitizen(any())).thenReturn(true);
        ServiceRequest comment = request("COMMENT", null);
        service.assign(comment, stored("RESOLVED"));
        assertNull(comment.getWorkflow().getAssignes());
        verify(repository, never()).fetchResult(any(), any());
    }

    @Test
    void emptySettingTurnsItOff() {
        when(config.getCitizenActionAssigneeRoles()).thenReturn("");
        when(principals.isPureCitizen(any())).thenReturn(true);
        ServiceRequest r = request("REOPEN", new ArrayList<>(List.of("client-value")));
        service.assign(r, stored("RESOLVED"));
        assertEquals(List.of("client-value"), r.getWorkflow().getAssignes());
        verify(repository, never()).fetchResult(any(), any());
    }

    @Test
    void settingIsParsedLeniently() {
        Map<String, String> m = CitizenActionAssigneeService.actionRoles(" reopen : CMS_SUPERVISOR ,RATE:CMS_CASE_MANAGER,broken,:X,Y:");
        assertEquals(Map.of("REOPEN", "CMS_SUPERVISOR", "RATE", "CMS_CASE_MANAGER"), m);
        assertTrue(CitizenActionAssigneeService.actionRoles(null).isEmpty());
        assertNull(CitizenActionAssigneeService.latestHolder(Collections.emptyList(), "CMS_SUPERVISOR"));
    }
}
