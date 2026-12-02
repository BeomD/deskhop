# ffs-bridge — 의존성 없음(libc + pthread 만). 커널 헤더만 있으면 된다.
CC      ?= cc
CFLAGS  ?= -O2 -g -std=gnu11 -Wall -Wextra -Wno-unused-parameter -pthread
LDFLAGS ?= -pthread
PREFIX  ?= /usr/local
DOCDIR  ?= $(PREFIX)/share/doc/nicless

all: ffs-bridge

ffs-bridge: ffs-bridge.c
	$(CC) $(CFLAGS) -o $@ $< $(LDFLAGS)

check: ffs-bridge
	./ffs-bridge --dump-descs | tail -1 | grep -q 'OK' && echo "descriptor OK"

install: ffs-bridge
	install -Dm755 ffs-bridge                     $(DESTDIR)$(PREFIX)/bin/ffs-bridge
	install -Dm755 dh-setup.sh                    $(DESTDIR)$(PREFIX)/bin/dh-setup.sh
	install -Dm644 ffs-bridge.service             $(DESTDIR)/etc/systemd/system/ffs-bridge.service
	install -Dm644 99-deskhop-webusb.rules        $(DESTDIR)/etc/udev/rules.d/99-deskhop-webusb.rules
	install -Dm644 README.md bulkbench.html       $(DESTDIR)$(DOCDIR)/
	@echo
	@echo "다음: /etc/default/ffs-bridge 에 ROLE/IFACE/LOCAL/PEER 를 쓰고"
	@echo "      systemctl daemon-reload && systemctl enable --now ffs-bridge"

uninstall:
	rm -f $(DESTDIR)$(PREFIX)/bin/ffs-bridge $(DESTDIR)$(PREFIX)/bin/dh-setup.sh
	rm -f $(DESTDIR)/etc/systemd/system/ffs-bridge.service
	rm -rf $(DESTDIR)$(DOCDIR)

clean:
	rm -f ffs-bridge

.PHONY: all check install uninstall clean
