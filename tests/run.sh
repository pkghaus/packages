#!/usr/bin/env bash
#
# The bump's decisions that are dangerous to get wrong and quiet when they are:
# what an upstream tag becomes as a Debian version, and what it refuses.
#
#   tests/run.sh
#
# Three habits of this file that shellcheck reads as mistakes, all deliberate.
# Each group runs in a subshell so its environment cannot leak into the next,
# hence the subshell-local assignment warnings. The fixtures are reached only
# through functions sourced from the script under test, which static analysis
# cannot follow. And the backticks in the expected markdown are code formatting,
# not command substitution.
# shellcheck disable=SC2016,SC2030,SC2031,SC2317,SC2329

set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
fail=0

# What stops this suite reporting success for work it did not do. Groups report
# failure by exit status, which catches an assertion that FAILS and says nothing
# about one that never RAN -- a group returning early, a renamed helper, a
# fixture that stopped being built. Without the count, a group that quietly
# stops asserting still prints "all tests passed".
#
# The count goes through a file because a variable incremented in a subshell
# never reaches this scope; traps reset in subshells, so the cleanup fires once.
# Update the number deliberately: that edit is someone noticing it moved.
EXPECTED_ASSERTIONS=272
TALLY="$(mktemp)"
trap 'rm -f "$TALLY"' EXIT

ok() { printf '  ok   %s\n' "$1"; echo ok >> "$TALLY"; }
no() { printf '  FAIL %s\n    %s\n' "$1" "$2"; fail=$((fail + 1)); echo no >> "$TALLY"; }

eq() { # label expected actual
    if [ "$2" = "$3" ]; then ok "$1"; else no "$1" "got [$3] want [$2]"; fi
}

echo "upstream bump"
(
    # shellcheck source=scripts/bump-upstream.sh
    . "$ROOT/scripts/bump-upstream.sh"

    # The fleet's tag schemes, verbatim. Every one of these is a real string
    # from a real package.conf; the mapping is what decides the Debian version.
    eq "a bare version is left alone"          "39.2.0"    "$(upstream_version 39.2.0)"
    eq "a letter inside a version survives"    "2.13.c.5"  "$(upstream_version 2.13.c.5)"
    eq "a leading v is stripped"               "1.0.5.2"   "$(upstream_version v1.0.5.2)"
    eq "a workspace prefix is stripped"        "0.24.2"    "$(upstream_version lychee-v0.24.2)"
    eq "a date-shaped version survives"        "2026.08.15" "$(upstream_version v2026.08.15)"
    eq "a SemVer pre-release takes a tilde"    "0.4.0~dev.52" "$(upstream_version v0.4.0-dev.52)"
    eq "only its first hyphen, which starts it" "1.0.0~alpha-1" "$(upstream_version v1.0.0-alpha-1)"
    eq "and the tilde survives a decoy HOME"   "0.4.0~dev.52" "$(HOME=/decoy upstream_version v0.4.0-dev.52)"

    work="$(mktemp -d)"
    make_pkg() { # dir source version format
        mkdir -p "$1/debian/source"
        printf '%s\n' "$4" > "$1/debian/source/format"
        printf 'UPSTREAM=https://github.com/x/y.git\nVERSION=v%s\n' "$3" > "$1/package.conf"
        printf '%s (%s-1) unstable; urgency=medium\n\n  * Previous\n\n -- pkg.haus archive <archive@pkg.haus>  Mon, 01 Jan 2001 00:00:00 +0000\n' \
            "$2" "$3" > "$1/debian/changelog"
    }

    make_pkg "$work/a" demo 1.0.0 "3.0 (quilt)"
    ( bump "$work/a" v1.1.0 >/dev/null 2>&1 )
    eq "package.conf takes the tag verbatim, not the stripped version" \
       "VERSION=v1.1.0" "$(grep '^VERSION=' "$work/a/package.conf")"
    eq "a new upstream version restarts the revision at 1" \
       "demo (1.1.0-1) unstable; urgency=medium" "$(head -1 "$work/a/debian/changelog")"

    # Regression: the entry was built through $(printf ...), which strips
    # trailing newlines, so the trailer was welded onto the previous entry's
    # first line, so the changelog does not parse past entry one.
    eq "the trailer is followed by a blank line, then the previous entry" \
       "" "$(sed -n '6p' "$work/a/debian/changelog")"
    eq "the previous entry survives intact" \
       "demo (1.0.0-1) unstable; urgency=medium" "$(sed -n '7p' "$work/a/debian/changelog")"

    # dpkg-source preserves an mtime older than SOURCE_DATE_EPOCH and clamps a
    # newer one down to it, so a file predating the changelog entry keeps its own
    # checkout mtime and that leg's source package stops matching the others'.
    # action-debian-build refuses the build for exactly that.
    #
    # `date -R` crossing a second boundary after the checkout leaves the tree in
    # that state: the entry truncates to whole seconds, so landing in the same
    # second leaves the files newer and landing in the next leaves every one of
    # them older. About one run in sixty, enough to take one leg of a three-leg
    # build while the other two, stamped a second earlier, pass.
    make_pkg "$work/mt" mt 1.0.0 "3.0 (quilt)"
    find "$work/mt" -exec touch {} +
    ( bump "$work/mt" v1.1.0 >/dev/null 2>&1 )
    mt_epoch="$(cd "$work/mt" && dpkg-parsechangelog -l debian/changelog -S Timestamp)"
    eq "no file under debian/ predates the entry the bump just wrote" \
       "0" "$(cd "$work/mt" && find debian ! -newermt "@$mt_epoch" -print | wc -l)"
    # One value, so every leg's dpkg-source clamps to the same thing.
    eq "the bump leaves a single mtime across the package" \
       "1" "$(find "$work/mt" -printf '%T@\n' | sort -u | wc -l)"

    # bump.yml parses this line for the new version, which fills the commit
    # message and the release tag. The shape is a contract, not just a log message.
    make_pkg "$work/e" fmt 1.0.0 "3.0 (quilt)"
    eq "the result line is '<source> <old> -> <new>'" \
       "fmt 1.0.0-1 -> 1.2.3-1" "$( ( bump "$work/e" v1.2.3 ) 2>/dev/null )"

    # The tag comes from upstream's API, and reaches sed's replacement, where
    # '&' means the whole match. Left unguarded this rewrote package.conf to
    # VERSION=v1VERSION=v1.02.
    # The & must sit in the part upstream_version strips, or dpkg rejects the
    # derived version first and the charset guard is never what refused it.
    # v&2.0.0 derives a valid 2.0.0, passes the comparison, and reaches sed.
    make_pkg "$work/amp" amp 1.0.0 "3.0 (quilt)"
    ( bump "$work/amp" 'v&2.0.0' >/dev/null 2>&1 )
    eq "a tag containing & is refused" "4" "$?"
    eq "the refused & tag left package.conf intact" \
       "VERSION=v1.0.0" "$(grep '^VERSION=' "$work/amp/package.conf")"

    make_pkg "$work/sp" sp 1.0.0 "3.0 (quilt)"
    ( bump "$work/sp" 'v1.0 rm -rf' >/dev/null 2>&1 )
    eq "a tag containing whitespace is refused" "4" "$?"

    # An epoch has no counterpart upstream; deriving a version from the tag
    # would drop it and read as a downgrade to apt.
    # Asserted on the message, not just the code: without the guard the version
    # comparison refuses it too, with the same 4 and a misleading reason.
    make_pkg "$work/ep" ep 1.0.0 "3.0 (quilt)"
    sed -i '1s/(1.0.0-1)/(1:1.0.0-1)/' "$work/ep/debian/changelog"
    ep_err="$( ( bump "$work/ep" v2.0.0 ) 2>&1 >/dev/null || true )"
    eq "a package with an epoch is refused, saying so" \
       "bump: ep carries an epoch (1:1.0.0-1); bump it by hand" "$ep_err"

    make_pkg "$work/b" native 2026.08.15 "3.0 (native)"
    ( bump "$work/b" v2026.09.01 >/dev/null 2>&1 )
    eq "a native package is refused" "4" "$?"

    make_pkg "$work/c" same 3.0.0 "3.0 (quilt)"
    ( bump "$work/c" v3.0.0 >/dev/null 2>&1 )
    eq "an unchanged version reports nothing to do" "3" "$?"

    make_pkg "$work/d" back 5.0.0 "3.0 (quilt)"
    ( bump "$work/d" v4.9.0 >/dev/null 2>&1 )
    eq "a downgrade is refused" "4" "$?"
    eq "a refused bump leaves package.conf untouched" \
       "VERSION=v5.0.0" "$(grep '^VERSION=' "$work/d/package.conf")"

    # A pre-release upstream: package.conf keeps upstream's hyphen, the
    # changelog Debian's tilde. Both sides of the plain release are covered,
    # because that is where the two spellings sort differently.
    make_pre() { # dir tag debian-upstream
        make_pkg "$1" pre 0 "3.0 (quilt)"
        printf 'UPSTREAM=https://github.com/x/y.git\nVERSION=%s\n' "$2" > "$1/package.conf"
        sed -i "1s/(0-1)/($3-1)/" "$1/debian/changelog"
    }
    make_pre "$work/p1" v0.4.0-dev.51 0.4.0~dev.51
    eq "a pre-release bumps to the next pre-release" \
       "pre 0.4.0~dev.51-1 -> 0.4.0~dev.52-1" "$( ( bump "$work/p1" v0.4.0-dev.52 ) 2>/dev/null )"
    eq "  and package.conf takes upstream's tag verbatim" \
       "VERSION=v0.4.0-dev.52" "$(grep '^VERSION=' "$work/p1/package.conf")"
    make_pre "$work/p2" v0.4.0-dev.52 0.4.0~dev.52
    eq "the release a pre-release precedes is an upgrade" \
       "pre 0.4.0~dev.52-1 -> 0.4.0-1" "$( ( bump "$work/p2" v0.4.0 ) 2>/dev/null )"
    make_pre "$work/p3" v0.4.0-dev.52 0.4.0~dev.52
    ( bump "$work/p3" v0.4.0-dev.52 >/dev/null 2>&1 )
    eq "an unchanged pre-release reports nothing to do" "3" "$?"
    make_pkg "$work/p4" pre 0.4.0 "3.0 (quilt)"
    ( bump "$work/p4" v0.4.0-dev.53 >/dev/null 2>&1 )
    eq "a pre-release after its own release is refused" "4" "$?"
    for t in v1.0.0-testing.1 v1.0.0-haus.2; do
        make_pkg "$work/q" pre 0.9.0 "3.0 (quilt)"
        ( bump "$work/q" "$t" >/dev/null 2>&1 )
        eq "a pre-release spelled like a suite qualifier is refused ($t)" "4" "$?"
        rm -rf "$work/q"
    done

    rm -rf "$work"
    exit $((fail > 0))
) || fail=$((fail + 1))

