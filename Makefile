calling_from_make:
	mix compile

UNAME := $(shell uname)

# CFLAGS and LDFLAGS only add to the flags below, so they are safe to override.
CFLAGS ?= -O2

BASE_CFLAGS = -std=c99 -Wall -Wextra -Wno-unused-parameter -pedantic -fstack-protector-strong

ifeq ($(UNAME), Darwin)
	NIF_LDFLAGS = -undefined dynamic_lookup -dynamiclib
else
	NIF_LDFLAGS = -shared
endif

ifeq ($(UNAME), Linux)
	# -D_POSIX_C_SOURCE=200809L is needed on musl. It breaks c_src/spawner.c on
	# FreeBSD, NetBSD and Darwin.
	BASE_CFLAGS += -D_POSIX_C_SOURCE=200809L
	ifeq ($(findstring _FORTIFY_SOURCE,$(CFLAGS)),)
		BASE_CFLAGS += -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=2
	endif
	BASE_LDFLAGS = -Wl,-z,relro,-z,now
	SPAWNER_CFLAGS = -fPIE
	SPAWNER_LDFLAGS = -pie
endif

# Source timestamps cannot detect a host/container ABI change.
.PHONY: priv/exile.so priv/spawner

all: priv/exile.so priv/spawner
	@echo > /dev/null

priv/exile.so: c_src/exile.c
	mkdir -p priv
	$(CC) $(BASE_CFLAGS) -fPIC $(CFLAGS) -I$(ERL_INTERFACE_INCLUDE_DIR) c_src/exile.c -o priv/exile.so $(NIF_LDFLAGS) $(BASE_LDFLAGS) $(LDFLAGS)

priv/spawner: c_src/spawner.c
	mkdir -p priv
	$(CC) $(BASE_CFLAGS) $(SPAWNER_CFLAGS) $(CFLAGS) c_src/spawner.c -o priv/spawner $(SPAWNER_LDFLAGS) $(BASE_LDFLAGS) $(LDFLAGS)

clean:
	@rm -rf priv/exile.so priv/spawner
