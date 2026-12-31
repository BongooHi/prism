# Entry points; the real work is in scripts/. IPA defaults to the first file in ipa/.
# Target Spotify version: 9.2.4 (override with TARGET_SPOTIFY_VERSION=... if needed).
TARGET_SPOTIFY_VERSION ?= 9.2.4
PRISM_BUILD_NUMBER ?= $(or $(GITHUB_RUN_NUMBER),local)
PRISM_GIT_SHA ?= $(or $(shell git rev-parse --short=7 HEAD 2>/dev/null),$(shell printf '%s' "$(GITHUB_SHA)" | cut -c1-7),unknown)
export TARGET_SPOTIFY_VERSION PRISM_BUILD_NUMBER PRISM_GIT_SHA
IPA ?= $(firstword $(wildcard ipa/*.ipa))

# What goes on the phone is the mod alone. FLEX is the inspector `make trees` reads the screens
# through, so it rides along only when it is asked for: make install FLEX=1. (A make target cannot
# take --flex; make would read that as an option of its own.)
FLEX ?= 0
FLEX_ARG := $(if $(filter 0,$(FLEX)),--no-flex,)

# A local install is renamed and re-iconed so it is told apart from the released app on the home
# screen.
DEV_NAME ?= Prism Dev
DEV_ICON ?= design/icons/prism-classic.png

.PHONY: build release install trees session log flags
build:    ## FLEX + Prism IPA into out/
	./scripts/pipeline.sh $(IPA)
release:  ## Prism only, no FLEX
	./scripts/pipeline.sh $(IPA) --no-flex
install:  ## build, sign with your certificate, push to the phone on USB (FLEX=1 to take FLEX too)
	./scripts/pipeline.sh $(IPA) --install $(FLEX_ARG) --name "$(DEV_NAME)" --icon "$(DEV_ICON)" -o out/Prism-dev.ipa
trees:    ## record per-screen view trees into trees/ (needs a FLEX build on the phone)
	./scripts/record-trees.py
session:  ## record clean trees screen by screen into trees/clean/, Enter per snapshot, n for the next screen (SCREENS="playlist artist" for some)
	./scripts/record-session.py $(SCREENS)
log:     ## stream the tweak's log lines from the phone
	./scripts/dump-log.sh
flags:    ## regenerate tweak/Sources/Shared/Flags/SGFlagList.m, Spotify's remote-config flags, from the IPA
	./scripts/extract-flags.py $(IPA)