echo "bump plan"
(
    # shellcheck source=scripts/plan-bumps.sh
    . "$ROOT/scripts/plan-bumps.sh"

    work="$(mktemp -d)"
    mk() { # dir version [format]
        mkdir -p "$work/$1/debian/source"
        printf '%s\n' "${3:-3.0 (quilt)}" > "$work/$1/debian/source/format"
        printf 'UPSTREAM=https://github.com/x/%s.git\nVERSION=%s\n' "$1" "$2" > "$work/$1/package.conf"
    }
    mk behind v1.0.0
    mk current v2.0.0
    mk native 2026.08.15 "3.0 (native)"
    printf 'behind\ncurrent\nnative\n' > "$work/packages.txt"

    # The upstream is stubbed, so this exercises the plan's own decisions and
    # nothing else. Overriding after the source is the point of the guard.
    latest_tag() { case "$1" in x/behind) echo v1.1.0 ;; x/current) echo v2.0.0 ;; *) echo v9 ;; esac; }
    ROOT="$work"; PACKAGES_FILE="$work/packages.txt"

    out="$(plan)"

    # The regression this exists for: deleting the row append while rewriting
    # the check above it leaves the plan detecting drift and emitting nothing.
    # That runs green for as long as
    # every package happened to be current, and an empty plan is
    # indistinguishable from a correct one until something is actually behind.
    eq "a package behind upstream produces a row" \
       '[{"package":"behind","tag":"v1.1.0"}]' "$out"

    mk behind v1.1.0
    eq "nothing behind produces an empty array" "[]" "$(plan)"

    # A package the plan could not check is not a current one. It stays out of
    # the matrix and goes on the skipped list, which the dashboard renders.
    # lost fails with upstream.sh's one-line cause; mute, checked right after,
    # fails without one and must not inherit lost's.
    mk lost v1.0.0
    mk mute v1.0.0
    printf 'behind\ncurrent\nlost\nmute\nghost\n' > "$work/packages.txt"
    latest_tag() { case "$1" in x/behind) echo v1.2.0 ;; x/current) echo v2.0.0 ;;
        x/lost) echo 'codeberg.org did not resolve' > "$UPSTREAM_CAUSE_FILE"; return 1 ;;
        x/mute) return 1 ;; *) echo v9 ;; esac; }
    eq "a failed lookup stays out of the matrix" '[{"package":"behind","tag":"v1.2.0"}]' \
       "$(plan "$work/skipped.json" 2>/dev/null)"
    eq "  and is on the skipped list with its cause, as is a missing directory" \
       '[{"package":"lost","reason":"codeberg.org did not resolve"},{"package":"mute","reason":"upstream lookup failed for github.com/x/mute"},{"package":"ghost","reason":"no package.conf"}]' \
       "$(cat "$work/skipped.json")"
    eq "  and is still logged" "1" \
       "$(plan 2>&1 >/dev/null | grep -c '^SKIP lost: codeberg.org did not resolve$')"

    # Rewritten every run: a stale list would keep naming a package that is fine.
    printf 'behind\ncurrent\n' > "$work/packages.txt"
    plan "$work/skipped.json" >/dev/null 2>&1
    eq "nothing skipped writes an empty list" "[]" "$(cat "$work/skipped.json")"

    rm -rf "$work"
    exit $((fail > 0))
) || fail=$((fail + 1))

echo "upstream lookup: absent and unreachable are different answers"
(
    # api() and the real latest_tag had no coverage at all: the plan tests
    # override latest_tag wholesale. These drive both through stubbed CLIs, so
    # they are offline and deterministic.
    bin="$(mktemp -d)"; log="$bin/asked"; : > "$log"
    export PATH="$bin:$PATH" API_BASE="http://127.0.0.1:1"
    # One attempt, so the transient cases below answer immediately. The retry
    # has its own group; here it would only add six seconds of sleeping per
    # failing lookup, of which this group has nine. Same reasoning as
    # action-debian-build lowering CLONE_ATTEMPTS in its retry test.
    export UPSTREAM_ATTEMPTS=1
    unset GH_TOKEN GITHUB_TOKEN
    # The one-line cause the dashboard shows. Emptied before each check of it.
    export UPSTREAM_CAUSE_FILE="$bin/cause"

    # A gh that logs what it was asked and answers per-path. Reproduces the
    # shape captured from the real one: the error JSON on STDOUT, the message
    # on stderr, non-zero exit.
    cat > "$bin/gh" <<'FAKE'
#!/bin/sh
printf '%s\n' "$*" >> "$ASKED"
case "$*" in
  *"$GH_404_PATH"*)
      printf '{"message":"Not Found","status":"404"}'
      echo 'gh: Not Found (HTTP 404)' >&2
      exit 1 ;;
  *"$GH_FAIL_PATH"*)
      printf '{"message":"Server Error"}'
      echo 'gh: Internal Server Error (HTTP 502)' >&2
      exit 1 ;;
esac
printf '%s' "$GH_BODY"
FAKE
    chmod +x "$bin/gh"
    export ASKED="$log"

    # A curl that answers per the env, matching the contract the real call
    # relies on: the body, a newline, then the HTTP status appended by
    # -w '\n%{http_code}'. The suite had no curl stub at all, so the entire
    # non-gh branch was only ever exercised by pointing API_BASE at a dead
    # port -- which tests the failure path and nothing else.
    # It also logs any Authorization header, and with CURL_REJECT_AUTH=1 answers
    # one with 401, which is what codeberg.org does with a GitHub token.
    # CURL_FAIL=<exit code> fails the transfer the way real curl -sS does,
    # message and all (captured live; 6 from codeberg.org on 2026-11-18).
    cat > "$bin/curl" <<'FAKE'
#!/bin/sh
auth=no
for a in "$@"; do case "$a" in http*) url="$a" ;; Authorization:*) auth=yes ;; esac; done
printf '%s\n' "curl $url" >> "$ASKED"
[ "$auth" = yes ] && printf '%s\n' "auth $url" >> "$ASKED"
if [ -n "${CURL_FAIL:-}" ]; then
    h="${url#*://}"; h="${h%%[:/]*}"
    case "$CURL_FAIL" in
      6)  echo "curl: (6) Could not resolve host: $h" >&2 ;;
      7)  echo "curl: (7) Failed to connect to $h:1 after 0 ms: Could not connect to server" >&2 ;;
      28) echo "curl: (28) Connection timed out after 10001 milliseconds" >&2 ;;
      *)  echo "curl: ($CURL_FAIL) other" >&2 ;;
    esac
    printf '\n000'
    exit "$CURL_FAIL"
fi
if [ "$auth" = yes ] && [ "${CURL_REJECT_AUTH:-0}" = 1 ]; then
    printf '%s\n%s' '{"message":"invalid token"}' 401
    exit 0
fi
printf '%s\n%s' "${CURL_BODY:-}" "${CURL_STATUS:-200}"
exit 0
FAKE
    chmod +x "$bin/curl"

    cat > "$bin/git" <<'FAKE'
#!/bin/sh
printf '%s\n' "ls-remote $*" >> "$ASKED"
case "$1" in
  ls-remote)
      [ "${GIT_FAIL:-0}" = 1 ] && { echo 'fatal: repository not found' >&2; exit 128; }
      printf '%s' "$GIT_REFS"
      exit 0 ;;
