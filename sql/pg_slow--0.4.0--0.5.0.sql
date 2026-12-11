/* pg_slow--0.4.0--0.5.0.sql
 *
 * Upgrade from 0.4.0 to 0.5.0: add structural index/table diagnostics.
 * Existing tables and APIs are preserved unchanged.
 */
/* pg_slow 0.5.0 additions — index & table structural diagnostics
 *
 * Read-only SECURITY INVOKER catalog/statistics helpers.
 * No new persistent tables. No DROP/CREATE INDEX, VACUUM, ANALYZE, or REINDEX.
 * Observations identify investigation candidates, not safe automated changes.
 */

-- ---------------------------------------------------------------------------
-- Shared helpers
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_is_system_namespace(nsp name)
RETURNS boolean
LANGUAGE sql
STABLE
PARALLEL SAFE
SET search_path FROM CURRENT
AS $$
    SELECT nsp IN ('pg_catalog', 'information_schema', 'pg_toast')
        OR nsp LIKE 'pg_temp_%'
        OR nsp LIKE 'pg_toast_temp_%';
$$;

COMMENT ON FUNCTION pg_slow_is_system_namespace(name) IS
    'True for catalogs, information_schema, toast, and temp namespaces';

REVOKE ALL ON FUNCTION pg_slow_is_system_namespace(name) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_is_system_namespace(name) TO PUBLIC;

CREATE FUNCTION pg_slow_reloptions_float(reloptions text[], opt_name text, default_value double precision)
RETURNS double precision
LANGUAGE plpgsql
STABLE
SET search_path FROM CURRENT
AS $$
#variable_conflict use_column
DECLARE
    opt text;
    prefix text := opt_name || '=';
BEGIN
    IF reloptions IS NULL THEN
        RETURN default_value;
    END IF;
    FOREACH opt IN ARRAY reloptions LOOP
        IF opt LIKE prefix || '%' THEN
            BEGIN
                RETURN substring(opt FROM length(prefix) + 1)::double precision;
            EXCEPTION WHEN others THEN
                RETURN default_value;
            END;
        END IF;
    END LOOP;
    RETURN default_value;
END;
$$;

COMMENT ON FUNCTION pg_slow_reloptions_float(text[], text, double precision) IS
    'Parse a numeric storage parameter from pg_class.reloptions';

REVOKE ALL ON FUNCTION pg_slow_reloptions_float(text[], text, double precision) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_reloptions_float(text[], text, double precision) TO PUBLIC;

CREATE FUNCTION pg_slow_reloptions_bool(reloptions text[], opt_name text, default_value boolean)
RETURNS boolean
LANGUAGE plpgsql
STABLE
SET search_path FROM CURRENT
AS $$
#variable_conflict use_column
DECLARE
    opt text;
    prefix text := opt_name || '=';
    raw text;
BEGIN
    IF reloptions IS NULL THEN
        RETURN default_value;
    END IF;
    FOREACH opt IN ARRAY reloptions LOOP
        IF opt LIKE prefix || '%' THEN
            raw := lower(substring(opt FROM length(prefix) + 1));
            IF raw IN ('true', 'on', '1', 'yes') THEN
                RETURN true;
            ELSIF raw IN ('false', 'off', '0', 'no') THEN
                RETURN false;
            END IF;
        END IF;
    END LOOP;
    RETURN default_value;
END;
$$;

COMMENT ON FUNCTION pg_slow_reloptions_bool(text[], text, boolean) IS
    'Parse a boolean storage parameter from pg_class.reloptions';

