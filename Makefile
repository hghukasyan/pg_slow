EXTENSION = pg_slow
DATA = sql/pg_slow--0.1.0.sql sql/pg_slow--0.1.0--0.2.0.sql sql/pg_slow--0.2.0.sql sql/pg_slow--0.2.0--0.3.0.sql sql/pg_slow--0.3.0.sql sql/pg_slow--0.3.0--0.4.0.sql sql/pg_slow--0.4.0.sql sql/pg_slow--0.4.0--0.5.0.sql sql/pg_slow--0.5.0.sql sql/pg_slow--0.5.0--0.6.0.sql sql/pg_slow--0.6.0.sql sql/pg_slow--0.6.0--0.7.0.sql sql/pg_slow--0.7.0.sql sql/pg_slow--0.7.0--0.8.0.sql sql/pg_slow--0.8.0.sql sql/pg_slow--0.8.0--0.9.0.sql sql/pg_slow--0.9.0.sql sql/pg_slow--0.9.0--1.0.0.sql sql/pg_slow--1.0.0.sql sql/pg_slow--1.0.0--1.0.1.sql sql/pg_slow--1.0.1.sql sql/pg_slow--1.0.1--1.0.2.sql sql/pg_slow--1.0.2.sql sql/pg_slow--1.0.2--1.0.3.sql sql/pg_slow--1.0.3.sql

REGRESS = pg_slow pg_slow_upgrade pg_slow_schema pg_slow_snapshots pg_slow_contention pg_slow_structural pg_slow_config pg_slow_investigate pg_slow_perf pg_slow_security pg_slow_permissions pg_slow_fix
REGRESS_OPTS = --temp-config=$(srcdir)/test/pg_slow.conf

PG_CONFIG ?= pg_config
PGXS := $(shell $(PG_CONFIG) --pgxs)
include $(PGXS)