esac
exec /usr/bin/git "$@"
FAKE
    chmod +x "$bin/git"
    export GIT_REFS GIT_FAIL

    # shellcheck source=scripts/upstream.sh
    . "$ROOT/scripts/upstream.sh"

    # --- api() tells the three outcomes apart -----------------------------
    GH_404_PATH="releases/latest" GH_FAIL_PATH="__none__" GH_BODY=''
    export GH_404_PATH GH_FAIL_PATH GH_BODY
    out="$(api "repos/x/y/releases/latest")" && rc=0 || rc=$?
    eq "a 404 is exit 3, not a generic failure" "3" "$rc"
    eq "and the error document is NOT passed off as a body" "" "$out"
    : > "$UPSTREAM_CAUSE_FILE"
    eq "  and logs nothing: absent is an answer" "" \
       "$(api "repos/x/y/releases/latest" 2>&1 >/dev/null)"
    eq "  and writes no cause" "" "$(cat "$UPSTREAM_CAUSE_FILE")"

    GH_404_PATH="__none__" GH_FAIL_PATH="releases/latest"
    out="$(api "repos/x/y/releases/latest")" && rc=0 || rc=$?
    eq "a 502 is exit 1, distinct from absent" "1" "$rc"
    eq "and it leaks no body either" "" "$out"
    eq "  and the log has gh's error" "1" \
       "$(api "repos/x/y/releases/latest" 2>&1 >/dev/null | grep -c '^gh: Internal Server Error (HTTP 502)$')"
    eq "  and the cause is one line" "github.com: Internal Server Error (HTTP 502)" \
       "$(cat "$UPSTREAM_CAUSE_FILE")"

    GH_404_PATH="__none__" GH_FAIL_PATH="__none__" GH_BODY='{"tag_name":"v3.2.1"}'
    out="$(api "repos/x/y/releases/latest")" && rc=0 || rc=$?
    eq "a success is exit 0 with the body" "0" "$rc"
    eq "  and the body is the response" '{"tag_name":"v3.2.1"}' "$out"

    # --- latest_tag acts on the distinction -------------------------------
    GH_404_PATH="__none__" GH_FAIL_PATH="__none__" GH_BODY='{"tag_name":"v3.2.1"}'
    eq "a released project resolves from releases/latest" "v3.2.1" "$(latest_tag x/y)"

    # No releases: falling back to the tag list is correct and permanent.
    # The list comes from ls-remote, not the API, so the fixture is refs.
    : > "$log"
    GH_404_PATH="releases/latest" GH_FAIL_PATH="__none__"
    GIT_FAIL=0
    GIT_REFS="$(printf 'a\trefs/tags/v0.8.2\nb\trefs/tags/v0.9.0\nc\trefs/tags/v0.8.10\n')"
    eq "a project with no releases resolves from the tag list" "v0.9.0" "$(latest_tag x/y)"
    eq "  and the tag list WAS consulted" "1" "$(grep -c 'ls-remote' "$log")"

    # THE POINT: unreachable must not be answered from the tag list.
    : > "$log"
    GH_404_PATH="__none__" GH_FAIL_PATH="releases/latest"
    GIT_FAIL=0 GIT_REFS="$(printf 'a\trefs/tags/v0.0.1\n')"
    out="$(latest_tag x/y 2>/dev/null)" && rc=0 || rc=$?
    eq "an unreachable releases endpoint fails" "1" "$rc"
    eq "  and answers nothing" "" "$out"
    eq "  and never consults the tag list" "0" "$(grep -c 'ls-remote' "$log")"

    # --- the tag list comes from ls-remote, so it cannot be truncated -----
    # A git that answers ls-remote from a fixture. The API fallback it replaced
    # took one 100-item page of an endpoint that documents no ordering.
    GH_404_PATH="releases/latest" GH_FAIL_PATH="__none__"

    # 120 tags, and the newest is the LAST line -- the position a 100-item
    # first page would cut off. A fallback that reads one page cannot pass this.
    # Built with seq/awk, not a shell loop appending $(printf ...): command
    # substitution strips trailing newlines, so that concatenates all 120 refs
    # onto ONE line and awk sees a single unparseable record.
    refs="$(seq 1 119 | awk '{print "aaaa\trefs/tags/v1.0." $1}'
            printf 'bbbb\trefs/tags/v9.9.9\n')"
    GIT_FAIL=0 GIT_REFS="$refs"
    eq "the fixture really has 120 lines" "120" "$(printf '%s\n' "$refs" | wc -l)"
    eq "the newest tag is found past the old 100-item page" "v9.9.9" "$(latest_tag x/y)"

    # --- a second forge --------------------------------------------------
    # Codeberg runs Forgejo. gh cannot speak to it, so the gh stub must NOT be
    # consulted, and both the API base and the clone URL have to follow the
    # host. Verified against the real service: ziglang/zig has no
    # releases (404, resolves through the tag list) and fairyglade/ly answers
    # 200 with tag_name v1.4.1.
    # API_BASE unset here so forge_api_base supplies the real Codeberg base and
    # the assertion below can see it; the curl stub answers, so nothing leaves
    # the machine.
    : > "$log"
    ( unset API_BASE
      GIT_FAIL=0 GIT_REFS="$(printf 'a\trefs/tags/0.15.2\nb\trefs/tags/0.16.0\n')"
      export GIT_FAIL GIT_REFS
      # 404: zig publishes tags and no releases, so the tag list is the answer.
      eq "a Codeberg project with no releases resolves from its tag list" "0.16.0" \
         "$(CURL_STATUS=404 CURL_BODY='{"tag_name":"v0.0.0-should-not-be-used"}' \
            latest_tag ziglang/zig codeberg.org)"
      eq "  gh was NOT asked (it speaks GitHub only)" "0" "$(grep -c '^repos/' "$log")"
      eq "  the API call went to the Forgejo base" "1" \
         "$(grep -c 'curl https://codeberg.org/api/v1/repos/ziglang/zig/releases/latest' "$log")"
      eq "  the clone URL followed the host" "1" \
         "$(grep -c 'ls-remote --tags https://codeberg.org/ziglang/zig' "$log")"

      # CI always has GH_TOKEN set, which every group here unsets. Sent to
      # Codeberg, the 401 read as "could not ask" and zig was skipped every run.
      : > "$log"
      eq "a Codeberg lookup with GH_TOKEN set still resolves" "0.16.0" \
         "$(GH_TOKEN=ghs_test CURL_REJECT_AUTH=1 CURL_STATUS=404 \
            latest_tag ziglang/zig codeberg.org 2>/dev/null)"
      eq "  and sent Codeberg no token" "0" "$(grep -c '^auth ' "$log")"

      # And a Codeberg project that DOES publish releases resolves from them,
      # without touching the tag list. fairyglade/ly answers exactly this.
      : > "$log"
      out="$(CURL_STATUS=200 CURL_BODY='{"tag_name":"v1.4.1"}' latest_tag fairyglade/ly codeberg.org)"
      eq "a Codeberg release resolves from releases/latest" "v1.4.1" "$out"
      eq "  and the tag list was not consulted" "0" "$(grep -c 'ls-remote' "$log")"
    )

    # --- GitLab -----------------------------------------------------------
    # Not GitHub-shaped: the project is one URL-encoded path segment and the
    # newest release is releases/permalink/latest. Answers captured 2026-12-19:
    # gitlab-org/gitlab-runner 200 tag_name v19.5.6, gnachman/iterm2 (no
    # releases) 404 {"message":"404 Not Found"}, WhyNotHugo/darkman (Releases
    # not public) 403 {"message":"403 Forbidden"}.
    : > "$log"
    ( unset API_BASE
      GIT_FAIL=0 GIT_REFS="$(printf 'a\trefs/tags/v2.3.0\nb\trefs/tags/v2.3.1\n')"
      export GIT_FAIL GIT_REFS

      out="$(CURL_STATUS=200 CURL_BODY='{"tag_name":"v19.5.6"}' \
             latest_tag gitlab-org/gitlab-runner gitlab.com)"
      eq "a GitLab release resolves from releases/permalink/latest" "v19.5.6" "$out"
      eq "  the API call went to the GitLab base, project path encoded" "1" \
         "$(grep -c 'curl https://gitlab.com/api/v4/projects/gitlab-org%2Fgitlab-runner/releases/permalink/latest' "$log")"
      eq "  gh was NOT asked (it speaks GitHub only)" "0" "$(grep -c '^api ' "$log")"
      eq "  and the tag list was not consulted" "0" "$(grep -c 'ls-remote' "$log")"

      : > "$log"
      eq "a GitLab project with no releases resolves from its tag list" "v2.3.1" \
         "$(CURL_STATUS=404 CURL_BODY='{"message":"404 Not Found"}' \
            latest_tag gnachman/iterm2 gitlab.com)"
      eq "  the clone URL followed the host" "1" \
         "$(grep -c 'ls-remote --tags https://gitlab.com/gnachman/iterm2' "$log")"

      : > "$log"; : > "$UPSTREAM_CAUSE_FILE"
      eq "a GitLab project whose Releases are not public resolves from its tag list" "v2.3.1" \
         "$(CURL_STATUS=403 CURL_BODY='{"message":"403 Forbidden"}' \
            latest_tag WhyNotHugo/darkman gitlab.com)"
      eq "  and writes no cause: it is an answer" "" "$(cat "$UPSTREAM_CAUSE_FILE")"

      # Only GitLab's own refusal means that. A challenge page in front of the
      # API is a 403 too, and reading it as "no releases" would let the tag
      # list answer a question the releases endpoint was never asked.
      : > "$log"; : > "$UPSTREAM_CAUSE_FILE"
      out="$(CURL_STATUS=403 CURL_BODY='<!DOCTYPE html><title>Just a moment...</title>' \
             latest_tag WhyNotHugo/darkman gitlab.com 2>/dev/null)" && rc=0 || rc=$?
      eq "any other GitLab 403 is a failure, not an absence" "1" "$rc"
      eq "  and yields no tag" "" "$out"
      eq "  and the tag list was not consulted" "0" "$(grep -c 'ls-remote' "$log")"
      eq "  and the cause names the status" "gitlab.com answered HTTP 403" \
         "$(cat "$UPSTREAM_CAUSE_FILE")"

      # Codeberg's lesson: CI's GitHub token must not travel to another forge.
      : > "$log"
      eq "a GitLab lookup with GH_TOKEN set still resolves" "v2.3.1" \
         "$(GH_TOKEN=ghs_test CURL_STATUS=404 CURL_BODY='{"message":"404 Not Found"}' \
            latest_tag gnachman/iterm2 gitlab.com 2>/dev/null)"
      eq "  and sent GitLab no token" "0" "$(grep -c '^auth ' "$log")"

      # A 404 for a project that does not exist is still absent here, as on the
      # other forges; ls-remote is what then fails, and says so.
      : > "$UPSTREAM_CAUSE_FILE"
      out="$(GIT_FAIL=1 CURL_STATUS=404 CURL_BODY='{"message":"404 Project Not Found"}' \
             latest_tag no-such/project gitlab.com 2>/dev/null)" && rc=0 || rc=$?
      eq "a GitLab project that does not exist fails at the tag list" "1" "$rc"
      eq "  and the cause says so" "could not read the tag list from gitlab.com" \
         "$(cat "$UPSTREAM_CAUSE_FILE")"
    )

    # The default is unchanged, which is what keeps every existing caller and
    # every test above honest.
    : > "$log"
    GH_404_PATH="releases/latest" GH_FAIL_PATH="__none__"
    latest_tag x/y >/dev/null 2>&1 || true
    eq "an omitted host still means github.com" "1" \
        "$(grep -c 'ls-remote --tags https://github.com/x/y' "$log")"

    # An unknown forge must refuse rather than fall back to GitHub's API: a
    # wrong base URL 404s on every path, and this file reads 404 as "absent",
    # which would report a real package as having no upstream release at all.
    out="$(forge_api_base git.example.invalid 2>/dev/null)" && rc=0 || rc=$?
    eq "an unknown forge is a failure, not a guess" "1" "$rc"
    eq "  and the cause names the host" "unknown forge host git.example.invalid" \
       "$(cat "$UPSTREAM_CAUSE_FILE")"
    eq "  and yields no base URL" "" "$out"

    eq "github.com maps to the API host" "https://api.github.com" "$(forge_api_base github.com)"
    eq "codeberg.org maps to its Forgejo base" "https://codeberg.org/api/v1" "$(forge_api_base codeberg.org)"
    eq "gitlab.com maps to its API base" "https://gitlab.com/api/v4" "$(forge_api_base gitlab.com)"

    # Peel lines are the dereferenced commits of annotated tags. Left in they
    # duplicate every annotated tag, and `v2.0.0^{}` sorts above `v2.0.0`.
    GIT_REFS="$(printf 'aaaa\trefs/tags/v1.0.0\nbbbb\trefs/tags/v2.0.0\ncccc\trefs/tags/v2.0.0^{}\n')"
    eq "a peel line is not mistaken for a tag" "v2.0.0" "$(latest_tag x/y)"

    # Version ordering, not lexicographic: v0.10.0 is newer than v0.9.0.
    GIT_REFS="$(printf 'aaaa\trefs/tags/v0.9.0\nbbbb\trefs/tags/v0.10.0\n')"
    eq "tags sort by version, not as text" "v0.10.0" "$(latest_tag x/y)"

    # A read failure is a refusal, and it says so.
    : > "$log"
    GIT_FAIL=1
    err="$(latest_tag x/y 2>&1 >/dev/null)" && rc=0 || rc=$?
    eq "an unreadable tag list fails" "1" "$rc"
    eq "  and names the cause" "1" "$(printf '%s' "$err" | grep -c 'cannot read the tag list')"
    eq "  and the log has git's error" "1" "$(printf '%s' "$err" | grep -c '^fatal: repository not found$')"
    eq "  and the cause is one line" "could not read the tag list from github.com" \
       "$(cat "$UPSTREAM_CAUSE_FILE")"

    # No tags at all is unresolvable, but NOT a read failure -- different
    # states, and conflating them is the bug this file keeps being about.
    GIT_FAIL=0 GIT_REFS=""
    err="$(latest_tag x/y 2>&1 >/dev/null)" && rc=0 || rc=$?
    eq "a project with no tags is unresolvable" "1" "$rc"
    eq "  and is not reported as a read failure" "0" \
       "$(printf '%s' "$err" | grep -c 'cannot read')"
    eq "  and the cause says what is missing" "github.com/x/y has no release or tag" \
       "$(cat "$UPSTREAM_CAUSE_FILE")"

    # And the API is not consulted for tags any more.
    : > "$log"
    GIT_FAIL=0 GIT_REFS="$(printf 'aaaa\trefs/tags/v1.0.0\n')"
    latest_tag x/y >/dev/null
    eq "the tags API is no longer called" "0" "$(grep -c 'tags?per_page' "$log")"
    eq "  and ls-remote is" "1" "$(grep -c 'ls-remote' "$log")"

    # --- and the curl path ------------------------------------------------
    # PATH is narrowed to the stub directory alone, not merely emptied of the
    # gh stub: `command -v gh` finds the REAL gh in /usr/bin otherwise, and the
    # curl branch is never reached -- these assertions would then pass against
    # live GitHub 404s without touching the code under test.
    #
    # The curl branch needs only builtins plus curl, so a one-entry PATH is
    # enough.
    rm -f "$bin/gh"
    eq "the real gh is out of reach for these" "" \
       "$(PATH="$bin" command -v gh || true)"

    export CURL_BODY CURL_STATUS CURL_FAIL
    CURL_BODY='{"message":"Not Found"}' CURL_STATUS=404
    out="$(PATH="$bin" api "repos/x/y/releases/latest")" && rc=0 || rc=$?
    eq "curl path: 404 is exit 3" "3" "$rc"
    eq "curl path: no body on a 404" "" "$out"

    : > "$UPSTREAM_CAUSE_FILE"
    eq "curl path: a 404 logs nothing" "" \
       "$(PATH="$bin" api "repos/x/y/releases/latest" 2>&1 >/dev/null)"
    eq "  and writes no cause" "" "$(cat "$UPSTREAM_CAUSE_FILE")"

    CURL_BODY='{"message":"boom"}' CURL_STATUS=500
    out="$(PATH="$bin" api "repos/x/y/releases/latest")" && rc=0 || rc=$?
    eq "curl path: 500 is exit 1" "1" "$rc"
    eq "  and the log has the URL, status and body" "1" \
       "$(PATH="$bin" api "repos/x/y/releases/latest" 2>&1 >/dev/null \
          | grep -c '^upstream GET http://127.0.0.1:1/repos/x/y/releases/latest: HTTP 500: {"message":"boom"}$')"
    eq "  and the cause is one line" "github.com answered HTTP 500" "$(cat "$UPSTREAM_CAUSE_FILE")"

    # A transport failure (curl exit 6) is a refusal, not "no releases": it
    # must not reach the tag-list fallback. The status and body are a valid
    # release, so only CURL_FAIL can account for the refusal.
    CURL_BODY='{"tag_name":"v9.9.9"}' CURL_STATUS=200 CURL_FAIL=6
    out="$(PATH="$bin" api "repos/x/y/releases/latest")" && rc=0 || rc=$?
    eq "curl path: a transport failure is exit 1" "1" "$rc"
    : > "$log"
    err="$(PATH="$bin" latest_tag x/y 2>&1 >/dev/null)" && rc=0 || rc=$?
    eq "curl path: a transport failure refuses to resolve" "1" "$rc"
    eq "  and names releases/latest" "1" \
       "$(printf '%s' "$err" | grep -c 'cannot reach releases/latest')"
    eq "  and the log has curl's error" "1" \
       "$(printf '%s' "$err" | grep -c '^curl: (6) Could not resolve host: 127.0.0.1$')"
    eq "  and the cause is one line" "github.com did not resolve" "$(cat "$UPSTREAM_CAUSE_FILE")"
    for c in "7:could not connect to github.com" "28:github.com timed out" \
             "35:curl failed against github.com (exit 35)"; do
        CURL_FAIL="${c%%:*}" PATH="$bin" api "repos/x/y/releases/latest" >/dev/null 2>&1 || true
        eq "curl path: exit ${c%%:*} reads as \"${c#*:}\"" "${c#*:}" "$(cat "$UPSTREAM_CAUSE_FILE")"
    done
    eq "  and the tag list was not consulted" "0" "$(grep -c 'ls-remote' "$log")"
    unset CURL_FAIL

    # No jq on PATH: a 200 cannot be parsed, which must refuse rather than
    # fall through to a tag list that includes prereleases.
    CURL_BODY='{"tag_name":"v1.2.3"}' CURL_STATUS=200
    GIT_FAIL=0 GIT_REFS="$(printf 'a\trefs/tags/v1.2.3\nb\trefs/tags/v2.0.0-rc1\n')"
    export GIT_FAIL GIT_REFS
    eq "no jq is on the narrowed PATH" "" "$(PATH="$bin" command -v jq || true)"
    : > "$log"
    err="$(PATH="$bin" latest_tag x/y 2>&1 >/dev/null)" && rc=0 || rc=$?
    eq "curl path: no jq refuses to resolve" "1" "$rc"
    eq "  and says jq is required" "1" "$(printf '%s' "$err" | grep -c 'jq is required')"
    eq "  and the cause says so" "jq is not installed" "$(cat "$UPSTREAM_CAUSE_FILE")"
    eq "  and the tag list was not consulted" "0" "$(grep -c 'ls-remote' "$log")"

    CURL_BODY='{"tag_name":"v1.2.3"}' CURL_STATUS=200
    out="$(PATH="$bin" api "repos/x/y/releases/latest")" && rc=0 || rc=$?
    eq "curl path: 200 is exit 0" "0" "$rc"
    eq "curl path: the body survives the status split" '{"tag_name":"v1.2.3"}' "$out"

    # The control for "sent Codeberg no token": the stub does see one when it is
    # sent, so that zero is a measurement and not a stub that cannot count.
    : > "$log"
    GH_TOKEN=ghs_test PATH="$bin" api "repos/x/y/releases/latest" >/dev/null
    eq "curl path: GitHub is sent the token" "1" "$(grep -c '^auth ' "$log")"

    rm -rf "$bin"
    exit $((fail > 0))
) || fail=$((fail + 1))

