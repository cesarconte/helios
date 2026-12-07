CC      ?= gcc
PKG_CONFIG ?= pkg-config

CFLAGS  := -std=c11 -O2 -Wall -Wextra -Werror -Wshadow -Wformat=2 -fPIC -fvisibility=hidden
CPPFLAGS := $(shell $(PKG_CONFIG) --cflags mpv gio-2.0 gio-unix-2.0 gobject-2.0 glib-2.0)
LDLIBS   := $(shell $(PKG_CONFIG) --libs gio-2.0 gio-unix-2.0 gobject-2.0 glib-2.0)

PREFIX  ?= $(HOME)/.config/helios/scripts
TARGET  := helios-mpris.so
SRC     := helios-mpris.c

.PHONY: all install clean

all: $(TARGET)

$(TARGET): $(SRC)
	$(CC) $(CFLAGS) $(CPPFLAGS) -shared -o $@ $< $(LDLIBS)

install: $(TARGET)
	install -d "$(PREFIX)"
	install -m 0755 $(TARGET) "$(PREFIX)/$(TARGET)"

clean:
	rm -f $(TARGET) *.o
