#!/usr/bin/env bash
#
# Resolving a package's newest upstream release. Sourced, never run.
#
# plan-bumps.sh is the one resolver of "newest": drift detection lives only in
# bump.yml.

# For GitHub: gh first (it carries its own auth), then a token from the
# environment, then anonymous. Anonymous works but shares a 60-requests-per-hour
# pool, which one full run very nearly exhausts. Other forges are always asked
# anonymously.
#
# Three outcomes, not two, and keeping them apart is the point:
#
#   0   the body is on stdout
#   3   the resource is genuinely absent (HTTP 404)
#   1   could not ask -- network, auth, rate limit, 5xx
#
# Collapsing 3 and 1 into "no answer" is how a blip becomes a claim about
# upstream. latest_tag below falls back to the tag list on 3, because a project
# with no releases is a real and permanent state; on 1 it must refuse, because
# the tag list cannot be trusted to answer a question the releases endpoint was
# never asked.
#
# gh writes its error JSON to STDOUT and the message to stderr, then exits
# non-zero. Captured against a repo with no releases:
#
#   $ gh api repos/pb-/gotypist/releases/latest
#   {"message":"Not Found",...,"status":"404"}      <- stdout
#   gh: Not Found (HTTP 404)                        <- stderr, exit 1
#
# So the body is held and only printed on success. Passing gh's output straight
# through hands the caller an error document, and every `[ -n "$body" ]` check
# reads that as a result -- which is exactly how a survey of this fleet
# concluded that gotypist publishes releases.
#
# Note gh cannot tell "no releases" from "no such repository": both are 404
# with that identical message. Absent is absent; nothing here needs to care.
# Retried on a transient failure, never on a 404.
#
# A blip that outlasts the retries fails the lookup, and plan-bumps.sh then
# skips the package: no bump, and the dashboard lists it as not checked until a
# run reaches it. Absent, by contrast, is a real answer -- gotypist publishes no
# releases at all -- so retrying a 404 would triple the cost of every package
# in that state for no information.
#
# The retry lives here rather than as curl --retry because gh is what CI
# actually uses: the curl branch below is the fallback for a machine without
# it, so a flag on that call would never fire where it matters.
UPSTREAM_ATTEMPTS="${UPSTREAM_ATTEMPTS:-3}"

# A failed lookup gives two accounts: the tool's own error on stderr for the run
# log, and one line in $UPSTREAM_CAUSE_FILE for the dashboard (plan-bumps.sh).
# A file because every caller reads these functions through a command
# substitution, which no variable survives. A 404 writes none: it is an answer.
upstream_cause() {
    printf '%s\n' "$1" > "${UPSTREAM_CAUSE_FILE:-/dev/null}"
}

# Which forge a package lives on. Everything below takes an optional host that
# defaults to github.com, so every existing caller and test is unchanged.
#
# Codeberg runs Forgejo, whose REST API is GitHub-shaped for the only two
# things this file asks of it: releases/latest returns a {"tag_name": ...}
# body, and a project with no releases answers 404. So only the base URL and
# the client change; the parsing and the 0/3/1 contract do not. Verified
# against codeberg.org/ziglang/zig (404 -- zig publishes tags and no releases,
# so it resolves through the tag-list fallback) and codeberg.org/fairyglade/ly
# (200, tag_name v1.4.1).
#
# GitLab is not GitHub-shaped, so its path differs (latest_release_path); the
# body, a release with tag_name, and the 404 for "none" are the same. Its 403
# is handled in _api_once.
#
# An unknown host is a hard failure rather than a guess at GitHub's API: a
# wrong base URL would 404 on every path, which this file is careful to read as
# "absent" rather than "could not ask", and that would report a package as
# having no upstream release at all.
forge_api_base() {
    case "$1" in
        github.com)   printf 'https://api.github.com' ;;
        codeberg.org) printf 'https://codeberg.org/api/v1' ;;
        gitlab.com)   printf 'https://gitlab.com/api/v4' ;;
        *)            printf 'upstream: unknown forge host %s\n' "$1" >&2
                      upstream_cause "unknown forge host $1"
                      return 1 ;;
    esac
}