echo "upstream retry"
(
    # The retry exists because a blip made a package silently un-bumped for six
    # hours: plan-bumps.sh reads "cannot reach" as "no release found" and skips.
    # It is deliberately at api() rather than on the curl call, because gh is
    # what CI uses and the curl branch is the fallback for a machine without it.
    bin="$(mktemp -d)"; log="$bin/asked"; : > "$log"
    export PATH="$bin:$PATH" API_BASE="http://127.0.0.1:1" ASKED="$log"
    export COUNTER="$bin/n"
    unset GH_TOKEN GITHUB_TOKEN

    # Fails the first $GH_FAIL_TIMES calls, then answers. Deterministic: the
    # failures are counted, not timed.
    cat > "$bin/gh" <<'FAKE'
#!/bin/sh
printf '%s\n' "$*" >> "$ASKED"
case "$*" in
  *"${GH_404_PATH:-__none__}"*)
      printf '{"message":"Not Found","status":"404"}'
      echo 'gh: Not Found (HTTP 404)' >&2
      exit 1 ;;
esac
n=$(cat "$COUNTER" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$COUNTER"
if [ "$n" -le "${GH_FAIL_TIMES:-0}" ]; then
    printf '{"message":"Server Error"}'
    echo 'gh: Internal Server Error (HTTP 502)' >&2
    exit 1
fi
printf '%s' "$GH_BODY"
FAKE
    chmod +x "$bin/gh"

    # shellcheck source=scripts/upstream.sh
    . "$ROOT/scripts/upstream.sh"

    reset() { : > "$ASKED"; : > "$COUNTER"; }

    # --- a transient failure is retried and the answer still arrives ---------
    reset
    export GH_BODY='{"tag_name":"v1.2.3"}' GH_FAIL_TIMES=1 UPSTREAM_ATTEMPTS=2
    out="$(api "repos/x/y/releases/latest")" && rc=0 || rc=$?
    eq "a transient failure is retried, not reported" "0" "$rc"
    eq "and the second attempt's answer is returned" '{"tag_name":"v1.2.3"}' "$out"
    eq "which took exactly two calls" "2" "$(grep -c . "$ASKED")"

    # The whole point, at the level plan-bumps.sh sees: before the retry this
    # blip made the package look like it had no upstream release at all.
    reset
    eq "a blip no longer loses the package" "v1.2.3" "$(latest_tag x/y)"

    # --- exhausting the budget still fails, and only after all of it ---------
    reset
    export GH_FAIL_TIMES=99 UPSTREAM_ATTEMPTS=2
    api "repos/x/y/releases/latest" >/dev/null 2>&1 && rc=0 || rc=$?
    eq "an unreachable upstream still fails" "1" "$rc"
    eq "after exactly the attempt budget" "2" "$(grep -c . "$ASKED")"

    # --- 404 is an answer, not a failure ------------------------------------
    # The load-bearing one. gotypist publishes no releases at all, so this is
    # the steady state for a real fleet package: retrying it would triple the
    # cost of every such lookup, every six hours, for no information.
    reset
    export GH_404_PATH="repos/x/y/releases/latest" GH_FAIL_TIMES=0 UPSTREAM_ATTEMPTS=3
    api "repos/x/y/releases/latest" >/dev/null 2>&1 && rc=0 || rc=$?
    eq "an absent release is reported as absent" "3" "$rc"
    eq "and is never retried" "1" "$(grep -c . "$ASKED")"

    # The default is what production uses: nothing sets this in CI. Every
    # assertion above sets its own budget, so a default of 1 would disable the
    # retry estate-wide and leave all of them green -- which is exactly what a
    # mutation test caught here.
    default="$(unset UPSTREAM_ATTEMPTS; . "$ROOT/scripts/upstream.sh"; printf '%s' "$UPSTREAM_ATTEMPTS")"
    if [ "${default:-0}" -gt 1 ]; then
        ok "the default budget actually retries"
    else
        no "the default budget actually retries" "got [$default]"
    fi

    rm -rf "$bin"
    exit $((fail > 0))
) || fail=$((fail + 1))

