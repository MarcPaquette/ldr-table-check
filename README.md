# ldr-table-check

A SQL script for CockroachDB that finds tables with known **Logical Data
Replication (LDR)** limitations, before you set up replication.

It installs two read-only views in a database. Query them to see, for every
table, whether LDR will accept it in **transactional** mode, **immediate**
mode, or neither, why, and what to do about it.

Written for application developers and database administrators. Validated
against CockroachDB **v26.4** (self-hosted).

## Quick start

```bash
# Install in the database you want to check (repeat per database)
cockroach sql --url "<connection-url>" -d <database> -f ldr_table_check.sql
```

```sql
-- Wait ~10 seconds after installing, then:
SELECT * FROM ldr_limitations
  AS OF SYSTEM TIME follower_read_timestamp()
 ORDER BY table_name;
```

## The two views

| View | Checks | Use |
|---|---|---|
| `ldr_limitations` | Everything except column families | Routinely. Fast (about 0.6 s for 1,000 tables). |
| `ldr_limitations_full` | Same rows, plus the multiple-column-family check | Once, off-peak, for a complete picture (about 6–7 s for 1,000 tables). |

Both return one row per limitation found. A table with several limitations
appears once for each.

| Column | Meaning |
|---|---|
| `schema_name`, `table_name` | The table |
| `blocks_transactional` | `true`: `CREATE LOGICAL REPLICATION STREAM ... WITH MODE = 'transactional'` is rejected |
| `blocks_immediate` | `true`: `... WITH MODE = 'immediate'` is rejected |
| `limitation` | What was found. If both `blocks_*` columns are `false`, the row is a **(warning)**: LDR can be set up, but the limitation applies at runtime or during setup |
| `detail` | The index, column, constraint or trigger involved |

A table is blocked for a mode if **any** of its rows has that mode's flag set.
A table with no rows in `ldr_limitations_full` has no known limitations.

## Example output

From the demo tables in [`demo/fixtures.sql`](demo/fixtures.sql) (a subset):

```sql
SELECT * FROM ldr_limitations_full ORDER BY table_name, limitation;
```

```text
  schema_name |  table_name  | blocks_transactional | blocks_immediate |                                          limitation                                          |                  detail
--------------+--------------+----------------------+------------------+----------------------------------------------------------------------------------------------+-------------------------------------------
  public      | accounts     |          f           |        f         | (warning) unique index: a txn that swaps unique values between rows pauses transactional LDR | accounts_email_key
  public      | accounts     |          f           |        t         | foreign key (not supported in immediate mode)                                                | orders_account_id_fkey
  public      | fams         |          t           |        t         | multiple column families                                                                     | NULL
  public      | hash_pk      |          t           |        t         | virtual computed column in primary key                                                       | hash_pk_pkey (crdb_internal_id_shard_16)
  public      | orders       |          f           |        t         | foreign key (not supported in immediate mode)                                                | orders_account_id_fkey
  public      | partial_uniq |          f           |        f         | (warning) unique index: a txn that swaps unique values between rows pauses transactional LDR | partial_uniq_email_key
  public      | partial_uniq |          t           |        f         | partial unique index                                                                         | partial_uniq_email_key
  public      | trg          |          t           |        t         | has a trigger                                                                                | t1
(8 rows)
```

How to read it:

- `orders` and `accounts` are linked by a foreign key. Both can use
  **transactional** LDR, but neither can use **immediate** LDR. `accounts`
  also has a unique index, which raises a runtime warning.
- `partial_uniq` is blocked for transactional LDR only. Use immediate mode, or
  replace the partial unique index.
- `fams`, `hash_pk` and `trg` are blocked for both modes.
- A table with no rows in `ldr_limitations_full` has no known limitations.

The same tables, one row each (the "One row per table" query below):

```text
  schema_name |  table_name  | blocks_transactional | blocks_immediate | warnings |                                                                 limitations
--------------+--------------+----------------------+------------------+----------+----------------------------------------------------------------------------------------------------------------------------------------------
  public      | accounts     |          f           |        t         |        1 | foreign key (not supported in immediate mode); (warning) unique index: a txn that swaps unique values between rows pauses transactional LDR
  public      | hash_pk      |          t           |        t         |        0 | virtual computed column in primary key
  public      | orders       |          f           |        t         |        0 | foreign key (not supported in immediate mode)
  public      | partial_uniq |          t           |        f         |        1 | partial unique index; (warning) unique index: a txn that swaps unique values between rows pauses transactional LDR
  public      | trg          |          t           |        t         |        0 | has a trigger
(5 rows)
```

