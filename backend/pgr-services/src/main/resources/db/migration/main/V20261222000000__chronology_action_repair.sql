-- Corrects what V20261217000000 did to the /pgr-services/v2/request/_chronology action.
-- Flyway applies each version once, so the correction is a new version. On a tenant with
-- an inactive copy and no active copy someone made or re-activated:
--   - a copy someone deactivated (changed after it was created, as mdms-v2 _update does)
--     keeps the action off, even when V20261214000000 added an active copy in the other
--     action master: the copy and grants the migrations added are deactivated, with a
--     WARNING;
--   - a copy that was inactive from the start (a leftover) keeps it off only when
--     V20261214000000 added no copy on that tenant. Where V20261217000000 deactivated the
--     added copy and grants because of such a leftover, they are re-activated, with a
--     WARNING per tenant: a copy deactivated by direct SQL looks the same as a leftover.
-- A copy with empty audit times, or a change time before its creation time, counts as
-- neither. Only rows the migrations made and last changed are touched. Re-activation skips
-- tenants with an active copy someone made or re-activated, and rows not changed after they
-- were created, so a migration row revoked by direct SQL stays off unless that SQL also
-- changed its lastmodifiedtime. Safe to re-run.
-- egov-accesscontrol caches these masters: restart it afterwards.

-- 1. Where the action is off, deactivate the action rows and grants the migrations added.
--    A grant is touched only when its action id is used by no other action.
WITH off AS (
  SELECT DISTINCT i.tenantid FROM eg_mdms_data i
  WHERE i.schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
    AND i.data->>'url' = '/pgr-services/v2/request/_chronology'
    AND NOT i.isactive AND i.lastmodifiedby IS DISTINCT FROM 'pgr-services-migration'
    AND NOT EXISTS (SELECT 1 FROM eg_mdms_data a
                    WHERE a.tenantid = i.tenantid AND a.schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
                      AND a.isactive AND a.data->>'url' = '/pgr-services/v2/request/_chronology'
                      AND a.lastmodifiedby IS DISTINCT FROM 'pgr-services-migration')
    AND (i.lastmodifiedtime > i.createdtime
         OR NOT EXISTS (SELECT 1 FROM eg_mdms_data m
                        WHERE m.tenantid = i.tenantid AND m.schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
                          AND m.data->>'url' = '/pgr-services/v2/request/_chronology'
                          AND m.createdby = 'pgr-services-migration' AND m.lastmodifiedby = 'pgr-services-migration'))
),
off_ids AS (
  SELECT DISTINCT a.tenantid, a.data->>'id' AS id FROM eg_mdms_data a
  JOIN off o ON o.tenantid = a.tenantid
  WHERE a.schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
    AND a.data->>'url' = '/pgr-services/v2/request/_chronology'
    AND NOT EXISTS (SELECT 1 FROM eg_mdms_data x
                    WHERE x.tenantid = a.tenantid
                      AND x.schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
                      AND x.data->>'id' = a.data->>'id'
                      AND x.data->>'url' IS DISTINCT FROM '/pgr-services/v2/request/_chronology')
)
UPDATE eg_mdms_data d
SET isactive = false, lastmodifiedby = 'pgr-services-migration',
    lastmodifiedtime = (EXTRACT(EPOCH FROM NOW()) * 1000)::bigint
WHERE d.createdby = 'pgr-services-migration' AND d.lastmodifiedby = 'pgr-services-migration' AND d.isactive
  AND d.tenantid IN (SELECT tenantid FROM off)
  AND ((d.schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
        AND d.data->>'url' = '/pgr-services/v2/request/_chronology')
    OR (d.schemacode = 'ACCESSCONTROL-ROLEACTIONS.roleactions'
        AND EXISTS (SELECT 1 FROM off_ids i WHERE i.tenantid = d.tenantid AND i.id = d.data->>'actionid')));

-- 2. On a tenant with a leftover, no active copy someone made or re-activated, and the
--    action not off, re-activate the action rows the migrations added that were deactivated
--    after they were created (by V20261217000000, or by SQL), then their grants when the
--    action is active and its id is used by no other action. Each tenant changed is
--    reported.
DO $$
DECLARE
  r record;
  n_actions bigint;
  n_grants bigint;