echo "release in flight"
(
    inflight="$ROOT/scripts/release-in-flight.sh"

    # The direction that matters. An unreachable API must not read as "nothing
    # is running": that is what turns a network blip into an issue accusing a
    # release of having failed.
    eq "an unreachable packages repo counts as in flight" "yes" \
       "$(PACKAGES_REPO=pkghaus/does-not-exist-xyz "$inflight")"
    eq "an unreachable archive repo counts as in flight" "yes" \
       "$(ARCHIVE_REPO=pkghaus/does-not-exist-xyz "$inflight")"

    # A gh that succeeds and says nothing. Distinct from the failures above:
    # `|| printf unknown` never fires, so an empty answer reaches the numeric
    # test as "" and falls through to "no" -- the false-accusation direction
    # this whole script exists to avoid.
    stub="$(mktemp -d)"
    printf '#!/bin/sh\nexit 0\n' > "$stub/gh"
    chmod +x "$stub/gh"
    eq "a gh that exits 0 with no output counts as in flight" "yes" \
       "$(PATH="$stub:$PATH" "$inflight")"

    # And the same emptiness on one repo only, where a numeric answer from the
    # other masks it through string concatenation.
    printf '%s\n' '#!/bin/sh' \
        'case "$*" in *does-not-exist-xyz*) exit 0 ;; esac' \
        'printf 0' > "$stub/gh"
    chmod +x "$stub/gh"
    eq "one empty answer beside a numeric one still counts as in flight" "yes" \
       "$(PATH="$stub:$PATH" ARCHIVE_REPO=pkghaus/does-not-exist-xyz "$inflight")"

    # The negative control: both answers real and zero means idle, so the
    # guards above cannot be passing by refusing everything.
    printf '#!/bin/sh\nprintf 0\n' > "$stub/gh"
    chmod +x "$stub/gh"
    eq "two zero answers read as idle" "no" \
       "$(PATH="$stub:$PATH" "$inflight")"

    rm -rf "$stub"
    exit $((fail > 0))
) || fail=$((fail + 1))

echo "dashboard decision"
(
    # The one decision in this pipeline nobody else makes: whether a failure
    # gets reported at all. It was thirty lines of workflow YAML, which no test
    # could reach -- and this repository's own comments record four production
    # bugs in workflow shell, none of them catchable where they sat.
    dash="$ROOT/scripts/dashboard.sh"
    work="$(mktemp -d)"
    trap 'rm -rf "$work"' EXIT
    export PATH="$work/bin:$PATH" REPO=pkghaus/packages GH_LOG="$work/gh.log"
    mkdir -p "$work/bin"

    # A gh that records what it was asked and answers `issue list` from a
    # fixture. Everything else succeeds silently, because what is asserted is
    # which call was made, not what GitHub would have replied.
    cat > "$work/bin/gh" <<'FAKE'
#!/bin/sh
printf '%s\n' "$*" >> "$GH_LOG"
case "$1 $2" in
    "issue list") printf '%s' "${GH_ISSUES:-[]}" ;;
esac
exit 0
FAKE
    chmod +x "$work/bin/gh"

    body="$work/body.md"
    reset() { : > "$GH_LOG"; }
    asked() { grep -c "$1" "$GH_LOG" 2>/dev/null || true; }

    # --- something is wrong and no issue exists yet --------------------------
    reset; printf '### Bumps that did not land\n' > "$body"
    export GH_ISSUES='[]'
    "$dash" "$body" yes yes https://run/1 >/dev/null
    eq "a body with no open issue creates one" "1" "$(asked 'issue create')"
    eq "and never edits or closes"             "0" "$(asked 'issue edit\|issue close')"

    # --- something is wrong and the issue is already open --------------------
    reset
    export GH_ISSUES='[{"number":17,"title":"Upstream release drift"}]'
    "$dash" "$body" yes yes https://run/1 >/dev/null
    eq "a body with an open issue edits it" "1" "$(asked 'issue edit 17')"
    eq "and does not open a second one"     "0" "$(asked 'issue create')"

    # Exact title, never a search. A fuzzy match eventually latches onto the
    # wrong issue and starts overwriting somebody else's report.
    reset
    export GH_ISSUES='[{"number":42,"title":"Upstream release drift (old)"}]'
    "$dash" "$body" yes yes https://run/1 >/dev/null
    eq "a near-miss title is not the dashboard" "1" "$(asked 'issue create')"
    eq "and is not edited"                      "0" "$(asked 'issue edit')"

    # --- nothing is wrong ----------------------------------------------------
    reset; : > "$body"
    export GH_ISSUES='[{"number":17,"title":"Upstream release drift"}]'
    "$dash" "$body" yes yes https://run/1 >/dev/null
    eq "an empty body closes the open issue" "1" "$(asked 'issue close 17')"

    reset; export GH_ISSUES='[]'
    "$dash" "$body" yes yes https://run/1 >/dev/null
    # It still lists, because it has to look before it can decide; what it must
    # not do is write.
    eq "with nothing open there is nothing to write" "0" \
       "$(asked 'issue create\|issue edit\|issue close')"

    # --- nothing to report, but a check did not run --------------------------
    # The fail-safe. "Nothing to report" is only "nothing is wrong" when both
    # checks actually ran; the published one is skipped while a release is in
    # flight, and a push run verifies nothing. Closing on half the evidence is
    # how a dashboard starts lying.
    reset; export GH_ISSUES='[{"number":17,"title":"Upstream release drift"}]'
    "$dash" "$body" yes no https://run/1 >/dev/null
    eq "an unrun published check does not close the issue" "0" "$(asked 'issue close')"

    reset
    "$dash" "$body" no yes https://run/1 >/dev/null
    eq "an unverified run does not close it either" "0" "$(asked 'issue close')"

    # A failed lookup must abort, not read as "no issue is open". Reading it
    # that way opens a duplicate dashboard on every run for as long as GitHub
    # is unreachable, and the duplicates are what a person sees first.
    reset; printf '### something is wrong\n' > "$body"
    cat > "$work/bin/gh" <<'BROKEN'
#!/bin/sh
printf '%s\n' "$*" >> "$GH_LOG"
case "$1 $2" in
    "issue list") echo 'gh: could not connect' >&2; exit 1 ;;
esac
exit 0
BROKEN
    chmod +x "$work/bin/gh"
    "$dash" "$body" yes yes https://run/1 >/dev/null 2>&1 && rc=0 || rc=$?
    eq "an unreadable issue list fails the step" "1" "$rc"
    eq "and opens no duplicate dashboard" "0" "$(asked 'issue create')"

    exit $((fail > 0))
) || fail=$((fail + 1))

echo "enrolment check"
(
    # The CI gate nothing tested. Its failure mode is the quiet one: if it
    # stopped detecting, an enrolled-but-absent package would be skipped by
    # plan-bumps.sh with a warning nobody reads, skipped again by the ingest,
    # and nothing would say the fleet had shrunk.
    ce="$ROOT/scripts/check-enrolment.sh"
    work="$(mktemp -d)"
    trap 'rm -rf "$work"' EXIT
    mkpkg() { mkdir -p "$work/$1"; : > "$work/$1/package.conf"; }
    run() { ROOT="$work" PACKAGES_FILE="$work/packages.txt" "$ce" 2>&1; }
    rc() { ROOT="$work" PACKAGES_FILE="$work/packages.txt" "$ce" >/dev/null 2>&1; echo $?; }

    mkpkg croc; printf 'croc\n' > "$work/packages.txt"
    eq "an enrolled package with a directory passes" "0" "$(rc)"
    eq "and is counted" "1 enrolled, 0 staged, 0 missing" "$(run | tail -1)"

    # The direction that matters: the ingest would try to build a package that
    # is not here.
    printf 'croc\nghost\n' > "$work/packages.txt"
    eq "an enrolled package with no directory fails" "1" "$(rc)"
    eq "and is named" "1" "$(run | grep -c 'enrolled but absent: ghost')"

    # Deliberately not an error. A directory without a line is a package staged
    # in the tree, built on pull requests and not published.
    printf 'croc\n' > "$work/packages.txt"; mkpkg vale
    eq "a directory with no line is staged, not an error" "0" "$(rc)"
    eq "and is reported as staged" "1 enrolled, 1 staged, 0 missing" "$(run | tail -1)"

    # A directory that is not a package at all must not be counted either way.
    mkdir -p "$work/docs"
    eq "a directory without package.conf is not a package" "1 enrolled, 1 staged, 0 missing" \
       "$(run | tail -1)"

    printf '# a comment\n\ncroc\n' > "$work/packages.txt"
    eq "comments and blank lines are ignored" "1 enrolled, 1 staged, 0 missing" "$(run | tail -1)"

    # Both loops have to agree about what a line means. They did not: the first
    # stripped trailing whitespace and the second grepped the raw file, so this
    # counted croc as enrolled AND reported croc as staged in the same breath.
    printf 'croc  \n' > "$work/packages.txt"; rm -rf "$work/vale" "$work/docs"
    eq "a line with trailing whitespace is enrolled exactly once" \
       "1 enrolled, 0 staged, 0 missing" "$(run | tail -1)"

    exit $((fail > 0))
) || fail=$((fail + 1))

echo "plan output"
(
    po="$ROOT/scripts/plan-output.sh"

    eq "a populated plan says there is work" \
       'matrix=[{"package":"croc","tag":"v1"}]
has_work=true' "$("$po" '[{"package":"croc","tag":"v1"}]')"

    eq "an empty plan says there is none" 'matrix=[]
has_work=false' "$("$po" '[]')"

    # build.yml's plan emits plain strings, so the count cannot come from
    # grepping for a "package" key -- which is what bump.yml did, correct only
    # for its own row shape.
    eq "an array of plain strings is counted" 'matrix=["croc","vale"]
has_work=true' "$("$po" '["croc","vale"]')"

    # The load-bearing one. A plan that produced garbage must fail the step, not
    # report has_work=false: false skips the matrix and the run goes green
    # having built nothing, which is the exact failure this repo has shipped
    # twice before under other names.
    out="$("$po" 'not json' 2>/dev/null)" && rc=0 || rc=$?
    eq "malformed input fails rather than reporting no work" "1" "$rc"
    eq "and prints nothing a caller could append" "" "$out"

    # The caller appends this verbatim to $GITHUB_OUTPUT, so the shape is the
    # contract: exactly two lines, name first.
    eq "exactly two lines are printed" "2" "$("$po" '[]' | grep -c .)"

    exit $((fail > 0))
) || fail=$((fail + 1))