## Useful queries

Add `AS OF SYSTEM TIME follower_read_timestamp()` after the view name in
production.

```sql
-- What blocks transactional LDR?
SELECT * FROM ldr_limitations WHERE blocks_transactional ORDER BY table_name;

-- What blocks immediate LDR?
SELECT * FROM ldr_limitations WHERE blocks_immediate ORDER BY table_name;

-- Warnings only
SELECT * FROM ldr_limitations
 WHERE NOT blocks_transactional AND NOT blocks_immediate ORDER BY table_name;

-- One row per table
SELECT schema_name, table_name,
       bool_or(blocks_transactional) AS blocks_transactional,
       bool_or(blocks_immediate)     AS blocks_immediate,
       count(*) FILTER (WHERE NOT blocks_transactional
                          AND NOT blocks_immediate) AS warnings,
       string_agg(DISTINCT limitation, '; ') AS limitations
  FROM ldr_limitations
 GROUP BY schema_name, table_name ORDER BY table_name;

-- Tables with no limitations at all
SELECT table_name FROM [SHOW TABLES] WHERE type = 'table'
EXCEPT SELECT table_name FROM ldr_limitations_full;
```

## What it detects

**Blocks transactional mode only**

| Limitation | What to do |
|---|---|
| Partial unique index | Make it a full unique index, or use immediate mode |
| `REGIONAL BY ROW` table | Change the locality (`REGIONAL BY TABLE` or `GLOBAL`), or use immediate mode |
| JSONB column in a unique constraint/index or foreign key | Remove the JSONB column from the constraint |
| Virtual computed column in a unique index (including expression and hash-sharded unique indexes) | Make the column `STORED`, or use a regular unique index |

**Blocks immediate mode only**

| Limitation | What to do |
|---|---|
| Foreign key (either side of the relationship) | Use transactional mode |

**Blocks both modes**

| Limitation | What to do |
|---|---|
| Multiple column families (`ldr_limitations_full` only) | Recreate the table with a single family |
| `UNIQUE WITHOUT INDEX` constraint | Replace it with a unique index |
| References a sequence (e.g. `DEFAULT nextval(...)`) | Use `gen_random_uuid()` or `unique_rowid()` |
| References a user-defined function (DEFAULT, ON UPDATE, computed column, CHECK) | Inline the expression, or compute the value in the application |
| Has a trigger | Drop it and move the logic to the application |
| `REFCURSOR` column | Change the column type |
| Virtual computed column in the primary key (including hash-sharded primary keys) | Use a non-sharded primary key or a `STORED` column |
| Composite-encoded primary key type: FLOAT, DECIMAL, JSONB, collated string, CITEXT, or arrays of these | Change the primary key type (supported from v27.1) |

**Warnings** (LDR can be set up, but…)

| Limitation | Impact and what to do |
|---|---|
| Foreign key reference cycle (self-reference, or tables referencing each other) | A transaction whose rows reference each other in a cycle can't be applied: the transactional stream pauses with `cycle detected in apply order`. Avoid such transactions, or ask Cockroach Labs about deferred foreign key checks (limited access). |
| Unique index | A transaction that swaps unique values between rows (e.g. `a→tmp, b→a, tmp→b`) pauses the transactional stream the same way. Swap values in separate transactions. |
| User-defined type column (enum, composite type; also `REGIONAL BY ROW`) | `CREATE LOGICALLY REPLICATED` can't create the table. Create the destination yourself, defining each type with the same statement on both clusters, or seed it with backup and restore; then use `CREATE LOGICAL REPLICATION STREAM`. |

A stream paused by either cycle warning pauses again if simply resumed, because
it retries the same transaction. Contact Cockroach Labs support.

## Workload and safety

- Reads **schema metadata only**: no table data, so cost depends on the number
  of tables, columns and constraints, not on data size.
