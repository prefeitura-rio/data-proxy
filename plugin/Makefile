MODULE_big = pg_data_proxy
OBJS = $(patsubst %.c,%.o,$(wildcard src/*.c))
EXTENSION = pg_data_proxy
DATA = pg_data_proxy--1.0.0.sql
HEADERS = include/pg_data_proxy_backend.h
PG_CPPFLAGS += -I$(srcdir)/include
PG_CFLAGS = -fstack-protector-strong -ftrivial-auto-var-init=zero -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=3
PG_LDFLAGS = -Wl,-z,relro,-z,now,-z,noexecstack
PG_CONFIG ?= pg_config
PGXS := $(shell $(PG_CONFIG) --pgxs)
include $(PGXS)

.PHONY: duckdb-all duckdb-install duckdb-clean
all: duckdb-all
install: duckdb-install
clean: duckdb-clean

duckdb-all:
	$(MAKE) -C extensions/duckdb all PG_CONFIG="$(PG_CONFIG)"
duckdb-install:
	$(MAKE) -C extensions/duckdb install PG_CONFIG="$(PG_CONFIG)"
duckdb-clean:
	$(MAKE) -C extensions/duckdb clean PG_CONFIG="$(PG_CONFIG)"
