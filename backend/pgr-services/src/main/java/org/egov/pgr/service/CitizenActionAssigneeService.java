package org.egov.pgr.service;

import com.fasterxml.jackson.databind.ObjectMapper;
import lombok.extern.slf4j.Slf4j;
import org.egov.common.contract.request.RequestInfo;
import org.egov.common.contract.request.Role;
import org.egov.common.contract.request.User;
import org.egov.pgr.config.PGRConfiguration;
import org.egov.pgr.repository.ServiceRequestRepository;
import org.egov.pgr.util.Principals;
import org.egov.pgr.web.models.RequestInfoWrapper;
import org.egov.pgr.web.models.Service;
import org.egov.pgr.web.models.ServiceRequest;
import org.egov.pgr.web.models.Workflow;
import org.egov.pgr.web.models.workflow.Action;
import org.egov.pgr.web.models.workflow.BusinessService;
import org.egov.pgr.web.models.workflow.ProcessInstance;
import org.egov.pgr.web.models.workflow.ProcessInstanceResponse;
import org.egov.pgr.web.models.workflow.State;
import org.springframework.stereotype.Component;
import org.springframework.util.CollectionUtils;

import java.util.ArrayList;
import java.util.Collections;
import java.util.Comparator;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;

/**
 * Picks the officer a citizen's action is routed to (CCSD-2167), on the server.
 *
 * <p>Reopen goes back to the supervisor who handled the complaint and Rate to its case manager.
 * The citizen app used to find that officer by reading the complaint's raw workflow history
 * itself, which kept the raw workflow search granted to every citizen, and that search answers
 * any complaint number with the complainant's name and mobile number (#246). pgr-services
 * reads the history on its own internal route instead, so the citizen grant can go.
 *
 * <p>The rule is the one the app used: the most recent history step routed to someone holding
 * the role (assignee first, then the step's actor). For a configured action from a citizen the
 * server's choice replaces whatever the client sent, so a citizen cannot route their reopen to
 * an officer of their choosing. Nothing found means no assignee, as before.
 *
 * <p>An action that ends the complaint (RATE closes it) gets no assignee: egov-workflow-v2 rejects
 * an assignee on a transition into a terminal state (INVALID_ASSIGNEE), which is why the app
 * already retried a rating without one.
 *
 * <p>Configured by {@code pgr.citizen.action.assignee.roles} ("REOPEN:CMS_SUPERVISOR,RATE:..."):
 * empty means off, so a workflow without these roles is untouched.
 */
@Slf4j
@Component
public class CitizenActionAssigneeService {

    private final PGRConfiguration config;
    private final WorkflowService workflowService;
    private final ServiceRequestRepository serviceRequestRepository;
    private final Principals principals;
    private final ObjectMapper mapper;

    public CitizenActionAssigneeService(PGRConfiguration config, WorkflowService workflowService,
                                        ServiceRequestRepository serviceRequestRepository, Principals principals,
                                        ObjectMapper mapper) {
        this.config = config;
        this.workflowService = workflowService;
        this.serviceRequestRepository = serviceRequestRepository;
        this.principals = principals;
        this.mapper = mapper;
    }

    /**
     * Sets the workflow's assignee for a citizen's configured action. A no-op for anything else.
     *
     * @param persistedService the complaint as stored: its status, not the client's, decides
     *                         where the action leads
     */
    public void assign(ServiceRequest request, Service persistedService) {
        Workflow workflow = request == null ? null : request.getWorkflow();
        if (workflow == null || workflow.getAction() == null || persistedService == null)
            return;
        String action = workflow.getAction().trim().toUpperCase();
        String role = actionRoles(config.getCitizenActionAssigneeRoles()).get(action);
        if (role == null || !principals.isPureCitizen(request.getRequestInfo()))
            return;
        if (leadsToTerminalState(request, persistedService.getApplicationStatus(), action)) {
            workflow.setAssignes(new ArrayList<>());
            return;
        }
        String officer = latestHolder(history(persistedService.getServiceRequestId(), persistedService.getTenantId(),
                request.getRequestInfo()), role);
        workflow.setAssignes(officer == null ? new ArrayList<>() : new ArrayList<>(Collections.singletonList(officer)));
    }