- Takes **no locks** on user tables and writes nothing when queried. The work
  runs on the node you connect to.
- Installing creates two small view definitions that depend only on system
  catalogs; they never change or block your tables or schema changes.
- Use `AS OF SYSTEM TIME follower_read_timestamp()` so queries never contend
  with live traffic or schema changes. Query on demand; don't poll the views
  from monitoring.

Measured on a single node with 1,000 tables: `ldr_limitations` about 0.6 s,
`ldr_limitations_full` about 6–7 s (the column-family check generates
`SHOW CREATE` output for every table, roughly 6 ms per table). Cost grows
roughly linearly with the number of tables.

## Requirements and privileges

- CockroachDB v26.4, self-hosted.
- Installing requires `CREATE` on the database's `public` schema.
- The views only report tables the querying user can see. For a complete
  report, query as a user with `SELECT` on all tables; `admin` isn't needed.
  Run this after installing (it also covers the two views):
  `GRANT SELECT ON ALL TABLES IN SCHEMA public TO <user>;`
- To avoid creating objects, copy the query after `CREATE VIEW ldr_limitations AS`
  in the script and run it directly.

Remove with:

```sql
DROP VIEW ldr_limitations_full;
DROP VIEW ldr_limitations;
```

## Scope

Each table is checked on its own. Not covered:

- Whether source and destination tables match (columns, types, nullability,
  unique indexes, CHECK constraints, enum definitions). LDR checks this when
  the stream is created.
- Stream options. For example, transactional mode on tables with a foreign key
  or unique index requires `ON_CONSTRAINT_CONFLICT = 'pause'` or `'dlq'`.
- `CREATE LOGICALLY REPLICATED` needs tables related by foreign keys to be in
  the same statement (or `WITH SKIP FOREIGN KEYS`).
- Sequence and UDF references are found in DEFAULT, ON UPDATE, computed-column
  and CHECK expressions.

## Try it locally / verify

`demo/` starts a local single-node cluster with one test table per limitation,
installs the views, and can check every prediction against real LDR.

```bash
demo/up.sh            # start on localhost:26411 with test tables + views
demo/verify.sh        # compare the views with real CREATE LOGICAL REPLICATION STREAM
demo/down.sh --wipe   # stop and delete the demo data
```

- `demo/up.sh --reset` rebuilds from scratch. `verify.sh` cancels every stream
  it creates, but CockroachDB finishes cancelling them in the background; reset
  for a completely clean cluster.
- Set `PORT` / `HTTP_PORT` to use other ports.
- Set `COCKROACH_BIN` to use a specific `cockroach` binary.

| File | Purpose |
|---|---|
| `ldr_table_check.sql` | The views (the only file you need) |
| `demo/fixtures.sql` | Test tables, each commented with the limitation it should hit |
| `demo/up.sh`, `demo/down.sh` | Start/stop the demo cluster (databases `ldrcheck` and `ldrcheck_dst`) |
| `demo/verify.sh` | Creates and cancels a real stream per table and mode; reports mismatches |
| `tests/run.sh` | Test suite used by CI (see [Tests](#tests)) |
| `tests/expected/ldr_limitations_full.tsv` | Expected view output for the demo tables |

## Tests

Every pull request runs the test suite in GitHub Actions
(`.github/workflows/test.yml`) against the official
[`cockroachdb/cockroach`](https://hub.docker.com/r/cockroachdb/cockroach)
image. It runs on `v26.4.2` (the validated version) and `latest-v26.4`, plus
ShellCheck on the scripts.

`tests/run.sh` starts the image, loads the demo tables, and checks that:

- the script installs and re-installs cleanly;
- `ldr_limitations_full` returns exactly the rows in
  `tests/expected/ldr_limitations_full.tsv`;
- `ldr_limitations` returns the same rows minus column families;
- every query documented in this README and in the script header runs;
- a non-admin user with `SELECT` on the tables sees the same results;
- every prediction matches real `CREATE LOGICAL REPLICATION STREAM`
  (`demo/verify.sh`).

Run it locally (needs Docker and python3):

```bash
tests/run.sh
IMAGE=cockroachdb/cockroach:latest-v26.4 tests/run.sh
UPDATE_GOLDEN=1 tests/run.sh   # after an intended change to the views' output
```