REVOKE ALL ON FUNCTION pg_slow_reloptions_bool(text[], text, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_reloptions_bool(text[], text, boolean) TO PUBLIC;

CREATE FUNCTION pg_slow_safe_ratio(numer double precision, denom double precision)
RETURNS double precision
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
SET search_path FROM CURRENT
AS $$
    SELECT CASE
        WHEN numer IS NULL OR denom IS NULL OR denom = 0 THEN NULL
        ELSE numer / denom
    END;
$$;

REVOKE ALL ON FUNCTION pg_slow_safe_ratio(double precision, double precision) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_safe_ratio(double precision, double precision) TO PUBLIC;

CREATE FUNCTION pg_slow_index_key_atts(index_oid oid)
RETURNS smallint[]
LANGUAGE sql
STABLE
PARALLEL SAFE
SET search_path FROM CURRENT
AS $$
    SELECT COALESCE(
        (
            SELECT array_agg(x.attnum ORDER BY x.ord)
            FROM (
                SELECT u.ord, i.indkey[u.ord] AS attnum
                FROM pg_catalog.pg_index AS i
                CROSS JOIN LATERAL generate_subscripts(i.indkey, 1) AS u(ord)
                WHERE i.indexrelid = index_oid
                  AND u.ord < i.indnkeyatts
            ) AS x
            WHERE x.attnum > 0
        ),
        ARRAY[]::smallint[]
    );
$$;

COMMENT ON FUNCTION pg_slow_index_key_atts(oid) IS
    'Key attribute numbers for an index (excludes INCLUDE / expression zeros)';

REVOKE ALL ON FUNCTION pg_slow_index_key_atts(oid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_index_key_atts(oid) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Index inventory
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_indexes(
    schema_name text DEFAULT NULL,
    table_name text DEFAULT NULL,
    min_index_bytes bigint DEFAULT 0,
    result_limit integer DEFAULT 100,
    include_system boolean DEFAULT false
)
RETURNS TABLE (
    nspname name,
    relname name,
    indexrelname name,
    reloid oid,
    indexrelid oid,
    amname name,
    index_bytes bigint,
    table_bytes bigint,
    index_to_table_ratio numeric,
    idx_scan bigint,
    idx_tup_read bigint,
    idx_tup_fetch bigint,
    idx_blks_read bigint,
    idx_blks_hit bigint,
    shared_hit_ratio numeric,
    is_unique boolean,
    is_primary boolean,
    is_exclusion boolean,
    is_partial boolean,
    is_expression boolean,
    has_include boolean,
    indisvalid boolean,
    indisready boolean,
    constraint_names text[],
    replica_identity text,
    is_partitioned_index boolean,
    stats_reset timestamptz
)
LANGUAGE plpgsql
STABLE
SET search_path FROM CURRENT
AS $$
#variable_conflict use_column
DECLARE
    v_limit integer;
BEGIN
    IF result_limit IS NULL OR result_limit < 1 THEN
        RAISE EXCEPTION 'pg_slow_indexes: result_limit must be >= 1';
    END IF;
    IF min_index_bytes IS NULL OR min_index_bytes < 0 THEN
        RAISE EXCEPTION 'pg_slow_indexes: min_index_bytes must be >= 0';
    END IF;
    v_limit := result_limit;

    RETURN QUERY
    WITH
    idx AS (
        SELECT
            n.nspname,
            c.relname,
            ic.relname AS indexrelname,
            c.oid AS reloid,
            i.indexrelid,
            a.amname,
            i.indisunique,
            i.indisprimary,
            i.indisexclusion,
            i.indpred IS NOT NULL AS is_partial,
            i.indexprs IS NOT NULL AS is_expression,
            (i.indnatts > i.indnkeyatts) AS has_include,
            i.indisvalid,
            i.indisready,
            ic.relkind = 'I' AS is_partitioned_index,
            pg_catalog.pg_relation_size(i.indexrelid) AS index_bytes,
            pg_catalog.pg_relation_size(c.oid) AS table_bytes
        FROM pg_catalog.pg_index AS i
        JOIN pg_catalog.pg_class AS ic ON ic.oid = i.indexrelid
        JOIN pg_catalog.pg_class AS c ON c.oid = i.indrelid
        JOIN pg_catalog.pg_namespace AS n ON n.oid = c.relnamespace
        JOIN pg_catalog.pg_am AS a ON a.oid = ic.relam
        WHERE c.relkind IN ('r', 'p', 'm')
          AND (include_system OR NOT pg_slow_is_system_namespace(n.nspname))
          AND (schema_name IS NULL OR n.nspname = schema_name::name)
          AND (table_name IS NULL OR c.relname = table_name::name)
    ),
    sized AS (
        SELECT *
        FROM idx
        WHERE index_bytes >= min_index_bytes
    ),
    cons AS (
        SELECT
            con.conindid AS indexrelid,
            array_agg(con.conname::text ORDER BY con.conname) AS constraint_names
        FROM pg_catalog.pg_constraint AS con
        WHERE con.conindid <> 0
        GROUP BY con.conindid
    ),
    stats AS (
        SELECT
            s.indexrelid,
            s.idx_scan,
            s.idx_tup_read,
            s.idx_tup_fetch
        FROM pg_catalog.pg_stat_user_indexes AS s
        UNION ALL
        SELECT
            s.indexrelid,
            s.idx_scan,
            s.idx_tup_read,
            s.idx_tup_fetch
        FROM pg_catalog.pg_stat_sys_indexes AS s
        WHERE include_system
    ),
    iostats AS (
        SELECT
            s.indexrelid,
            s.idx_blks_read,
            s.idx_blks_hit
        FROM pg_catalog.pg_statio_user_indexes AS s
        UNION ALL
        SELECT
            s.indexrelid,
            s.idx_blks_read,
            s.idx_blks_hit
        FROM pg_catalog.pg_statio_sys_indexes AS s
        WHERE include_system
    ),
    reset AS (
        SELECT d.stats_reset
        FROM pg_catalog.pg_stat_database AS d
        WHERE d.datname = pg_catalog.current_database()
    )
    SELECT
        x.nspname,
        x.relname,
        x.indexrelname,
        x.reloid,
        x.indexrelid,
        x.amname,
        x.index_bytes,
        x.table_bytes,
        round(pg_slow_safe_ratio(x.index_bytes::double precision, NULLIF(x.table_bytes, 0)::double precision)::numeric, 3),
        COALESCE(st.idx_scan, 0),
        COALESCE(st.idx_tup_read, 0),
        COALESCE(st.idx_tup_fetch, 0),
        COALESCE(io.idx_blks_read, 0),
        COALESCE(io.idx_blks_hit, 0),
        round(
            pg_slow_safe_ratio(
                COALESCE(io.idx_blks_hit, 0)::double precision,
                (COALESCE(io.idx_blks_hit, 0) + COALESCE(io.idx_blks_read, 0))::double precision
            )::numeric,
            4
        ),
        x.indisunique,
        x.indisprimary,
        x.indisexclusion,
        x.is_partial,
        x.is_expression,
        x.has_include,
        x.indisvalid,
        x.indisready,
        COALESCE(cs.constraint_names, ARRAY[]::text[]),
        CASE c.relreplident
            WHEN 'd' THEN 'default'
            WHEN 'n' THEN 'nothing'
            WHEN 'f' THEN 'full'
            WHEN 'i' THEN 'index'
            ELSE c.relreplident::text
        END,
        x.is_partitioned_index,
        (SELECT r.stats_reset FROM reset r)
    FROM sized AS x
    JOIN pg_catalog.pg_class AS c ON c.oid = x.reloid
    LEFT JOIN stats AS st ON st.indexrelid = x.indexrelid
    LEFT JOIN iostats AS io ON io.indexrelid = x.indexrelid
    LEFT JOIN cons AS cs ON cs.indexrelid = x.indexrelid
    ORDER BY x.index_bytes DESC, x.nspname, x.relname, x.indexrelname
    LIMIT v_limit;
END;
$$;

COMMENT ON FUNCTION pg_slow_indexes(text, text, bigint, integer, boolean) IS
    'User index inventory with sizes and observed scan counters; idx_scan is not an application query count';

REVOKE ALL ON FUNCTION pg_slow_indexes(text, text, bigint, integer, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_indexes(text, text, bigint, integer, boolean) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Unused / low-usage indexes
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_unused_indexes(
    schema_name text DEFAULT NULL,
    min_index_bytes bigint DEFAULT 1048576,
    max_idx_scan bigint DEFAULT 0,
    result_limit integer DEFAULT 50,
    include_system boolean DEFAULT false
)
RETURNS TABLE (
    nspname name,
    relname name,
    indexrelname name,
    index_bytes bigint,
    idx_scan bigint,
    table_modifications bigint,
    stats_reset timestamptz,
    constraint_names text[],
    replica_identity text,
    classification text,
    evidence text,
    investigations text
)
LANGUAGE plpgsql
STABLE
SET search_path FROM CURRENT
AS $$
#variable_conflict use_column
DECLARE
    v_limit integer;
BEGIN
    IF result_limit IS NULL OR result_limit < 1 THEN
        RAISE EXCEPTION 'pg_slow_unused_indexes: result_limit must be >= 1';
    END IF;
    IF min_index_bytes IS NULL OR min_index_bytes < 0 THEN
        RAISE EXCEPTION 'pg_slow_unused_indexes: min_index_bytes must be >= 0';
    END IF;
    IF max_idx_scan IS NULL OR max_idx_scan < 0 THEN
        RAISE EXCEPTION 'pg_slow_unused_indexes: max_idx_scan must be >= 0';
    END IF;
    v_limit := result_limit;

    RETURN QUERY
    WITH
    base AS (
        SELECT
            i.nspname,
            i.relname,
            i.indexrelname,
            i.indexrelid,
            i.reloid,
            i.index_bytes,
            i.idx_scan,
            i.is_unique,
            i.is_primary,
            i.is_exclusion,
            i.indisvalid,
            i.is_partitioned_index,
            i.constraint_names,
            i.replica_identity,
            i.stats_reset
        FROM pg_slow_indexes(schema_name, NULL, min_index_bytes, 100000, include_system) AS i
        WHERE i.idx_scan <= max_idx_scan
    ),
    mods AS (
        SELECT
            t.relid,
            (COALESCE(t.n_tup_ins, 0) + COALESCE(t.n_tup_upd, 0) + COALESCE(t.n_tup_del, 0))::bigint AS modifications
        FROM pg_catalog.pg_stat_user_tables AS t
    ),
    ri AS (
        SELECT c.oid AS reloid, c.relreplident, i.indexrelid AS ri_index
        FROM pg_catalog.pg_class AS c
        LEFT JOIN pg_catalog.pg_index AS i
               ON i.indrelid = c.oid AND c.relreplident = 'i' AND i.indisreplident
    )
    SELECT
        b.nspname,
        b.relname,
        b.indexrelname,
        b.index_bytes,
        b.idx_scan,
        COALESCE(m.modifications, 0),
        b.stats_reset,
        b.constraint_names,
        b.replica_identity,
        CASE
            WHEN NOT b.indisvalid THEN 'INVALID_INDEX_REQUIRES_REVIEW'
            WHEN EXISTS (
                SELECT 1 FROM ri
                WHERE ri.reloid = b.reloid
                  AND ri.relreplident = 'i'
                  AND ri.ri_index = b.indexrelid
            ) THEN 'REPLICA_IDENTITY_PROTECTED'
            WHEN b.is_primary OR b.is_unique OR b.is_exclusion
                 OR cardinality(b.constraint_names) > 0 THEN 'CONSTRAINT_PROTECTED'
            WHEN b.is_partitioned_index THEN 'PARTITION_USAGE_REQUIRES_REVIEW'
            WHEN b.stats_reset IS NULL THEN 'INSUFFICIENT_OBSERVATION'
            WHEN b.idx_scan = 0 AND COALESCE(m.modifications, 0) = 0 THEN 'INSUFFICIENT_OBSERVATION'
            WHEN b.idx_scan = 0 AND b.index_bytes >= GREATEST(min_index_bytes, 10485760) THEN 'LARGE_LOW_USAGE_INDEX'
            WHEN b.idx_scan = 0 THEN 'NO_USAGE_OBSERVED'
            ELSE 'LOW_USAGE_OBSERVED'
        END,
        format(
            'idx_scan=%s index_bytes=%s table_modifications=%s stats_reset=%s constraints=%s',
            b.idx_scan,
            b.index_bytes,
            COALESCE(m.modifications, 0),
            COALESCE(b.stats_reset::text, 'NULL'),
            COALESCE(array_to_string(b.constraint_names, ','), '')
        ),
        CASE
            WHEN EXISTS (
                SELECT 1 FROM ri
                WHERE ri.reloid = b.reloid
                  AND ri.relreplident = 'i'
                  AND ri.ri_index = b.indexrelid
            ) THEN
                'Replica-identity index: required for logical decoding / replica identity; not a drop candidate.'
            WHEN b.is_primary OR b.is_unique OR b.is_exclusion
                 OR cardinality(b.constraint_names) > 0 THEN
                'Constraint-backed index: do not treat as a drop candidate based on idx_scan alone.'
            WHEN b.stats_reset IS NULL OR (b.idx_scan = 0 AND COALESCE(m.modifications, 0) = 0) THEN
                'Observation window is uncertain or quiet; absence of idx_scan is not proof the index is unused (replicas, rare jobs, resets).'
            ELSE
                'Low observed usage: review application/replica/batch workloads before any manual DROP INDEX outside pg_slow. Never auto-drop.'
        END
    FROM base AS b
    LEFT JOIN mods AS m ON m.relid = b.reloid
    ORDER BY
        CASE
            WHEN NOT b.indisvalid THEN 0
            WHEN b.is_primary OR b.is_unique OR b.is_exclusion OR cardinality(b.constraint_names) > 0 THEN 3
            ELSE 1
        END,
        b.index_bytes DESC,
        b.nspname,
        b.relname,
        b.indexrelname
    LIMIT v_limit;
END;
$$;

COMMENT ON FUNCTION pg_slow_unused_indexes(text, bigint, bigint, integer, boolean) IS
    'Low/zero idx_scan candidates with constraint/replica protections; never emits DROP INDEX';

REVOKE ALL ON FUNCTION pg_slow_unused_indexes(text, bigint, bigint, integer, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_unused_indexes(text, bigint, bigint, integer, boolean) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Duplicate / overlapping indexes
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_duplicate_indexes(
    schema_name text DEFAULT NULL,
    result_limit integer DEFAULT 50,
    include_system boolean DEFAULT false
)
RETURNS TABLE (
    nspname name,
    relname name,
    index_a name,
    index_b name,
    index_a_bytes bigint,
    index_b_bytes bigint,
    amname name,
    classification text,
    evidence text,
    investigations text
)
LANGUAGE plpgsql
STABLE
SET search_path FROM CURRENT
AS $$
#variable_conflict use_column
DECLARE
    v_limit integer;
BEGIN
    IF result_limit IS NULL OR result_limit < 1 THEN
        RAISE EXCEPTION 'pg_slow_duplicate_indexes: result_limit must be >= 1';
    END IF;
    v_limit := result_limit;

    RETURN QUERY
    WITH
    idx AS (
        SELECT
            n.nspname,
            c.relname,
            ic.relname AS indexrelname,
            i.indexrelid,
            i.indrelid,
            a.amname,
            i.indisunique,
            i.indisprimary,
            i.indisexclusion,
            i.indisvalid,
            i.indnkeyatts,
            i.indnatts,
            i.indkey,
            i.indcollation,
            i.indclass,
            i.indoption,
            i.indexprs,
            i.indpred,
            COALESCE((to_jsonb(i) ->> 'indnullsnotdistinct')::boolean, false) AS indnullsnotdistinct,
            pg_catalog.pg_relation_size(i.indexrelid) AS index_bytes,
            pg_catalog.pg_get_expr(i.indexprs, i.indrelid) AS expr_text,
            pg_catalog.pg_get_expr(i.indpred, i.indrelid) AS pred_text,
            EXISTS (
                SELECT 1 FROM pg_catalog.pg_constraint con
                WHERE con.conindid = i.indexrelid
            ) AS has_constraint,
            EXISTS (
                SELECT 1 FROM pg_catalog.pg_class tc
                WHERE tc.oid = i.indrelid AND tc.relreplident = 'i' AND i.indisreplident
            ) AS is_replica_identity
        FROM pg_catalog.pg_index AS i
        JOIN pg_catalog.pg_class AS ic ON ic.oid = i.indexrelid
        JOIN pg_catalog.pg_class AS c ON c.oid = i.indrelid
        JOIN pg_catalog.pg_namespace AS n ON n.oid = c.relnamespace
        JOIN pg_catalog.pg_am AS a ON a.oid = ic.relam
        WHERE c.relkind IN ('r', 'p', 'm')
          AND (include_system OR NOT pg_slow_is_system_namespace(n.nspname))
          AND (schema_name IS NULL OR n.nspname = schema_name::name)
    ),
    pairs AS (
        SELECT
            a.nspname,
            a.relname,
            a.indexrelname AS index_a,
            b.indexrelname AS index_b,
            a.index_bytes AS index_a_bytes,
            b.index_bytes AS index_b_bytes,
            a.amname,
            a.indexrelid AS a_oid,
            b.indexrelid AS b_oid,
            a.has_constraint OR a.is_replica_identity OR a.indisprimary OR a.indisunique OR a.indisexclusion AS a_protected,
            b.has_constraint OR b.is_replica_identity OR b.indisprimary OR b.indisunique OR b.indisexclusion AS b_protected,
            CASE
                WHEN a.amname IS DISTINCT FROM b.amname THEN NULL
                -- Same key identity (atts/collation/opclass/options/expr/pred)
                WHEN a.indkey = b.indkey
                 AND a.indnkeyatts = b.indnkeyatts
                 AND a.indnatts = b.indnatts
                 AND a.indcollation = b.indcollation
                 AND a.indclass = b.indclass
                 AND a.indoption = b.indoption
                 AND a.indexprs IS NOT DISTINCT FROM b.indexprs
                 AND a.indpred IS NOT DISTINCT FROM b.indpred
                THEN CASE
                    WHEN a.indisunique IS DISTINCT FROM b.indisunique
                      OR a.indnullsnotdistinct IS DISTINCT FROM b.indnullsnotdistinct
                    THEN 'UNIQUE_CONSTRAINT_DIFFERENCE'
                    ELSE 'STRUCTURALLY_EQUIVALENT'
                END
                WHEN a.indpred IS DISTINCT FROM b.indpred
                 AND a.indkey[0:LEAST(a.indnkeyatts,b.indnkeyatts)-1]
                     = b.indkey[0:LEAST(a.indnkeyatts,b.indnkeyatts)-1]
                THEN 'PREDICATE_DIFFERENCE'
                WHEN a.indexprs IS DISTINCT FROM b.indexprs
                 AND a.indkey = b.indkey
                THEN 'EXPRESSION_DIFFERENCE'
                WHEN a.indnkeyatts <= b.indnkeyatts
                 AND a.indnkeyatts >= 1
                 AND a.indkey[0:a.indnkeyatts-1] = b.indkey[0:a.indnkeyatts-1]
                 AND a.indcollation[0:a.indnkeyatts-1] = b.indcollation[0:a.indnkeyatts-1]
                 AND a.indclass[0:a.indnkeyatts-1] = b.indclass[0:a.indnkeyatts-1]
                 AND a.indoption[0:a.indnkeyatts-1] = b.indoption[0:a.indnkeyatts-1]
                 AND a.indexprs IS NOT DISTINCT FROM b.indexprs
                 AND a.indpred IS NOT DISTINCT FROM b.indpred
                THEN CASE
                    WHEN a.indnkeyatts = b.indnkeyatts
                     AND a.indnatts IS DISTINCT FROM b.indnatts
                    THEN 'INCLUDE_COLUMN_DIFFERENCE'
                    WHEN a.indnkeyatts < b.indnkeyatts
                    THEN 'POTENTIAL_PREFIX_OVERLAP'
                    ELSE 'INCLUDE_COLUMN_DIFFERENCE'
                END
                WHEN b.indnkeyatts <= a.indnkeyatts
                 AND b.indnkeyatts >= 1
                 AND b.indkey[0:b.indnkeyatts-1] = a.indkey[0:b.indnkeyatts-1]
                 AND b.indcollation[0:b.indnkeyatts-1] = a.indcollation[0:b.indnkeyatts-1]
                 AND b.indclass[0:b.indnkeyatts-1] = a.indclass[0:b.indnkeyatts-1]
                 AND b.indoption[0:b.indnkeyatts-1] = a.indoption[0:b.indnkeyatts-1]
                 AND a.indexprs IS NOT DISTINCT FROM b.indexprs
                 AND a.indpred IS NOT DISTINCT FROM b.indpred
                THEN CASE
                    WHEN a.indnkeyatts = b.indnkeyatts
                     AND a.indnatts IS DISTINCT FROM b.indnatts
                    THEN 'INCLUDE_COLUMN_DIFFERENCE'
                    WHEN b.indnkeyatts < a.indnkeyatts
                    THEN 'POTENTIAL_PREFIX_OVERLAP'
                    ELSE 'INCLUDE_COLUMN_DIFFERENCE'
                END
                ELSE NULL
            END AS classification
        FROM idx AS a
        JOIN idx AS b
          ON a.indrelid = b.indrelid
         AND a.indexrelid < b.indexrelid
    )
    SELECT
        p.nspname,
        p.relname,
        p.index_a,
        p.index_b,
        p.index_a_bytes,
        p.index_b_bytes,
        p.amname,
        p.classification,
        format(
            'compare %s (%s bytes) vs %s (%s bytes); protected_a=%s protected_b=%s',
            p.index_a, p.index_a_bytes, p.index_b, p.index_b_bytes, p.a_protected, p.b_protected
        ),
        CASE p.classification
            WHEN 'STRUCTURALLY_EQUIVALENT' THEN
                'Structural equivalence observed; still verify constraints/replica identity and workload before any manual drop. Prefix-smaller indexes can remain useful.'
            WHEN 'POTENTIAL_PREFIX_OVERLAP' THEN
                'Potential B-tree prefix overlap: the wider index may serve some queries of the narrower one, but not vice versa; do not auto-remove either.'
            WHEN 'INCLUDE_COLUMN_DIFFERENCE' THEN
                'Key prefix matches with INCLUDE/key-count differences; review covering-query needs.'
            WHEN 'UNIQUE_CONSTRAINT_DIFFERENCE' THEN
                'Uniqueness / NULLS NOT DISTINCT semantics differ; not interchangeable.'
            WHEN 'PREDICATE_DIFFERENCE' THEN
                'Partial predicates differ; not equivalent.'
            WHEN 'EXPRESSION_DIFFERENCE' THEN
                'Index expressions differ; do not infer semantic equivalence from text similarity.'
            ELSE
                'Access method or other semantics differ; not interchangeable.'
        END
    FROM pairs AS p
    WHERE p.classification IS NOT NULL
    ORDER BY
        CASE p.classification
            WHEN 'STRUCTURALLY_EQUIVALENT' THEN 0
            WHEN 'POTENTIAL_PREFIX_OVERLAP' THEN 1
            ELSE 2
        END,
        GREATEST(p.index_a_bytes, p.index_b_bytes) DESC,
        p.nspname,
        p.relname,
        p.index_a,
        p.index_b
    LIMIT v_limit;
END;
$$;

COMMENT ON FUNCTION pg_slow_duplicate_indexes(text, integer, boolean) IS
    'Same-relation structural/prefix index comparisons; never declares indexes safe to drop';

REVOKE ALL ON FUNCTION pg_slow_duplicate_indexes(text, integer, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_duplicate_indexes(text, integer, boolean) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Foreign key index coverage
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_foreign_keys(
    schema_name text DEFAULT NULL,
    result_limit integer DEFAULT 50,
    include_system boolean DEFAULT false
)
RETURNS TABLE (
    referencing_schema name,
    referencing_table name,
    referenced_schema name,
    referenced_table name,
    constraint_name name,
    referencing_columns name[],
    referenced_columns name[],
    referencing_table_bytes bigint,
    referencing_modifications bigint,
    constraint_validated boolean,
    candidate_indexes text[],
    coverage_classification text,
    evidence text,
    investigations text
)
LANGUAGE plpgsql
STABLE
SET search_path FROM CURRENT
AS $$
#variable_conflict use_column
DECLARE
    v_limit integer;
BEGIN
    IF result_limit IS NULL OR result_limit < 1 THEN
        RAISE EXCEPTION 'pg_slow_foreign_keys: result_limit must be >= 1';
    END IF;
    v_limit := result_limit;

    RETURN QUERY
    WITH
    fks AS (
        SELECT
            con.oid AS conoid,
            con.conname,
            con.conrelid,
            con.confrelid,
            con.conkey,
            con.confkey,
            con.convalidated,
            rn.nspname AS referencing_schema,
            rc.relname AS referencing_table,
            fn.nspname AS referenced_schema,
            fc.relname AS referenced_table,
            pg_catalog.pg_relation_size(rc.oid) AS referencing_table_bytes
        FROM pg_catalog.pg_constraint AS con
        JOIN pg_catalog.pg_class AS rc ON rc.oid = con.conrelid
        JOIN pg_catalog.pg_namespace AS rn ON rn.oid = rc.relnamespace
        JOIN pg_catalog.pg_class AS fc ON fc.oid = con.confrelid
        JOIN pg_catalog.pg_namespace AS fn ON fn.oid = fc.relnamespace
        WHERE con.contype = 'f'
          AND (include_system OR NOT pg_slow_is_system_namespace(rn.nspname))
          AND (schema_name IS NULL OR rn.nspname = schema_name::name)
    ),
    cols AS (
        SELECT
            f.conoid,
            array_agg(a.attname ORDER BY u.ord) AS referencing_columns,
            array_agg(fa.attname ORDER BY u.ord) AS referenced_columns,
            array_agg(f.conkey[u.ord] ORDER BY u.ord) AS ref_attnums
        FROM fks AS f
        CROSS JOIN LATERAL generate_subscripts(f.conkey, 1) AS u(ord)
        JOIN pg_catalog.pg_attribute AS a
          ON a.attrelid = f.conrelid AND a.attnum = f.conkey[u.ord]
        JOIN pg_catalog.pg_attribute AS fa
          ON fa.attrelid = f.confrelid AND fa.attnum = f.confkey[u.ord]
        GROUP BY f.conoid
    ),
    idx AS (
        SELECT
            i.indrelid,
            i.indexrelid,
            ic.relname AS indexrelname,
            i.indisvalid,
            i.indisready,
            i.indpred IS NOT NULL AS is_partial,
            i.indexprs IS NOT NULL AS is_expression,
            i.indnkeyatts,
            pg_slow_index_key_atts(i.indexrelid) AS key_atts,
            a.amname
        FROM pg_catalog.pg_index AS i
        JOIN pg_catalog.pg_class AS ic ON ic.oid = i.indexrelid
        JOIN pg_catalog.pg_am AS a ON a.oid = ic.relam
        WHERE a.amname = 'btree'
    ),
    coverage AS (
        SELECT
            f.conoid,
            array_agg(DISTINCT i.indexrelname::text) FILTER (WHERE i.indexrelid IS NOT NULL) AS candidate_indexes,
            bool_or(i.indisvalid AND i.indisready AND NOT i.is_partial AND NOT i.is_expression
                    AND (SELECT count(*) FROM unnest(c.ref_attnums) x(att)
                         WHERE x.att = ANY (i.key_atts[1:cardinality(c.ref_attnums)]))
                        = cardinality(c.ref_attnums)
                    AND cardinality(i.key_atts) >= cardinality(c.ref_attnums)
            ) AS fully_covered,
            bool_or(i.is_partial AND i.indisvalid) AS has_partial,
            bool_or(i.is_expression AND i.indisvalid) AS has_expr,
            bool_or(NOT i.indisvalid) AS has_invalid,
            bool_or(i.indexrelid IS NOT NULL) AS has_any
        FROM fks AS f
        JOIN cols AS c ON c.conoid = f.conoid
        LEFT JOIN idx AS i
          ON i.indrelid = f.conrelid
         AND cardinality(i.key_atts) >= cardinality(c.ref_attnums)
         AND (SELECT count(*) FROM unnest(c.ref_attnums) x(att)
              WHERE x.att = ANY (i.key_atts[1:cardinality(c.ref_attnums)]))
             = cardinality(c.ref_attnums)
        GROUP BY f.conoid
    ),
    mods AS (
        SELECT
            t.relid,
            (COALESCE(t.n_tup_ins,0)+COALESCE(t.n_tup_upd,0)+COALESCE(t.n_tup_del,0))::bigint AS modifications
        FROM pg_catalog.pg_stat_user_tables AS t
    )
    SELECT
        f.referencing_schema,
        f.referencing_table,
        f.referenced_schema,
        f.referenced_table,
        f.conname,
        c.referencing_columns,
        c.referenced_columns,
        f.referencing_table_bytes,
        COALESCE(m.modifications, 0),
        f.convalidated,
        COALESCE(cv.candidate_indexes, ARRAY[]::text[]),
        CASE
            WHEN COALESCE(cv.fully_covered, false) THEN 'COVERED'
            WHEN COALESCE(cv.has_partial, false) THEN 'PARTIAL_INDEX_REQUIRES_REVIEW'
            WHEN COALESCE(cv.has_expr, false) THEN 'EXPRESSION_INDEX_REQUIRES_REVIEW'
            WHEN COALESCE(cv.has_invalid, false) AND COALESCE(cv.has_any, false) THEN 'INVALID_INDEX'
            WHEN COALESCE(cv.has_any, false) THEN 'POTENTIALLY_COVERED'
            ELSE 'NO_SUITABLE_INDEX_OBSERVED'
        END,
        format(
            'fk_cols=%s candidates=%s table_bytes=%s mods=%s',
            array_to_string(c.referencing_columns, ','),
            COALESCE(array_to_string(cv.candidate_indexes, ','), ''),
            f.referencing_table_bytes,
            COALESCE(m.modifications, 0)
        ),
        CASE
            WHEN COALESCE(cv.fully_covered, false) THEN
                'Leading btree key columns cover the FK; still verify delete/update parent paths in production plans.'
            WHEN COALESCE(cv.has_partial, false) THEN
                'Only partial indexes observed; they may not cover all FK checks. Review carefully; do not auto-create indexes.'
            ELSE
                'No suitable non-partial btree leading-key coverage observed. FK indexing can affect parent deletes/updates and lock duration; inspect workload before creating indexes manually.'
        END
    FROM fks AS f
    JOIN cols AS c ON c.conoid = f.conoid
    LEFT JOIN coverage AS cv ON cv.conoid = f.conoid
    LEFT JOIN mods AS m ON m.relid = f.conrelid
    ORDER BY
        CASE
            WHEN COALESCE(cv.fully_covered, false) THEN 2
            ELSE 0
        END,
        f.referencing_table_bytes DESC,
        COALESCE(m.modifications, 0) DESC,
        f.referencing_schema,
        f.referencing_table,
        f.conname
    LIMIT v_limit;
END;
$$;

COMMENT ON FUNCTION pg_slow_foreign_keys(text, integer, boolean) IS
    'FK referencing-side btree coverage candidates; never auto-creates indexes';

REVOKE ALL ON FUNCTION pg_slow_foreign_keys(text, integer, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_foreign_keys(text, integer, boolean) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Table access patterns
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_tables(
    schema_name text DEFAULT NULL,
    result_limit integer DEFAULT 100,
    include_system boolean DEFAULT false
)
RETURNS TABLE (
    nspname name,
    relname name,
    relkind "char",
    n_live_tup bigint,
    n_dead_tup bigint,
    seq_scan bigint,
    seq_tup_read bigint,
    idx_scan bigint,
    idx_tup_fetch bigint,
    n_tup_ins bigint,
    n_tup_upd bigint,
    n_tup_del bigint,
    n_tup_hot_upd bigint,
    n_tup_nonhot_upd bigint,
    heap_blks_read bigint,
    heap_blks_hit bigint,
    shared_hit_ratio numeric,
    table_bytes bigint,
    index_bytes bigint,
    toast_bytes bigint,
    total_bytes bigint,
    last_vacuum timestamptz,
    last_autovacuum timestamptz,
    last_analyze timestamptz,
    last_autoanalyze timestamptz,
    n_mod_since_analyze bigint,
    vacuum_count bigint,
    autovacuum_count bigint,
    analyze_count bigint,
    autoanalyze_count bigint,
    is_partitioned boolean,
    is_partition boolean,
    seq_scan_share numeric,
    avg_seq_tup_read numeric,
    hot_update_ratio numeric,
    dead_tuple_ratio numeric,
    index_to_table_ratio numeric,
    mods_to_live_ratio numeric
)
LANGUAGE plpgsql
STABLE
SET search_path FROM CURRENT
AS $$
#variable_conflict use_column
DECLARE
    v_limit integer;
BEGIN
    IF result_limit IS NULL OR result_limit < 1 THEN
        RAISE EXCEPTION 'pg_slow_tables: result_limit must be >= 1';
    END IF;
    v_limit := result_limit;

    RETURN QUERY
    WITH
    rels AS (
        SELECT
            n.nspname,
            c.relname,
            c.oid AS reloid,
            c.relkind,
            c.relispartition,
            c.relkind = 'p' AS is_partitioned,
            pg_catalog.pg_relation_size(c.oid) AS table_bytes,
            pg_catalog.pg_indexes_size(c.oid) AS index_bytes,
            CASE WHEN c.reltoastrelid <> 0
                 THEN pg_catalog.pg_relation_size(c.reltoastrelid)
                 ELSE 0 END AS toast_bytes,
            pg_catalog.pg_total_relation_size(c.oid) AS total_bytes
        FROM pg_catalog.pg_class AS c
        JOIN pg_catalog.pg_namespace AS n ON n.oid = c.relnamespace
        WHERE c.relkind IN ('r', 'p', 'm')
          AND (include_system OR NOT pg_slow_is_system_namespace(n.nspname))
          AND (schema_name IS NULL OR n.nspname = schema_name::name)
    ),
    st AS (
        SELECT * FROM pg_catalog.pg_stat_all_tables
    ),
    io AS (
        SELECT * FROM pg_catalog.pg_statio_all_tables
    )
    SELECT
        r.nspname,
        r.relname,
        r.relkind,
        COALESCE(s.n_live_tup, 0),
        COALESCE(s.n_dead_tup, 0),
        COALESCE(s.seq_scan, 0),
        COALESCE(s.seq_tup_read, 0),
        COALESCE(s.idx_scan, 0),
        COALESCE(s.idx_tup_fetch, 0),
        COALESCE(s.n_tup_ins, 0),
        COALESCE(s.n_tup_upd, 0),
        COALESCE(s.n_tup_del, 0),
        COALESCE(s.n_tup_hot_upd, 0),
        GREATEST(COALESCE(s.n_tup_upd, 0) - COALESCE(s.n_tup_hot_upd, 0), 0),
        COALESCE(i.heap_blks_read, 0),
        COALESCE(i.heap_blks_hit, 0),
        round(
            pg_slow_safe_ratio(
                COALESCE(i.heap_blks_hit, 0)::double precision,
                (COALESCE(i.heap_blks_hit, 0) + COALESCE(i.heap_blks_read, 0))::double precision
            )::numeric, 4),
        r.table_bytes,
        r.index_bytes,
        r.toast_bytes,
        r.total_bytes,
        s.last_vacuum,
        s.last_autovacuum,
        s.last_analyze,
        s.last_autoanalyze,
        COALESCE(s.n_mod_since_analyze, 0),
        COALESCE(s.vacuum_count, 0),
        COALESCE(s.autovacuum_count, 0),
        COALESCE(s.analyze_count, 0),
        COALESCE(s.autoanalyze_count, 0),
        r.is_partitioned,
        r.relispartition,
        round(
            pg_slow_safe_ratio(
                COALESCE(s.seq_scan, 0)::double precision,
                (COALESCE(s.seq_scan, 0) + COALESCE(s.idx_scan, 0))::double precision
            )::numeric, 4),
        round(
            pg_slow_safe_ratio(
                COALESCE(s.seq_tup_read, 0)::double precision,
                NULLIF(COALESCE(s.seq_scan, 0), 0)::double precision
            )::numeric, 2),
        round(
            pg_slow_safe_ratio(
                COALESCE(s.n_tup_hot_upd, 0)::double precision,
                NULLIF(COALESCE(s.n_tup_upd, 0), 0)::double precision
            )::numeric, 4),
        round(
            pg_slow_safe_ratio(
                COALESCE(s.n_dead_tup, 0)::double precision,
                NULLIF(COALESCE(s.n_live_tup, 0) + COALESCE(s.n_dead_tup, 0), 0)::double precision
            )::numeric, 4),
        round(
            pg_slow_safe_ratio(
                r.index_bytes::double precision,
                NULLIF(r.table_bytes, 0)::double precision
            )::numeric, 3),
        round(
            pg_slow_safe_ratio(
                (COALESCE(s.n_tup_ins,0)+COALESCE(s.n_tup_upd,0)+COALESCE(s.n_tup_del,0))::double precision,
                NULLIF(COALESCE(s.n_live_tup, 0), 0)::double precision
            )::numeric, 3)
    FROM rels AS r
    LEFT JOIN st AS s ON s.relid = r.reloid
    LEFT JOIN io AS i ON i.relid = r.reloid
    ORDER BY r.total_bytes DESC, r.nspname, r.relname
    LIMIT v_limit;
END;
$$;

COMMENT ON FUNCTION pg_slow_tables(text, integer, boolean) IS
    'Table access/size/maintenance counters from catalogs; estimates are not exact counts';

REVOKE ALL ON FUNCTION pg_slow_tables(text, integer, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_tables(text, integer, boolean) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Sequential scan candidates
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_scan_candidates(
    schema_name text DEFAULT NULL,
    min_table_bytes bigint DEFAULT 10485760,
    min_seq_scan bigint DEFAULT 50,
    min_avg_seq_tup_read double precision DEFAULT 10000,
    result_limit integer DEFAULT 50,
    include_system boolean DEFAULT false
)
RETURNS TABLE (
    nspname name,
    relname name,
    table_bytes bigint,
    seq_scan bigint,
    seq_tup_read bigint,
    avg_seq_tup_read numeric,
    idx_scan bigint,
    signals text[],
    evidence text,
    investigations text
)
LANGUAGE plpgsql
STABLE
SET search_path FROM CURRENT
AS $$
#variable_conflict use_column
DECLARE
    v_limit integer;
BEGIN
    IF result_limit IS NULL OR result_limit < 1 THEN
        RAISE EXCEPTION 'pg_slow_scan_candidates: result_limit must be >= 1';
    END IF;
    v_limit := result_limit;

    RETURN QUERY
    SELECT
        t.nspname,
        t.relname,
        t.table_bytes,
        t.seq_scan,
        t.seq_tup_read,
        t.avg_seq_tup_read,
        t.idx_scan,
        ARRAY_REMOVE(ARRAY[
            CASE WHEN t.table_bytes >= min_table_bytes AND t.seq_scan >= min_seq_scan
                 THEN 'LARGE_TABLE_SCAN_ACTIVITY' END,
            CASE WHEN t.seq_tup_read >= (min_avg_seq_tup_read * min_seq_scan)
                 THEN 'HIGH_SEQUENTIAL_TUPLES_READ' END,
            CASE WHEN t.seq_scan >= min_seq_scan
                  AND COALESCE(t.avg_seq_tup_read, 0) >= min_avg_seq_tup_read
                 THEN 'REPEATED_LARGE_SCANS' END,
            CASE WHEN t.seq_scan >= min_seq_scan AND t.idx_scan = 0
                 THEN 'LOW_INDEX_ACCESS_ACTIVITY' END,
            CASE WHEN t.last_analyze IS NULL AND t.last_autoanalyze IS NULL
                 THEN 'INSUFFICIENT_STATISTICS' END
        ], NULL),
        format(
            'table_bytes=%s seq_scan=%s seq_tup_read=%s avg_seq_tup=%s idx_scan=%s',
            t.table_bytes, t.seq_scan, t.seq_tup_read, t.avg_seq_tup_read, t.idx_scan
        ),
        'Table-level counters alone cannot prove a missing index. Inspect query patterns, selectivity, and EXPLAIN plans before considering indexes. Large sequential scans can be appropriate.'
    FROM pg_slow_tables(schema_name, 100000, include_system) AS t
    WHERE t.relkind IN ('r', 'm')
      AND t.table_bytes >= min_table_bytes
      AND (
            t.seq_scan >= min_seq_scan
         OR t.seq_tup_read >= (min_avg_seq_tup_read * GREATEST(min_seq_scan, 1))
      )
    ORDER BY t.seq_tup_read DESC, t.table_bytes DESC
    LIMIT v_limit;
END;
$$;

COMMENT ON FUNCTION pg_slow_scan_candidates(text, bigint, bigint, double precision, integer, boolean) IS
    'Large-table sequential scan investigation candidates; not automatic index advice';

REVOKE ALL ON FUNCTION pg_slow_scan_candidates(text, bigint, bigint, double precision, integer, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_scan_candidates(text, bigint, bigint, double precision, integer, boolean) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- HOT updates
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_hot_updates(
    schema_name text DEFAULT NULL,
    min_updates bigint DEFAULT 1000,
    max_hot_ratio double precision DEFAULT 0.50,
    result_limit integer DEFAULT 50,
    include_system boolean DEFAULT false
)
RETURNS TABLE (
    nspname name,
    relname name,
    n_tup_upd bigint,
    n_tup_hot_upd bigint,
    n_tup_nonhot_upd bigint,
    hot_update_ratio numeric,
    fillfactor double precision,
    n_live_tup bigint,
    n_dead_tup bigint,
    table_bytes bigint,
    index_bytes bigint,
    index_count bigint,
    signals text[],
    investigations text
)
LANGUAGE plpgsql
STABLE
SET search_path FROM CURRENT
AS $$
#variable_conflict use_column
DECLARE
    v_limit integer;
BEGIN
    IF result_limit IS NULL OR result_limit < 1 THEN
        RAISE EXCEPTION 'pg_slow_hot_updates: result_limit must be >= 1';
    END IF;
    v_limit := result_limit;

    RETURN QUERY
    WITH
    rels AS (
        SELECT
            n.nspname,
            c.relname,
            c.oid AS reloid,
            c.reloptions,
            pg_catalog.pg_relation_size(c.oid) AS table_bytes,
            pg_catalog.pg_indexes_size(c.oid) AS index_bytes,
            pg_slow_reloptions_float(c.reloptions, 'fillfactor', 100) AS fillfactor
        FROM pg_catalog.pg_class AS c
        JOIN pg_catalog.pg_namespace AS n ON n.oid = c.relnamespace
        WHERE c.relkind IN ('r', 'm')
          AND (include_system OR NOT pg_slow_is_system_namespace(n.nspname))
          AND (schema_name IS NULL OR n.nspname = schema_name::name)
    ),
    st AS (
        SELECT
            s.relid,
            COALESCE(s.n_tup_upd, 0) AS n_tup_upd,
            COALESCE(s.n_tup_hot_upd, 0) AS n_tup_hot_upd,
            COALESCE(s.n_live_tup, 0) AS n_live_tup,
            COALESCE(s.n_dead_tup, 0) AS n_dead_tup
        FROM pg_catalog.pg_stat_all_tables AS s
    ),
    idxcnt AS (
        SELECT i.indrelid, count(*)::bigint AS index_count
        FROM pg_catalog.pg_index AS i
        GROUP BY i.indrelid
    )
    SELECT
        r.nspname,
        r.relname,
        s.n_tup_upd,
        s.n_tup_hot_upd,
        GREATEST(s.n_tup_upd - s.n_tup_hot_upd, 0),
        round(pg_slow_safe_ratio(s.n_tup_hot_upd::double precision, NULLIF(s.n_tup_upd, 0)::double precision)::numeric, 4),
        r.fillfactor,
        s.n_live_tup,
        s.n_dead_tup,
        r.table_bytes,
        r.index_bytes,
        COALESCE(ic.index_count, 0),
        ARRAY_REMOVE(ARRAY[
            CASE WHEN s.n_tup_upd >= min_updates THEN 'HIGH_UPDATE_ACTIVITY' END,
            CASE WHEN s.n_tup_upd >= min_updates
                  AND pg_slow_safe_ratio(s.n_tup_hot_upd::double precision, NULLIF(s.n_tup_upd, 0)::double precision) <= max_hot_ratio
                 THEN 'LOW_HOT_UPDATE_RATIO' END,
            CASE WHEN (s.n_tup_upd - s.n_tup_hot_upd) >= min_updates
                 THEN 'HIGH_NON_HOT_UPDATE_ACTIVITY' END,
            CASE WHEN COALESCE(ic.index_count, 0) >= 3
                  AND s.n_tup_upd >= min_updates
                  AND pg_slow_safe_ratio(s.n_tup_hot_upd::double precision, NULLIF(s.n_tup_upd, 0)::double precision) <= max_hot_ratio
                 THEN 'HIGH_INDEX_MAINTENANCE_CANDIDATE' END,
            CASE WHEN r.fillfactor < 100 THEN 'LOW_FILLFACTOR_REQUIRES_REVIEW' END,
            CASE WHEN s.n_tup_upd < min_updates THEN 'INSUFFICIENT_UPDATE_ACTIVITY' END
        ], NULL),
        'Low HOT ratio is not proof of insufficient fillfactor. Updates to indexed columns (and some expression indexes) are not HOT-eligible. Investigate updated columns and index set before changing fillfactor or dropping indexes.'
    FROM rels AS r
    JOIN st AS s ON s.relid = r.reloid
    LEFT JOIN idxcnt AS ic ON ic.indrelid = r.reloid
    WHERE s.n_tup_upd >= min_updates
      AND COALESCE(
            pg_slow_safe_ratio(s.n_tup_hot_upd::double precision, NULLIF(s.n_tup_upd, 0)::double precision),
            1
          ) <= max_hot_ratio
    ORDER BY (s.n_tup_upd - s.n_tup_hot_upd) DESC, s.n_tup_upd DESC
    LIMIT v_limit;
END;
$$;

COMMENT ON FUNCTION pg_slow_hot_updates(text, bigint, double precision, integer, boolean) IS
    'Tables with meaningful updates and low HOT ratios; investigation only';

REVOKE ALL ON FUNCTION pg_slow_hot_updates(text, bigint, double precision, integer, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_hot_updates(text, bigint, double precision, integer, boolean) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Vacuum / autovacuum
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_vacuum(
    schema_name text DEFAULT NULL,
    result_limit integer DEFAULT 50,
    include_system boolean DEFAULT false
)
RETURNS TABLE (
    nspname name,
    relname name,
    n_live_tup bigint,
    n_dead_tup bigint,
    dead_tuple_ratio numeric,
    reltuples real,
    n_ins_since_vacuum bigint,
    last_vacuum timestamptz,
    last_autovacuum timestamptz,
    vacuum_count bigint,
    autovacuum_count bigint,
    autovacuum_enabled boolean,
    effective_vacuum_threshold double precision,
    effective_vacuum_scale_factor double precision,
    estimated_vacuum_trigger_threshold double precision,
    estimated_insert_trigger_threshold double precision,
    xid_age integer,
    mxid_age integer,
    vacuum_in_progress boolean,
    signals text[],
    investigations text
)
LANGUAGE plpgsql
STABLE
SET search_path FROM CURRENT
AS $$
#variable_conflict use_column
DECLARE
    v_limit integer;
    v_thresh double precision;
    v_scale double precision;
    v_ins_thresh double precision;
    v_ins_scale double precision;
    v_enabled boolean;
BEGIN
    IF result_limit IS NULL OR result_limit < 1 THEN
        RAISE EXCEPTION 'pg_slow_vacuum: result_limit must be >= 1';
    END IF;
    v_limit := result_limit;
    v_thresh := current_setting('autovacuum_vacuum_threshold')::double precision;
    v_scale := current_setting('autovacuum_vacuum_scale_factor')::double precision;
    BEGIN
        v_ins_thresh := current_setting('autovacuum_vacuum_insert_threshold')::double precision;
    EXCEPTION WHEN undefined_object THEN
        v_ins_thresh := NULL;
    END;
    BEGIN
        v_ins_scale := current_setting('autovacuum_vacuum_insert_scale_factor')::double precision;
    EXCEPTION WHEN undefined_object THEN
        v_ins_scale := NULL;
    END;
    v_enabled := current_setting('autovacuum')::boolean;

    RETURN QUERY
    WITH
    rels AS (
        SELECT
            n.nspname,
            c.relname,
            c.oid AS reloid,
            c.reltuples,
            c.reloptions,
            c.relfrozenxid,
            c.relminmxid
        FROM pg_catalog.pg_class AS c
        JOIN pg_catalog.pg_namespace AS n ON n.oid = c.relnamespace
        WHERE c.relkind IN ('r', 'm')
          AND (include_system OR NOT pg_slow_is_system_namespace(n.nspname))
          AND (schema_name IS NULL OR n.nspname = schema_name::name)
    ),
    st AS (
        SELECT * FROM pg_catalog.pg_stat_all_tables
    ),
    prog AS (
        SELECT p.relid
        FROM pg_catalog.pg_stat_progress_vacuum AS p
    )
    SELECT
        r.nspname,
        r.relname,
        COALESCE(s.n_live_tup, 0),
        COALESCE(s.n_dead_tup, 0),
        round(
            pg_slow_safe_ratio(
                COALESCE(s.n_dead_tup, 0)::double precision,
                NULLIF(COALESCE(s.n_live_tup, 0) + COALESCE(s.n_dead_tup, 0), 0)::double precision
            )::numeric, 4),
        r.reltuples,
        COALESCE(s.n_ins_since_vacuum, 0),
        s.last_vacuum,
        s.last_autovacuum,
        COALESCE(s.vacuum_count, 0),
        COALESCE(s.autovacuum_count, 0),
        CASE
            WHEN NOT v_enabled THEN false
            ELSE pg_slow_reloptions_bool(r.reloptions, 'autovacuum_enabled', true)
        END,
        pg_slow_reloptions_float(r.reloptions, 'autovacuum_vacuum_threshold', v_thresh),
        pg_slow_reloptions_float(r.reloptions, 'autovacuum_vacuum_scale_factor', v_scale),
        pg_slow_reloptions_float(r.reloptions, 'autovacuum_vacuum_threshold', v_thresh)
          + pg_slow_reloptions_float(r.reloptions, 'autovacuum_vacuum_scale_factor', v_scale)
            * GREATEST(r.reltuples, 0)::double precision,
        CASE
            WHEN v_ins_thresh IS NULL THEN NULL
            ELSE pg_slow_reloptions_float(r.reloptions, 'autovacuum_vacuum_insert_threshold', v_ins_thresh)
               + COALESCE(pg_slow_reloptions_float(r.reloptions, 'autovacuum_vacuum_insert_scale_factor', COALESCE(v_ins_scale, 0)), 0)
                 * GREATEST(r.reltuples, 0)::double precision
        END,
        pg_catalog.age(r.relfrozenxid),
        pg_catalog.mxid_age(r.relminmxid),
        EXISTS (SELECT 1 FROM prog p WHERE p.relid = r.reloid),
        ARRAY_REMOVE(ARRAY[
            CASE WHEN COALESCE(s.n_dead_tup, 0) >= 10000
                  AND pg_slow_safe_ratio(
                        COALESCE(s.n_dead_tup, 0)::double precision,
                        NULLIF(COALESCE(s.n_live_tup, 0) + COALESCE(s.n_dead_tup, 0), 0)::double precision
                     ) >= 0.10
                 THEN 'HIGH_DEAD_TUPLE_ESTIMATE' END,
            CASE WHEN COALESCE(s.n_dead_tup, 0) >=
                      (pg_slow_reloptions_float(r.reloptions, 'autovacuum_vacuum_threshold', v_thresh)
                       + pg_slow_reloptions_float(r.reloptions, 'autovacuum_vacuum_scale_factor', v_scale)
                         * GREATEST(r.reltuples, 0)::double precision)
                 THEN 'ESTIMATED_VACUUM_THRESHOLD_EXCEEDED' END,
            CASE WHEN (NOT v_enabled)
                   OR (NOT pg_slow_reloptions_bool(r.reloptions, 'autovacuum_enabled', true))
                 THEN 'AUTOVACUUM_DISABLED' END,
            CASE WHEN pg_catalog.age(r.relfrozenxid) >= 500000000 THEN 'HIGH_XID_AGE' END,
            CASE WHEN pg_catalog.mxid_age(r.relminmxid) >= 500000000 THEN 'HIGH_MULTIXACT_AGE' END,
            CASE WHEN EXISTS (SELECT 1 FROM prog p WHERE p.relid = r.reloid)
                 THEN 'VACUUM_IN_PROGRESS' END,
            CASE WHEN v_ins_thresh IS NOT NULL
                  AND COALESCE(s.n_ins_since_vacuum, 0) >=
                      COALESCE(
                        pg_slow_reloptions_float(r.reloptions, 'autovacuum_vacuum_insert_threshold', v_ins_thresh)
                        + COALESCE(pg_slow_reloptions_float(r.reloptions, 'autovacuum_vacuum_insert_scale_factor', COALESCE(v_ins_scale,0)),0)
                          * GREATEST(r.reltuples,0)::double precision,
                        0)
                 THEN 'HIGH_INSERT_ACTIVITY_SINCE_VACUUM' END
        ], NULL),
        'Estimated thresholds are investigative approximations, not scheduling guarantees. Disabled autovacuum does not stop anti-wraparound vacuum. Do not run VACUUM from pg_slow. Also see pg_slow_vacuum_horizon() for xmin retention.'
    FROM rels AS r
    LEFT JOIN st AS s ON s.relid = r.reloid
    ORDER BY COALESCE(s.n_dead_tup, 0) DESC, pg_catalog.age(r.relfrozenxid) DESC
    LIMIT v_limit;
END;
$$;

COMMENT ON FUNCTION pg_slow_vacuum(text, integer, boolean) IS
    'Vacuum/autovacuum investigation candidates with version-aware threshold estimates';

REVOKE ALL ON FUNCTION pg_slow_vacuum(text, integer, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_vacuum(text, integer, boolean) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Statistics freshness
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_statistics(
    schema_name text DEFAULT NULL,
    result_limit integer DEFAULT 50,
    include_system boolean DEFAULT false
)
RETURNS TABLE (
    nspname name,
    relname name,
    n_live_tup bigint,
    n_mod_since_analyze bigint,
    last_analyze timestamptz,
    last_autoanalyze timestamptz,
    analyze_count bigint,
    autoanalyze_count bigint,
    effective_analyze_threshold double precision,
    effective_analyze_scale_factor double precision,
    estimated_analyze_trigger_threshold double precision,
    default_statistics_target integer,
    has_extended_stats boolean,
    is_partitioned boolean,
    signals text[],
    investigations text
)
LANGUAGE plpgsql
STABLE
SET search_path FROM CURRENT
AS $$
#variable_conflict use_column
DECLARE
    v_limit integer;
    v_thresh double precision;
    v_scale double precision;
    v_enabled boolean;
    v_default_target integer;
BEGIN
    IF result_limit IS NULL OR result_limit < 1 THEN
        RAISE EXCEPTION 'pg_slow_statistics: result_limit must be >= 1';
    END IF;
    v_limit := result_limit;
    v_thresh := current_setting('autovacuum_analyze_threshold')::double precision;
    v_scale := current_setting('autovacuum_analyze_scale_factor')::double precision;
    v_enabled := current_setting('autovacuum')::boolean;
    v_default_target := current_setting('default_statistics_target')::integer;

    RETURN QUERY
    WITH
    rels AS (
        SELECT
            n.nspname,
            c.relname,
            c.oid AS reloid,
            c.relkind,
            c.reltuples,
            c.reloptions,
            c.relkind = 'p' AS is_partitioned
        FROM pg_catalog.pg_class AS c
        JOIN pg_catalog.pg_namespace AS n ON n.oid = c.relnamespace
        WHERE c.relkind IN ('r', 'p', 'm')
          AND (include_system OR NOT pg_slow_is_system_namespace(n.nspname))
          AND (schema_name IS NULL OR n.nspname = schema_name::name)
    ),
    st AS (
        SELECT * FROM pg_catalog.pg_stat_all_tables
    ),
    ext AS (
        SELECT s.stxrelid, true AS has_ext
        FROM pg_catalog.pg_statistic_ext AS s
        GROUP BY s.stxrelid
    )
    SELECT
        r.nspname,
        r.relname,
        COALESCE(s.n_live_tup, 0),
        COALESCE(s.n_mod_since_analyze, 0),
        s.last_analyze,
        s.last_autoanalyze,
        COALESCE(s.analyze_count, 0),
        COALESCE(s.autoanalyze_count, 0),
        pg_slow_reloptions_float(r.reloptions, 'autovacuum_analyze_threshold', v_thresh),
        pg_slow_reloptions_float(r.reloptions, 'autovacuum_analyze_scale_factor', v_scale),
        pg_slow_reloptions_float(r.reloptions, 'autovacuum_analyze_threshold', v_thresh)
          + pg_slow_reloptions_float(r.reloptions, 'autovacuum_analyze_scale_factor', v_scale)
            * GREATEST(r.reltuples, 0)::double precision,
        v_default_target,
        COALESCE(e.has_ext, false),
        r.is_partitioned,
        ARRAY_REMOVE(ARRAY[
            CASE WHEN COALESCE(s.n_mod_since_analyze, 0) >= 1000 THEN 'HIGH_MODIFICATIONS_SINCE_ANALYZE' END,
            CASE WHEN COALESCE(s.n_mod_since_analyze, 0) >=
                      (pg_slow_reloptions_float(r.reloptions, 'autovacuum_analyze_threshold', v_thresh)
                       + pg_slow_reloptions_float(r.reloptions, 'autovacuum_analyze_scale_factor', v_scale)
                         * GREATEST(r.reltuples, 0)::double precision)
                 THEN 'ESTIMATED_ANALYZE_THRESHOLD_EXCEEDED' END,
            CASE WHEN s.last_analyze IS NULL AND s.last_autoanalyze IS NULL
                  AND COALESCE(s.n_live_tup, 0) > 0
                 THEN 'NO_ANALYZE_OBSERVED' END,
            CASE WHEN r.is_partitioned THEN 'PARTITIONED_PARENT_STATISTICS_REVIEW' END,
            CASE WHEN (NOT v_enabled)
                   OR (NOT pg_slow_reloptions_bool(r.reloptions, 'autovacuum_enabled', true))
                 THEN 'AUTOVACUUM_DISABLED' END
        ], NULL),
        'Stale statistics may affect plans but are not proof of a specific bad plan without EXPLAIN evidence. Do not auto-run ANALYZE or change statistics targets from pg_slow.'
    FROM rels AS r
    LEFT JOIN st AS s ON s.relid = r.reloid
    LEFT JOIN ext AS e ON e.stxrelid = r.reloid
    WHERE COALESCE(s.n_mod_since_analyze, 0) > 0
       OR (s.last_analyze IS NULL AND s.last_autoanalyze IS NULL AND COALESCE(s.n_live_tup, 0) > 0)
       OR r.is_partitioned
    ORDER BY COALESCE(s.n_mod_since_analyze, 0) DESC, r.nspname, r.relname
    LIMIT v_limit;
END;
$$;

COMMENT ON FUNCTION pg_slow_statistics(text, integer, boolean) IS
    'ANALYZE freshness investigation candidates; does not expose sensitive pg_stats MCVs/histograms';

REVOKE ALL ON FUNCTION pg_slow_statistics(text, integer, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_statistics(text, integer, boolean) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Storage health (not exact bloat %)
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_storage_health(
    schema_name text DEFAULT NULL,
    result_limit integer DEFAULT 50,
    include_system boolean DEFAULT false
)
RETURNS TABLE (
    nspname name,
    relname name,
    table_bytes bigint,
    index_bytes bigint,
    toast_bytes bigint,
    total_bytes bigint,
    n_live_tup bigint,
    n_dead_tup bigint,
    dead_tuple_ratio numeric,
    relpages bigint,
    index_to_table_ratio numeric,
    bytes_per_live_tup numeric,
    fillfactor double precision,
    signals text[],
    investigations text
)
LANGUAGE plpgsql
STABLE
SET search_path FROM CURRENT
AS $$
#variable_conflict use_column
DECLARE
    v_limit integer;
BEGIN
    IF result_limit IS NULL OR result_limit < 1 THEN
        RAISE EXCEPTION 'pg_slow_storage_health: result_limit must be >= 1';
    END IF;
    v_limit := result_limit;

    RETURN QUERY
    SELECT
        t.nspname,
        t.relname,
        t.table_bytes,
        t.index_bytes,
        t.toast_bytes,
        t.total_bytes,
        t.n_live_tup,
        t.n_dead_tup,
        t.dead_tuple_ratio,
        c.relpages::bigint,
        t.index_to_table_ratio,
        round(
            pg_slow_safe_ratio(
                t.table_bytes::double precision,
                NULLIF(t.n_live_tup, 0)::double precision
            )::numeric, 2),
        pg_slow_reloptions_float(c.reloptions, 'fillfactor', 100),
        ARRAY_REMOVE(ARRAY[
            CASE WHEN COALESCE(t.dead_tuple_ratio, 0) >= 0.20
                  AND t.n_dead_tup >= 10000
                 THEN 'HIGH_DEAD_TUPLE_ESTIMATE' END,
            CASE WHEN COALESCE(t.index_to_table_ratio, 0) >= 2.0
                  AND t.index_bytes >= 10485760
                 THEN 'LARGE_INDEX_FOOTPRINT' END,
            CASE WHEN t.toast_bytes >= GREATEST(t.table_bytes, 1)
                  AND t.toast_bytes >= 10485760
                 THEN 'LARGE_TOAST_FOOTPRINT' END,
            CASE WHEN t.n_live_tup > 0
                  AND pg_slow_safe_ratio(t.table_bytes::double precision, t.n_live_tup::double precision) >= 2048
                 THEN 'LOW_ESTIMATED_LIVE_TUPLE_DENSITY' END,
            CASE WHEN t.total_bytes >= 104857600 THEN 'STORAGE_INVESTIGATION_CANDIDATE' END
        ], NULL),
        'Dead-tuple ratio is NOT physical bloat percentage. bytes/live_tup is not reclaimable space. Do not treat these as VACUUM FULL/REINDEX mandates. Accurate physical bloat needs separate measurement (e.g. optional pgstattuple) outside pg_slow.'
    FROM pg_slow_tables(schema_name, 100000, include_system) AS t
    JOIN pg_catalog.pg_namespace AS n ON n.nspname = t.nspname
    JOIN pg_catalog.pg_class AS c ON c.relnamespace = n.oid AND c.relname = t.relname
    WHERE t.relkind IN ('r', 'm')
    ORDER BY t.total_bytes DESC
    LIMIT v_limit;
END;
$$;

COMMENT ON FUNCTION pg_slow_storage_health(text, integer, boolean) IS
    'Structural storage observations; deliberately does not report exact bloat percentages';

REVOKE ALL ON FUNCTION pg_slow_storage_health(text, integer, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_storage_health(text, integer, boolean) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Index health / build state
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_index_health(
    schema_name text DEFAULT NULL,
    result_limit integer DEFAULT 50,
    include_system boolean DEFAULT false
)
RETURNS TABLE (
    nspname name,
    relname name,
    indexrelname name,
    index_bytes bigint,
    amname name,
    indisvalid boolean,
    indisready boolean,
    indislive boolean,
    indcheckxmin boolean,
    constraint_names text[],
    replica_identity text,
    index_build_in_progress boolean,
    signals text[],
    investigations text
)
LANGUAGE plpgsql
STABLE
SET search_path FROM CURRENT
AS $$
#variable_conflict use_column
DECLARE
    v_limit integer;
BEGIN
    IF result_limit IS NULL OR result_limit < 1 THEN
        RAISE EXCEPTION 'pg_slow_index_health: result_limit must be >= 1';
    END IF;
    v_limit := result_limit;

    RETURN QUERY
    WITH
    build AS (
        SELECT p.index_relid
        FROM pg_catalog.pg_stat_progress_create_index AS p
    )
    SELECT
        i.nspname,
        i.relname,
        i.indexrelname,
        i.index_bytes,
        i.amname,
        i.indisvalid,
        i.indisready,
        idx.indislive,
        idx.indcheckxmin,
        i.constraint_names,
        i.replica_identity,
        EXISTS (SELECT 1 FROM build b WHERE b.index_relid = i.indexrelid),
        ARRAY_REMOVE(ARRAY[
            CASE WHEN NOT i.indisvalid THEN 'INVALID_INDEX' END,
            CASE WHEN NOT i.indisready THEN 'INDEX_NOT_READY' END,
            CASE WHEN NOT idx.indislive THEN 'INDEX_NOT_LIVE' END,
            CASE WHEN EXISTS (SELECT 1 FROM build b WHERE b.index_relid = i.indexrelid)
                 THEN 'INDEX_BUILD_IN_PROGRESS' END,
            CASE WHEN i.indisvalid AND i.indisready AND idx.indislive
                  AND NOT EXISTS (SELECT 1 FROM build b WHERE b.index_relid = i.indexrelid)
                 THEN 'NO_SIGNIFICANT_SIGNAL_OBSERVED' END,
            CASE WHEN NOT i.indisvalid OR NOT i.indisready OR NOT idx.indislive
                 THEN 'INDEX_STATE_REQUIRES_REVIEW' END
        ], NULL),
        'Invalid/not-ready indexes may be transient during CREATE INDEX CONCURRENTLY or leftover from failed builds. Do not auto-REINDEX or DROP from pg_slow.'
    FROM pg_slow_indexes(schema_name, NULL, 0, 100000, include_system) AS i
    JOIN pg_catalog.pg_index AS idx ON idx.indexrelid = i.indexrelid
    WHERE (NOT i.indisvalid)
       OR (NOT i.indisready)
       OR (NOT idx.indislive)
       OR EXISTS (SELECT 1 FROM build b WHERE b.index_relid = i.indexrelid)
    ORDER BY i.indisvalid ASC, i.index_bytes DESC
    LIMIT v_limit;
END;
$$;

COMMENT ON FUNCTION pg_slow_index_health(text, integer, boolean) IS
    'Index validity/readiness/build-progress investigation; no destructive commands';

REVOKE ALL ON FUNCTION pg_slow_index_health(text, integer, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_index_health(text, integer, boolean) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Unified structural report
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_structural(
    schema_name text DEFAULT NULL,
    result_limit integer DEFAULT 100
)
RETURNS TABLE (
    object_type text,
    nspname name,
    object_name name,
    object_oid oid,
    related_table name,
    signal text,
    priority text,
    observed_metric text,
    threshold text,
    evidence text,
    investigations text,
    observation_status text
)
LANGUAGE plpgsql
STABLE
SET search_path FROM CURRENT
AS $$
#variable_conflict use_column
DECLARE
    v_limit integer;
BEGIN
    IF result_limit IS NULL OR result_limit < 1 THEN
        RAISE EXCEPTION 'pg_slow_structural: result_limit must be >= 1';
    END IF;
    v_limit := result_limit;

    RETURN QUERY
    WITH
    health AS (
        SELECT * FROM pg_slow_index_health(schema_name, 100, false)
    ),
    unused AS (
        SELECT * FROM pg_slow_unused_indexes(schema_name, 1048576, 0, 100, false)
    ),
    dups AS (
        SELECT * FROM pg_slow_duplicate_indexes(schema_name, 50, false)
    ),
    fks AS (
        SELECT * FROM pg_slow_foreign_keys(schema_name, 50, false)
    ),
    hot AS (
        SELECT * FROM pg_slow_hot_updates(schema_name, 1000, 0.50, 50, false)
    ),
    vac AS (
        SELECT * FROM pg_slow_vacuum(schema_name, 50, false)
    ),
    stats AS (
        SELECT * FROM pg_slow_statistics(schema_name, 50, false)
    ),
    storage AS (
        SELECT * FROM pg_slow_storage_health(schema_name, 50, false)
    ),
    rows AS (
        SELECT
            'INDEX_HEALTH'::text,
            h.nspname,
            h.indexrelname,
            NULL::oid,
            h.relname,
            unnest(ARRAY_REMOVE(h.signals, 'NO_SIGNIFICANT_SIGNAL_OBSERVED')),
            CASE
                WHEN 'INVALID_INDEX' = ANY (h.signals) THEN 'HIGH'
                WHEN 'INDEX_BUILD_IN_PROGRESS' = ANY (h.signals) THEN 'INFO'
                ELSE 'MEDIUM'
            END,
            'indisvalid=' || h.indisvalid::text,
            NULL::text,
            array_to_string(h.signals, ','),
            h.investigations,
            'POINT_IN_TIME'::text
        FROM health h

        UNION ALL
        SELECT
            'INDEX_USAGE',
            u.nspname,
            u.indexrelname,
            NULL,
            u.relname,
            u.classification,
            CASE
                WHEN u.classification IN ('CONSTRAINT_PROTECTED', 'REPLICA_IDENTITY_PROTECTED', 'INSUFFICIENT_OBSERVATION')
                    THEN 'INFO'
                WHEN u.classification = 'LARGE_LOW_USAGE_INDEX' THEN 'MEDIUM'
                ELSE 'INFO'
            END,
            'idx_scan=' || u.idx_scan::text || ' bytes=' || u.index_bytes::text,
            'min_index_bytes filter applies',
            u.evidence,
            u.investigations,
            'POINT_IN_TIME'
        FROM unused u
        WHERE u.classification NOT IN ('CONSTRAINT_PROTECTED', 'REPLICA_IDENTITY_PROTECTED')

        UNION ALL
        SELECT
            'INDEX_OVERLAP',
            d.nspname,
            d.index_a,
            NULL,
            d.relname,
            d.classification,
            CASE WHEN d.classification = 'STRUCTURALLY_EQUIVALENT' THEN 'MEDIUM' ELSE 'INFO' END,
            d.index_a || ' vs ' || d.index_b,
            NULL,
            d.evidence,
            d.investigations,
            'POINT_IN_TIME'
        FROM dups d

        UNION ALL
        SELECT
            'FOREIGN_KEY_COVERAGE',
            f.referencing_schema,
            f.constraint_name,
            NULL,
            f.referencing_table,
            f.coverage_classification,
            CASE
                WHEN f.coverage_classification = 'NO_SUITABLE_INDEX_OBSERVED'
                 AND f.referencing_table_bytes >= 10485760 THEN 'MEDIUM'
                ELSE 'INFO'
            END,
            'table_bytes=' || f.referencing_table_bytes::text,
            NULL,
            f.evidence,
            f.investigations,
            'POINT_IN_TIME'
        FROM fks f
        WHERE f.coverage_classification IS DISTINCT FROM 'COVERED'

        UNION ALL
        SELECT
            'UPDATE_EFFICIENCY',
            h.nspname,
            h.relname,
            NULL,
            h.relname,
            unnest(h.signals),
            'MEDIUM',
            'hot_ratio=' || COALESCE(h.hot_update_ratio::text, 'NULL'),
            'min_updates / max_hot_ratio filters',
            array_to_string(h.signals, ','),
            h.investigations,
            'POINT_IN_TIME'
        FROM hot h

        UNION ALL
        SELECT
            'VACUUM',
            v.nspname,
            v.relname,
            NULL,
            v.relname,
            unnest(v.signals),
            CASE
                WHEN 'HIGH_XID_AGE' = ANY (v.signals) OR 'HIGH_MULTIXACT_AGE' = ANY (v.signals)
                    THEN 'HIGH'
                WHEN 'ESTIMATED_VACUUM_THRESHOLD_EXCEEDED' = ANY (v.signals)
                  OR 'HIGH_DEAD_TUPLE_ESTIMATE' = ANY (v.signals)
                    THEN 'MEDIUM'
                ELSE 'INFO'
            END,
            'dead=' || v.n_dead_tup::text || ' xid_age=' || v.xid_age::text,
            'estimated threshold=' || COALESCE(v.estimated_vacuum_trigger_threshold::text, 'NULL'),
            array_to_string(v.signals, ','),
            v.investigations,
            'POINT_IN_TIME'
        FROM vac v
        WHERE cardinality(v.signals) > 0

        UNION ALL
        SELECT
            'STATISTICS',
            s.nspname,
            s.relname,
            NULL,
            s.relname,
            unnest(s.signals),
            CASE
                WHEN 'ESTIMATED_ANALYZE_THRESHOLD_EXCEEDED' = ANY (s.signals) THEN 'MEDIUM'
                ELSE 'INFO'
            END,
            'n_mod_since_analyze=' || s.n_mod_since_analyze::text,
            'estimated threshold=' || COALESCE(s.estimated_analyze_trigger_threshold::text, 'NULL'),
            array_to_string(s.signals, ','),
            s.investigations,
            'POINT_IN_TIME'
        FROM stats s
        WHERE cardinality(s.signals) > 0

        UNION ALL
        SELECT
            'STORAGE',
            st.nspname,
            st.relname,
            NULL,
            st.relname,
            unnest(st.signals),
            'INFO',
            'total_bytes=' || st.total_bytes::text,
            NULL,
            array_to_string(st.signals, ','),
            st.investigations,
            'POINT_IN_TIME'
        FROM storage st
        WHERE cardinality(st.signals) > 0
    )
    SELECT *
    FROM rows
    ORDER BY
        CASE priority WHEN 'HIGH' THEN 0 WHEN 'MEDIUM' THEN 1 ELSE 2 END,
        object_type,
        nspname,
        object_name
    LIMIT v_limit;
END;
$$;

COMMENT ON FUNCTION pg_slow_structural(text, integer) IS
    'Prioritized structural investigation report; not a health score';

REVOKE ALL ON FUNCTION pg_slow_structural(text, integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_structural(text, integer) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Structural summary
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_structural_summary(
    schema_name text DEFAULT NULL
)
RETURNS TABLE (
    user_tables bigint,
    leaf_partitions bigint,
    partitioned_parents bigint,
    physical_indexes bigint,
    total_table_bytes bigint,
    total_index_bytes bigint,
    total_toast_bytes bigint,
    total_live_tup bigint,
    total_dead_tup bigint,
    weighted_hot_update_ratio numeric,
    invalid_index_candidates bigint,
    low_usage_index_candidates bigint,
    structurally_equivalent_pairs bigint,
    foreign_key_coverage_candidates bigint,
    vacuum_investigation_candidates bigint,
    statistics_freshness_candidates bigint,
    incomplete_observations bigint
)
LANGUAGE plpgsql
STABLE
SET search_path FROM CURRENT
AS $$
BEGIN
    RETURN QUERY
    WITH
    classes AS (
        SELECT
            c.oid,
            c.relkind,
            c.relispartition,
            c.reltoastrelid,
            n.nspname
        FROM pg_catalog.pg_class AS c
        JOIN pg_catalog.pg_namespace AS n ON n.oid = c.relnamespace
        WHERE NOT pg_slow_is_system_namespace(n.nspname)
          AND (schema_name IS NULL OR n.nspname = schema_name::name)
          AND c.relkind IN ('r', 'p', 'm', 'i', 'I')
    ),
    tables AS (
        SELECT c.oid, c.relkind, c.relispartition, c.reltoastrelid
        FROM classes c
        WHERE c.relkind IN ('r', 'p', 'm')
    ),
    sizes AS (
        SELECT
            sum(pg_catalog.pg_relation_size(t.oid)) FILTER (WHERE t.relkind IN ('r', 'm') AND NOT t.relispartition)::bigint AS table_bytes_nonpart,
            -- partition leaf heap storage only (avoid counting partitioned parents)
            sum(pg_catalog.pg_relation_size(t.oid)) FILTER (WHERE t.relkind = 'r' AND t.relispartition)::bigint AS table_bytes_parts,
            sum(pg_catalog.pg_indexes_size(t.oid)) FILTER (WHERE t.relkind IN ('r', 'm'))::bigint AS index_bytes,
            sum(CASE WHEN t.reltoastrelid <> 0 THEN pg_catalog.pg_relation_size(t.reltoastrelid) ELSE 0 END)
                FILTER (WHERE t.relkind IN ('r', 'm'))::bigint AS toast_bytes
        FROM tables t
    ),
    stats AS (
        SELECT
            sum(COALESCE(s.n_live_tup, 0))::bigint AS live_tup,
            sum(COALESCE(s.n_dead_tup, 0))::bigint AS dead_tup,
            sum(COALESCE(s.n_tup_hot_upd, 0))::bigint AS hot,
            sum(COALESCE(s.n_tup_upd, 0))::bigint AS upd
        FROM tables t
        JOIN pg_catalog.pg_stat_all_tables s ON s.relid = t.oid
        WHERE t.relkind IN ('r', 'm')
    )
    SELECT
        (SELECT count(*) FROM tables t WHERE t.relkind IN ('r', 'm') AND NOT t.relispartition),
        (SELECT count(*) FROM tables t WHERE t.relkind = 'r' AND t.relispartition),
        (SELECT count(*) FROM tables t WHERE t.relkind = 'p'),
        (SELECT count(*) FROM classes c WHERE c.relkind = 'i'),
        COALESCE((SELECT COALESCE(table_bytes_nonpart,0) + COALESCE(table_bytes_parts,0) FROM sizes), 0),
        COALESCE((SELECT index_bytes FROM sizes), 0),
        COALESCE((SELECT toast_bytes FROM sizes), 0),
        COALESCE((SELECT live_tup FROM stats), 0),
        COALESCE((SELECT dead_tup FROM stats), 0),
        round(
            pg_slow_safe_ratio(
                (SELECT hot FROM stats)::double precision,
                NULLIF((SELECT upd FROM stats), 0)::double precision
            )::numeric, 4),
        (SELECT count(*) FROM pg_slow_index_health(schema_name, 100000, false) h
          WHERE 'INVALID_INDEX' = ANY (h.signals)),
        (SELECT count(*) FROM pg_slow_unused_indexes(schema_name, 1048576, 0, 100000, false) u
          WHERE u.classification IN ('NO_USAGE_OBSERVED', 'LOW_USAGE_OBSERVED', 'LARGE_LOW_USAGE_INDEX')),
        (SELECT count(*) FROM pg_slow_duplicate_indexes(schema_name, 100000, false) d
          WHERE d.classification = 'STRUCTURALLY_EQUIVALENT'),
        (SELECT count(*) FROM pg_slow_foreign_keys(schema_name, 100000, false) f
          WHERE f.coverage_classification = 'NO_SUITABLE_INDEX_OBSERVED'),
        (SELECT count(*) FROM pg_slow_vacuum(schema_name, 100000, false) v
          WHERE cardinality(v.signals) > 0),
        (SELECT count(*) FROM pg_slow_statistics(schema_name, 100000, false) s
          WHERE cardinality(s.signals) > 0),
        (SELECT count(*) FROM pg_slow_unused_indexes(schema_name, 0, 0, 100000, false) u
          WHERE u.classification = 'INSUFFICIENT_OBSERVATION');
END;
$$;

COMMENT ON FUNCTION pg_slow_structural_summary(text) IS
    'Database-level structural observation counts; not an overall health percentage';

REVOKE ALL ON FUNCTION pg_slow_structural_summary(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_structural_summary(text) TO PUBLIC;
