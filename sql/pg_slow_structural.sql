-- Regression + false-positive tests for pg_slow 0.5.0 structural APIs
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;
SELECT CASE WHEN EXISTS (SELECT 1 FROM pg_extension WHERE extname='pg_slow') THEN 'exists' ELSE 'missing' END AS ext_state;
CREATE EXTENSION IF NOT EXISTS pg_slow;

SELECT extversion FROM pg_extension WHERE extname = 'pg_slow';

SELECT proname
FROM pg_proc p
JOIN pg_extension e ON e.extname = 'pg_slow' AND p.pronamespace = e.extnamespace
WHERE p.proname IN (
  'pg_slow_indexes', 'pg_slow_unused_indexes', 'pg_slow_duplicate_indexes',
  'pg_slow_foreign_keys', 'pg_slow_tables', 'pg_slow_scan_candidates',
  'pg_slow_hot_updates', 'pg_slow_vacuum', 'pg_slow_statistics',
  'pg_slow_storage_health', 'pg_slow_index_health',
  'pg_slow_structural', 'pg_slow_structural_summary'
)
ORDER BY 1;

-- Invalid parameters
\set VERBOSITY terse
SELECT * FROM pg_slow_indexes(result_limit := 0);
SELECT * FROM pg_slow_unused_indexes(result_limit := 0);
\set VERBOSITY default

-- Fixture schema
CREATE SCHEMA pgslow_struct;
SET search_path TO pgslow_struct, public;

CREATE TABLE parent_t (id int PRIMARY KEY);
CREATE TABLE child_t (
  id int PRIMARY KEY,
  parent_id int REFERENCES parent_t(id),
  payload text,
  created_at timestamptz DEFAULT now()
);

-- Regular / unique / expression / partial / include
CREATE INDEX child_payload_idx ON child_t (payload);
CREATE UNIQUE INDEX child_payload_uidx ON child_t (id, payload);
CREATE INDEX child_expr_idx ON child_t ((lower(payload)));
CREATE INDEX child_partial_idx ON child_t (parent_id) WHERE payload IS NOT NULL;
CREATE INDEX child_include_idx ON child_t (parent_id) INCLUDE (payload);

-- Structurally equivalent pair
CREATE INDEX child_dup_a ON child_t (created_at);
CREATE INDEX child_dup_b ON child_t (created_at);

-- Prefix overlap: plain (parent_id) vs (parent_id, created_at)
CREATE INDEX child_parent_idx ON child_t (parent_id);
CREATE INDEX child_prefix_wide ON child_t (parent_id, created_at);

-- FK without dedicated index on referencing side (drop covering candidates except PK)
-- child_t.parent_id has child_partial_idx (partial) and child_include_idx and child_prefix_wide
-- Add a second FK table with no index on fk col
CREATE TABLE orphan_child (
  id int PRIMARY KEY,
  parent_id int NOT NULL REFERENCES parent_t(id)
);

-- Exclusion constraint
CREATE TABLE excl_t (
  id int PRIMARY KEY,
  period tstzrange NOT NULL,
  EXCLUDE USING gist (period WITH &&)
);

-- Inventory shapes
SELECT count(*) >= 1 AS has_indexes
FROM pg_slow_indexes('pgslow_struct');

SELECT count(*) >= 1 AS has_tables
FROM pg_slow_tables('pgslow_struct');

-- Duplicate detection should see child_dup_a/b
SELECT count(*) >= 1 AS has_struct_equiv
FROM pg_slow_duplicate_indexes('pgslow_struct')
WHERE classification = 'STRUCTURALLY_EQUIVALENT'
  AND relname = 'child_t';

SELECT count(*) >= 1 AS has_prefix_overlap
FROM pg_slow_duplicate_indexes('pgslow_struct')
WHERE classification IN ('POTENTIAL_PREFIX_OVERLAP', 'INCLUDE_COLUMN_DIFFERENCE')
  AND relname = 'child_t'
  AND (
        (index_a = 'child_parent_idx' AND index_b = 'child_prefix_wide')
     OR (index_b = 'child_parent_idx' AND index_a = 'child_prefix_wide')
  );

-- Different predicates must not be STRUCTURALLY_EQUIVALENT to non-partial
SELECT count(*) = 0 AS partial_not_equiv_to_plain
FROM pg_slow_duplicate_indexes('pgslow_struct')
WHERE classification = 'STRUCTURALLY_EQUIVALENT'
  AND (index_a = 'child_partial_idx' OR index_b = 'child_partial_idx')
  AND (index_a IN ('child_include_idx', 'child_prefix_wide')
    OR index_b IN ('child_include_idx', 'child_prefix_wide'));

-- FK coverage: orphan_child lacks suitable index
SELECT coverage_classification
FROM pg_slow_foreign_keys('pgslow_struct')
WHERE referencing_table = 'orphan_child'
ORDER BY 1;

