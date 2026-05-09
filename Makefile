UNAME_S := $(shell uname -s)
BUILD_LINUX := $(or $(filter Linux,$(UNAME_S)),$(if $(CROSSCOMPILE),Linux,),$(if $(findstring linux,$(CC)),Linux,))

PRIV_DIR := $(if $(MIX_APP_PATH),$(MIX_APP_PATH)/priv,priv)
TARGET := $(PRIV_DIR)/phosphor_nif.so
SRC := c_src/phosphor_nif.c

.PHONY: all clean

ifeq ($(BUILD_LINUX),Linux)
CC ?= cc
ERTS_INCLUDE_DIR ?= $(shell erl -noshell -eval 'io:format("~s/erts-~s/include", [code:root_dir(), erlang:system_info(version)]), halt().')

CFLAGS_COMMON := -std=c11 -O2 -fPIC -Wall -Wextra -Werror=implicit-function-declaration -I$(ERTS_INCLUDE_DIR)
LDFLAGS_COMMON := -shared

all: $(TARGET)

$(TARGET): $(SRC)
	@mkdir -p $(PRIV_DIR)
	$(CC) $(CFLAGS_COMMON) $(CFLAGS) -o $@ $< $(LDFLAGS_COMMON) $(LDFLAGS)
else
all:
	@echo "Skipping $(TARGET) build on $(UNAME_S) (Linux DRM/KMS UAPI NIF)"
endif

clean:
	rm -f $(TARGET) priv/phosphor_nif.so
