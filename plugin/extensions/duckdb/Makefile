MODULE_big = pg_data_proxy_duckdb
OBJS = $(patsubst %.c,%.o,$(wildcard src/*.c))
EXTENSION = pg_data_proxy_duckdb
DATA = pg_data_proxy_duckdb--1.0.0.sql
PG_CPPFLAGS += -I$(srcdir)/../../include
PG_CFLAGS = -fstack-protector-strong -ftrivial-auto-var-init=zero -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=3
PG_LDFLAGS = -Wl,-z,relro,-z,now,-z,noexecstack
PG_CONFIG ?= pg_config
PGXS := $(shell $(PG_CONFIG) --pgxs)
include $(PGXS)
