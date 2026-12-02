# Copyright 2026 Michael L. Gran <spk121@yahoo.com>
#
# This program is free software; you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation; either version 3, or (at your option)
# any later version.
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with this program.  If not, see <http://www.gnu.org/licenses/>.

# Makefile for gano, a simple console text editor in GNU Guile
#
#   make             byte-compile the modules into build/, with warnings
#   make check       run the test suites (after compiling)
#   make install     install the modules, compiled modules and bin/gano
#   make uninstall   remove what `make install` installed
#   make dist        make gano-$(VERSION).tar.gz and gano-$(VERSION).zip
#   make distcheck   make the tarball, then build and check it unpacked
#   make clean       remove build products
#
# Guile's programs are found with pkg-config; set GUILE_PC to pick another
# Guile (default guile-3.0), or set GUILE / GUILD directly.

PACKAGE    = gano
# The version is defined once, in src/gano/editor.scm (gano --version)
VERSION   := $(shell sed -n 's/^(define gano-version "\(.*\)")$$/\1/p' src/gano/editor.scm)

PKG_CONFIG ?= pkg-config
GUILE_PC   ?= guile-3.0
GUILE      ?= $(shell $(PKG_CONFIG) --variable=guile $(GUILE_PC))
GUILD      ?= $(shell $(PKG_CONFIG) --variable=guild $(GUILE_PC))

ifeq ($(strip $(GUILD)),)
$(error Cannot find guild: is $(GUILE_PC).pc installed (e.g. the Guile -dev package)?)
endif

BUILDDIR   = build

# Installation directories.  The modules go where Guile looks by
# default; `make install DESTDIR=/tmp/stage` stages the install.
prefix         = /usr/local
bindir         = $(prefix)/bin
guilesitedir   = $(shell $(PKG_CONFIG) --variable=sitedir $(GUILE_PC))
guileccachedir = $(shell $(PKG_CONFIG) --variable=siteccachedir $(GUILE_PC))
INSTALL        = install
INSTALL_DATA   = $(INSTALL) -m 644
INSTALL_SCRIPT = $(INSTALL) -m 755

# Every warning except the unused-variable / unused-toplevel ones
WARNINGS   = -Wunbound-variable -Warity-mismatch -Wformat \
             -Wmacro-use-before-definition -Wuse-before-definition \
             -Wshadowed-toplevel -Wnon-idempotent-definition \
             -Wduplicate-case-datum -Wbad-case-datum
GUILDFLAGS = -O2 $(WARNINGS) -L src

MODULES    := $(sort $(wildcard src/gano/*.scm))
OBJECTS    := $(MODULES:src/gano/%.scm=$(BUILDDIR)/gano/%.go)

TESTS      := $(sort $(wildcard test/test-*.scm))
DISTFILES  = Makefile README NEWS AUTHORS COPYING LICENSE \
             bin/gano $(MODULES) \
             Dockerfile test/run-all.sh $(TESTS) \
             tools/guile-cache.sh tools/generate-wcwidth.py tools/gano.in
DISTDIR    = $(PACKAGE)-$(VERSION)

.PHONY: all check install uninstall dist distcheck clean

all: $(OBJECTS)

# Compile against the already-compiled modules in $(BUILDDIR); the
# dependency rules below make sure those are built (and rebuilt) first.
$(BUILDDIR)/gano/%.go: src/gano/%.scm
	@mkdir -p $(@D)
	GUILE_AUTO_COMPILE=0 GUILE_LOAD_COMPILED_PATH=$(BUILDDIR) \
	  $(GUILD) compile $(GUILDFLAGS) -o $@ $<

# A module is recompiled when a module it imports changes (Guile inlines
# across modules, so a stale import can leave stale code).  The
# dependencies come from the (gano ...) names each source mentions
# outside comments.
$(BUILDDIR)/deps.mk: $(MODULES)
	@mkdir -p $(@D)
	@for f in $(MODULES); do \
	  m=$$(basename $$f .scm); \
	  for d in $$(grep -v '^[[:space:]]*;' $$f | grep -o '(gano [a-z0-9-]*)' | sed 's/(gano \(.*\))/\1/' | sort -u); do \
	    if [ "$$d" != "$$m" ] && [ -f src/gano/$$d.scm ]; then \
	      echo "$(BUILDDIR)/gano/$$m.go: $(BUILDDIR)/gano/$$d.go"; \
	    fi; \
	  done; \
	done > $@

-include $(BUILDDIR)/deps.mk

# The suites load the modules compiled above; the test files themselves
# are auto-compiled into .cache/guile (see tools/guile-cache.sh).
check: all
	GUILE=$(GUILE) GUILE_LOAD_COMPILED_PATH=$(abspath $(BUILDDIR)) test/run-all.sh

# The sources are installed before the compiled modules so that each .go
# is newer than its .scm; otherwise Guile would think it stale.  The
# installed bin/gano is made from tools/gano.in, since the source-tree
# bin/gano finds the modules relative to itself.
install: all
	$(INSTALL) -d $(DESTDIR)$(guilesitedir)/gano $(DESTDIR)$(guileccachedir)/gano $(DESTDIR)$(bindir)
	$(INSTALL_DATA) $(MODULES) $(DESTDIR)$(guilesitedir)/gano
	$(INSTALL_DATA) $(OBJECTS) $(DESTDIR)$(guileccachedir)/gano
	sed -e 's|@GUILE@|$(GUILE)|g' \
	    -e 's|@guilesitedir@|$(guilesitedir)|g' \
	    -e 's|@guileccachedir@|$(guileccachedir)|g' \
	    tools/gano.in > $(BUILDDIR)/gano.sh
	$(INSTALL_SCRIPT) $(BUILDDIR)/gano.sh $(DESTDIR)$(bindir)/gano

uninstall:
	rm -f $(MODULES:src/gano/%=$(DESTDIR)$(guilesitedir)/gano/%)
	rm -f $(OBJECTS:$(BUILDDIR)/gano/%=$(DESTDIR)$(guileccachedir)/gano/%)
	rm -f $(DESTDIR)$(bindir)/gano
	-rmdir $(DESTDIR)$(guilesitedir)/gano $(DESTDIR)$(guileccachedir)/gano 2>/dev/null

dist: $(DISTDIR).tar.gz $(DISTDIR).zip

$(DISTDIR).tar.gz: $(DISTFILES)
	rm -rf $(DISTDIR)
	mkdir -p $(DISTDIR)
	tar cf - $(DISTFILES) | (cd $(DISTDIR) && tar xf -)
	tar czf $@ $(DISTDIR)
	rm -rf $(DISTDIR)

$(DISTDIR).zip: $(DISTFILES)
	rm -rf $(DISTDIR) $@
	mkdir -p $(DISTDIR)
	tar cf - $(DISTFILES) | (cd $(DISTDIR) && tar xf -)
	zip -qr $@ $(DISTDIR)
	rm -rf $(DISTDIR)

distcheck: $(DISTDIR).tar.gz
	rm -rf $(BUILDDIR)/distcheck
	mkdir -p $(BUILDDIR)/distcheck
	tar xzf $(DISTDIR).tar.gz -C $(BUILDDIR)/distcheck
	$(MAKE) -C $(BUILDDIR)/distcheck/$(DISTDIR) check
	rm -rf $(BUILDDIR)/distcheck
	@echo "$(DISTDIR).tar.gz is ready"

clean:
	rm -rf $(BUILDDIR) $(DISTDIR) $(DISTDIR).tar.gz $(DISTDIR).zip
