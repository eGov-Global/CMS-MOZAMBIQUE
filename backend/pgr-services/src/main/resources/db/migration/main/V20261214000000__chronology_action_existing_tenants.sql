-- Existing tenants get the access-control action for /pgr-services/v2/request/_chronology,
-- which the complaint timeline and the inbox now call (#2846); without it the gateway
-- answers 403. New tenants and fresh stacks get it from the seed. This does what
-- local-setup/scripts/citizen-chronology-rbac.py does with APPLY=1, without its revokes.
-- The action is matched by url, never by id: a live tenant may already use the seed's id
-- (2635) for another action. Safe to re-run; changes nothing on a tenant without
-- access-control masters. egov-accesscontrol caches these masters: restart it afterwards.

-- 1. The action, in each action master the tenant uses, where it is missing. It keeps an id
--    the tenant already gave it, else takes the seed's 2635 when free, else the next free id.
WITH tenants AS (
  SELECT DISTINCT tenantid FROM eg_mdms_data
  WHERE schemacode = 'ACCESSCONTROL-ACTIONS-TEST.actions-test'
    AND data->>'url' = '/egov-workflow-v2/egov-wf/process/_search'
),
action_ids AS (
  SELECT tenantid, data->>'url' AS url, data->>'id' AS id FROM eg_mdms_data
  WHERE schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
    AND data->>'id' ~ '^[0-9]+$'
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
),
masters AS (
  SELECT DISTINCT tenantid, schemacode FROM eg_mdms_data
  WHERE schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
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
ON CONFLICT (tenantid, schemacode, uniqueidentifier) DO NOTHING;

-- 2. Grant it to every role that holds the raw workflow search on the tenant, as the script
--    does. A grant that exists but was deactivated is left alone.
WITH chronology AS (
  SELECT tenantid, min((data->>'id')::bigint) AS id FROM eg_mdms_data
  WHERE schemacode = 'ACCESSCONTROL-ACTIONS-TEST.actions-test'
    AND data->>'url' = '/pgr-services/v2/request/_chronology'
  GROUP BY tenantid
),
raw_search AS (
  SELECT tenantid, data->>'id' AS id FROM eg_mdms_data
  WHERE schemacode = 'ACCESSCONTROL-ACTIONS-TEST.actions-test'
    AND data->>'url' = '/egov-workflow-v2/egov-wf/process/_search'
),
wanted AS (
  SELECT DISTINCT ra.tenantid, ra.data->>'rolecode' AS rolecode, c.id AS actionid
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
                      AND g.data->>'actionid' = c.id::text)
),
nxt AS (
  SELECT coalesce(max((data->>'id')::bigint), 0) AS id FROM eg_mdms_data
  WHERE schemacode = 'ACCESSCONTROL-ROLEACTIONS.roleactions' AND data->>'id' ~ '^[0-9]+$'
)
INSERT INTO eg_mdms_data (id, tenantid, uniqueidentifier, schemacode, data, isactive,
                          createdby, lastmodifiedby, createdtime, lastmodifiedtime)
SELECT gen_random_uuid()::text, w.tenantid, w.rolecode || '.' || w.actionid,
       'ACCESSCONTROL-ROLEACTIONS.roleactions',
       jsonb_build_object('id', nxt.id + row_number() OVER (ORDER BY w.tenantid, w.rolecode),
                          'actionid', w.actionid, 'rolecode', w.rolecode,
                          'tenantId', w.tenantid, 'actioncode', ''),
       true, 'pgr-services-migration', 'pgr-services-migration',
       (EXTRACT(EPOCH FROM NOW()) * 1000)::bigint, (EXTRACT(EPOCH FROM NOW()) * 1000)::bigint
FROM wanted w CROSS JOIN nxt
ON CONFLICT (tenantid, schemacode, uniqueidentifier) DO NOTHING;
