#!/usr/bin/env bats
# Tests for chezmoi-drift-check's `brew bundle cleanup` output parser, via the
# --parse-cleanup test hook (stdin → "<count>\t<space-joined names>"). No
# chezmoi or brew required.

load helpers

setup() {
    REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
    DRIFT_CHECK="$REPO_ROOT/dot_local/bin/executable_chezmoi-drift-check"
    ZSHRC="$REPO_ROOT/dot_zshrc"
    SHARED_PATHS="$REPO_ROOT/dot_local/lib/brewup-paths.sh"

    TMPHOME="$(mktemp -d)"
    export HOME="$TMPHOME/home"
    export XDG_CACHE_HOME="$TMPHOME/cache"
    mkdir -p "$HOME/.cache" "$XDG_CACHE_HOME/chezmoi-drift" "$TMPHOME/bin" "$TMPHOME/src"
    STATE="$XDG_CACHE_HOME/chezmoi-drift/state"
}

teardown() {
    rm -rf "$TMPHOME"
}

# Stub every binary a full run shells out to, and put them first on PATH.
# chezmoi is not optional: the script exits early without it, so an unstubbed
# run would exercise nothing and still pass. The brew stubs have to emit output
# the *parsers* accept rather than just an exit code — the counts are what the
# banner is composed from, so stubs that yield zeroes prove nothing.
#
# Nothing here touches the real machine: PATH is replaced, HOME and
# XDG_CACHE_HOME are temporary, and no stub runs a privileged command.
make_stubs() {
    printf 'brew "restic"\n' >"$TMPHOME/src/Brewfile.tmpl"

    cat >"$TMPHOME/bin/chezmoi" <<EOF
#!/bin/sh
# Records that it ran, so tests can assert the --brief fast path did not.
echo "\$@" >>"$TMPHOME/chezmoi-invoked"
case "\$1" in
    status) printf 'MM .zshrc\nMM .gitconfig\n' ;;
    source-path) printf '%s\n' "$TMPHOME/src" ;;
    execute-template) cat ;;
    *) exit 0 ;;
esac
EOF

    # 1 missing formula; 3 extras across two block headers.
    cat >"$TMPHOME/bin/brew" <<'EOF'
#!/bin/sh
case "$2" in
    check)
        printf 'Homebrew Bundle: foo needs to be installed\n'
        exit 1
        ;;
    cleanup)
        printf 'Would uninstall formulae:\nrestic\nWould uninstall casks:\nsteam\nobsidian\n'
        exit 1
        ;;
