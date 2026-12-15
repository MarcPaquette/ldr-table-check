-- Test tables for ldr_table_check.sql: one table per limitation, plus clean controls.
-- Run with:  cockroach sql ... -d <db> -f fixtures.sql   (database must exist and be multi-region)
-- Each table's comment says which limitation it should hit; "OK" means it doesn't block either mode.

SET experimental_enable_unique_without_index_constraints = true;

-- Clean tables (expected: no blocking rows) --------------------------------
CREATE TABLE ok_tbl          (id UUID PRIMARY KEY DEFAULT gen_random_uuid(), v STRING, email STRING UNIQUE,
                              s INT AS (length(v)) STORED);                           -- OK (unique-index warning only)
CREATE TABLE partial_nonuniq (id INT PRIMARY KEY, email STRING, active BOOL,
                              INDEX (email) WHERE active);                            -- OK (non-unique partial index is fine)
CREATE TABLE lastval_def     (id INT PRIMARY KEY, a INT DEFAULT lastval());           -- OK (lastval names no sequence)
CREATE SEQUENCE seq1;
CREATE TABLE regclass_def    (id INT PRIMARY KEY, a REGCLASS DEFAULT 'seq1'::REGCLASS); -- OK (not a sequence reference)

-- Transactional mode only ------------------------------------------------
CREATE TABLE partial_uniq    (id INT PRIMARY KEY, email STRING, active BOOL,
                              UNIQUE INDEX (email) WHERE active);                     -- partial unique index
CREATE TABLE rbr             (id INT PRIMARY KEY, v STRING) LOCALITY REGIONAL BY ROW; -- REGIONAL BY ROW
CREATE TABLE json_uc         (id INT PRIMARY KEY, j JSONB, UNIQUE (j));               -- JSONB in unique constraint
CREATE TABLE virt_uniq       (id INT PRIMARY KEY, a INT, b INT AS (a*2) VIRTUAL,
                              UNIQUE INDEX (b));                                      -- virtual column in unique index
CREATE TABLE expr_uniq       (id INT PRIMARY KEY, a STRING, UNIQUE INDEX ((lower(a)))); -- expression unique index (hidden virtual col)
CREATE TABLE hash_uniq       (id UUID PRIMARY KEY, a INT, UNIQUE INDEX (a) USING HASH); -- hash-sharded unique index (hidden virtual col)

-- Foreign keys: immediate mode rejects both sides; JSONB FK also blocks transactional
CREATE TABLE json_parent     (j JSONB PRIMARY KEY);                                   -- JSONB PK (both) + FK parent (immediate)
CREATE TABLE json_fk         (id INT PRIMARY KEY, j JSONB REFERENCES json_parent(j)); -- JSONB in FK (txn) + FK (immediate)
CREATE TABLE accounts        (id UUID PRIMARY KEY DEFAULT gen_random_uuid(), email STRING NOT NULL,
                              UNIQUE INDEX accounts_email_key (email));               -- FK parent -> immediate only
CREATE TABLE orders          (id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
                              account_id UUID NOT NULL REFERENCES accounts (id), status STRING,
                              INDEX orders_open_idx (account_id) WHERE status = 'open'); -- FK child -> immediate only

-- Both modes ---------------------------------------------------------------
CREATE TABLE fams            (id INT PRIMARY KEY, a INT, b INT,
                              FAMILY f1 (id, a), FAMILY f2 (b));                      -- multiple column families
CREATE TABLE uwi             (id INT PRIMARY KEY, a INT, UNIQUE WITHOUT INDEX (a));   -- UNIQUE WITHOUT INDEX
CREATE TABLE seq_ref         (id INT PRIMARY KEY DEFAULT nextval('seq1'), v STRING);  -- sequence (nextval)
CREATE TABLE seq_fn          (id INT PRIMARY KEY, a INT DEFAULT currval('seq1'));     -- sequence (currval)
CREATE FUNCTION f_double(x INT) RETURNS INT LANGUAGE SQL IMMUTABLE AS 'SELECT x*2';
CREATE TABLE udf_def         (id INT PRIMARY KEY, a INT DEFAULT f_double(2));         -- UDF in DEFAULT
CREATE TABLE udf_comp        (id INT PRIMARY KEY, a INT, b INT AS (f_double(a)) STORED); -- UDF in computed column
CREATE TABLE onupd           (id INT PRIMARY KEY, a INT ON UPDATE f_double(1));       -- UDF in ON UPDATE
CREATE TABLE udf_ref         (id INT PRIMARY KEY, a INT, CONSTRAINT check_a CHECK (f_double(a) > 0)); -- UDF in CHECK
CREATE TABLE trg             (id INT PRIMARY KEY, v STRING);                          -- trigger
CREATE FUNCTION trg_fn() RETURNS TRIGGER LANGUAGE PLpgSQL AS $$ BEGIN RETURN NEW; END $$;
CREATE TRIGGER t1 BEFORE INSERT ON trg FOR EACH ROW EXECUTE FUNCTION trg_fn();
CREATE TABLE refc            (id INT PRIMARY KEY, c REFCURSOR);                       -- REFCURSOR column
CREATE TABLE virt_pk         (a INT, b INT AS (a*2) VIRTUAL, PRIMARY KEY (b));        -- virtual column in PK
CREATE TABLE hash_pk         (id INT PRIMARY KEY USING HASH, v STRING);               -- hash-sharded PK (hidden virtual col)
CREATE TABLE float_pk        (id FLOAT PRIMARY KEY);                                  -- composite PK (FLOAT)
CREATE TABLE dec_pk          (id DECIMAL PRIMARY KEY);                                -- composite PK (DECIMAL)
CREATE TABLE coll_pk         (id STRING COLLATE en PRIMARY KEY);                      -- composite PK (collated string)
CREATE TABLE citext_pk       (id CITEXT PRIMARY KEY);                                 -- composite PK (CITEXT)
CREATE TABLE arr_pk          (id FLOAT[] PRIMARY KEY);                                -- composite PK (FLOAT[])

-- Warnings (stream can be created, but a limitation applies) ---------------
CREATE TABLE selfref         (id INT PRIMARY KEY, parent INT REFERENCES selfref(id)); -- FK cycle (self) + FK (immediate)
CREATE TABLE cyc_a           (id INT PRIMARY KEY, b_id INT);
CREATE TABLE cyc_b           (id INT PRIMARY KEY, a_id INT REFERENCES cyc_a(id));
ALTER TABLE cyc_a ADD CONSTRAINT cyc_a_b_fk FOREIGN KEY (b_id) REFERENCES cyc_b(id);  -- FK cycle a<->b + FK (immediate)
CREATE TYPE status_enum AS ENUM ('new', 'open', 'closed');
CREATE TABLE enum_col        (id INT PRIMARY KEY, s status_enum NOT NULL DEFAULT 'new'); -- UDT -> no CREATE LOGICALLY REPLICATED
CREATE TYPE point_t AS (x INT, y INT);
CREATE TABLE comp_col        (id INT PRIMARY KEY, p point_t);                         -- UDT -> no CREATE LOGICALLY REPLICATED
