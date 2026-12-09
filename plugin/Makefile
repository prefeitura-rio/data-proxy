MODULE_big = pg_data_proxy
OBJS = $(patsubst %.c,%.o,$(wildcard src/*.c))
EXTENSION = pg_data_proxy
DATA = pg_data_proxy--1.0.0.sql
# PGXS adds -fvisibility=hidden to every module through CFLAGS_SL_MODULE.
PG_CONFIG ?= pg_config
PGXS := $(shell $(PG_CONFIG) --pgxs)
include $(PGXS)
