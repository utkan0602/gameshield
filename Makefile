PREFIX ?= /usr/local
DESTDIR ?=
BINDIR ?= $(PREFIX)/bin
MANDIR ?= $(PREFIX)/share/man
SYSTEMD_USER_DIR ?= $(PREFIX)/lib/systemd/user
SYSCONFDIR ?= /etc
shell_quote = '$(subst ','"'"',$(1))'

.PHONY: all install uninstall check

all:

install:
	install -Dm755 bin/gameshield $(call shell_quote,$(DESTDIR)$(BINDIR)/gameshield)
	sed -i "s|^sysconfdir=.*|sysconfdir=$$(printf '%s' $(call shell_quote,$(call shell_quote,$(SYSCONFDIR))) | sed 's/[\\&|]/\\&/g')|" \
		$(call shell_quote,$(DESTDIR)$(BINDIR)/gameshield)
	install -Dm644 doc/gameshield.1 $(call shell_quote,$(DESTDIR)$(MANDIR)/man1/gameshield.1)
	install -d $(call shell_quote,$(DESTDIR)$(SYSTEMD_USER_DIR))
	sed "s|@BINDIR@|$$(printf '%s' $(call shell_quote,$(BINDIR)) | sed 's/[\\"]/\\&/g; s/%/%%/g; s/[\\&|]/\\&/g')|g" \
		data/gameshield.service > $(call shell_quote,$(DESTDIR)$(SYSTEMD_USER_DIR)/gameshield.service)
	chmod 644 $(call shell_quote,$(DESTDIR)$(SYSTEMD_USER_DIR)/gameshield.service)
	install -Dm644 data/gameshield.conf $(call shell_quote,$(DESTDIR)$(SYSCONFDIR)/xdg/gameshield/gameshield.conf)

uninstall:
	rm -f -- $(call shell_quote,$(DESTDIR)$(BINDIR)/gameshield) $(call shell_quote,$(DESTDIR)$(MANDIR)/man1/gameshield.1) \
		$(call shell_quote,$(DESTDIR)$(SYSTEMD_USER_DIR)/gameshield.service) $(call shell_quote,$(DESTDIR)$(SYSCONFDIR)/xdg/gameshield/gameshield.conf)

check:
	shellcheck -x bin/gameshield tests/bin/systemctl tests/helpers.bash
	shellcheck -s bash -x tests/*.bats
	bats tests