esac
exit 0
EOF

    # Audit protocol: "<ok>\t<bad>\t<skip>" — drift is always column 2.
    printf '#!/bin/sh\nprintf "10\\t2\\t0\\n"\n' >"$TMPHOME/bin/chezmoi-defaults-audit"
    printf '#!/bin/sh\nprintf "8\\t1\\t0\\n"\n' >"$TMPHOME/bin/chezmoi-security-audit"

    chmod +x "$TMPHOME/bin"/*
    export PATH="$TMPHOME/bin:/usr/bin:/bin"
}

# Stub only what --brief needs to get past its preconditions, so a test can
# prove the fast path never reached the expensive checks.
make_minimal_stubs() {
    cat >"$TMPHOME/bin/chezmoi" <<EOF
#!/bin/sh
echo "\$@" >>"$TMPHOME/chezmoi-invoked"
exit 0
EOF
    chmod +x "$TMPHOME/bin/chezmoi"
    export PATH="$TMPHOME/bin:/usr/bin:/bin"
}

# Extract the dot_zshrc banner block so it can be run in isolation. The anchor
# is a comment, so guard against it silently matching nothing — a zero-byte
# extraction would make every assertion below vacuously pass.
extract_banner_block() {
    sed -n '/^# chezmoi drift banner/,/^fi$/p' "$ZSHRC" >"$TMPHOME/banner.zsh"
    [ -s "$TMPHOME/banner.zsh" ]
    grep -q 'chezmoi:' "$TMPHOME/banner.zsh"
    # The block only runs if it can find the drift checker on PATH.
    printf '#!/bin/sh\nexit 0\n' >"$TMPHOME/bin/chezmoi-drift-check"
    chmod +x "$TMPHOME/bin/chezmoi-drift-check"
    export PATH="$TMPHOME/bin:/usr/bin:/bin"
}

# Stage a shared brewup-paths file that relocates every path away from its
# default. Any component that still hardcodes the default silently misses it,
# which is exactly the desync the sharing exists to prevent — so the tests
# below can assert on the relocated paths and mean it.
stage_relocated_paths() {
    mkdir -p "$HOME/.local/lib"
    cat >"$HOME/.local/lib/brewup-paths.sh" <<'EOF'
BREWUP_STAMP="$HOME/.cache/relocated-brewup.last"
BREWUP_FAIL="$HOME/.cache/relocated-brewup.failed"
BREWUP_LOG="$HOME/.cache/relocated-brewup.log"
BREWUP_LOCK="$HOME/.cache/relocated-brewup.lock"
EOF
}

# Extract the brewup path block together with brewup() itself. The two must be
# taken as a unit: the paths block is what sources the shared file, and the
# function reads the variables it leaves behind.
extract_brewup_block() {
    sed -n '/^# Homebrew maintenance paths/,/^}$/p' "$ZSHRC" >"$TMPHOME/brewup.zsh"
    [ -s "$TMPHOME/brewup.zsh" ]
    grep -q '^brewup()' "$TMPHOME/brewup.zsh"
}

# A brew stub whose `upgrade` fails, so brewup() takes its marker-writing path.
stub_failing_brew() {
    printf '#!/bin/sh\n[ "$1" = "upgrade" ] && exit 1\nexit 0\n' >"$TMPHOME/bin/brew"
    chmod +x "$TMPHOME/bin/brew"
}

@test "modern block output: counts package names, not header lines" {
    run "$DRIFT_CHECK" --parse-cleanup <<'EOF'
Would uninstall formulae:
restic
Would uninstall casks:
google-chrome
obsidian
steam
whatsapp
Run `brew bundle cleanup --force` to make these changes.
EOF
    [ "$status" -eq 0 ]
    [ "$output" = "$(printf '5\trestic google-chrome obsidian steam whatsapp')" ]
}

@test "modern block output: blank line ends a block, next header restarts" {
    run "$DRIFT_CHECK" --parse-cleanup <<'EOF'
Would uninstall formulae:
restic

Would uninstall casks:
obsidian
EOF
    [ "$status" -eq 0 ]
    [ "$output" = "$(printf '2\trestic obsidian')" ]
}

@test "legacy inline output still counts" {
    run "$DRIFT_CHECK" --parse-cleanup <<'EOF'
Would uninstall google-chrome
Would untap homebrew/cask-fonts
Would remove obsidian
EOF
    [ "$status" -eq 0 ]
    [ "$output" = "$(printf '3\tgoogle-chrome homebrew/cask-fonts obsidian')" ]
}

@test "cache-path cleanups are not packages" {
    run "$DRIFT_CHECK" --parse-cleanup <<'EOF'
Would remove: /Users/ed/Library/Caches/Homebrew/foo--1.2.3.tar.gz (1.2MB)
Would remove: /Users/ed/Library/Caches/Homebrew/bar--4.5.tar.gz (900KB)
EOF
    [ "$status" -eq 0 ]
    [ "$output" = "$(printf '0\t')" ]
}

@test "empty-directory sweeps are not packages" {
    # Real `brew bundle cleanup` output (2026-08): empty-directory lines have
    # `(` after "remove", slipping past the colon guard and yielding a phantom
    # package literally named "(empty" per line.
    run "$DRIFT_CHECK" --parse-cleanup <<'EOF'
Would `brew cleanup`:
Would remove: /Users/ed/Library/Caches/Homebrew/xz--5.8.3 (770.8KB)
Would remove: /Users/ed/Library/Caches/Homebrew/Cask/lulu--4.4.3.dmg (7.3MB)
Would remove (empty directory): /opt/homebrew/lib/gio/modules
Would remove (empty directory): /opt/homebrew/lib/gio
Run `brew bundle cleanup --force` to make these changes.
EOF
    [ "$status" -eq 0 ]
    [ "$output" = "$(printf '0\t')" ]
}

@test "mixed modern blocks and cache paths: only packages counted" {
    run "$DRIFT_CHECK" --parse-cleanup <<'EOF'
Would uninstall casks:
steam
whatsapp
Would remove: /Users/ed/Library/Caches/Homebrew/baz--2.0.tar.gz (3MB)
EOF
    [ "$status" -eq 0 ]
    [ "$output" = "$(printf '2\tsteam whatsapp')" ]
}

@test "empty input yields zero" {
    run "$DRIFT_CHECK" --parse-cleanup </dev/null
    [ "$status" -eq 0 ]
    [ "$output" = "$(printf '0\t')" ]
}

@test "full run writes the counts, the extra names, and the brewup signal" {
    # Behavioural replacement for the greps that used to pin `BREW_EXTRA_NAMES=%q`
    # and `BREWUP_FAILED=%s` in the source. Those passed while behaviour was
    # broken and failed on any harmless rename; this drives the real script and
    # reads the file it actually wrote.
    make_stubs
    run "$DRIFT_CHECK" --full --quiet
    [ "$status" -eq 1 ] # drift present

    # shellcheck disable=SC1090
    . "$STATE"
    [ "$HOME_DRIFT" -eq 2 ]
    [ "$BREW_MISSING" -eq 1 ]
    [ "$BREW_EXTRA" -eq 3 ]
    [ "$BREW_EXTRA_NAMES" = "restic steam obsidian" ]
    [ "$DEFAULTS_DRIFT" -eq 2 ]
    [ "$SECURITY_DRIFT" -eq 1 ]
    [ "$BREWUP_FAILED" -eq 0 ]
    [ "$HAD_ERROR" -eq 0 ]
}

@test "full run writes a drift_total consistent with the counts it wrote" {
    # The invariant that lets every consumer read drift_total instead of
    # re-summing. Asserted here rather than re-derived at runtime, which is
    # what would have kept the hand-written sums alive.
    make_stubs
    run "$DRIFT_CHECK" --full --quiet

    # shellcheck disable=SC1090
    . "$STATE"
    [ "$drift_total" -eq $((HOME_DRIFT + BREW_MISSING + BREW_EXTRA + DEFAULTS_DRIFT + SECURITY_DRIFT)) ]
    [ "$drift_total" -eq 9 ]
}

@test "full run composes the banner the shell used to build by hand" {
    # The banner must render byte-identically to dot_zshrc's old composition:
    # ' · ' separators, space-separated labels (not the 'home: 2' form used by
    # $summary), and 'brewup-failed' as a bare segment rather than a count.
    make_stubs
    printf '2026-08-14 09:00:00\n' >"$HOME/.cache/brewup.failed"
    run "$DRIFT_CHECK" --full --quiet

    # shellcheck disable=SC1090
    . "$STATE"
    [ "$banner" = "home 2 · brew-missing 1 · brew-extra 3 · defaults 2 · security 1 · brewup-failed" ]
    # brewup is a condition, not a quantity — it must not inflate the total.
    [ "$drift_total" -eq 9 ]
}

@test "a brew-side failure suppresses both brew counts, not just the failing probe's" {
    # Replays the 2026-09-07 incident: a formulae-API outage made `bundle
    # check` "succeed" with phantom "needs to be installed" lines while only
    # `cleanup` visibly failed. The three brew probes share one substrate, so
    # any failure among them must discard both brew counts — otherwise the
    # phantom brew-missing count is reported as trustworthy drift.
    make_stubs
    cat >"$TMPHOME/bin/brew" <<'EOF'
#!/bin/sh
case "$2" in
    check)
        printf 'Homebrew Bundle: foo needs to be installed\n'
        printf 'Homebrew Bundle: bar needs to be installed\n'
        printf 'Homebrew Bundle: baz needs to be installed\n'
        exit 1
        ;;
    cleanup)
        printf 'Error: Cannot download non-corrupt packages.json!\n'
        exit 1
        ;;
esac
exit 0
EOF
    chmod +x "$TMPHOME/bin/brew"

    run "$DRIFT_CHECK" --full --quiet
    [ "$status" -eq 2 ]

    # shellcheck disable=SC1090
    . "$STATE"
    [ "$HAD_ERROR" -eq 1 ]
    [ "$BREW_MISSING" -eq 0 ]
    [ "$BREW_EXTRA" -eq 0 ]
    # Untainted domains keep their counts: the taint must not spread.
    [ "$HOME_DRIFT" -eq 2 ]
    [[ "$banner" != *"brew-missing"* ]]
    [[ "$banner" == *"check-error"* ]]
    [[ "$summary" == *"brew bundle cleanup failed"* ]]
    [[ "$summary" == *"affected counts suppressed"* ]]
    [[ "$summary" != *"brew-missing"* ]]
}

@test "a check failure suppresses the extras count and names too" {
    # The taint runs both ways: a failed `bundle check` discards what a
    # "successful" cleanup dry-run reported, names included — chezmoi-fix's
    # brew-extra menu is built from BREW_EXTRA_NAMES and must not act on
    # names gathered from an unhealthy brew.
    make_stubs
    cat >"$TMPHOME/bin/brew" <<'EOF'
#!/bin/sh
case "$2" in
    check)
        printf 'Error: brew exploded\n'
        exit 1
        ;;
    cleanup)
        printf 'Would uninstall formulae:\nrestic\n'
        exit 0
        ;;
esac
exit 0
EOF
    chmod +x "$TMPHOME/bin/brew"

    run "$DRIFT_CHECK" --full --quiet
    [ "$status" -eq 2 ]

    # shellcheck disable=SC1090
    . "$STATE"
    [ "$HAD_ERROR" -eq 1 ]
    [ "$BREW_EXTRA" -eq 0 ]
    [ -z "$BREW_EXTRA_NAMES" ]
    [[ "$banner" != *"brew-extra"* ]]
    [[ "$summary" == *"brew bundle check failed"* ]]
}

@test "a clean full run writes an empty banner, not a missing one" {
    # The distinction the shell's fallback turns on: present-and-empty means
    # 'nothing to report', absent means 'this cache predates the field'.
    printf 'brew "restic"\n' >"$TMPHOME/src/Brewfile.tmpl"
    cat >"$TMPHOME/bin/chezmoi" <<EOF
#!/bin/sh
case "\$1" in
    status) exit 0 ;;
    source-path) printf '%s\n' "$TMPHOME/src" ;;
    execute-template) cat ;;
    *) exit 0 ;;
esac
EOF
    chmod +x "$TMPHOME/bin/chezmoi"
    export PATH="$TMPHOME/bin:/usr/bin:/bin"

    run "$DRIFT_CHECK" --full --quiet
    [ "$status" -eq 0 ]
    grep -q "^banner=''$" "$STATE"
    grep -q "^drift_total=0$" "$STATE"
}

@test "--brief reports the cached total without re-running any check" {
    make_minimal_stubs
    write_state home=2 brew_extra=5 summary='drift: home: 2, brew-extra: 5'

    run "$DRIFT_CHECK" --brief --quiet
    [ "$status" -eq 1 ] # drift_total is 7
    [ ! -f "$TMPHOME/chezmoi-invoked" ]
}

@test "--brief falls back to summing counts when drift_total is absent" {
    # A state file written before this field existed survives the 4h TTL, so
    # the fast path has to keep working against it.
    make_minimal_stubs
    write_state home=3 legacy=1 summary='drift: home: 3'
    ! grep -q '^drift_total=' "$STATE"

    run "$DRIFT_CHECK" --brief --quiet
    [ "$status" -eq 1 ]
    [ ! -f "$TMPHOME/chezmoi-invoked" ]
}

@test "--brief falls through to a full check once the cache goes stale" {
    # The other half of the cache-freshness contract. Without this, a broken
    # freshness test that answered "never fresh" would still pass the tests
    # above — which is exactly the state this script was in: `stat -f %m` runs
    # as GNU stat on a machine with coreutils ahead of /usr/bin on PATH, prints
    # filesystem info to stdout, exits 1, and left mtime as a value no numeric
    # guard would accept. The fast
    # path was unreachable and nothing said so.
    make_minimal_stubs
    write_state home=2
    touch -t 202001010000 "$STATE"

    run "$DRIFT_CHECK" --brief --quiet
    [ -f "$TMPHOME/chezmoi-invoked" ]
}

@test "--brief falls through to the full check when HAD_ERROR is non-numeric" {
    # HAD_ERROR feeds an arithmetic test on the fast path; before it joined
    # the numeric-validation conjunction, a corrupted value leaned on bash
    # coercion instead of falling through like every other field would.
    make_minimal_stubs
    # The cache is fresh (write_state just wrote it), so only the corrupted
    # field can force the fallthrough the assertion below observes.
    write_state home=2 error=garbage

    run "$DRIFT_CHECK" --brief --quiet
    [ -f "$TMPHOME/chezmoi-invoked" ]
}

@test "--brief exits clean on a cached zero total" {
    make_minimal_stubs
    write_state summary='drift: clean'

    run "$DRIFT_CHECK" --brief --quiet
    [ "$status" -eq 0 ]
}

@test "banner block prints the composed banner verbatim" {
    command -v zsh >/dev/null || skip "zsh not available"
    extract_banner_block
    write_state home=2 brew_extra=5 banner='home 2 · brew-extra 5'

    run zsh -c "source '$TMPHOME/banner.zsh'"
    [ "$status" -eq 0 ]
    [[ "$output" == *"chezmoi: home 2 · brew-extra 5 — run 'mac'"* ]]
}

@test "banner block recomposes from counts when the banner field is absent" {
    # The upgrade path: this is what every shell sees until the 4h TTL expires
    # and the first full run rewrites the cache. A blank banner here is a bug,
    # not a cosmetic issue.
    command -v zsh >/dev/null || skip "zsh not available"
    extract_banner_block
    write_state home=2 brew_extra=5 legacy=1

    run zsh -c "source '$TMPHOME/banner.zsh'"
    [ "$status" -eq 0 ]
    [[ "$output" == *"chezmoi: home 2 · brew-extra 5 — run 'mac'"* ]]
}

@test "a clean state prints the tip rather than a banner" {
    command -v zsh >/dev/null || skip "zsh not available"
    extract_banner_block
    write_state banner=''

    run zsh -c "source '$TMPHOME/banner.zsh'"
    [ "$status" -eq 0 ]
    [[ "$output" == *"tip:"* ]]
    [[ "$output" != *"chezmoi:"* ]]
}

@test "a present-but-empty banner wins over the raw counts" {
    # This is what makes the composed value authoritative, and the only case
    # where the set-test guard differs observably from `[[ -n $banner ]]`.
    # Under an emptiness test this fixture falls through to the legacy path and
    # prints "home 2" — the banner and the writer disagreeing in the same
    # shell, which is the failure this whole change exists to make impossible.
    #
    # The fixture is deliberately self-inconsistent: no real run produces it.
    # It is the discriminating input, and without it the guard is untested.
    command -v zsh >/dev/null || skip "zsh not available"
    extract_banner_block
    write_state home=2 banner=''

    run zsh -c "source '$TMPHOME/banner.zsh'"
    [ "$status" -eq 0 ]
    [[ "$output" != *"home 2"* ]]
    [[ "$output" == *"tip:"* ]]
}

@test "banner block leaks no state-file variables into the shell" {
    # The file is sourced straight into the interactive shell, so every field
    # it defines has to be cleaned up — including the two new ones.
    command -v zsh >/dev/null || skip "zsh not available"
    extract_banner_block
    write_state home=1 banner='home 1'

    # \${+parameters[x]} is the reliable set-test here: \${(P)+v} reports "set"
    # for an unset name, which would make this assertion vacuous.
    run zsh -c "source '$TMPHOME/banner.zsh'; for v in banner drift_total summary HOME_DRIFT CHECKED_AT; do
        (( \${+parameters[\$v]} )) && print \"LEAKED: \$v\"
    done; print DONE"
    [[ "$output" == *"DONE"* ]]
    [[ "$output" != *"LEAKED"* ]]
}

@test "banner reads the same state path the scripts write" {
    # dot_zshrc used to hardcode \$HOME/.cache while both scripts honoured
    # XDG_CACHE_HOME, so setting it made the banner read a file nothing wrote.
    command -v zsh >/dev/null || skip "zsh not available"
    extract_banner_block
    write_state home=4 banner='home 4'

    run zsh -c "source '$TMPHOME/banner.zsh'"
    [[ "$output" == *"home 4"* ]]
}

@test "the shared brewup paths file is sourceable by POSIX sh" {
    # It is sourced by a zsh startup file and two bash executables, so it may
    # use nothing beyond plain POSIX assignments.
    run sh -c ". '$SHARED_PATHS' >/dev/null; printf '%s\n' \"\$BREWUP_STAMP\" \"\$BREWUP_FAIL\" \"\$BREWUP_LOG\" \"\$BREWUP_LOCK\""
    [ "$status" -eq 0 ]
    [ "${lines[0]}" = "$HOME/.cache/brewup.last" ]
    [ "${lines[1]}" = "$HOME/.cache/brewup.failed" ]
    [ "${lines[2]}" = "$HOME/.cache/brewup.log" ]
    [ "${lines[3]}" = "$HOME/.cache/brewup.lock" ]
}

@test "shared brewup paths ignore XDG_CACHE_HOME" {
    # Deliberate asymmetry, not an oversight: the drift state file is XDG-aware
    # but the brewup files are not, because every writer hardcodes $HOME/.cache.
    # Honouring XDG here would point the readers at a path nothing ever writes.
    # $XDG_CACHE_HOME is already set to a directory that is not $HOME/.cache.
    [ "$XDG_CACHE_HOME" != "$HOME/.cache" ]
    run sh -c ". '$SHARED_PATHS' >/dev/null; printf '%s\n' \"\$BREWUP_FAIL\""
    [ "$output" = "$HOME/.cache/brewup.failed" ]
}

@test "a path edit in the shared file reaches the brewup writer" {
    # Replaces the grep that pinned the marker literal in three files. That
    # test could only prove the literals matched today; this one proves the
    # sharing holds, by moving the path and watching the writer follow.
    command -v zsh >/dev/null || skip "zsh not available"
    stage_relocated_paths
    extract_brewup_block
    stub_failing_brew

    run env PATH="$TMPHOME/bin:/usr/bin:/bin" zsh -c "source '$TMPHOME/brewup.zsh'; brewup"
    [ "$status" -ne 0 ]
    [ -f "$HOME/.cache/relocated-brewup.failed" ]
    [ ! -f "$HOME/.cache/brewup.failed" ]
}

@test "a path edit in the shared file reaches the drift-check reader" {
    stage_relocated_paths
    make_stubs
    printf '2026-08-14 09:00:00\n' >"$HOME/.cache/relocated-brewup.failed"

    run "$DRIFT_CHECK" --full --quiet
    # shellcheck disable=SC1090
    . "$STATE"
    [ "$BREWUP_FAILED" -eq 1 ]
    [[ "$banner" == *"brewup-failed"* ]]
}

@test "brewup paths fall back to their defaults when the shared file is absent" {
    # A fresh machine, or a $HOME mid-apply, has no shared file yet. Shell
    # startup must survive that, and the fallbacks must reproduce exactly what
    # the shared file would have said — the other readers' fallbacks are pinned
    # the same way by the marker tests that run without the file staged.
    command -v zsh >/dev/null || skip "zsh not available"
    [ ! -e "$HOME/.local/lib/brewup-paths.sh" ]
    extract_brewup_block

    run zsh -c "source '$TMPHOME/brewup.zsh'; printf '%s\n' \"\$BREWUP_STAMP\" \"\$BREWUP_FAIL\" \"\$BREWUP_LOG\" \"\$BREWUP_LOCK\""
    [ "$status" -eq 0 ]
    [ "${lines[0]}" = "$HOME/.cache/brewup.last" ]
    [ "${lines[1]}" = "$HOME/.cache/brewup.failed" ]
    [ "${lines[2]}" = "$HOME/.cache/brewup.log" ]
    [ "${lines[3]}" = "$HOME/.cache/brewup.lock" ]
}

@test "brewup daily stamp is written unconditionally" {
    # Regression guard. Stamping only inside the success branch turned any
    # persistent upgrade failure into one brewup per new shell instead of one
    # per day. Nothing may branch on brewup's exit status in the daily runner —
    # `if brewup; then` is the shape that made success-gated state possible.
    run bash -c "grep -c 'if brewup; then' '$ZSHRC'"
    [ "$output" = "0" ]
    run bash -c "grep -c 'date +%F >| \"\$BREWUP_STAMP\"' '$ZSHRC'"
    [ "$output" = "1" ]
}

@test "brewup owns its failure marker, not the daily runner" {
    # The marker must be set/cleared inside brewup() so that *any* invocation
    # updates it. While the daily runner owned it, a manual `brewup` could
    # neither clear a stale marker nor record a fresh failure — a successful
    # manual run left the banner reporting an already-fixed failure.
    run bash -c "sed -n '/^brewup()/,/^}/p' '$ZSHRC' | grep -c 'rm -f \"\$marker\"'"
    [ "$output" = "1" ]
    run bash -c "sed -n '/^brewup()/,/^}/p' '$ZSHRC' | grep -c '>| \"\$marker\"'"
    [ "$output" = "1" ]
}

@test "brewup sets the marker on failure and clears it on success" {
    # Behavioural counterpart to the grep guards above. Extracts brewup() and
    # runs it against a stubbed brew, so no real packages are touched.
    command -v zsh >/dev/null || skip "zsh not available"
    tmp="$(mktemp -d)"
    sed -n '/^brewup()/,/^}/p' "$ZSHRC" >"$tmp/brewup.zsh"
    mkdir -p "$tmp/bin"
    printf '#!/bin/sh\n[ "$1" = "upgrade" ] && [ "${FAIL_UPGRADE:-0}" = "1" ] && exit 1\nexit 0\n' \
        >"$tmp/bin/brew"
    chmod +x "$tmp/bin/brew"

    # A failing upgrade records the marker and returns non-zero.
    run env FAIL_UPGRADE=1 PATH="$tmp/bin:$PATH" BREWUP_FAIL="$tmp/marker" \
        zsh -c "source '$tmp/brewup.zsh'; brewup"
    [ "$status" -ne 0 ]
    [ -f "$tmp/marker" ]

    # A later successful run clears it. This is the case the daily-runner-owned
    # marker could never handle: a manual `brewup` left the stale marker in
    # place, so the banner kept reporting an already-fixed failure.
    run env FAIL_UPGRADE=0 PATH="$tmp/bin:$PATH" BREWUP_FAIL="$tmp/marker" \
        zsh -c "source '$tmp/brewup.zsh'; brewup"
    [ "$status" -eq 0 ]
    [ ! -f "$tmp/marker" ]

    rm -rf "$tmp"
}

@test "daily runner no longer touches the marker directly" {
    # Ownership is single-sited: the runner writes only the stamp.
    run bash -c "sed -n '/Auto-run brewup once per day/,\$p' '$ZSHRC' | grep -c 'BREWUP_FAIL\b'"
    [ "$output" = "0" ]
}

@test "brewup runs doctor and cleanup even when upgrade fails" {
    # The old `return 1` on upgrade failure skipped both. Assert the failure
    # path sets a return code rather than returning early.
    run bash -c "sed -n '/^brewup()/,/^}/p' '$ZSHRC' | grep -c 'return 1'"
    [ "$output" = "0" ]
    run bash -c "sed -n '/^brewup()/,/^}/p' '$ZSHRC' | grep -c 'command brew cleanup'"
    [ "$output" = "1" ]
}

# Extract brewup() alone, with a brew stub that records each subcommand and,
# during `upgrade`, whether the run lock exists at that moment. Callers must put
# $TMPHOME/bin first on PATH — an unstubbed brewup() would upgrade real packages.
stage_brewup_with_recording_brew() {
    sed -n '/^brewup()/,/^}/p' "$ZSHRC" >"$TMPHOME/brewup.zsh"
    grep -q '^brewup()' "$TMPHOME/brewup.zsh"
    cat >"$TMPHOME/bin/brew" <<EOF
#!/bin/sh
echo "\$1" >>"$TMPHOME/brew-calls"
if [ "\$1" = "upgrade" ]; then
    [ -d "$HOME/.cache/brewup.lock" ] && echo held >"$TMPHOME/lock-during-upgrade"
    [ "\${FAIL_UPGRADE:-0}" = "1" ] && exit 1
fi
exit 0
EOF
    chmod +x "$TMPHOME/bin/brew"
}

@test "brewup refuses to start while another run holds the lock" {
    # Two `brew upgrade` processes lock each other out of half the packages and
    # both report failure. The refused run must touch nothing: not brew, not the
    # other run's lock, and not the marker — it attempted no upgrade.
    command -v zsh >/dev/null || skip "zsh not available"
    stage_brewup_with_recording_brew
    mkdir "$HOME/.cache/brewup.lock"
    printf '2026-08-14 09:00:00\n' >"$HOME/.cache/brewup.failed"

    run env PATH="$TMPHOME/bin:/usr/bin:/bin" zsh -c "source '$TMPHOME/brewup.zsh'; brewup"
    [ "$status" -eq 75 ]
    [[ "$output" == *"another run is in progress"* ]]
    [ ! -e "$TMPHOME/brew-calls" ]
    [ -d "$HOME/.cache/brewup.lock" ]
    [ "$(cat "$HOME/.cache/brewup.failed")" = "2026-08-14 09:00:00" ]
}

@test "brewup holds the lock for its run and releases it afterwards" {
    command -v zsh >/dev/null || skip "zsh not available"
    stage_brewup_with_recording_brew

    run env PATH="$TMPHOME/bin:/usr/bin:/bin" zsh -c "source '$TMPHOME/brewup.zsh'; brewup"
    [ "$status" -eq 0 ]
    [ "$(cat "$TMPHOME/lock-during-upgrade")" = "held" ]
    [ ! -e "$HOME/.cache/brewup.lock" ]

    # A failed upgrade must release it too, or the next run is refused.
    run env FAIL_UPGRADE=1 PATH="$TMPHOME/bin:/usr/bin:/bin" zsh -c "source '$TMPHOME/brewup.zsh'; brewup"
    [ "$status" -ne 0 ]
    [ ! -e "$HOME/.cache/brewup.lock" ]
}

@test "brewup leaves alone a lock its caller already holds" {
    # The daily runner's side of the handoff: it owns the lock, so brewup()
    # must neither refuse to run nor release it early.
    command -v zsh >/dev/null || skip "zsh not available"
    stage_brewup_with_recording_brew
    mkdir "$HOME/.cache/brewup.lock"

    run env PATH="$TMPHOME/bin:/usr/bin:/bin" zsh -c "source '$TMPHOME/brewup.zsh'; _brewup_lock_held=1; brewup"
    [ "$status" -eq 0 ]
    grep -qx upgrade "$TMPHOME/brew-calls"
    [ -d "$HOME/.cache/brewup.lock" ]
}

# Write a zsh script that runs dot_zshrc's daily-runner block against a stubbed
# brewup() — or against the definition given as $2. The runner is disowned, so
# the script itself waits for the stamp — up to $1 tenths of a second — and
# nothing outlives it.
stage_daily_runner() {
    local brewup_def='brewup() { print ran; }'
    [ $# -ge 2 ] && brewup_def=$2
    sed -n '/^# Auto-run brewup once per day/,/^# Short aliases/p' "$ZSHRC" >"$TMPHOME/runner.zsh"
    grep -q 'BREWUP_STAMP' "$TMPHOME/runner.zsh"
    cat >"$TMPHOME/drive.zsh" <<EOF
BREWUP_STAMP='$HOME/.cache/brewup.last'
BREWUP_LOG='$HOME/.cache/brewup.log'
BREWUP_LOCK='$HOME/.cache/brewup.lock'
$brewup_def
source '$TMPHOME/runner.zsh'
for _ in {1..$1}; do [[ -f \$BREWUP_STAMP ]] && break; sleep 0.1; done
EOF
}

@test "daily runner is not locked out by its own lock" {
    # Both halves together: the runner takes the lock, then the real brewup()
    # must recognise it as its caller's and run, where a second taker is refused.
    command -v zsh >/dev/null || skip "zsh not available"
    command -v python3 >/dev/null || skip "python3 not available (needed for a pty)"
    stage_brewup_with_recording_brew
    stage_daily_runner 50 "PATH='$TMPHOME/bin:/usr/bin:/bin'; source '$TMPHOME/brewup.zsh'"

    run python3 -c 'import pty, sys; pty.spawn(sys.argv[1:])' zsh "$TMPHOME/drive.zsh" </dev/null
    [ "$status" -eq 0 ]
    [ "$(cat "$HOME/.cache/brewup.last")" = "$(date +%F)" ]
    grep -qx upgrade "$TMPHOME/brew-calls"
    [ "$(cat "$TMPHOME/lock-during-upgrade")" = "held" ]
    run grep -c 'another run is in progress' "$HOME/.cache/brewup.log"
    [ "$output" = "0" ]
}

@test "daily runner starts brewup from a shell on a terminal" {
    command -v zsh >/dev/null || skip "zsh not available"
    command -v python3 >/dev/null || skip "python3 not available (needed for a pty)"
    stage_daily_runner 50

    run python3 -c 'import pty, sys; pty.spawn(sys.argv[1:])' zsh "$TMPHOME/drive.zsh" </dev/null
    [ "$status" -eq 0 ]
    [ "$(cat "$HOME/.cache/brewup.last")" = "$(date +%F)" ]
    grep -q '^ran$' "$HOME/.cache/brewup.log"
}

@test "daily runner stays out of a shell with no terminal" {
    # The shell an IDE or its updater starts to read the environment. A run
    # begun there is killed with that app: brew upgrading JetBrains Toolbox
    # took down the brewup that Toolbox's own updater had started.
    command -v zsh >/dev/null || skip "zsh not available"
    stage_daily_runner 10

    run zsh "$TMPHOME/drive.zsh" </dev/null
    [ "$status" -eq 0 ]
    [ ! -e "$HOME/.cache/brewup.last" ]
    [ ! -e "$HOME/.cache/brewup.log" ]
    [ ! -e "$HOME/.cache/brewup.lock" ]
}

# ------------------------------------------------------------------------------
# Audit protocol — `<audit> --quiet` prints one "<ok>\t<bad>\t<skip>" line and
# exits 0/1/2; drift is column 2. Both audits reach the state file through
# audit_drift_count, so these drive the real script with a stubbed audit and
# read what it wrote. See docs/runbooks/recover-from-drift.md, "Audit
# protocol".
# ------------------------------------------------------------------------------

# stub_audit <tool> <body> — replace one audit stub with a shell body.
stub_audit() {
    printf '#!/bin/sh\n%s\n' "$2" >"$TMPHOME/bin/$1"
    chmod +x "$TMPHOME/bin/$1"
}

@test "audit protocol: both audits are read through column 2" {
    make_stubs
    stub_audit chezmoi-defaults-audit 'printf "3\t2\t1\n"'
    stub_audit chezmoi-security-audit 'printf "5\t4\t0\n"; exit 1'
    run "$DRIFT_CHECK" --full --quiet
    # shellcheck disable=SC1090
    . "$STATE"
    [ "$DEFAULTS_DRIFT" -eq 2 ]
    [ "$SECURITY_DRIFT" -eq 4 ]
    [ "$HAD_ERROR" -eq 0 ]
}

@test "audit protocol: exit 1 with a well-formed line is drift, not an error" {
    make_stubs
    stub_audit chezmoi-defaults-audit 'printf "0\t7\t0\n"; exit 1'
    run "$DRIFT_CHECK" --full --quiet
    # shellcheck disable=SC1090
    . "$STATE"
    [ "$DEFAULTS_DRIFT" -eq 7 ]
    [ "$HAD_ERROR" -eq 0 ]
    [[ "$summary" != *"audit failed"* ]]
}

@test "audit protocol: empty output is an error that names the audit" {
    make_stubs
    stub_audit chezmoi-security-audit 'exit 2'
    run "$DRIFT_CHECK" --full --quiet
    # shellcheck disable=SC1090
    . "$STATE"
    [ "$HAD_ERROR" -eq 1 ]
    [ "$SECURITY_DRIFT" -eq 0 ]
    [[ "$summary" == *"security audit failed"* ]]
    # The other audit is unaffected.
    [ "$DEFAULTS_DRIFT" -eq 2 ]
}

@test "audit protocol: garbled output is an error, not a silent zero" {
    # A number-shaped fragment inside garbage must not be read as drift.
    make_stubs
    stub_audit chezmoi-defaults-audit 'printf "Error: 5 things\t2\n"'
    run "$DRIFT_CHECK" --full --quiet
    # shellcheck disable=SC1090
    . "$STATE"
    [ "$HAD_ERROR" -eq 1 ]
    [ "$DEFAULTS_DRIFT" -eq 0 ]
    [[ "$summary" == *"defaults audit failed"* ]]
}

@test "audit protocol: more than one line is an error" {
    make_stubs
    stub_audit chezmoi-defaults-audit 'printf "3\t2\t1\nextra\n"'
    run "$DRIFT_CHECK" --full --quiet
    # shellcheck disable=SC1090
    . "$STATE"
    [ "$HAD_ERROR" -eq 1 ]
    [ "$DEFAULTS_DRIFT" -eq 0 ]
}

@test "audit protocol: an audit missing from PATH is skipped, not an error" {
    make_stubs
    /bin/rm -f "$TMPHOME/bin/chezmoi-security-audit"
    run "$DRIFT_CHECK" --full --quiet
    # shellcheck disable=SC1090
    . "$STATE"
    [ "$HAD_ERROR" -eq 0 ]
    [ "$SECURITY_DRIFT" -eq 0 ]
    [ "$DEFAULTS_DRIFT" -eq 2 ]
}
