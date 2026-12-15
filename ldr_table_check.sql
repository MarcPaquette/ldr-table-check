-- =============================================================================
-- ldr_table_check.sql: LDR table readiness check for CockroachDB
-- =============================================================================
--
-- WHAT IT DOES
--   Creates two read-only views that list every table in the current database
--   with a known Logical Data Replication (LDR) limitation. Use them before
--   setting up LDR to see which tables can be replicated in transactional
--   mode, immediate mode, or neither, and why.
--
--     ldr_limitations       Fast. Checks everything except column families.
--                           Use this one routinely.
--     ldr_limitations_full  Same rows plus the column-family check. Costs more
--                           on large schemas (see WORKLOAD AND SAFETY); run it
--                           once, off-peak, to complete the picture.
--
--   Written for application developers and database administrators.
--   Applies to CockroachDB v26.4 (self-hosted).
--
-- -----------------------------------------------------------------------------
-- INSTALL
-- -----------------------------------------------------------------------------
--   Run once in each database you want to check (a view belongs to one
--   database):
--
--     cockroach sql --url "<connection-url>" -d <database> -f ldr_table_check.sql
--
--   Running it again replaces both views. To remove them:
--     DROP VIEW ldr_limitations_full;
--     DROP VIEW ldr_limitations;
--
--   Privileges:
--   * Installing requires CREATE on the database's public schema.
--   * The views only report tables the querying user can see. For a complete
--     report, query as a user with SELECT on all tables; admin isn't needed:
--       GRANT SELECT ON ALL TABLES IN SCHEMA public TO <user>;
--     (run after installing; this also grants SELECT on the two views).
--
--   Prefer not to create any objects? Copy the query that follows
--   "CREATE VIEW ldr_limitations AS" below and run it directly.
--
-- -----------------------------------------------------------------------------
-- RUN
-- -----------------------------------------------------------------------------
--   Recommended for production: a historical read, which never waits on or
--   blocks other transactions (install the views at least 10 seconds first):
--
--     SELECT * FROM ldr_limitations
--       AS OF SYSTEM TIME follower_read_timestamp()
--      ORDER BY table_name;
--
--   Common questions (add the AS OF SYSTEM TIME clause above to any of them):
--
--     -- What blocks transactional LDR?
--     SELECT * FROM ldr_limitations WHERE blocks_transactional ORDER BY table_name;
--
--     -- What blocks immediate LDR?
--     SELECT * FROM ldr_limitations WHERE blocks_immediate ORDER BY table_name;
--
--     -- Warnings: LDR can be set up, but read the note
--     SELECT * FROM ldr_limitations
--      WHERE NOT blocks_transactional AND NOT blocks_immediate ORDER BY table_name;
--
--     -- Tables with no limitations at all
--     SELECT table_name FROM [SHOW TABLES] WHERE type = 'table'
--     EXCEPT SELECT table_name FROM ldr_limitations;
--
--     -- One table
--     SELECT * FROM ldr_limitations WHERE table_name = 'orders';
--
--     -- One row per table (a table is blocked for a mode if ANY of its rows is)
--     SELECT schema_name, table_name,
--            bool_or(blocks_transactional) AS blocks_transactional,
--            bool_or(blocks_immediate)     AS blocks_immediate,
--            count(*) FILTER (WHERE NOT blocks_transactional
--                               AND NOT blocks_immediate) AS warnings,
--            string_agg(DISTINCT limitation, '; ') AS limitations
--       FROM ldr_limitations
--      GROUP BY schema_name, table_name ORDER BY table_name;
--
--     -- Complete check including column families (off-peak on large schemas)
--     SELECT * FROM ldr_limitations_full
--       AS OF SYSTEM TIME follower_read_timestamp()
--      ORDER BY table_name;
--
-- -----------------------------------------------------------------------------
-- OUTPUT COLUMNS (one row per limitation found; a table with several
-- limitations, or the same limitation on several indexes or constraints,
-- appears once for each)
-- -----------------------------------------------------------------------------
--   schema_name, table_name  the table
--   blocks_transactional     true: CREATE LOGICAL REPLICATION STREAM ... WITH
--                            MODE = 'transactional' is rejected for this table
--   blocks_immediate         true: ... WITH MODE = 'immediate' is rejected
--   limitation               what was found. If both blocks_* columns are false
--                            the row is a "(warning)": LDR can be set up, but
--                            the limitation applies at runtime or during setup.
--   detail                   the index, column, constraint or trigger involved
--
--   A table with no rows in ldr_limitations_full has no known limitations.
--
-- -----------------------------------------------------------------------------
-- LIMITATIONS AND WHAT TO DO
-- -----------------------------------------------------------------------------
--   Blocks transactional mode only:
--   * partial unique index: make it a full unique index, or use immediate mode.
--   * REGIONAL BY ROW table: change the locality (REGIONAL BY TABLE or GLOBAL),
--     or use immediate mode.
--   * JSONB column in unique constraint/index or foreign key: remove the JSONB
--     column from the constraint.
--   * virtual computed column in unique index (including expression indexes
--     and hash-sharded unique indexes): make the column STORED or use a
--     regular unique index.
--
--   Blocks immediate mode only:
--   * foreign key (either side of the relationship): use transactional mode.
--
--   Blocks both modes:
--   * multiple column families (reported by ldr_limitations_full only):
--     recreate the table with a single family.
--   * UNIQUE WITHOUT INDEX constraint: replace it with a unique index.
--   * references a sequence (e.g. DEFAULT nextval(...)): use
--     gen_random_uuid() or unique_rowid() instead.
--   * references a UDF (DEFAULT, ON UPDATE, computed column or CHECK): inline
--     the expression or compute the value in the application.
--   * has a trigger: drop the trigger and move the logic to the application.
--   * REFCURSOR column: change the column type.
--   * virtual computed column in primary key (including the hidden shard
--     column of a hash-sharded primary key): use a non-sharded primary key
--     or a STORED column.
--   * composite-encoded primary key type (FLOAT, DECIMAL, JSONB, collated
--     string, CITEXT, or arrays of these): change the primary key type.
--     Supported from v27.1.
--
--   Warnings (LDR can be set up; the stream may pause or setup is limited):
--   * FK reference cycle (a table that references itself, or tables that
--     reference each other): a transaction whose rows reference each other in
--     a cycle cannot be applied, and the transactional stream pauses with
--     "cycle detected in apply order". Avoid such transactions, or ask
--     Cockroach Labs about deferred foreign key checks (limited access).
--   * unique index: a transaction that swaps unique values between rows (for
--     example a->tmp, b->a, tmp->b) pauses the transactional stream the same
--     way. Swap values in separate transactions.
--   * user-defined type column (enum or composite type; REGIONAL BY ROW tables
--     also use one): CREATE LOGICALLY REPLICATED can't create this table.
--     Create the destination table yourself, defining each type with the same
--     statement on both clusters, or seed it with backup and restore. Then use
--     CREATE LOGICAL REPLICATION STREAM.
--
--   A stream paused by either cycle warning pauses again if simply resumed,
--   because it retries the same transaction. Contact Cockroach Labs support.
--
-- -----------------------------------------------------------------------------
-- WORKLOAD AND SAFETY
-- -----------------------------------------------------------------------------
--   * Reads schema metadata only. It never reads table data, so cost depends
--     on the number of tables, columns and constraints, not on data size.
--   * Takes no locks on user tables and writes nothing when queried. The work
--     runs on the node you connect to.
--   * Measured cost (single node, v26.4, database with 1,000 tables):
--       ldr_limitations       about 0.6 seconds per query
--       ldr_limitations_full  about 6-7 seconds per query (the column-family
--                             check generates SHOW CREATE output for every
--                             table, roughly 6 ms per table)
--     Cost grows roughly linearly with the number of tables.
--   * Installing creates two small view definitions. They depend only on
--     system catalogs, so they never change or block your tables or schema
--     changes.
--   * Use AS OF SYSTEM TIME follower_read_timestamp() (see RUN) so queries
--     never contend with live traffic or concurrent schema changes. Query on
--     demand; don't poll the views from monitoring.
--
-- -----------------------------------------------------------------------------
-- SCOPE
-- -----------------------------------------------------------------------------
--   Checks each table on its own. Not covered:
--   * Whether source and destination tables match (same columns, types,
--     nullability, unique indexes, CHECK constraints, enum definitions). LDR
--     checks this when the stream is created.
--   * Stream options. For example, transactional mode on tables with a
--     foreign key or unique index requires ON_CONSTRAINT_CONFLICT = 'pause'
--     or 'dlq'.
--   * CREATE LOGICALLY REPLICATED needs tables related by foreign keys to be
--     listed in the same statement (or WITH SKIP FOREIGN KEYS).
--   * Sequence and UDF references are found in DEFAULT, ON UPDATE,
--     computed-column and CHECK expressions.
-- =============================================================================