echo "drift dashboard"
(
    report="$ROOT/scripts/drift-report.sh"
    two='[{"package":"a","tag":"v1"},{"package":"b","tag":"v2"}]'
    one='[{"package":"a","tag":"v1"}]'
    render() { "$report" "$1" "$2" "$3" "${5:-[]}" https://run/1 "${4:-yes}"; }
    # "<package>\t<verify>\t<land>", as bump-status.sh emits it.
    st() { printf '%s\t%s\t%s' "$1" "$2" "$3"; }

    # The whole shape of the surface. A bump that passed and landed is not a
    # problem, so it is not listed and -- with nothing else wrong -- there is no
    # body at all. The caller reads an empty body as "close it", so this one
    # assertion is what stops a clean bump leaving an issue open until the next
    # scheduled run six hours later.
    eq "a package that passed and landed is not listed" "" \
       "$(render "$one" "$(st a success success)" '[]')"
    eq "nor is a whole run of them" "" \
       "$(render "$two" "$(printf '%s\n%s' "$(st a success success)" "$(st b success success)")" '[]')"
    eq "and the word landed appears nowhere" "0" \
       "$(render "$two" "$(printf '%s\n%s' "$(st a success success)" "$(st b success success)")" '[]' \
          | grep -c 'landed' || true)"

    eq "a failed package is listed, in its own row" "1" \
       "$(render "$two" "$(printf '%s\n%s' "$(st a success success)" "$(st b failure success)")" '[]' \
          | grep -c '^| `b`.*verification failed')"
    # The counterpart of the first assertion, on a run that does render: the
    # passing package must not ride along into a table about problems.
    eq "and the passing one beside it is left out" "0" \
       "$(render "$two" "$(printf '%s\n%s' "$(st a success success)" "$(st b failure success)")" '[]' \
          | grep -c '^| `a`')"
    eq "a cancelled package says cancelled" "1" \
       "$(render "$one" "$(st a cancelled success)" '[]' | grep -c 'verification cancelled')"
    eq "an unheard-of verify status is named, not rounded off" "1" \
       "$(render "$one" "$(st a timed_out success)" '[]' | grep -c '^| `a`.*timed_out')"

    # The gap the land column closes. Every suite green and the commit never
    # written: nothing else in the estate reports this, because package.conf is
    # unchanged so the next drift run calls the package behind rather than
    # broken, and the archive has nothing to be missing.
    eq "a package that verified but did not land is listed" "1" \
       "$(render "$one" "$(st a success failure)" '[]' | grep -c 'verified, but landing failed')"
    eq "a cancelled landing says so" "1" \
       "$(render "$one" "$(st a success cancelled)" '[]' | grep -c 'verified, but landing was cancelled')"
    eq "an unaccounted-for landing is not read as fine" "1" \
       "$(render "$one" "$(st a success unknown)" '[]' | grep -c 'landing is unaccounted for')"
    eq "an unheard-of land status is named too" "1" \
       "$(render "$one" "$(st a success timed_out)" '[]' | grep -c '^| `a`.*landing timed_out')"
    # Verify first: a package that failed verification also has a land job that
    # concluded success, because the gate exits 0 after refusing it. Reading the
    # land column first would report every verification failure as landed.
    eq "a verification failure outranks its own land success" "1" \
       "$(render "$one" "$(st a failure success)" '[]' | grep -c 'verification failed')"

    # The load-bearing one. A package the status table never mentioned must not
    # read as fine, or a reporter that silently found nothing looks like a clean
    # run.
    eq "a package with no status reads as not verified" "1" \
       "$(render "$one" "" '[]' | grep -c 'not verified')"
    # A short line is a caller that did not report on landing, which is not the
    # same as one that reported it went well.
    eq "a status line missing its land column is not read as landed" "1" \
       "$(render "$one" "$(printf 'a\tsuccess')" '[]' | grep -c 'landing is unaccounted for')"

    # A push runs neither verify nor land, so it has no verdict on anything.
    # Without this the status table would call every planned package "not
    # verified" and raise an issue about packages an earlier run had tested.
    eq "an unverified run reports no bumps at all" "" \
       "$(render "$one" "" '[]' no)"
    stuck='[{"package":"k","arch":"amd64","packaged":"2","published":"1"}]'
    eq "but still reports what the archive does not serve" "1" \
       "$(render "$one" "" "$stuck" no | grep -c '^| `k` | amd64')"
    eq "and says nothing about verification while doing it" "0" \
       "$(render "$one" "" "$stuck" no | grep -c 'not verified')"

    eq "nothing behind upstream prints no bump table" "0" \
       "$(render '[]' '' "$stuck" | grep -c '^| package | upstream tag')"
    eq "and the stuck table stands on its own" "1" \
       "$(render '[]' '' "$stuck" | grep -c '^### Packaged but not published')"
    eq "a listed bump gets its own heading" "1" \
       "$(render "$one" "$(st a failure success)" '[]' | grep -c '^### Bumps that did not land')"

    stuck='[{"package":"ouch","arch":"arm64","packaged":"0.8.3-1","published":"0.8.2-1"}]'
    eq "nothing stuck renders no second table" "0" \
       "$(render "$one" "$(st a failure success)" '[]' | grep -c 'Packaged but not published')"
    eq "a stuck package renders the second table" "1" \
       "$(render "$one" "$(st a failure success)" "$stuck" | grep -c 'Packaged but not published')"
    eq "and names the package, arch and both versions" "1" \
       "$(render "$one" "$(st a failure success)" "$stuck" \
          | grep -c '^| `ouch` | arm64 | `0.8.3-1` | `0.8.2-1` |')"
    eq "both tables render together when both apply" "2" \
       "$(render "$one" "$(st a failure success)" "$stuck" | grep -c '^### ')"

    # A stuck package alone is reason enough to open the issue, with no bump
    # behind upstream anywhere in the run.
    eq "a stuck package alone produces a body" "1" \
       "$(render '[]' '' "$stuck" | grep -c 'Checked by https://run/1')"
    eq "and nothing wrong produces none" "" \
       "$(render '[]' '' '[]')"

    # Packages the plan could not check. Without these the issue closed saying
    # every package was current while zig had never been asked about.
    lost='[{"package":"zig","reason":"codeberg.org did not resolve"}]'
    eq "an unchecked package alone produces a body" "1" \
       "$(render '[]' '' '[]' yes "$lost" | grep -c '^### Not checked against upstream')"
    eq "  naming the package and its reason" "1" \
       "$(render '[]' '' '[]' yes "$lost" \
          | grep -c '^| `zig` | codeberg.org did not resolve |$')"
    eq "  on an unverified run too, whose plan still ran" "1" \
       "$(render '[]' '' '[]' no "$lost" | grep -c '^| `zig` |')"
    eq "nothing skipped renders no such table" "0" \
       "$(render "$one" "$(st a failure success)" '[]' | grep -c 'Not checked')"

    # Required, and parsed even when empty: a list that did not arrive, or
    # arrived broken, must not read as "nothing was skipped".
    out="$("$report" '[]' '' '[]' '' https://run/1 2>/dev/null)" && rc=0 || rc=$?
    if [ "$rc" -ne 0 ] && [ -z "$out" ]; then ok "a missing skipped list fails, printing nothing"
    else no "a missing skipped list fails, printing nothing" "rc=$rc out=[$out]"; fi
    out="$("$report" '[]' '' '[]' 'not json' https://run/1 2>/dev/null)" && rc=0 || rc=$?
    if [ "$rc" -ne 0 ] && [ -z "$out" ]; then ok "a malformed skipped list fails, printing nothing"
    else no "a malformed skipped list fails, printing nothing" "rc=$rc out=[$out]"; fi

    exit $((fail > 0))
) || fail=$((fail + 1))

echo "release plan"
(
    # shellcheck source=scripts/plan-release.sh
    . "$ROOT/scripts/plan-release.sh"

    work="$(mktemp -d)"
    trap 'rm -rf "$work"' EXIT
    mk() { # name version
        mkdir -p "$work/$1/debian"
        printf '%s (%s) unstable; urgency=medium\n' "$1" "$2" > "$work/$1/debian/changelog"
        : > "$work/$1/package.conf"
    }
    mk croc 11.3.6-1
    mk vale 3.19.0-2
    mk epoch 1:2.3-1
    # A changelog in a directory that is not a package, and a changelog one
    # level too deep. Both are shaped like the real thing.
    mkdir -p "$work/docs/debian" "$work/vendor/sub/debian"
    printf 'docs (1-1) unstable; urgency=medium\n'   > "$work/docs/debian/changelog"
    printf 'sub (1-1) unstable; urgency=medium\n'    > "$work/vendor/sub/debian/changelog"
    : > "$work/vendor/package.conf"

    ROOT="$work"
    tagged=""
    tag_exists() { case " $tagged " in *" $1 "*) return 0 ;; esac; return 1; }
    for_paths() { printf '%s\n' "$@" | plan 2>/dev/null; }

    eq "a changed changelog releases at its changelog version" \
       '[{"package":"croc","version":"11.3.6-1","tag":"croc/v11.3.6-1"}]' \
       "$(for_paths croc/debian/changelog)"

    # The trigger is the changelog, because the Debian revision exists nowhere
    # else. package.conf moving on its own cannot name a tag.
    eq "package.conf alone releases nothing" "[]" \
       "$(for_paths croc/package.conf)"

    eq "a directory without package.conf is not a package" "[]" \
       "$(for_paths docs/debian/changelog)"

    # '*/debian/changelog' as a glob would accept this and call the package
    # 'vendor', which has a package.conf and would have released.
    eq "a nested changelog does not name a package" "[]" \
       "$(for_paths vendor/sub/debian/changelog)"

    eq "two packages in one merge both release" "2" \
       "$(for_paths croc/debian/changelog vale/debian/changelog | grep -o '"package"' | wc -l)"

    eq "the same path twice releases once" "1" \
       "$(for_paths croc/debian/changelog croc/debian/changelog | grep -o '"package"' | wc -l)"

    # The idempotency key for the whole path: a re-run, a changelog edit that
    # does not bump, and a hand-pushed tag all land here.
    tagged="croc/v11.3.6-1"
    eq "an existing tag drops that package" \
       '[{"package":"vale","version":"3.19.0-2","tag":"vale/v3.19.0-2"}]' \
       "$(for_paths croc/debian/changelog vale/debian/changelog)"
    eq "and releases nothing when it was the only one" "[]" \
       "$(for_paths croc/debian/changelog)"
    tagged=""

    # A colon cannot be in a ref. Skipping quietly would look exactly like a
    # package with nothing to release, for as long as the epoch survives.
    out="$(printf 'epoch/debian/changelog\n' | plan 2>&1)"; rc=$?
    eq "an epoch fails rather than vanishing" "1" "$rc"
    eq "and names the package that cannot be tagged" "1" \
       "$(printf '%s' "$out" | grep -c 'epoch 1:2.3-1 cannot be a tag name')"

    # Cases the hand-written character class accepted and git refuses. Absurd
    # for a Debian version, which is the point: the check is git's rule now,
    # not a list of the absurd cases somebody thought of.
    for bad in 1.0.lock 1.0.; do
        mk reflock "$bad"
        out="$(printf 'reflock/debian/changelog\n' | plan 2>&1)"; rc=$?
        eq "a version ending '$bad' is refused, not tagged" "1" "$rc"
        eq "  and it says why" "1" \
           "$(printf '%s' "$out" | grep -c "reflock $bad cannot be a tag name")"
    done

    # And the legitimate shapes still pass, or the fix would be a regression.
    # 1.0.LOCK is here deliberately: git's .lock rule is case-sensitive, so it
    # accepts that one, and asserting otherwise would encode a guess about
    # git's rule rather than the rule.
    for good in 1.0-1 2.13.c.5 1.0-1+b1 2026.09.02.1 1.0.LOCK; do
        mk refok "$good"
        out="$(printf 'refok/debian/changelog\n' | plan 2>&1)"
        eq "a legitimate version still plans: $good" "1" \
           "$(printf '%s' "$out" | grep -c "refok/v$good")"
    done

    # git refuses '~' in a ref; the version keeps it, the tag spells it '_'.
    mk pre 0.4.0~dev.52-1
    eq "a pre-release plans under a tag git accepts" \
       '[{"package":"pre","version":"0.4.0~dev.52-1","tag":"pre/v0.4.0_dev.52-1"}]' \
       "$(for_paths pre/debian/changelog)"
    tagged="pre/v0.4.0_dev.52-1"
    eq "  and its tag is the idempotency key like any other" "[]" \
       "$(for_paths pre/debian/changelog)"
    tagged=""

    exit $((fail > 0))
) || fail=$((fail + 1))

