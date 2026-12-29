-- Re-checks the /pgr-services/v2/request/_chronology action that V20261214000000 adds to
-- existing tenants. Flyway applies each version once, so a database where V20261214000000
-- already ran gets these fixes only from a new version:
--   - an action someone deactivated, in either action master, is left off when no active
--     copy is left that someone other than the migration made or re-activated: nothing is
--     added on that tenant, and the action rows and grants V20261214000000 added there are
--     deactivated again;
--   - only an active action is granted;
--   - the row key (uniqueidentifier) is checked before every insert, and a new action id
--     skips keys already taken;
--   - ids are cast only when they have at most 18 digits, so a long id cannot stop the run;
--   - a tenant whose _chronology id is not such a number gets nothing added, only a WARNING.
-- Step 4 reports, with a WARNING, each tenant and role still left without an active grant.
-- Safe to re-run; changes nothing on a tenant without access-control masters.
-- egov-accesscontrol caches these masters: restart it afterwards.

-- 1. Where someone deactivated the action, deactivate again the action rows and grants that
--    V20261214000000 added on that tenant. A grant is touched only when its action id is
--    used by no other action, so another action's grant is never deactivated.
WITH off AS (
  SELECT DISTINCT i.tenantid FROM eg_mdms_data i
  WHERE i.schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
    AND i.data->>'url' = '/pgr-services/v2/request/_chronology'
    AND NOT i.isactive AND i.lastmodifiedby IS DISTINCT FROM 'pgr-services-migration'
    AND NOT EXISTS (SELECT 1 FROM eg_mdms_data a
                    WHERE a.tenantid = i.tenantid AND a.schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
                      AND a.isactive AND a.data->>'url' = '/pgr-services/v2/request/_chronology'
                      AND a.lastmodifiedby IS DISTINCT FROM 'pgr-services-migration')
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
WHERE d.createdby = 'pgr-services-migration' AND d.isactive
  AND d.tenantid IN (SELECT tenantid FROM off)
  AND ((d.schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
        AND d.data->>'url' = '/pgr-services/v2/request/_chronology')
    OR (d.schemacode = 'ACCESSCONTROL-ROLEACTIONS.roleactions'
        AND EXISTS (SELECT 1 FROM off_ids i WHERE i.tenantid = d.tenantid AND i.id = d.data->>'actionid')));

-- 2. The action, in each action master the tenant uses, where it is missing. It keeps an id
--    the tenant already gave it, else takes the seed's 2635 when free, else the next free id.
WITH off AS (
  SELECT DISTINCT i.tenantid FROM eg_mdms_data i
  WHERE i.schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
    AND i.data->>'url' = '/pgr-services/v2/request/_chronology'
    AND NOT i.isactive AND i.lastmodifiedby IS DISTINCT FROM 'pgr-services-migration'
    AND NOT EXISTS (SELECT 1 FROM eg_mdms_data a
                    WHERE a.tenantid = i.tenantid AND a.schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
                      AND a.isactive AND a.data->>'url' = '/pgr-services/v2/request/_chronology'
                      AND a.lastmodifiedby IS DISTINCT FROM 'pgr-services-migration')
),
masters AS (
  SELECT DISTINCT tenantid, schemacode FROM eg_mdms_data
  WHERE schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
),
action_ids AS (
  SELECT tenantid, data->>'url' AS url, data->>'id' AS id FROM eg_mdms_data
  WHERE schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
    AND data->>'id' ~ '^[0-9]{1,18}$'
),
taken AS (
  SELECT tenantid, id FROM action_ids
  UNION
  SELECT tenantid, uniqueidentifier FROM eg_mdms_data
  WHERE schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
    AND uniqueidentifier ~ '^[0-9]{1,18}$'
),
tenants AS (
  SELECT DISTINCT tenantid FROM action_ids
  WHERE url = '/egov-workflow-v2/egov-wf/process/_search'
    AND tenantid NOT IN (SELECT tenantid FROM off)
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
           CASE WHEN NOT EXISTS (SELECT 1 FROM taken k WHERE k.tenantid = t.tenantid AND k.id = '2635')
                THEN 2635
                ELSE (SELECT max(k.id::bigint) + 1 FROM taken k WHERE k.tenantid = t.tenantid)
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
  AND NOT EXISTS (SELECT 1 FROM eg_mdms_data d
                  WHERE d.tenantid = c.tenantid AND d.schemacode = m.schemacode
                    AND d.uniqueidentifier = c.id::text)
ON CONFLICT (tenantid, schemacode, uniqueidentifier) DO NOTHING;

-- 3. Grant it to every role that holds the raw workflow search on the tenant. Only an active
--    action whose id no other action uses is granted. A grant that exists but was
--    deactivated, or whose key another row holds, is left alone.
WITH off AS (
  SELECT DISTINCT i.tenantid FROM eg_mdms_data i
  WHERE i.schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
    AND i.data->>'url' = '/pgr-services/v2/request/_chronology'
    AND NOT i.isactive AND i.lastmodifiedby IS DISTINCT FROM 'pgr-services-migration'
    AND NOT EXISTS (SELECT 1 FROM eg_mdms_data a
                    WHERE a.tenantid = i.tenantid AND a.schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
                      AND a.isactive AND a.data->>'url' = '/pgr-services/v2/request/_chronology'
                      AND a.lastmodifiedby IS DISTINCT FROM 'pgr-services-migration')
),
action_ids AS (
  SELECT tenantid, data->>'url' AS url, data->>'id' AS id, isactive FROM eg_mdms_data
  WHERE schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
    AND data->>'id' ~ '^[0-9]{1,18}$'
),
chronology AS (
  SELECT DISTINCT c.tenantid, c.id FROM action_ids c
  WHERE c.url = '/pgr-services/v2/request/_chronology' AND c.isactive
    AND c.tenantid NOT IN (SELECT tenantid FROM off)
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
    AND NOT EXISTS (SELECT 1 FROM eg_mdms_data u
                    WHERE u.tenantid = ra.tenantid AND u.schemacode = 'ACCESSCONTROL-ROLEACTIONS.roleactions'
                      AND u.uniqueidentifier = (ra.data->>'rolecode') || '.' || c.id::bigint)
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

-- 4. Report every tenant and role left without an active grant, once, with its cause.
DO $$
DECLARE
  r record;
BEGIN
  FOR r IN
    SELECT o.tenantid,
           (SELECT string_agg(DISTINCT x.data->>'id', ', ') FROM eg_mdms_data x
            WHERE x.tenantid = o.tenantid
              AND x.schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
              AND x.data->>'url' = '/pgr-services/v2/request/_chronology') AS ids
    FROM (SELECT DISTINCT i.tenantid FROM eg_mdms_data i
          WHERE i.schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
            AND i.data->>'url' = '/pgr-services/v2/request/_chronology'
            AND NOT i.isactive AND i.lastmodifiedby IS DISTINCT FROM 'pgr-services-migration'
            AND NOT EXISTS (SELECT 1 FROM eg_mdms_data a
                            WHERE a.tenantid = i.tenantid AND a.schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
                              AND a.isactive AND a.data->>'url' = '/pgr-services/v2/request/_chronology'
                              AND a.lastmodifiedby IS DISTINCT FROM 'pgr-services-migration')) o
  LOOP
    RAISE WARNING 'tenant %: the _chronology action (id %) is deactivated, so it was left off and no grants were added. To turn it on, re-activate its action rows and grants through mdms-v2 _update with isActive true (citizen-chronology-rbac.py only creates rows); then local-setup/scripts/citizen-chronology-rbac.py with ACTION_ID set to that id adds any grant still missing.',
      r.tenantid, r.ids;
  END LOOP;
  FOR r IN
    SELECT DISTINCT tenantid, data->>'id' AS id FROM eg_mdms_data
    WHERE schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
      AND data->>'url' = '/pgr-services/v2/request/_chronology'
      AND (data->>'id' IS NULL OR data->>'id' !~ '^[0-9]{1,18}$')
  LOOP
    RAISE WARNING 'tenant %: the _chronology action id % is not a number of at most 18 digits; no grants added. Fix the id, then run local-setup/scripts/citizen-chronology-rbac.py with ACTION_ID set to the fixed id (it defaults to 2635).',
      r.tenantid, r.id;
  END LOOP;
  FOR r IN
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
      r.tenantid, r.id;
  END LOOP;
  -- A master still without an active action, on a tenant none of the checks above covers:
  -- its action row is inactive (deactivated earlier by this migration, by direct SQL, or
  -- by someone while another active copy keeps the tenant on), or it has no row because
  -- the action's key is held by another row there.
  FOR r IN
    SELECT DISTINCT m.tenantid, m.schemacode,
           EXISTS (SELECT 1 FROM eg_mdms_data i
                   WHERE i.tenantid = m.tenantid AND i.schemacode = m.schemacode
                     AND i.data->>'url' = '/pgr-services/v2/request/_chronology') AS inactive,
           (SELECT string_agg(DISTINCT x.data->>'id', ', ') FROM eg_mdms_data x
            WHERE x.tenantid = m.tenantid
              AND x.schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
              AND x.data->>'url' = '/pgr-services/v2/request/_chronology') AS ids
    FROM (SELECT DISTINCT tenantid, schemacode FROM eg_mdms_data
          WHERE schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')) m
    WHERE EXISTS (SELECT 1 FROM eg_mdms_data w
                  WHERE w.tenantid = m.tenantid
                    AND w.schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
                    AND w.data->>'url' = '/egov-workflow-v2/egov-wf/process/_search'
                    AND w.data->>'id' ~ '^[0-9]{1,18}$')
      AND NOT EXISTS (SELECT 1 FROM eg_mdms_data c
                      WHERE c.tenantid = m.tenantid
                        AND c.schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
                        AND c.data->>'url' = '/pgr-services/v2/request/_chronology'
                        AND ((NOT c.isactive AND c.lastmodifiedby IS DISTINCT FROM 'pgr-services-migration'
                              AND NOT EXISTS (SELECT 1 FROM eg_mdms_data a
                                              WHERE a.tenantid = c.tenantid AND a.schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
                                                AND a.isactive AND a.data->>'url' = '/pgr-services/v2/request/_chronology'
                                                AND a.lastmodifiedby IS DISTINCT FROM 'pgr-services-migration'))
                             OR c.data->>'id' IS NULL OR c.data->>'id' !~ '^[0-9]{1,18}$'
                             OR EXISTS (SELECT 1 FROM eg_mdms_data o
                                        WHERE o.tenantid = c.tenantid
                                          AND o.schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
                                          AND o.data->>'id' = c.data->>'id'
                                          AND o.data->>'url' IS DISTINCT FROM '/pgr-services/v2/request/_chronology')))
      AND NOT EXISTS (SELECT 1 FROM eg_mdms_data c
                      WHERE c.tenantid = m.tenantid AND c.schemacode = m.schemacode AND c.isactive
                        AND c.data->>'url' = '/pgr-services/v2/request/_chronology')
  LOOP
    IF r.inactive THEN
      RAISE WARNING 'tenant %: the _chronology action in % is inactive. If this master should have it, re-activate it through mdms-v2 _update with isActive true.',
        r.tenantid, r.schemacode;
    ELSE
      RAISE WARNING 'tenant %: % has no _chronology action because its key is held by another row. Fix that row, then run local-setup/scripts/citizen-chronology-rbac.py with ACTION_ID=% (it defaults to 2635).',
        r.tenantid, r.schemacode, coalesce(r.ids, '<a free id>');
    END IF;
  END LOOP;
  FOR r IN
    SELECT DISTINCT ra.tenantid, ra.data->>'rolecode' AS rolecode, c.data->>'id' AS id
    FROM eg_mdms_data ra
    JOIN eg_mdms_data w ON w.tenantid = ra.tenantid
     AND w.schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
     AND w.data->>'url' = '/egov-workflow-v2/egov-wf/process/_search'
     AND w.data->>'id' = ra.data->>'actionid'
    JOIN eg_mdms_data c ON c.tenantid = ra.tenantid
     AND c.schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
     AND c.isactive AND c.data->>'url' = '/pgr-services/v2/request/_chronology'
     AND c.data->>'id' ~ '^[0-9]{1,18}$'
    WHERE ra.schemacode = 'ACCESSCONTROL-ROLEACTIONS.roleactions' AND ra.isactive
      AND ra.tenantid NOT IN (SELECT b.tenantid FROM eg_mdms_data b
                          WHERE b.schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
                            AND b.data->>'url' = '/pgr-services/v2/request/_chronology'
                            AND (b.data->>'id' IS NULL OR b.data->>'id' !~ '^[0-9]{1,18}$'))
      AND EXISTS (SELECT 1 FROM eg_mdms_data ro
                  WHERE ro.tenantid = ra.tenantid AND ro.schemacode = 'ACCESSCONTROL-ROLES.roles'
                    AND ro.data->>'code' = ra.data->>'rolecode')
      AND NOT EXISTS (SELECT 1 FROM eg_mdms_data x
                      WHERE x.tenantid = ra.tenantid
                        AND x.schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
                        AND x.data->>'url' = '/pgr-services/v2/request/_chronology'
                        AND NOT x.isactive AND x.lastmodifiedby IS DISTINCT FROM 'pgr-services-migration'
                        AND NOT EXISTS (SELECT 1 FROM eg_mdms_data a
                                        WHERE a.tenantid = x.tenantid AND a.schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
                                          AND a.isactive AND a.data->>'url' = '/pgr-services/v2/request/_chronology'
                                          AND a.lastmodifiedby IS DISTINCT FROM 'pgr-services-migration'))
      AND NOT EXISTS (SELECT 1 FROM eg_mdms_data o
                      WHERE o.tenantid = ra.tenantid
                        AND o.schemacode IN ('ACCESSCONTROL-ACTIONS-TEST.actions-test', 'ACCESSCONTROL-ACTIONS.actions')
                        AND o.data->>'id' = c.data->>'id'
                        AND o.data->>'url' IS DISTINCT FROM '/pgr-services/v2/request/_chronology')
      AND NOT EXISTS (SELECT 1 FROM eg_mdms_data g
                      WHERE g.tenantid = ra.tenantid AND g.schemacode = 'ACCESSCONTROL-ROLEACTIONS.roleactions'
                        AND g.isactive AND g.data->>'rolecode' = ra.data->>'rolecode'
                        AND g.data->>'actionid' = c.data->>'id')
  LOOP
    RAISE WARNING 'tenant %: role % has no active grant on the _chronology action % (deactivated, or its key is held by another row). Re-activate or fix it through mdms-v2.',
      r.tenantid, r.rolecode, r.id;
  END LOOP;
END $$;
