-- Existing tenants get the access-control action for /pgr-services/v2/request/_chronology,
-- which the complaint timeline and the inbox now call (#2846); without it the gateway
-- answers 403. New tenants and fresh stacks get it from the seed. This does what
-- local-setup/scripts/citizen-chronology-rbac.py does with APPLY=1, without its revokes.
-- The action is matched by url, never by id: a live tenant may already use the seed's id
-- (2635) for another action. Both action masters (ACTIONS-TEST and ACTIONS) are read.
-- An id another action already uses is never inserted or granted; such a tenant is
-- reported with a WARNING and left for citizen-chronology-rbac.py. Safe to re-run;
-- changes nothing on a tenant without access-control masters. Ids are read only when they
-- have at most 18 digits, so the bigint casts cannot overflow; a tenant whose _chronology id
-- is not such a number gets nothing added, only a WARNING. egov-accesscontrol caches
-- these masters: restart it afterwards.

-- 1. The action, in each action master the tenant uses, where it is missing. It keeps an id
--    the tenant already gave it, else takes the seed's 2635 when free, else the next free id.
WITH masters AS (
  SELECT DISTINCT tenantid, schemacode FROM eg_mdms_data
  WHERE schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
),
action_ids AS (
  SELECT tenantid, data->>'url' AS url, data->>'id' AS id FROM eg_mdms_data
  WHERE schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
    AND data->>'id' ~ '^[0-9]{1,18}$'
),
tenants AS (
  SELECT DISTINCT tenantid FROM action_ids
  WHERE url = '/egov-workflow-v2/egov-wf/process/_search'
    AND tenantid NOT IN (SELECT b.tenantid FROM eg_mdms_data b
                        WHERE b.schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
                          AND b.data->>'url' = '/pgr-services/v2/request/_chronology'
                          AND (b.data->>'id' IS NULL OR b.data->>'id' !~ '^[0-9]{1,18}$'))
),
chosen AS (
  SELECT t.tenantid,
         coalesce(
           (SELECT min(a.id::bigint) FROM action_ids a
            WHERE a.tenantid = t.tenantid AND a.url = '/pgr-services/v2/request/_chronology'),
           CASE WHEN NOT EXISTS (SELECT 1 FROM action_ids a WHERE a.tenantid = t.tenantid AND a.id = '2635')
                THEN 2635
                ELSE (SELECT max(a.id::bigint) + 1 FROM action_ids a WHERE a.tenantid = t.tenantid)
           END) AS id
  FROM tenants t
)
INSERT INTO eg_mdms_data (id, tenantid, uniqueidentifier, schemacode, data, isactive,
                          createdby, lastmodifiedby, createdtime, lastmodifiedtime)
SELECT gen_random_uuid()::text, c.tenantid, c.id::text, m.schemacode,
       jsonb_build_object('id', c.id, 'url', '/pgr-services/v2/request/_chronology', 'code', 'null',
                          'name', 'Chronology Filtered Search', 'path', '', 'enabled', false,
                          'displayName', 'Chronology Filtered Search', 'orderNumber', 0,
                          'serviceCode', 'pgr-services', 'parentModule', '', 'method', 'POST'),
       true, 'pgr-services-migration', 'pgr-services-migration',
       (EXTRACT(EPOCH FROM NOW()) * 1000)::bigint, (EXTRACT(EPOCH FROM NOW()) * 1000)::bigint
FROM chosen c
JOIN masters m ON m.tenantid = c.tenantid
WHERE NOT EXISTS (SELECT 1 FROM eg_mdms_data d
                  WHERE d.tenantid = c.tenantid AND d.schemacode = m.schemacode
                    AND d.data->>'url' = '/pgr-services/v2/request/_chronology')
  AND NOT EXISTS (SELECT 1 FROM action_ids a
                  WHERE a.tenantid = c.tenantid AND a.id = c.id::text
                    AND a.url IS DISTINCT FROM '/pgr-services/v2/request/_chronology')
ON CONFLICT (tenantid, schemacode, uniqueidentifier) DO NOTHING;

-- 2. Grant it to every role that holds the raw workflow search on the tenant, as the script
--    does. Only a chronology id no other action uses is granted. A grant that exists but
--    was deactivated is left alone.
WITH action_ids AS (
  SELECT tenantid, data->>'url' AS url, data->>'id' AS id FROM eg_mdms_data
  WHERE schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
    AND data->>'id' ~ '^[0-9]{1,18}$'
),
chronology AS (
  SELECT DISTINCT c.tenantid, c.id FROM action_ids c
  WHERE c.url = '/pgr-services/v2/request/_chronology'
    AND c.tenantid NOT IN (SELECT b.tenantid FROM eg_mdms_data b
                        WHERE b.schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
                          AND b.data->>'url' = '/pgr-services/v2/request/_chronology'
                          AND (b.data->>'id' IS NULL OR b.data->>'id' !~ '^[0-9]{1,18}$'))
    AND NOT EXISTS (SELECT 1 FROM action_ids o
                    WHERE o.tenantid = c.tenantid AND o.id = c.id
                      AND o.url IS DISTINCT FROM '/pgr-services/v2/request/_chronology')
),
raw_search AS (
  SELECT DISTINCT tenantid, id FROM action_ids
  WHERE url = '/egov-workflow-v2/egov-wf/process/_search'
),
wanted AS (
  SELECT DISTINCT ra.tenantid, ra.data->>'rolecode' AS rolecode, c.id::bigint AS actionid
  FROM eg_mdms_data ra
  JOIN raw_search r ON r.tenantid = ra.tenantid AND ra.data->>'actionid' = r.id
  JOIN chronology c ON c.tenantid = ra.tenantid
  WHERE ra.schemacode = 'ACCESSCONTROL-ROLEACTIONS.roleactions' AND ra.isactive
    AND EXISTS (SELECT 1 FROM eg_mdms_data ro
                WHERE ro.tenantid = ra.tenantid AND ro.schemacode = 'ACCESSCONTROL-ROLES.roles'
                  AND ro.data->>'code' = ra.data->>'rolecode')
    AND NOT EXISTS (SELECT 1 FROM eg_mdms_data g
                    WHERE g.tenantid = ra.tenantid AND g.schemacode = 'ACCESSCONTROL-ROLEACTIONS.roleactions'
                      AND g.data->>'rolecode' = ra.data->>'rolecode'
                      AND g.data->>'actionid' = c.id)
),
nxt AS (
  SELECT coalesce(max((data->>'id')::bigint), 0) AS id FROM eg_mdms_data
  WHERE schemacode = 'ACCESSCONTROL-ROLEACTIONS.roleactions' AND data->>'id' ~ '^[0-9]{1,18}$'
)
INSERT INTO eg_mdms_data (id, tenantid, uniqueidentifier, schemacode, data, isactive,
                          createdby, lastmodifiedby, createdtime, lastmodifiedtime)
SELECT gen_random_uuid()::text, w.tenantid, w.rolecode || '.' || w.actionid,
       'ACCESSCONTROL-ROLEACTIONS.roleactions',
       jsonb_build_object('id', nxt.id + row_number() OVER (ORDER BY w.tenantid, w.rolecode, w.actionid),
                          'actionid', w.actionid, 'rolecode', w.rolecode,
                          'tenantId', w.tenantid, 'actioncode', ''),
       true, 'pgr-services-migration', 'pgr-services-migration',
       (EXTRACT(EPOCH FROM NOW()) * 1000)::bigint, (EXTRACT(EPOCH FROM NOW()) * 1000)::bigint
FROM wanted w CROSS JOIN nxt
ON CONFLICT (tenantid, schemacode, uniqueidentifier) DO NOTHING;

-- 3. Report every tenant left without grants: its chronology id is not a number, or another
--    action uses it.
DO $$
DECLARE
  clash record;
BEGIN
  FOR clash IN
    SELECT DISTINCT tenantid, data->>'id' AS id FROM eg_mdms_data
    WHERE schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
      AND data->>'url' = '/pgr-services/v2/request/_chronology'
      AND (data->>'id' IS NULL OR data->>'id' !~ '^[0-9]{1,18}$')
  LOOP
    RAISE WARNING 'tenant %: the _chronology action id % is not a number of at most 18 digits; no grants added. Fix the id, then run local-setup/scripts/citizen-chronology-rbac.py with ACTION_ID set to the fixed id (it defaults to 2635).',
      clash.tenantid, clash.id;
  END LOOP;
  FOR clash IN
    SELECT DISTINCT c.tenantid, c.data->>'id' AS id FROM eg_mdms_data c
    WHERE c.schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
      AND c.data->>'url' = '/pgr-services/v2/request/_chronology'
      AND EXISTS (SELECT 1 FROM eg_mdms_data o
                  WHERE o.tenantid = c.tenantid
                    AND o.schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
                    AND o.data->>'id' = c.data->>'id'
                    AND o.data->>'url' IS DISTINCT FROM '/pgr-services/v2/request/_chronology')
  LOOP
    RAISE WARNING 'tenant %: the _chronology action id % is also used by another action; no grants added. Fix the ids, then run local-setup/scripts/citizen-chronology-rbac.py with ACTION_ID set to the _chronology action''s new id (it defaults to 2635).',
      clash.tenantid, clash.id;
  END LOOP;
END $$;