echo "keyring guard"
(
    guard="$ROOT/scripts/check-keyring-author.sh"
    work="$(mktemp -d)"
    trap 'rm -rf "$work"' EXIT
    git -C "$work" init -q -b master .
    mk() { # author file
        mkdir -p "$work/$(dirname "$2")"
        echo "$2 $RANDOM" > "$work/$2"
        git -C "$work" add -A
        git -C "$work" -c user.name="$1" -c user.email=x@y.z \
            -c commit.gpgsign=false commit -q -m "touch $2"
    }
    at() { git -C "$work" rev-parse HEAD; }
    run() { ROOT="$work" "$guard" "$1" HEAD >/dev/null 2>&1; echo $?; }

    mk "Martin Simon" README.md
    base="$(at)"

    # A person may change the keyring. That is the whole point: it is the one
    # directory the automation must not reach, not one nobody may touch.
    mk "Martin Simon" pkghaus-archive-keyring/debian/changelog
    eq "a person may touch the keyring"        "0" "$(run "$base")"
    b2="$(at)"

    mk "github-actions[bot]" croc/package.conf
    eq "a bot may touch an ordinary package"   "0" "$(run "$b2")"
    b3="$(at)"

    mk "github-actions[bot]" pkghaus-archive-keyring/debian/changelog
    eq "a bot may not touch the keyring"       "1" "$(run "$b3")"

    # The range, not just the tip. The bad commit has to sit BEHIND the tip for
    # this to test anything -- placed AT the tip, a check that reads only the
    # tip still passes. Caught by mutating
    # rev-list to -1.
    mk "Martin Simon" README.md
    eq "a bad commit behind the tip still fails" "1" "$(run "$b3")"
    eq "and the tip alone is clean"              "0" "$(run "$(git -C "$work" rev-parse HEAD~1)")"

    # Email cannot distinguish them -- a person with email privacy on has the
    # same users.noreply.github.com domain as the bot -- so the check reads the
    # author name. This asserts the domain alone does not trip it.
    mkdir -p "$work/pkghaus-archive-keyring/debian"
    echo x > "$work/pkghaus-archive-keyring/debian/control"
    git -C "$work" add -A
    git -C "$work" -c user.name="Martin Simon" \
        -c user.email="1234+barnumbirr@users.noreply.github.com" \
        -c commit.gpgsign=false commit -q -m "human with a noreply address"
    eq "a noreply address alone is not a bot"  "0" "$(run "$(git -C "$work" rev-parse HEAD~1)")"

    # github.event.before is all-zeros on a branch's first push and empty on
    # events carrying no before. The script owns that normalisation, rather than
    # three copies in the workflow that no test can reach.
    mk "github-actions[bot]" pkghaus-archive-keyring/keys/pkg.asc
    eq "an all-zeros before still catches the bot" "1" \
       "$(run 0000000000000000000000000000000000000000)"
    eq "an empty before still catches the bot" "1" "$(run '')"

    # And the sentinel must not become a blanket amnesty: with the bot commit
    # one deeper, HEAD^ is the range base and HEAD itself is clean.
    mk "Martin Simon" README.md
    eq "a clean tip under a sentinel before passes" "0" \
       "$(run 0000000000000000000000000000000000000000)"

    # The walk used to sit in a process substitution, where a failing rev-list
    # cannot trip set -e: the loop read nothing, bad stayed 0, and an
    # unresolvable range printed ok having examined no commits. A force-push
    # leaving github.event.before unfetchable is the reachable path. Caught by
    # putting the rev-list back in `done < <(...)`.
    eq "an unwalkable range fails rather than passing" "1" \
       "$(run deadbeefdeadbeefdeadbeefdeadbeefdeadbeef)"

    exit $((fail > 0))
) || fail=$((fail + 1))

echo "bump status"
(
    bs="$ROOT/scripts/bump-status.sh"
    jobs='{"jobs":[
      {"name":"Find upstream releases","conclusion":"success"},
      {"name":"a v1 / trixie","conclusion":"success"},
      {"name":"a v1 / testing","conclusion":"success"},
      {"name":"a v1 / unstable","conclusion":"success"},
      {"name":"b v2 / trixie","conclusion":"failure"},
      {"name":"b v2 / testing","conclusion":"success"},
      {"name":"b v2 / unstable","conclusion":"cancelled"},
      {"name":"land a","conclusion":"success"},
      {"name":"land b","conclusion":"success"},
      {"name":"Drift dashboard","conclusion":"success"}]}'
    m='[{"package":"a","tag":"v1"},{"package":"b","tag":"v2"},{"package":"c","tag":"v3"}]'
    got="$(printf '%s' "$jobs" | "$bs" "$m")"

    eq "all legs green is success"        "a	success	success"   "$(printf '%s\n' "$got" | grep '^a')"
    # failure outranks cancelled: a cancelled leg alongside a real failure must
    # not soften the verdict.
    eq "any failing leg is failure"       "b	failure	success"   "$(printf '%s\n' "$got" | grep '^b')"
    eq "a package with no legs is unknown" "c	unknown	unknown"  "$(printf '%s\n' "$got" | grep '^c')"
    eq "jobs that are not legs are ignored" "3"                  "$(printf '%s\n' "$got" | grep -c .)"

    # b verified red and its land job still concluded success, because the land
    # job's gate exits 0 after refusing to land it. That is why the land column
    # is only ever read once verify has said success.
    eq "a land job concluding success does not mean the package landed" "success" \
       "$(printf '%s\n' "$got" | awk -F'\t' '$1=="b"{print $3}')"

    # The gap this column exists for: every suite green, and the commit never
    # written.
    lf='{"jobs":[{"name":"a v1 / trixie","conclusion":"success"},
                 {"name":"land a","conclusion":"failure"}]}'
    eq "a verified package whose landing failed says so" "a	success	failure" \
       "$(printf '%s' "$lf" | "$bs" '[{"package":"a","tag":"v1"}]')"

    # A land leg that never ran is unaccounted for, not fine. Same rule as the
    # verify column: absence is never success.
    nl='{"jobs":[{"name":"a v1 / trixie","conclusion":"success"}]}'
    eq "a missing land leg is unknown" "a	success	unknown" \
       "$(printf '%s' "$nl" | "$bs" '[{"package":"a","tag":"v1"}]')"

    # `land` is a legal Debian source name. Its own verify legs must not be
    # filed as a land leg belonging to its tag, which is why " / " is tested
    # before the "land " prefix.
    ln='{"jobs":[{"name":"land v1 / trixie","conclusion":"failure"},
                 {"name":"land land","conclusion":"success"}]}'
    eq "a package called land is not confused with a land leg" "land	failure	success" \
       "$(printf '%s' "$ln" | "$bs" '[{"package":"land","tag":"v1"}]')"

    cx='{"jobs":[{"name":"a v1 / trixie","conclusion":"cancelled"},
                 {"name":"a v1 / testing","conclusion":"success"},
                 {"name":"land a","conclusion":"success"}]}'
    eq "cancelled without failure is cancelled" "a	cancelled	success" \
       "$(printf '%s' "$cx" | "$bs" '[{"package":"a","tag":"v1"}]')"

    # gh api --paginate --slurp wraps the pages in a list. A run with more than
    # a page of jobs must not lose the ones on page two.
    pg='[{"jobs":[{"name":"a v1 / trixie","conclusion":"success"}]},
         {"jobs":[{"name":"a v1 / testing","conclusion":"failure"},
                  {"name":"land a","conclusion":"success"}]}]'
    eq "a paginated payload is read across pages" "a	failure	success" \
       "$(printf '%s' "$pg" | "$bs" '[{"package":"a","tag":"v1"}]')"

    ip='{"jobs":[{"name":"a v1 / trixie","status":"in_progress","conclusion":null},
                 {"name":"land a","status":"in_progress","conclusion":null}]}'
    eq "an unfinished leg is named, not rounded to success" "a	in_progress	in_progress" \
       "$(printf '%s' "$ip" | "$bs" '[{"package":"a","tag":"v1"}]')"

    exit $((fail > 0))
) || fail=$((fail + 1))

echo "published check"
(
    . "$ROOT/scripts/check-published.sh"
    work="$(mktemp -d)"
    # $TMP comes with the sourced script, which sets its own EXIT trap at file
    # scope -- deliberately, since scratch state made inside a command
    # substitution is undone when it returns. Installing a trap here replaces
    # that one, so $TMP has to be named or it leaks on every run.
    trap 'rm -rf "$work" "$TMP"' EXIT
    mk() { mkdir -p "$work/$1/debian"
           printf '%s (%s) unstable; urgency=medium\n' "$1" "$2" > "$work/$1/debian/changelog"; }
    mk ouch 0.8.3-1
    mk croc 11.3.6-1
    printf 'ouch\ncroc\n' > "$work/packages.txt"
    printf 'Package: ouch\nVersion: 0.8.2-1\n\nPackage: croc\nVersion: 11.3.6-1\n' > "$work/amd64"
    cp "$work/amd64" "$work/arm64"

    ROOT="$work"; PACKAGES_FILE="$work/packages.txt"; ARCHES="amd64 arm64"
    fetch_index() { cat "$work/$1"; }

    out="$(published)"
    eq "a package the archive serves at an older version is reported" "2" \
       "$(printf '%s' "$out" | grep -o '"package":"ouch"' | wc -l)"
    eq "a current package is not"                                     "0" \
       "$(printf '%s' "$out" | grep -o '"package":"croc"' | wc -l)"

    printf 'Package: croc\nVersion: 11.3.6-1\n' > "$work/arm64"
    eq "a package absent from one arch is reported for that arch" "1" \
       "$(published | grep -o '"published":"<absent>"' | wc -l)"

    cp "$work/amd64" "$work/arm64"
    sed -i 's/0.8.2-1/0.8.3-1/' "$work/amd64" "$work/arm64"
    eq "everything published is an empty array" "[]" "$(published)"

    # A network failure must not read as "every package is stuck". It reports
    # nothing and fails, so the caller can tell the difference.
    fetch_index() { return 1; }
    published >/dev/null 2>&1
    eq "an unreadable index fails rather than reporting" "1" "$?"

    exit $((fail > 0))
) || fail=$((fail + 1))

