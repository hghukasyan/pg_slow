EXTENSION = pg_slow
DATA = sql/pg_slow--0.1.0.sql sql/pg_slow--0.1.0--0.2.0.sql sql/pg_slow--0.2.0.sql sql/pg_slow--0.2.0--0.3.0.sql sql/pg_slow--0.3.0.sql

REGRESS = pg_slow pg_slow_upgrade pg_slow_schema pg_slow_snapshots
REGRESS_OPTS = --temp-config=$(srcdir)/test/pg_slow.conf

PG_CONFIG ?= pg_config
PGXS := $(shell $(PG_CONFIG) --pgxs)
include $(PGXS)
