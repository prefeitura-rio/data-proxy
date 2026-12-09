MODULE_big = pg_data_proxy
OBJS = $(patsubst %.c,%.o,$(wildcard src/*.c))
EXTENSION = pg_data_proxy
DATA = pg_data_proxy--1.0.0.sql
PG_CFLAGS = -fvisibility=hidden
PG_CONFIG ?= pg_config
PGXS := $(shell $(PG_CONFIG) --pgxs)
include $(PGXS)