DROP VIEW IF EXISTS ldr_limitations_full;
DROP VIEW IF EXISTS ldr_limitations;

-- Fast check: metadata catalogs only.
CREATE VIEW ldr_limitations AS
WITH RECURSIVE
  tbl AS (
    SELECT c.oid, n.nspname AS schema_name, c.relname AS table_name
      FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
     WHERE c.relkind = 'r'
       AND n.nspname NOT IN ('pg_catalog', 'information_schema', 'crdb_internal', 'pg_extension')
  ),
  col AS (
    SELECT a.attrelid AS oid, a.attnum, a.attname, a.attgenerated, a.atttypid,
           t.typname, et.typname AS elem_typname, a.attcollation,
           -- User-defined enum (including the multi-region crdb_internal_region
           -- type used by REGIONAL BY ROW) or standalone composite type. A
           -- table's own row type is excluded (its pg_class entry isn't kind 'c').
           coalesce(et.typtype, t.typtype) = 'e'
             OR EXISTS (SELECT 1 FROM pg_class rc
                         WHERE rc.oid = coalesce(et.typrelid, t.typrelid) AND rc.relkind = 'c') AS is_udt
      FROM pg_attribute a
      JOIN pg_type t ON t.oid = a.atttypid
      LEFT JOIN pg_type et ON et.oid = t.typelem AND t.typelem <> 0
     WHERE a.attnum > 0 AND NOT a.attisdropped
  ),
  -- Key columns of every index (STORING columns excluded).
  idx_key AS (
    SELECT i.indexrelid, i.indrelid AS oid, ic.relname AS index_name,
           i.indisunique, i.indisprimary, i.indpred,
           k.attnum, k.pos
      FROM pg_index i
      JOIN pg_class ic ON ic.oid = i.indexrelid
      CROSS JOIN LATERAL unnest(i.indkey::INT2[]) WITH ORDINALITY AS k(attnum, pos)
     WHERE k.pos <= i.indnkeyatts
  ),
  -- Expressions that can reference sequences or user-defined functions.
  expr AS (
    SELECT d.adrelid AS oid, false AS is_check,
           CASE WHEN a.attgenerated <> '' THEN 'computed column ' ELSE 'DEFAULT on ' END
             || a.attname AS site,
           pg_get_expr(d.adbin, d.adrelid) AS e
      FROM pg_attrdef d JOIN pg_attribute a ON a.attrelid = d.adrelid AND a.attnum = d.adnum
    UNION ALL
    SELECT t.oid, false, 'ON UPDATE on ' || c.column_name, c.column_on_update
      FROM information_schema.columns c
      JOIN tbl t ON t.schema_name = c.table_schema AND t.table_name = c.table_name
     WHERE c.column_on_update IS NOT NULL
    UNION ALL
    SELECT conrelid, true, 'constraint ' || conname, pg_get_constraintdef(oid)
      FROM pg_constraint WHERE contype = 'c'
  ),
  user_fn AS (
    SELECT n.nspname AS schema_name, p.proname
      FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
     WHERE n.nspname NOT IN ('pg_catalog', 'information_schema', 'crdb_internal', 'pg_extension')
  ),
  locality AS (
    SELECT t.oid, st.locality
      FROM [SHOW TABLES] AS st
      JOIN tbl t ON t.schema_name = st.schema_name AND t.table_name = st.table_name
     WHERE st.type = 'table'
  ),
  fk AS (
    SELECT conrelid AS src, confrelid AS dst FROM pg_constraint WHERE contype = 'f'
  ),
  -- Tables reachable from each table by following foreign keys. UNION removes
  -- duplicates, so the work is bounded by (tables with FKs)^2.
  fk_reach (start, cur) AS (
    SELECT src, dst FROM fk
    UNION
    SELECT r.start, fk.dst FROM fk_reach r JOIN fk ON fk.src = r.cur
  ),
  -- A table is in a cycle if it can reach itself. List the other tables in
  -- the cycle (reachable from it and able to reach it back).
  fk_cycle AS (
    SELECT s.start AS oid,
           coalesce((SELECT 'cycle with: ' || string_agg(pc.relname, ', ' ORDER BY pc.relname)
                       FROM fk_reach a
                       JOIN fk_reach b ON b.start = a.cur AND b.cur = s.start
                       JOIN pg_class pc ON pc.oid = a.cur
                      WHERE a.start = s.start AND a.cur <> s.start),
                    'references itself') AS members
      FROM fk_reach s WHERE s.cur = s.start
  ),
  hits (oid, blocks_mode, limitation, detail) AS (
    ---------------------------------------------------------------- transactional only
    SELECT DISTINCT oid, 'transactional', 'partial unique index', index_name
      FROM idx_key WHERE indisunique AND indpred IS NOT NULL
    UNION ALL
    SELECT oid, 'transactional', 'REGIONAL BY ROW table', locality
      FROM locality WHERE locality LIKE 'REGIONAL BY ROW%'
    UNION ALL
    SELECT k.oid, 'transactional', 'JSONB column in unique constraint/index',
           k.index_name || ' (' || c.attname || ')'
      FROM idx_key k JOIN col c ON c.oid = k.oid AND c.attnum = k.attnum
     WHERE k.indisunique AND NOT k.indisprimary AND c.typname = 'jsonb'
    UNION ALL
    SELECT con.conrelid, 'transactional', 'JSONB column in foreign key',
           con.conname || ' (' || c.attname || ')'
      FROM pg_constraint con
      CROSS JOIN LATERAL unnest(con.conkey) AS k(attnum)
      JOIN col c ON c.oid = con.conrelid AND c.attnum = k.attnum
     WHERE con.contype = 'f' AND c.typname = 'jsonb'
    UNION ALL
    -- Expression indexes (key column 0) and hash-sharded indexes use a hidden
    -- virtual computed column.
    SELECT k.oid, 'transactional', 'virtual computed column in unique index',
           k.index_name || ' (' || coalesce(c.attname, 'expression') || ')'
      FROM idx_key k LEFT JOIN col c ON c.oid = k.oid AND c.attnum = k.attnum
     WHERE k.indisunique AND NOT k.indisprimary AND (c.attgenerated = 'v' OR k.attnum = 0)
    ---------------------------------------------------------------- immediate only
    UNION ALL
    SELECT DISTINCT r.oid, 'immediate', 'foreign key (not supported in immediate mode)', con.conname
      FROM pg_constraint con
      CROSS JOIN LATERAL (VALUES (con.conrelid), (con.confrelid)) AS r(oid)
     WHERE con.contype = 'f'
    ---------------------------------------------------------------- both modes
    UNION ALL
    SELECT conrelid, 'both', 'UNIQUE WITHOUT INDEX constraint', conname
      FROM pg_constraint WHERE contype = 'u' AND conindid = 0
    UNION ALL
    SELECT oid, 'both', 'references a sequence', site || ': ' || e
      FROM expr
     WHERE NOT is_check
       AND e ILIKE '%val%(%'  -- cheap filter before the regex
       AND e ~* '(^|[^[:alnum:]_])(nextval|currval|setval)\s*\('
    UNION ALL
    -- In a CHECK constraint, a UDF reference makes the source and destination
    -- constraints differ, so stream creation fails unless WITH SKIP SCHEMA CHECK.
    SELECT DISTINCT x.oid, 'both',
           CASE WHEN x.is_check
                THEN 'references a UDF in a CHECK constraint (blocked unless SKIP SCHEMA CHECK)'
                ELSE 'references a UDF' END,
           x.site || ': ' || x.e
      FROM expr x JOIN user_fn f
        ON x.e LIKE '%.%(%'               -- UDF calls are schema-qualified
       AND strpos(x.e, f.proname) > 0  -- cheap filters before the regex
       AND x.e ~ ('(^|[^[:alnum:]_."])"?' || f.schema_name || '"?\."?' || f.proname || '"?\s*\(')
    UNION ALL
    SELECT tgrelid, 'both', 'has a trigger', tgname FROM pg_trigger
    UNION ALL
    SELECT oid, 'both', 'REFCURSOR column', attname
      FROM col WHERE typname = 'refcursor' OR elem_typname = 'refcursor'
    UNION ALL
    -- Includes the hidden shard column of a hash-sharded primary key.
    SELECT k.oid, 'both', 'virtual computed column in primary key',
           k.index_name || ' (' || c.attname || ')'
      FROM idx_key k JOIN col c ON c.oid = k.oid AND c.attnum = k.attnum
     WHERE k.indisprimary AND c.attgenerated = 'v'
    UNION ALL
    SELECT k.oid, 'both', 'composite-encoded primary key type (FLOAT/DECIMAL/JSONB/collated string/CITEXT; supported from v27.1)',
           c.attname || ' ' || format_type(c.atttypid, NULL)
             || CASE WHEN coll.collname IS NOT NULL THEN ' COLLATE ' || coll.collname ELSE '' END
      FROM idx_key k
      JOIN col c ON c.oid = k.oid AND c.attnum = k.attnum
      LEFT JOIN pg_collation coll ON coll.oid = c.attcollation AND coll.collname NOT IN ('default', 'C', 'POSIX')
     WHERE k.indisprimary
       AND (   c.typname IN ('float4', 'float8', 'numeric', 'jsonb', 'citext')
            OR c.elem_typname IN ('float4', 'float8', 'numeric', 'jsonb', 'citext')
            OR coll.collname IS NOT NULL)
    ---------------------------------------------------------------- warnings
    UNION ALL
    SELECT oid, 'none', '(warning) FK reference cycle: a txn forming a cycle pauses transactional LDR', members
      FROM fk_cycle
    UNION ALL
    SELECT DISTINCT oid, 'none',
           '(warning) unique index: a txn that swaps unique values between rows pauses transactional LDR',
           index_name
      FROM idx_key WHERE indisunique AND NOT indisprimary
    UNION ALL
    SELECT DISTINCT ON (c.oid, c.attnum) c.oid, 'none',
           '(warning) user-defined type column: cannot use CREATE LOGICALLY REPLICATED',
           c.attname || ' ' || format_type(c.atttypid, NULL)
      FROM col c WHERE c.is_udt
  )
SELECT t.schema_name, t.table_name,
       h.blocks_mode IN ('transactional', 'both') AS blocks_transactional,
       h.blocks_mode IN ('immediate', 'both')     AS blocks_immediate,
       h.limitation, h.detail::STRING AS detail
  FROM hits h JOIN tbl t ON t.oid = h.oid;

-- Full check: everything above plus multiple column families, which is only
-- visible in SHOW CREATE output. Costs more (see WORKLOAD AND SAFETY).
CREATE VIEW ldr_limitations_full AS
SELECT * FROM ldr_limitations
UNION ALL
SELECT n.nspname, c.relname, true, true, 'multiple column families', NULL
  FROM [SHOW CREATE ALL TABLES] AS s
  JOIN pg_class c ON c.relkind = 'r'
  JOIN pg_namespace n ON n.oid = c.relnamespace
 WHERE substring(s.create_statement FROM '^CREATE TABLE ([^ ]+) \(')
         = quote_ident(n.nspname) || '.' || quote_ident(c.relname)
   AND s.create_statement ~ E'\tFAMILY [^\n]*\n\tFAMILY ';
