PREFIX ?= /usr/local
DESTDIR ?=
BINDIR ?= $(PREFIX)/bin
MANDIR ?= $(PREFIX)/share/man
SYSTEMD_USER_DIR ?= $(PREFIX)/lib/systemd/user
SYSCONFDIR ?= /etc
SHELL := /bin/bash
shell_quote = '$(subst ','"'"',$(1))'
config_path = $(call shell_quote,$(DESTDIR)$(SYSCONFDIR)/xdg/gameshield/gameshield.conf)
config_matches = [[ -f "$$config" && ! -L "$$config" ]] && \
	! IFS= read -r -d '' shipped < data/gameshield.conf && \
	! IFS= read -r -d '' installed < "$$config" && [[ $$shipped == "$$installed" ]]

.PHONY: all install uninstall check validate-paths

all:

validate-paths:
	@validate_path() { \
		[[ $$2 == /* && $$2/ != */../* ]] && return 0; \
		printf '%s must be an absolute path without a .. component\n' "$$1" >&2; \
		return 1; \
	}; \
	{ [[ -z $(call shell_quote,$(DESTDIR)) ]] || validate_path DESTDIR $(call shell_quote,$(DESTDIR)); } && \
	validate_path PREFIX $(call shell_quote,$(PREFIX)) && \
	validate_path BINDIR $(call shell_quote,$(BINDIR)) && \
	validate_path MANDIR $(call shell_quote,$(MANDIR)) && \
	validate_path SYSTEMD_USER_DIR $(call shell_quote,$(SYSTEMD_USER_DIR)) && \
	validate_path SYSCONFDIR $(call shell_quote,$(SYSCONFDIR))

install: | validate-paths
	install -Dm755 bin/gameshield $(call shell_quote,$(DESTDIR)$(BINDIR)/gameshield)
	sed -i "s|^sysconfdir=.*|sysconfdir=$$(printf '%s' $(call shell_quote,$(call shell_quote,$(SYSCONFDIR))) | sed 's/[\\&|]/\\&/g')|" \
		$(call shell_quote,$(DESTDIR)$(BINDIR)/gameshield)
	install -Dm644 doc/gameshield.1 $(call shell_quote,$(DESTDIR)$(MANDIR)/man1/gameshield.1)
	install -d $(call shell_quote,$(DESTDIR)$(SYSTEMD_USER_DIR))
	sed "s|@BINDIR@|$$(printf '%s' $(call shell_quote,$(BINDIR)) | sed 's/[\\"]/\\&/g; s/%/%%/g; s/[\\&|]/\\&/g')|g" \
		data/gameshield.service > $(call shell_quote,$(DESTDIR)$(SYSTEMD_USER_DIR)/gameshield.service)
	chmod 644 $(call shell_quote,$(DESTDIR)$(SYSTEMD_USER_DIR)/gameshield.service)
	@config=$(config_path); \
	if [[ ! -e "$$config" && ! -L "$$config" ]]; then \
		install -Dm644 data/gameshield.conf "$$config"; \
	elif ! { $(config_matches); }; then \
		printf 'Preserving existing configuration %s\n' "$$config"; \
	fi

uninstall: | validate-paths
	rm -f -- $(call shell_quote,$(DESTDIR)$(BINDIR)/gameshield) $(call shell_quote,$(DESTDIR)$(MANDIR)/man1/gameshield.1) \
		$(call shell_quote,$(DESTDIR)$(SYSTEMD_USER_DIR)/gameshield.service)
	@config=$(config_path); \
	if $(config_matches); then \
		rm -f -- "$$config"; \
	elif [[ -e "$$config" || -L "$$config" ]]; then \
		printf 'Preserving existing configuration %s\n' "$$config"; \
	fi

check:
	shellcheck -x bin/gameshield tests/bin/systemctl tests/helpers.bash
	shellcheck -s bash -x tests/*.bats
	bats tests