# The API path of a project's newest release. GitLab names the project by its
# URL-encoded path and answers releases/permalink/latest with a 302 to the
# release itself, which curl -L follows. Captured 2026-12-19:
# gitlab-org/gitlab-runner 200 tag_name v19.5.6; gnachman/iterm2, which
# publishes none, 404 {"message":"404 Not Found"}.
latest_release_path() {
    case "$2" in
        gitlab.com) printf 'projects/%s/releases/permalink/latest' "${1//\//%2F}" ;;
        *)          printf 'repos/%s/releases/latest' "$1" ;;
    esac
}

api() {
    local path="$1" host="${2:-github.com}" attempt=1 delay=2 rc
    while true; do
        if _api_once "$path" "$host"; then
            return 0
        else
            rc=$?
        fi
        if [ "$rc" -eq 3 ] || [ "$attempt" -ge "$UPSTREAM_ATTEMPTS" ]; then
            return "$rc"
        fi
        printf 'upstream %s %s: attempt %s/%s failed; retrying in %ss\n' \
            "$host" "$path" "$attempt" "$UPSTREAM_ATTEMPTS" "$delay" >&2
        sleep "$delay"
        attempt=$((attempt + 1))
        delay=$((delay * 2))
    done
}

_api_once() {
    local path="$1" host="${2:-github.com}" body errfile rc status base msg
    local -a auth=()

    # gh speaks GitHub and nothing else, so it is skipped for any other forge.
    if [ "$host" = github.com ] && command -v gh >/dev/null 2>&1; then
        errfile="$(mktemp)"
        if body="$(gh api "$path" 2>"$errfile")"; then
            rm -f "$errfile"
            printf '%s' "$body"
            return 0
        fi
        rc=1
        if grep -q '(HTTP 404)' "$errfile"; then
            rc=3
        else
            cat "$errfile" >&2
            msg="$(head -n1 "$errfile")"
            upstream_cause "github.com: ${msg#gh: }"
        fi
        rm -f "$errfile"
        return "$rc"
    fi

    # The token is GitHub's and goes to GitHub only. Sent to Codeberg it hands a
    # credential to a third party, and Forgejo answers 401: "could not ask".
    #
    # An `if` rather than `[ ... ] && auth=(...)`: as a bare && list whose test
    # fails, that statement returns 1 and takes the whole run down under set -e.
    if [ "$host" = github.com ] && [ -n "${GH_TOKEN:-${GITHUB_TOKEN:-}}" ]; then
        auth=(-H "Authorization: Bearer ${GH_TOKEN:-$GITHUB_TOKEN}")
    fi

    # No -f here on purpose: the status IS the answer, and -f discards it along
    # with the body. -w appends it, so one call yields both.
    # API_BASE stays an override so the tests can point this at a dead port,
    # but it now has a real default. It had none: the variable was referenced
    # and never set anywhere in the repository, so this branch only ever worked
    # under the tests that export it. On a runner without gh it would have
    # requested "/repos/..." with no host at all.
    base="${API_BASE:-$(forge_api_base "$host")}" || return 1

    # curl's stderr is left alone: -sS prints only a failure, and that line
    # ("Could not resolve host: codeberg.org") is the run log's account.
    body="$(curl -sSL --connect-timeout 10 --max-time 30 \
        "${auth[@]}" -H "Accept: application/json" \
        -w '\n%{http_code}' "$base/$path")" && rc=0 || rc=$?
    case "$rc" in
        0)  ;;
        6)  upstream_cause "$host did not resolve"; return 1 ;;
        7)  upstream_cause "could not connect to $host"; return 1 ;;
        28) upstream_cause "$host timed out"; return 1 ;;
        *)  upstream_cause "curl failed against $host (exit $rc)"; return 1 ;;
    esac

    status="${body##*$'\n'}"
    body="${body%$'\n'*}"
    # GitLab answers 403 with its own JSON when a project's Releases feature is
    # not public (WhyNotHugo/darkman, captured 2026-12-19). That lasts as long
    # as having no releases, so it is absent too; any other 403, such as a
    # Cloudflare challenge page, is "could not ask".
    if [ "$host" = gitlab.com ] && [ "$status" = 403 ] \
        && [ "$body" = '{"message":"403 Forbidden"}' ]; then
        return 3
    fi
    case "$status" in
        2??) printf '%s' "$body"; return 0 ;;
        404) return 3 ;;
        *)   printf 'upstream GET %s: HTTP %s: %.300s\n' \
                 "$base/$path" "$status" "${body//$'\n'/ }" >&2
             upstream_cause "$host answered HTTP $status"
             return 1 ;;
    esac
}
# Every tag the remote has, one per line.
#
# git rather than the API: ls-remote has no pagination, so this cannot miss a
# newest tag that fell past page one. croc has 223 upstream tags against the
# 100 `tags?per_page=100` returned, and the API documents no ordering, so the
# old fallback sorted an arbitrary subset and took its maximum -- which can
# only under-report, never over-report, and therefore showed up as a package
# silently staying current rather than as an error.
#
# It also needs no token and does not consume the API rate limit, which one
# full fleet run very nearly exhausts anonymously.
#
# GIT_TERMINAL_PROMPT=0 because ls-remote against a private or absent
# repository asks for a username, and a prompt on a runner is a hung job
# rather than a failed one.
#
# The awk drops `^{}` peel lines -- the dereferenced commits of annotated
# tags, which would otherwise duplicate every annotated tag -- and strips the
# prefix. One awk rather than grep piped to sed, because grep exits 1 when it
# filters everything away, which turns a repository with no tags into a read
# failure under pipefail.
upstream_tags() {
    local repo="$1" host="${2:-github.com}" refs
    refs="$(GIT_TERMINAL_PROMPT=0 git ls-remote --tags \
        "https://$host/$repo")" || return 1

    printf '%s\n' "$refs" | awk '
        $2 !~ /\^\{\}$/ { sub(/^refs\/tags\//, "", $2); if ($2 != "") print $2 }'
}

# The newest upstream tag. releases/latest is authoritative where it
# exists: it already excludes prereleases (lychee publishes a rolling
# "nightly" that would otherwise win) and it follows a project's own
# notion of a release, including workspace-prefixed schemes like
# lychee-v0.24.2. Projects that publish no releases at all (gotypist)
# fall back to the tag list, sorted properly rather than trusting the
# API's unspecified ordering.
latest_tag() {
    local repo="$1" host="${2:-github.com}" body tag rc

    body="$(api "$(latest_release_path "$repo" "$host")" "$host")" && rc=0 || rc=$?
    case "$rc" in
        0)
            # Without jq the parse would be empty and silently fall through
            # to the tag list, which includes prereleases.
            command -v jq >/dev/null 2>&1 \
                || { echo "upstream.sh: jq is required" >&2
                     upstream_cause "jq is not installed"; return 1; }
            tag="$(printf '%s' "$body" | jq -r '.tag_name // empty')"
            if [ -n "$tag" ]; then
                printf '%s\n' "$tag"
                return 0
            fi
            ;;
        3) ;;  # No releases published. Permanent, so the tag list is correct.
        *)
            # Could not ask. Refusing here is the whole point: the tag list
            # answers a different question, and one package in this fleet has
            # 223 upstream tags against a 100-per-page fallback.
            printf 'upstream: cannot reach releases/latest for %s\n' "$repo" >&2
            return 1
            ;;
    esac

    local tags
    tags="$(upstream_tags "$repo" "$host")" || {
        printf 'upstream: cannot read the tag list for %s\n' "$repo" >&2
        upstream_cause "could not read the tag list from $host"
        return 1
    }

    # Empty is not a read failure: a project with neither releases nor tags is
    # unresolvable, and saying so is different from saying the read broke.
    tag="$(printf '%s\n' "$tags" | sort -V | tail -n1)"
    if [ -n "$tag" ]; then
        printf '%s\n' "$tag"
        return 0
    fi
    printf 'upstream: %s/%s has no release or tag\n' "$host" "$repo" >&2
    upstream_cause "$host/$repo has no release or tag"
    return 1
}