BEGIN
  FOR r IN
    SELECT DISTINCT l.tenantid FROM eg_mdms_data l
    WHERE l.schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
      AND l.data->>'url' = '/pgr-services/v2/request/_chronology'
      AND NOT l.isactive AND l.lastmodifiedby IS DISTINCT FROM 'pgr-services-migration'
      AND l.lastmodifiedtime = l.createdtime
      AND NOT EXISTS (SELECT 1 FROM eg_mdms_data h
                      WHERE h.tenantid = l.tenantid AND h.isactive
                        AND h.schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
                        AND h.data->>'url' = '/pgr-services/v2/request/_chronology'
                        AND (h.createdby IS DISTINCT FROM 'pgr-services-migration'
                             OR h.lastmodifiedby IS DISTINCT FROM 'pgr-services-migration'))
      AND l.tenantid NOT IN (
        SELECT i.tenantid FROM eg_mdms_data i
        WHERE i.schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
          AND i.data->>'url' = '/pgr-services/v2/request/_chronology'
          AND NOT i.isactive AND i.lastmodifiedby IS DISTINCT FROM 'pgr-services-migration'
          AND NOT EXISTS (SELECT 1 FROM eg_mdms_data a
                          WHERE a.tenantid = i.tenantid AND a.schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
                            AND a.isactive AND a.data->>'url' = '/pgr-services/v2/request/_chronology'
                            AND a.lastmodifiedby IS DISTINCT FROM 'pgr-services-migration')
          AND (i.lastmodifiedtime > i.createdtime
               OR NOT EXISTS (SELECT 1 FROM eg_mdms_data m
                              WHERE m.tenantid = i.tenantid AND m.schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
                                AND m.data->>'url' = '/pgr-services/v2/request/_chronology'
                                AND m.createdby = 'pgr-services-migration' AND m.lastmodifiedby = 'pgr-services-migration')))
  LOOP
    UPDATE eg_mdms_data d
    SET isactive = true, lastmodifiedby = 'pgr-services-migration',
        lastmodifiedtime = (EXTRACT(EPOCH FROM NOW()) * 1000)::bigint
    WHERE d.tenantid = r.tenantid
      AND d.createdby = 'pgr-services-migration' AND d.lastmodifiedby = 'pgr-services-migration' AND NOT d.isactive
      AND d.lastmodifiedtime > d.createdtime
      AND d.schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
      AND d.data->>'url' = '/pgr-services/v2/request/_chronology';
    GET DIAGNOSTICS n_actions = ROW_COUNT;

    UPDATE eg_mdms_data g
    SET isactive = true, lastmodifiedby = 'pgr-services-migration',
        lastmodifiedtime = (EXTRACT(EPOCH FROM NOW()) * 1000)::bigint
    WHERE g.tenantid = r.tenantid
      AND g.createdby = 'pgr-services-migration' AND g.lastmodifiedby = 'pgr-services-migration' AND NOT g.isactive
      AND g.lastmodifiedtime > g.createdtime
      AND g.schemacode = 'ACCESSCONTROL-ROLEACTIONS.roleactions'
      AND EXISTS (SELECT 1 FROM eg_mdms_data a
                  WHERE a.tenantid = g.tenantid AND a.isactive
                    AND a.schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
                    AND a.data->>'url' = '/pgr-services/v2/request/_chronology'
                    AND a.data->>'id' = g.data->>'actionid')
      AND NOT EXISTS (SELECT 1 FROM eg_mdms_data x
                      WHERE x.tenantid = g.tenantid
                        AND x.schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
                        AND x.data->>'id' = g.data->>'actionid'
                        AND x.data->>'url' IS DISTINCT FROM '/pgr-services/v2/request/_chronology');
    GET DIAGNOSTICS n_grants = ROW_COUNT;

    IF n_actions + n_grants > 0 THEN
      RAISE WARNING 'tenant %: re-activated % _chronology action rows and % grants that were deactivated after they were created, by V20261217000000 because of an inactive copy nobody changed, or by SQL. If the action or a grant was switched off on purpose, deactivate it again through mdms-v2 _update with isActive false.',
        r.tenantid, n_actions, n_grants;
    END IF;
  END LOOP;
END $$;

-- 3. Report each tenant where the action is off because someone deactivated it while a
--    copy or a grant the migrations added is left (a grant only when step 1 can touch it:
--    its action id is used by no other action).
DO $$
DECLARE
  r record;
BEGIN
  FOR r IN
    SELECT DISTINCT i.tenantid, i.schemacode FROM eg_mdms_data i
    WHERE i.schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
      AND i.data->>'url' = '/pgr-services/v2/request/_chronology'
      AND NOT i.isactive AND i.lastmodifiedby IS DISTINCT FROM 'pgr-services-migration'
      AND i.lastmodifiedtime > i.createdtime
      AND NOT EXISTS (SELECT 1 FROM eg_mdms_data a
                      WHERE a.tenantid = i.tenantid AND a.schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
                        AND a.isactive AND a.data->>'url' = '/pgr-services/v2/request/_chronology'
                        AND a.lastmodifiedby IS DISTINCT FROM 'pgr-services-migration')
      AND (EXISTS (SELECT 1 FROM eg_mdms_data m
                   WHERE m.tenantid = i.tenantid AND m.schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
                     AND m.data->>'url' = '/pgr-services/v2/request/_chronology'
                     AND m.createdby = 'pgr-services-migration' AND m.lastmodifiedby = 'pgr-services-migration')
           OR EXISTS (SELECT 1 FROM eg_mdms_data g
                      JOIN eg_mdms_data c ON c.tenantid = g.tenantid AND c.data->>'id' = g.data->>'actionid'
                      WHERE g.tenantid = i.tenantid AND g.schemacode = 'ACCESSCONTROL-ROLEACTIONS.roleactions'
                        AND g.createdby = 'pgr-services-migration' AND g.lastmodifiedby = 'pgr-services-migration'
                        AND c.schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
                        AND c.data->>'url' = '/pgr-services/v2/request/_chronology'
                        AND NOT EXISTS (SELECT 1 FROM eg_mdms_data x
                                        WHERE x.tenantid = c.tenantid
                                          AND x.schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
                                          AND x.data->>'id' = c.data->>'id'
                                          AND x.data->>'url' IS DISTINCT FROM '/pgr-services/v2/request/_chronology')))
  LOOP
    RAISE WARNING 'tenant %: the _chronology action was deactivated in %, so the action rows and grants the migrations added are off too. To turn it on, re-activate the action rows and grants through mdms-v2 _update with isActive true.',
      r.tenantid, r.schemacode;
  END LOOP;
END $$;
