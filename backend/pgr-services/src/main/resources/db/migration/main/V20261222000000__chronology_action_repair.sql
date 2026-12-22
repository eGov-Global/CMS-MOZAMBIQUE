-- Corrects what V20261217000000 did to the /pgr-services/v2/request/_chronology action, on
-- every database, whichever text of V20261217000000 ran there. Flyway applies each version
-- once, so the correction is a new version. The action is left off on a tenant only when
-- someone switched it off and no active copy someone made or re-activated is left:
--   - a copy someone deactivated (changed after it was created, as mdms-v2 _update does)
--     keeps it off, even when V20261214000000 added an active copy in the other action
--     master: that copy and its grants are deactivated;
--   - a copy that was inactive from the start (a leftover) keeps it off only when
--     V20261214000000 added no copy on that tenant. Where V20261217000000 deactivated the
--     added copy and grants because of such a leftover, they are re-activated.
-- Only rows V20261214000000 or V20261217000000 made and nobody changed since are touched.
-- Safe to re-run. egov-accesscontrol caches these masters: restart it afterwards.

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

-- 2. Elsewhere, re-activate the action rows the migrations added and then deactivated.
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
)
UPDATE eg_mdms_data d
SET isactive = true, lastmodifiedby = 'pgr-services-migration',
    lastmodifiedtime = (EXTRACT(EPOCH FROM NOW()) * 1000)::bigint
WHERE d.createdby = 'pgr-services-migration' AND d.lastmodifiedby = 'pgr-services-migration' AND NOT d.isactive
  AND d.tenantid NOT IN (SELECT tenantid FROM off)
  AND d.schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
  AND d.data->>'url' = '/pgr-services/v2/request/_chronology';

-- 3. There, re-activate the grants the migrations added and then deactivated, when their
--    action is active and its id is used by no other action.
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
)
UPDATE eg_mdms_data g
SET isactive = true, lastmodifiedby = 'pgr-services-migration',
    lastmodifiedtime = (EXTRACT(EPOCH FROM NOW()) * 1000)::bigint
WHERE g.createdby = 'pgr-services-migration' AND g.lastmodifiedby = 'pgr-services-migration' AND NOT g.isactive
  AND g.tenantid NOT IN (SELECT tenantid FROM off)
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

-- 4. Report each tenant where the action is off because someone deactivated it while a
--    copy the migrations added is left.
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
      AND EXISTS (SELECT 1 FROM eg_mdms_data m
                  WHERE m.tenantid = i.tenantid AND m.schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
                    AND m.data->>'url' = '/pgr-services/v2/request/_chronology'
                    AND m.createdby = 'pgr-services-migration' AND m.lastmodifiedby = 'pgr-services-migration')
  LOOP
    RAISE WARNING 'tenant %: the _chronology action was deactivated in %, so the copy and grants the migrations added are off too. To turn it on, re-activate the action rows and grants through mdms-v2 _update with isActive true.',
      r.tenantid, r.schemacode;
  END LOOP;
END $$;