    /**
     * Whether {@code action} from {@code status} ends the complaint, by the workflow's own
     * definition. Unknown (definition unreadable, action not found) counts as terminal: no
     * assignee is the safe answer, as the workflow would refuse one on a terminal transition.
     */
    private boolean leadsToTerminalState(ServiceRequest request, String status, String action) {
        try {
            return leadsToTerminalState(workflowService.getBusinessService(request), status, action);
        } catch (RuntimeException e) {
            log.warn("Citizen action routing: workflow definition unreadable; sending no assignee", e);
            return true;
        }
    }

    static boolean leadsToTerminalState(BusinessService definition, String status, String action) {
        if (definition == null || definition.getStates() == null || status == null)
            return true;
        for (State state : definition.getStates()) {
            if (state == null || !status.equals(state.getState()) || state.getActions() == null)
                continue;
            for (Action a : state.getActions()) {
                if (a == null || !action.equalsIgnoreCase(a.getAction()))
                    continue;
                for (State next : definition.getStates())
                    if (next != null && a.getNextState() != null && a.getNextState().equals(next.getUuid()))
                        return Boolean.TRUE.equals(next.getIsTerminateState());
                return true;
            }
        }
        return true;
    }

    /** "REOPEN:CMS_SUPERVISOR, RATE:CMS_CASE_MANAGER" -> {REOPEN=CMS_SUPERVISOR, RATE=CMS_CASE_MANAGER}. */
    static Map<String, String> actionRoles(String setting) {
        Map<String, String> map = new HashMap<>();
        if (setting == null)
            return map;
        for (String pair : setting.split(",")) {
            String[] parts = pair.split(":");
            if (parts.length == 2 && !parts[0].isBlank() && !parts[1].isBlank())
                map.put(parts[0].trim().toUpperCase(), parts[1].trim());
        }
        return map;
    }

    /** The most recent participant holding {@code role}: assignees first, then the step's actor. */
    static String latestHolder(List<ProcessInstance> history, String role) {
        if (CollectionUtils.isEmpty(history))
            return null;
        List<ProcessInstance> newestFirst = new ArrayList<>(history);
        newestFirst.removeIf(Objects::isNull);
        newestFirst.sort(Comparator.comparingLong(CitizenActionAssigneeService::modifiedAt).reversed());
        for (ProcessInstance step : newestFirst)
            if (step.getAssignes() != null)
                for (User u : step.getAssignes())
                    if (holds(u, role))
                        return u.getUuid();
        for (ProcessInstance step : newestFirst)
            if (holds(step.getAssigner(), role))
                return step.getAssigner().getUuid();
        return null;
    }

    private static long modifiedAt(ProcessInstance step) {
        return step.getAuditDetails() != null && step.getAuditDetails().getLastModifiedTime() != null
                ? step.getAuditDetails().getLastModifiedTime() : 0L;
    }

    private static boolean holds(User user, String role) {
        if (user == null || user.getUuid() == null || user.getRoles() == null)
            return false;
        for (Role r : user.getRoles())
            if (r != null && role.equals(r.getCode()))
                return true;
        return false;
    }

    /**
     * The complaint's history on pgr-services' own route to the workflow service. A failure is
     * logged and means no assignee, the same fallback the app had: the action itself still goes
     * through.
     */
    private List<ProcessInstance> history(String serviceRequestId, String tenantId, RequestInfo requestInfo) {
        try {
            StringBuilder url = workflowService.getprocessInstanceSearchURL(tenantId, serviceRequestId);
            url.append("&history=true&limit=").append(EscalationService.PROCESS_HISTORY_LIMIT);
            Object result = serviceRequestRepository.fetchResult(url, RequestInfoWrapper.builder().requestInfo(requestInfo).build());
            if (result == null) {
                log.warn("Citizen action routing: no workflow history for {}; sending no assignee", serviceRequestId);
                return Collections.emptyList();
            }
            ProcessInstanceResponse response = mapper.convertValue(result, ProcessInstanceResponse.class);
            return response == null || response.getProcessInstances() == null ? Collections.emptyList() : response.getProcessInstances();
        } catch (RuntimeException e) {
            log.warn("Citizen action routing: workflow history for {} failed; sending no assignee", serviceRequestId, e);
            return Collections.emptyList();
        }
    }
}