echo "waiting for the release tag a dispatch was supposed to create"
(
    # shellcheck source=scripts/await-tag.sh
    . "$ROOT/scripts/await-tag.sh"
    REPO=pkghaus/packages

    # Counters as plain variables, so await_tag must be called directly rather
    # than inside a substitution: a subshell would increment its own copy and
    # every count below would read zero.
    checks=0
    naps=0
    nap() { naps=$((naps + 1)); }

    ATTEMPTS=60
    tag_exists() { checks=$((checks + 1)); return 0; }
    await_tag "croc/v11.5.3-1" >/dev/null && rc=0 || rc=$?
    eq "a tag that is already there succeeds"      "0" "$rc"
    eq "and it is asked for exactly once"          "1" "$checks"
    eq "and nothing sleeps"                        "0" "$naps"

    # The ordinary case: the release run needs a moment to plan, build and tag.
    checks=0; naps=0
    tag_exists() { checks=$((checks + 1)); [ "$checks" -ge 3 ]; }
    await_tag "ouch/v0.8.3-1" >/dev/null && rc=0 || rc=$?
    eq "a tag that appears late still succeeds"    "0" "$rc"
    eq "and it stops looking once it is there"     "3" "$checks"
    eq "and sleeps between looks, never after one that found it" "2" "$naps"

    # The incident. A dispatch that resolved the wrong tree tags nothing, and
    # release.yml exits 0 having planned nothing, so the tag is the only thing
    # that can tell the two apart.
    checks=0; naps=0
    ATTEMPTS=5
    tag_exists() { checks=$((checks + 1)); return 1; }
    await_tag "ouch/v0.8.3-1" >/dev/null 2>&1 && rc=0 || rc=$?
    eq "a tag that never appears fails"            "1" "$rc"
    eq "and it looks exactly ATTEMPTS times"       "5" "$checks"
    eq "and does not sleep after the last look"    "4" "$naps"

    out="$(await_tag "ouch/v0.8.3-1" 2>&1)" || true
    eq "and the message names the tag that is missing" "1" \
       "$(printf '%s' "$out" | grep -c 'ouch/v0.8.3-1 never appeared')"

    # A missing REPO would make every gh call fail identically to a missing
    # tag, so the whole window would be spent before saying anything useful.
    checks=0
    REPO=""
    await_tag "ouch/v0.8.3-1" >/dev/null 2>&1 && rc=0 || rc=$?
    eq "an unset REPO fails without polling at all" "1-0" "$rc-$checks"

    exit $((fail > 0))
) || fail=$((fail + 1))

echo "the tag the bump waits for is the tag the release creates"
(
    # Both scripts, because the coupling BETWEEN them is what is under test.
    # bump.yml builds the tag it waits for out of bump-upstream.sh's version
    # line; release.yml creates the tag plan-release.sh derives from the
    # changelog. Nothing else compares the two, and if they ever diverge
    # await-tag.sh waits its whole window and fails every bump in the fleet.
    # shellcheck source=scripts/bump-upstream.sh
    . "$ROOT/scripts/bump-upstream.sh"
    # shellcheck source=scripts/plan-release.sh
    . "$ROOT/scripts/plan-release.sh"

    work="$(mktemp -d)"
    trap 'rm -rf "$work"' EXIT
    mkdir -p "$work/ouch/debian/source"
    printf '3.0 (quilt)\n' > "$work/ouch/debian/source/format"
    printf 'UPSTREAM=https://github.com/ouch-org/ouch.git\nVERSION=v0.8.2\n' \
        > "$work/ouch/package.conf"
    printf 'ouch (0.8.2-2) unstable; urgency=medium\n\n  * Previous\n\n -- pkg.haus archive <archive@pkg.haus>  Mon, 01 Jan 2001 00:00:00 +0000\n' \
        > "$work/ouch/debian/changelog"

    # Both scripts spelled their bail-out `die` until the second source here
    # silently shadowed the first, turning bump-upstream.sh's documented exit 4
    # into plan-release.sh's exit 1 for all eleven of its refusal paths. Nested
    # so the exit ends that shell rather than this group.
    eq "a refusal keeps exit 4 with both scripts sourced" "4" \
       "$( (bump /nope/nothing v1 >/dev/null 2>&1); echo $? )"

    # Exactly what the land job does with the script's output.
    line="$(bump "$work/ouch" v0.8.3 | grep ' -> ' | tail -1)"
    version="${line##* }"
    eq "the bump reports the new Debian version" "0.8.3-1" "$version"

    # bump.yml spells the tag it waits for with release_tag, in a run step no
    # unit test can execute, so assert that call while $ROOT still points at
    # the repo. Without this the two scripts can agree perfectly while the
    # workflow between them waits for a tag nobody creates.
    eq "bump.yml waits for release_tag of the package and the bumped version" "1" \
       "$(grep -c 'scripts/await-tag.sh "$(release_tag "$PKG" "$VERSION")"' \
          "$ROOT/.github/workflows/bump.yml")"
    step="$(awk '/- name: Confirm the release was tagged/ {p = 1; next}
                 p && (/^      - (name|uses): / || /^  [a-z]/) {exit} p' \
            "$ROOT/.github/workflows/bump.yml")"
    eq "  with PKG and VERSION from the matrix and the bump, in that step" "2" \
       "$(printf '%s\n' "$step" | grep -cE '^ +(PKG: \$\{\{ matrix\.entry\.package \}\}|VERSION: \$\{\{ steps\.bump\.outputs\.version \}\})$')"

    # Exactly what the land job then hands to await-tag.sh, against exactly
    # what release.yml will create for the same tree.
    ROOT="$work"
    tag_exists() { return 1; }
    created="$(printf 'ouch/debian/changelog\n' | plan \
        | python3 -c 'import json,sys; print(json.load(sys.stdin)[0]["tag"])')"
    eq "and the release creates the tag the bump waits for" "$created" "$(release_tag ouch "$version")"

    # The same coupling for a pre-release, where the tag is not the version.
    mkdir -p "$work/pre/debian/source"
    printf '3.0 (quilt)\n' > "$work/pre/debian/source/format"
    printf 'UPSTREAM=https://github.com/x/pre.git\nVERSION=v0.4.0-dev.51\n' > "$work/pre/package.conf"
    printf 'pre (0.4.0~dev.51-1) unstable; urgency=medium\n\n  * Previous\n\n -- pkg.haus archive <archive@pkg.haus>  Mon, 01 Jan 2001 00:00:00 +0000\n' \
        > "$work/pre/debian/changelog"
    line="$(bump "$work/pre" v0.4.0-dev.52 | grep ' -> ' | tail -1)"
    version="${line##* }"
    created="$(printf 'pre/debian/changelog\n' | plan \
        | python3 -c 'import json,sys; print(json.load(sys.stdin)[0]["tag"])')"
    eq "a pre-release's bump waits for the tag its release creates" \
       "pre/v0.4.0_dev.52-1" "$(release_tag pre "$version")"
    eq "  which is that tag" "$created" "$(release_tag pre "$version")"

    exit $((fail > 0))
) || fail=$((fail + 1))

echo "release gate skip"
(
    # shellcheck source=scripts/prebuilt.sh
    . "$ROOT/scripts/prebuilt.sh"

    # The gate may be skipped only when the pull request this merge came from
    # built this exact tree, green, with the builder v1 resolves to now. Every
    # other answer is "build", because skipping wrongly tags a tree nobody
    # compiled while building wrongly costs 824 seconds.
    eq "the whole set holding is the only true" \
       "true" "$(prebuilt_verdict TREE TREE success BLD BLD 'croc
d2' 'croc')"

    eq "a different tree builds" \
       "false" "$(prebuilt_verdict TREE OTHER success BLD BLD 'croc' 'croc')"

    # Merging does not require green checks here -- the ruleset carries
    # required_signatures and deletion, not required status checks -- so this
    # is the only thing that knows a red pull request was merged.
    eq "a red pull-request run builds" \
       "false" "$(prebuilt_verdict TREE TREE failure BLD BLD 'croc' 'croc')"
    eq "a cancelled pull-request run builds" \
       "false" "$(prebuilt_verdict TREE TREE cancelled BLD BLD 'croc' 'croc')"

    # build.yml is called as @v1, a floating tag. Equal package trees say
    # nothing about which builder ran.
    eq "a builder that moved since the pull request builds" \
       "false" "$(prebuilt_verdict TREE TREE success OLDBLD NEWBLD 'croc' 'croc')"

    eq "a planned package the run did not build builds" \
       "false" "$(prebuilt_verdict TREE TREE success BLD BLD 'croc' 'zola')"
    eq "a planned package matches only whole, not as a prefix" \
       "false" "$(prebuilt_verdict TREE TREE success BLD BLD 'croc-extra' 'croc')"

    # Each empty field is a lookup that did not answer: no pull request, an
    # API shape that changed, a run that could not be found.
    eq "an unknown merge tree builds" \
       "false" "$(prebuilt_verdict '' TREE success BLD BLD 'croc' 'croc')"
    eq "an unknown pull-request tree builds" \
       "false" "$(prebuilt_verdict TREE '' success BLD BLD 'croc' 'croc')"
    eq "an unknown builder builds" \
       "false" "$(prebuilt_verdict TREE TREE success '' BLD 'croc' 'croc')"
    eq "an unresolvable v1 builds" \
       "false" "$(prebuilt_verdict TREE TREE success BLD '' 'croc' 'croc')"
    eq "an empty release set builds" \
       "false" "$(prebuilt_verdict TREE TREE success BLD BLD 'croc' '')"
    eq "no arguments at all builds" \
       "false" "$(prebuilt_verdict)"

    exit $((fail > 0))
) || fail=$((fail + 1))

echo
ran="$(wc -l < "$TALLY")"

if [ "$ran" -ne "$EXPECTED_ASSERTIONS" ]; then
    echo "FAIL: $ran assertions ran, expected $EXPECTED_ASSERTIONS."
    echo "      An assertion was skipped, not failed -- look for a group that"
    echo "      exited early, a renamed helper, or a fixture that stopped being"
    echo "      built. If the change was deliberate, update EXPECTED_ASSERTIONS."
    exit 1
fi
if [ "$fail" -eq 0 ]; then
    echo "all $ran assertions passed"
else
    echo "$fail failing test group(s)"
fi
exit $((fail > 0))