-- FK coverage: child_t has btree leading keys on parent_id
SELECT coverage_classification IN ('COVERED', 'POTENTIALLY_COVERED', 'PARTIAL_INDEX_REQUIRES_REVIEW') AS child_fk_reviewed
FROM pg_slow_foreign_keys('pgslow_struct')
WHERE referencing_table = 'child_t'
LIMIT 1;

-- Unused unique / PK protections
SELECT classification
FROM pg_slow_unused_indexes('pgslow_struct', 0, 0, 100)
WHERE indexrelname LIKE '%_pkey'
ORDER BY indexrelname
LIMIT 5;

SELECT bool_and(classification = 'CONSTRAINT_PROTECTED') AS pkeys_protected
FROM pg_slow_unused_indexes('pgslow_struct', 0, 0, 100)
WHERE indexrelname LIKE '%_pkey';

-- Exclusion protected
SELECT bool_or(classification = 'CONSTRAINT_PROTECTED') AS exclusion_protected
FROM pg_slow_unused_indexes('pgslow_struct', 0, 0, 100)
WHERE relname = 'excl_t';

-- No DROP INDEX text anywhere in unused investigations for protected
SELECT count(*) = 0 AS no_drop_commands
FROM pg_slow_unused_indexes('pgslow_struct', 0, 0, 100)
WHERE investigations ILIKE '%DROP INDEX%';

-- Scan candidates: tiny tables must not appear with default large min size
SELECT count(*) = 0 AS tiny_not_scan_candidate
FROM pg_slow_scan_candidates('pgslow_struct');

-- Vacuum / statistics / storage / summary callable
SELECT count(*) >= 0 AS vacuum_ok FROM pg_slow_vacuum('pgslow_struct');
SELECT count(*) >= 0 AS stats_ok FROM pg_slow_statistics('pgslow_struct');
SELECT count(*) >= 0 AS storage_ok FROM pg_slow_storage_health('pgslow_struct');
SELECT count(*) >= 0 AS idx_health_ok FROM pg_slow_index_health('pgslow_struct');
SELECT count(*) = 1 AS summary_one FROM pg_slow_structural_summary('pgslow_struct');
SELECT user_tables >= 1 AS summary_tables FROM pg_slow_structural_summary('pgslow_struct');
SELECT count(*) >= 0 AS structural_ok FROM pg_slow_structural('pgslow_struct', 50);

-- Storage must not claim bloat percentage in investigations
SELECT count(*) = 0 AS no_bloat_percent_claim
FROM pg_slow_storage_health('pgslow_struct')
WHERE investigations ILIKE '%bloat percentage%'
   OR investigations ILIKE '%is physical bloat%';
-- Actually the investigation text says it is NOT bloat percentage — ensure wording present
SELECT COALESCE((
  SELECT bool_and(investigations ILIKE '%NOT physical bloat%')
  FROM pg_slow_storage_health('pgslow_struct')
), true) AS explains_not_bloat;

-- Partition fixture
CREATE TABLE part_parent (id int, v int) PARTITION BY RANGE (id);
CREATE TABLE part_p1 PARTITION OF part_parent FOR VALUES FROM (0) TO (100);
CREATE TABLE part_p2 PARTITION OF part_parent FOR VALUES FROM (100) TO (200);
CREATE INDEX ON part_parent (v);

SELECT partitioned_parents >= 1 AS has_part_parent
FROM pg_slow_structural_summary('pgslow_struct');
SELECT leaf_partitions >= 2 AS has_leaves
FROM pg_slow_structural_summary('pgslow_struct');

-- Replica identity protection
CREATE TABLE ri_t (id int PRIMARY KEY, email text NOT NULL);
CREATE UNIQUE INDEX ri_t_email_uidx ON ri_t (email);
ALTER TABLE ri_t REPLICA IDENTITY USING INDEX ri_t_email_uidx;

SELECT bool_or(classification = 'REPLICA_IDENTITY_PROTECTED') AS ri_protected
FROM pg_slow_unused_indexes('pgslow_struct', 0, 0, 100)
WHERE indexrelname = 'ri_t_email_uidx';

-- Backward compatibility surfaces still present
SELECT count(*) >= 0 AS classic_ok FROM pg_slow(5, 1);
SELECT count(*) = 0 AS blocking_ok FROM pg_slow_blocking();
SELECT pg_slow_snapshot('struct_snap') > 0 AS snap_ok;
SELECT pg_slow_delete_snapshot('struct_snap') > 0 AS snap_deleted;

-- No destructive wrappers
SELECT count(*) = 0 AS no_destructive_wrappers
FROM pg_proc p
JOIN pg_extension e ON e.extname = 'pg_slow' AND p.pronamespace = e.extnamespace
WHERE p.proname ~* '(terminate|cancel|drop_index|reindex|vacuum_full)';

SELECT count(*) = 0 AS no_security_definer
FROM pg_proc p
JOIN pg_extension e ON e.extname = 'pg_slow' AND p.pronamespace = e.extnamespace
WHERE p.proname LIKE 'pg_slow%' AND p.prosecdef;

-- Cleanup
DROP SCHEMA pgslow_struct CASCADE;
RESET search_path;
