#!/bin/sh
# Aethergram repo checks.
#
#   Scripts/run-checks.sh               every gate; needs Xcode
#   Scripts/run-checks.sh --portable    the gates that need no Apple tool, which is what CI runs on Linux
#
# Both need the release tags, so not a shallow clone. Neither needs the network, except that Linux
# fetches swift-crypto.
#
# The leak scan runs first because it is milliseconds and its failure is about what is committed
# rather than what the code does. The commit-message gate is proved next on known-bad input, since
# a gate that never fires looks exactly like one that passes. The release heading gate is proved
# on the refusals a tag push would make, the version stamp gate holds the version a signal carries
# to that heading, and `swift test` is the correctness gate. Then the gates only a Mac can run: the
# build gates compile what the suite cannot reach, the consumer fixture compiles what a host writes,
# and the api-break gate holds the public API to what the release being prepared may change.

set -u

PORTABLE=""
case "${1:-}" in
    "") ;;
    --portable) PORTABLE=1 ;;
    *) printf 'usage: run-checks.sh [--portable]\n' >&2; exit 2 ;;
esac

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

PASS=0
FAIL=0
CURRENT=""

it() { CURRENT="$1"; STARTED="$(date +%s)"; }
took() { echo "$(($(date +%s) - STARTED)) s"; }
# Count first, print second. A printf that fails to write -- a full disk, a closed pipe -- must
# still leave FAIL nonzero, or a real failure becomes exit 0 on the run a release gates on.
pass() { PASS=$((PASS + 1)); printf '  ok    %s (%s)\n' "$CURRENT" "$(took)"; }
fail() { FAIL=$((FAIL + 1)); printf '  FAIL  %s (%s)\n         %s\n' "$CURRENT" "$(took)" "$1"; }
finish() {
    printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
    [ "$FAIL" -eq 0 ]
    exit
}

printf '\nleak scan\n'

# The tree is what this reads. A squash replaces a branch's commits with the pull request's title and
# description, so a branch's messages never land: the commit-msg hook reads them as they are
# written, and `scan-for-leaks.sh --all` audits all of history.
it "nothing tracked identifies a consumer, a person, or a machine"
OUT="$("$ROOT/Scripts/scan-for-leaks.sh" 2>&1)"; SCAN_RC=$?
if [ "$SCAN_RC" -eq 0 ]; then
    pass
else
    printf '%s\n' "$OUT"
    fail "Scripts/scan-for-leaks.sh refused the tree"
fi

# The hook is only worth having once it has been watched refusing input it is meant to refuse.
TMP="$(mktemp -d "${TMPDIR:-/tmp}/aethergram-checks.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

# Each shape the file scan refuses is assembled at run time, from a printf argument or `$FOREIGN`,
# so no line of this file carries one and the scan exempts none of it. `$FOREIGN` is the lowest
# number the scan reads as a foreign issue number and `$OWN` the highest it lets pass, so a scan that
# moves that floor fails here.
FOREIGN=200
OWN=199
NEAR=7

it "a leak staged then reverted in the working tree is still refused"
CLONE="$TMP/clone"
mkdir -p "$CLONE/Scripts"
cp "$ROOT/Scripts/scan-for-leaks.sh" "$CLONE/Scripts/scan-for-leaks.sh"
chmod +x "$CLONE/Scripts/scan-for-leaks.sh"
(
    cd "$CLONE" \
    && git init -q \
    && printf 'see /Users/%s\n' example > leak.txt \
    && git add leak.txt \
    && printf 'clean\n' > leak.txt
)
# Trust nothing about the fixture: confirm it actually staged a leak the working copy no
# longer carries, or a scanner that always refuses would pass this test for the wrong reason.
(cd "$CLONE" && git diff --quiet); WORKING_RC=$?
(cd "$CLONE" && git diff --cached --quiet); STAGED_RC=$?
OUT="$(cd "$CLONE" && ./Scripts/scan-for-leaks.sh 2>&1)"; SCAN_RC=$?
if [ "$WORKING_RC" -eq 0 ] || [ "$STAGED_RC" -eq 0 ]; then
    fail "the fixture did not leave a staged file whose working copy differs"
elif [ "$SCAN_RC" -eq 0 ]; then
    fail "a leak staged then reverted in the working tree was not caught"
elif ! printf '%s\n' "$OUT" | grep -q "absolute home path" || ! printf '%s\n' "$OUT" | grep -q "leak.txt"; then
    fail "the scanner refused for a reason other than the staged leak"
else
    pass
fi

it "a scan with no work tree to read fails rather than reporting clean"
NOTREE="$TMP/no-tree"
mkdir -p "$NOTREE/Scripts"
cp "$ROOT/Scripts/scan-for-leaks.sh" "$NOTREE/Scripts/scan-for-leaks.sh"
chmod +x "$NOTREE/Scripts/scan-for-leaks.sh"
# The ceiling keeps git from finding a repository above the fixture, wherever TMPDIR points.
if (cd "$NOTREE" && GIT_CEILING_DIRECTORIES="$TMP" git rev-parse --is-inside-work-tree >/dev/null 2>&1); then
    fail "the fixture is inside a work tree"
else
    OUT="$(cd "$NOTREE" && GIT_CEILING_DIRECTORIES="$TMP" ./Scripts/scan-for-leaks.sh 2>&1)"; SCAN_RC=$?
    if [ "$SCAN_RC" -ne 2 ] || printf '%s\n' "$OUT" | grep -q '^clean$'; then
        printf '%s\n' "$OUT"
        fail "a scan outside a work tree exited $SCAN_RC rather than 2"
    else
        pass
    fi
fi

it "a leak staged into the runner is refused"
RUNNER="$TMP/runner"
mkdir -p "$RUNNER/Scripts"
cp "$ROOT/Scripts/scan-for-leaks.sh" "$ROOT/Scripts/run-checks.sh" "$RUNNER/Scripts/"
chmod +x "$RUNNER/Scripts/scan-for-leaks.sh"
(cd "$RUNNER" && git init -q && git add Scripts)
# The unmodified runner must scan clean first, or a scanner that refuses the runner wholesale
# would pass this test for the wrong reason.
if ! OUT="$(cd "$RUNNER" && ./Scripts/scan-for-leaks.sh 2>&1)"; then
    printf '%s\n' "$OUT"
    fail "the unmodified runner was refused"
else
    printf '# see /Users/%s\n' somebody >> "$RUNNER/Scripts/run-checks.sh"
    (cd "$RUNNER" && git add Scripts/run-checks.sh)
    OUT="$(cd "$RUNNER" && ./Scripts/scan-for-leaks.sh 2>&1)"; SCAN_RC=$?
    if [ "$SCAN_RC" -eq 0 ]; then
        fail "a leak staged into the runner was accepted"
    elif ! printf '%s\n' "$OUT" | grep -q 'absolute home path: Scripts/run-checks.sh:.*somebody'; then
        printf '%s\n' "$OUT"
        fail "the scanner refused for a reason other than the staged line"
    else
        pass
    fi
fi

# One row a shape the file scan refuses: what is staged, and the label its refusal must name,
# since a line can match more than one pattern and only its own proves that one is there. The
# message tier reads one expression of its own, so its rows prove nothing about these. Rows are
# read on fd 3 so nothing in the loop can consume them from stdin.
AT=@
WHO=somebody
_n=0
while IFS='|' read -r name label line <&3; do
    _n=$((_n + 1))
    it "$name staged into a tracked file is refused"
    SHAPE="$TMP/file-shape-$_n"
    mkdir -p "$SHAPE/Scripts"
    cp "$ROOT/Scripts/scan-for-leaks.sh" "$SHAPE/Scripts/scan-for-leaks.sh"
    chmod +x "$SHAPE/Scripts/scan-for-leaks.sh"
    (cd "$SHAPE" && git init -q && printf '%s\n' "$line" > note.txt && git add note.txt)
    OUT="$(cd "$SHAPE" && ./Scripts/scan-for-leaks.sh 2>&1)"; SCAN_RC=$?
    if [ "$SCAN_RC" -eq 0 ]; then
        fail "$name staged into a tracked file was accepted"
    elif ! printf '%s\n' "$OUT" | grep -qF "$label: note.txt:"; then
        printf '%s\n' "$OUT"
        fail "the scanner refused for a reason other than $label"
    else
        pass
    fi
done 3<<EOF
a Linux home path|absolute home path|see /home/$WHO/notes
an email address|email address|write to someone${AT}example.com
a cross-repo issue reference|cross-repo issue reference|see foo/bar#$FOREIGN
a cross-repo reference to a dotted name|cross-repo issue reference|see foo/.bar.baz#$NEAR
a foreign issue number|foreign issue number|see #$FOREIGN
another repo's name on a low number|foreign issue number|see widget#$OWN
a private record reference|private record reference|see DR-$FOREIGN
a private ruling reference|private record reference|see RL-$FOREIGN
an issue URL|issue or pull request URL|see github.com/foo/bar/issues/$FOREIGN
a pull request URL|issue or pull request URL|see github.com/foo/bar/pull/$FOREIGN
EOF

printf '\ncommit message gate\n'

it "an ordinary message is accepted"
printf 'fix: a thing\n\nOne sentence saying why.\n' > "$TMP/clean"
if OUT="$("$ROOT/Scripts/scan-for-leaks.sh" --message "$TMP/clean" 2>&1)"; then
    pass
else
    printf '%s\n' "$OUT"
    fail "a clean message was refused"
fi

it "this repo's own issue numbers are accepted"
printf 'fix: a thing (#%s)\n\nCloses #%s\n' "$OWN" "$OWN" > "$TMP/own-number"
if OUT="$("$ROOT/Scripts/scan-for-leaks.sh" --message "$TMP/own-number" 2>&1)"; then
    pass
else
    printf '%s\n' "$OUT"
    fail "a message naming this repo's own issue was refused"
fi

# One row a shape the message scan refuses, as the subject or in the body. A refused message names
# no pattern, so each row matches exactly one alternative: the cross-repo number stays under the
# foreign-number floor, and an address in a co-author trailer is set aside before the address
# pattern reads the line, so an agent's co-author is refused by the trailer rule alone. A
# co-author trailer with no address is not one GitHub credits, so it is refused as a trailer
# rather than read as a person. A `#` line is still scanned,
# since whether git strips it depends on how the commit was made. GitHub's merge subject is refused
# here although history forgives it, because no hook ever sees one GitHub wrote.
_n=0
while IFS='|' read -r name where line <&3; do
    _n=$((_n + 1))
    it "$name in a message is refused"
    if [ "$where" = subject ]; then
        printf '%s\n' "$line" > "$TMP/message-shape-$_n"
    else
        printf 'fix: a thing\n\n%s\n' "$line" > "$TMP/message-shape-$_n"
    fi
    if "$ROOT/Scripts/scan-for-leaks.sh" --message "$TMP/message-shape-$_n" >/dev/null 2>&1; then
        fail "a message carrying $name was accepted"
    else
        pass
    fi
done 3<<EOF
a macOS home path|body|See /Users/$WHO/notes.
a Linux home path|body|See /home/$WHO/notes.
an email address|body|Reported by someone${AT}example.com.
a cross-repo issue reference|body|See foo/bar#$NEAR.
a cross-repo reference to a dotted name|body|See foo/.bar.baz#$NEAR.
an issue number|body|See #$FOREIGN for why.
another repo's name on a low number|body|See widget#$OWN.
a pull request number ending the subject|subject|fix: crash when the widget reloads (#$FOREIGN)
GitHub's merge subject|subject|Merge pull request #$FOREIGN from seriouslysean/x
a private record reference|body|See DR-$FOREIGN.
a private ruling reference|body|See RL-$FOREIGN.
an issue URL|body|See github.com/foo/bar/issues/$NEAR
an issue URL on a # line|body|# see github.com/foo/bar/issues/$NEAR
a pull request URL|body|See github.com/foo/bar/pull/$NEAR.
a session trailer|body|Agent-Session: 0f21
a session id trailer|body|Agent-Session-Id: 0f21
a session trailer in lower case|body|agent-session: 0f21
a co-author trailer with no address|body|Co-authored-by: someone
a co-author trailer with no address in title case|body|Co-Authored-By: someone
an app account as co-author|body|Co-authored-by: dependabot[bot] <49699333+dependabot[bot]${AT}users.noreply.github.com>
an agent's no-reply address as co-author|body|Co-Authored-By: Claude <noreply${AT}anthropic.com>
an agent's hyphenated no-reply address as co-author|body|Co-authored-by: Agent <no-reply${AT}example.com>
a home path in a person's co-author trailer|body|Co-authored-by: Drizzt /Users/$WHO <drizzt${AT}example.org>
Anthropic's domain as co-author|body|Co-authored-by: Claude <claude${AT}anthropic.com>
a home path in a co-author's address|body|Co-authored-by: Drizzt <x/Users/$WHO${AT}example.org>
a cross-repo issue in a co-author's address|body|Co-authored-by: Drizzt <foo/bar#$NEAR${AT}example.org>
a private record in a co-author's address|body|Co-authored-by: Drizzt <DR-$FOREIGN${AT}example.org>
an issue URL in a co-author's address|body|Co-authored-by: Drizzt <github.com/foo/bar/issues/$NEAR${AT}example.org>
EOF

# A person credited the way GitHub writes it, on a squash merge or by hand, is not a leak: GitHub
# adds one for the maintainer whenever the commit author is not the pull request's.
_n=0
while IFS='|' read -r name line <&3; do
    _n=$((_n + 1))
    it "$name in a message is accepted"
    printf 'fix: a thing\n\nOne sentence saying why.\n\n%s\n' "$line" > "$TMP/message-person-$_n"
    if OUT="$("$ROOT/Scripts/scan-for-leaks.sh" --message "$TMP/message-person-$_n" 2>&1)"; then
        pass
    else
        printf '%s\n' "$OUT"
        fail "a message crediting $name was refused"
    fi
done 3<<EOF
a person as co-author|Co-authored-by: Drizzt Do'Urden <drizzt${AT}example.org>
a person as co-author in title case|Co-Authored-By: Drizzt Do'Urden <drizzt${AT}example.org>
a person's GitHub no-reply address as co-author|Co-authored-by: Drizzt Do'Urden <12345+drizzt${AT}users.noreply.github.com>
EOF

# A read that fails leaves nothing to match, so each of these must fail the scan rather than let
# it print clean over input it never saw.
it "a message in another encoding is still scanned"
printf 'fix: caf\351\n\nAgent-Session: 0f21\n' > "$TMP/latin1"
OUT="$(LC_ALL=en_US.UTF-8 "$ROOT/Scripts/scan-for-leaks.sh" --message "$TMP/latin1" 2>&1)"; SCAN_RC=$?
# Refusing the unreadable message is not enough: the scan must have read it and found the trailer.
if [ "$SCAN_RC" -ne 1 ] || ! printf '%s\n' "$OUT" | grep -q 'message: 3:Agent-Session'; then
    printf '%s\n' "$OUT"
    fail "a message with a byte invalid in the caller's locale exited $SCAN_RC without its trailer refused"
else
    pass
fi

it "a message the scan cannot read fails rather than reporting clean"
OUT="$("$ROOT/Scripts/scan-for-leaks.sh" --message "$TMP/no-such-message" 2>&1)"; SCAN_RC=$?
if [ "$SCAN_RC" -ne 2 ] || printf '%s\n' "$OUT" | grep -q '^clean$'; then
    printf '%s\n' "$OUT"
    fail "a missing message file exited $SCAN_RC rather than 2"
else
    pass
fi

# Each grep in the message tier is failed alone, by a stand-in that errors on that grep's flags and
# runs the real one otherwise, so dropping either check fails its own row.
REAL_GREP="$(command -v grep)"
for flags in -nE -inE; do
    it "a message grep that fails on $flags fails the scan rather than reporting clean"
    FAKE="$TMP/fake-grep$flags"
    mkdir -p "$FAKE"
    printf '#!/bin/sh\n[ "$1" = "%s" ] && exit 2\nexec "%s" "$@"\n' "$flags" "$REAL_GREP" > "$FAKE/grep"
    chmod +x "$FAKE/grep"
    OUT="$(PATH="$FAKE:$PATH" "$ROOT/Scripts/scan-for-leaks.sh" --message "$TMP/clean" 2>&1)"; SCAN_RC=$?
    if [ "$SCAN_RC" -ne 2 ] || printf '%s\n' "$OUT" | grep -q '^clean$'; then
        printf '%s\n' "$OUT"
        fail "a failing grep on $flags exited $SCAN_RC rather than 2"
    else
        pass
    fi
done

# The history tier reads `%H %s` lines rather than a message file, so it is proved on real commits.
# These are throwaway repos: the hooks are switched off so a fixture meant to be refused can exist.
fixture_git() {
    git -c user.name=fixture -c user.email=fixture -c commit.gpgsign=false \
        -c core.hooksPath=/dev/null "$@"
}

# A repository named $1 with the scanner in it and one commit, whose message is the arguments after.
history_repo() {
    HIST="$TMP/history-$1"; shift
    mkdir -p "$HIST/Scripts" && cp "$ROOT/Scripts/scan-for-leaks.sh" "$HIST/Scripts/" \
        && fixture_git -C "$HIST" init -q && fixture_git -C "$HIST" commit -q --allow-empty "$@"
}
# The same with a side branch merged into it under the subject $2.
history_merge() {
    history_repo "$1" -m 'fix: a thing' \
        && fixture_git -C "$HIST" checkout -q -b side \
        && fixture_git -C "$HIST" commit -q --allow-empty -m 'fix: another thing' \
        && fixture_git -C "$HIST" checkout -q - \
        && fixture_git -C "$HIST" merge -q --no-ff -m "$2" side
}
history_scan() { OUT="$(cd "$HIST" && ./Scripts/scan-for-leaks.sh --all 2>&1)"; }
accepted_in_history() {
    if history_scan; then pass; else printf '%s\n' "$OUT"; fail "$1 was refused in history"; fi
}
# The number is what each refused message carries, so a refusal that does not name it is for another
# reason.
refused_in_history() {
    if history_scan; then
        fail "$1 was accepted in history"
    elif ! printf '%s\n' "$OUT" | grep -q "#$FOREIGN"; then
        printf '%s\n' "$OUT"
        fail "the scanner refused for a reason other than $1"
    else
        pass
    fi
}
MERGE_SUBJECT="Merge pull request #$FOREIGN from seriouslysean/$FOREIGN-a-branch"

it "a merge commit carrying GitHub's merge subject is accepted in history"
history_merge ok "$MERGE_SUBJECT" || fail "the fixture history could not be built"
accepted_in_history "the subject GitHub writes on a merge commit"

it "a pull request number ending a subject is refused in history"
history_repo squash -m "fix: crash when the widget reloads (#$FOREIGN)" || fail "the fixture history could not be built"
refused_in_history "a subject ending in a pull request number"

it "a merge subject on a commit that is not a merge is refused in history"
history_repo typed-merge -m "$MERGE_SUBJECT" || fail "the fixture history could not be built"
refused_in_history "a merge subject typed onto a single-parent commit"

it "a merge subject naming another owner is refused in history"
history_merge other-owner "Merge pull request #$FOREIGN from another-owner/$FOREIGN-a-branch" \
    || fail "the fixture history could not be built"
refused_in_history "a merge subject naming another owner"

it "a merge subject's shape in a body is still refused in history"
history_repo body -m 'fix: a thing' -m "$MERGE_SUBJECT" || fail "the fixture history could not be built"
refused_in_history "a merge subject's shape in a body"

it "a person's co-author trailer on a squash merge is accepted in history"
history_repo person -m 'chore: a thing (#7)' -m "Co-authored-by: Drizzt Do'Urden <drizzt${AT}example.org>" \
    || fail "the fixture history could not be built"
accepted_in_history "a person's co-author trailer"

it "what a verbose commit appends below the scissors line is not scanned"
printf 'fix: a thing\n\n# ------------------------ >8 ------------------------\ndiff --git a/x b/x\n+see #%s\n' "$FOREIGN" > "$TMP/verbose"
if OUT="$("$ROOT/Scripts/scan-for-leaks.sh" --message "$TMP/verbose" 2>&1)"; then
    pass
else
    printf '%s\n' "$OUT"
    fail "the diff a verbose commit appends was scanned"
fi

printf '\nrelease heading gate\n'

# CI runs the check on a tag push only, so every refusal it can make is proved here, on each run.
heading_gate() { "$ROOT/Scripts/check-release-heading.sh" "$1" --changelog "$2"; }
EM="$(printf '\342\200\224')"
heading_fixture() { printf '# Changelog\n\nIntro.\n\n%s\n\nBody.\n\n## 0.3.2 %s 2026-09-23\n' "$1" "$EM" > "$2"; }

it "the tag v0.3.2 was cut from matches its own CHANGELOG's heading"
git -C "$ROOT" show v0.3.2:CHANGELOG.md > "$TMP/changelog-v0.3.2" 2>/dev/null
if OUT="$(heading_gate v0.3.2 "$TMP/changelog-v0.3.2" 2>&1)"; then
    pass
else
    printf '%s\n' "$OUT"
    fail "the heading gate refused the CHANGELOG v0.3.2 shipped with"
fi

it "a heading naming another release, one with no date, or a hyphen for the dash is refused"
MISSING=""
for CASE in "## 0.3.2 $EM 2026-09-23|the top heading is" "## 0.4.0|is not" "## 0.4.0 - 2026-09-23|is not" \
    "## Unreleased|the top heading is" "## 0.4.0 $EM soon|is not" "##$(printf '\t')0.4.0 $EM 2026-10-01|is not"; do
    HEADING="${CASE%|*}"; REASON="${CASE##*|}"
    heading_fixture "$HEADING" "$TMP/changelog-bad"
    OUT="$(heading_gate v0.4.0 "$TMP/changelog-bad" 2>&1)"; GATE_RC=$?
    { [ "$GATE_RC" -eq 1 ] && printf '%s\n' "$OUT" | grep -qF "$REASON"; } \
        || MISSING="$MISSING [$HEADING: exit $GATE_RC, $OUT]"
done
heading_fixture "## 0.4.0 $EM 2026-10-01" "$TMP/changelog-good"
if [ -n "$MISSING" ]; then
    fail "not refused as expected:$MISSING"
elif ! OUT="$(heading_gate v0.4.0 "$TMP/changelog-good" 2>&1)"; then
    printf '%s\n' "$OUT"
    fail "the same fixture with a dated 0.4.0 heading was refused, so the refusals are not about the heading"
else
    pass
fi

# SemVer 2.0.0 item 2: a version number must not contain leading zeroes.
it "a tag that is not vX.Y.Z, or has a leading zero, cannot run the heading gate"
MISSING=""
heading_fixture "## 0.04.0 $EM 2026-10-01" "$TMP/changelog-zero"
for CASE in "0.4.0|$TMP/changelog-good" "v0.04.0|$TMP/changelog-zero"; do
    OUT="$(heading_gate "${CASE%|*}" "${CASE##*|}" 2>&1)"; GATE_RC=$?
    [ "$GATE_RC" -eq 2 ] || MISSING="$MISSING [${CASE%|*}: exit $GATE_RC, $OUT]"
done
if [ -n "$MISSING" ]; then
    fail "exited other than 2:$MISSING"
else
    pass
fi

printf '\nversion stamp gate\n'

# The heading gate holds the tag to the heading; this one holds the stamped version to it, on every
# run rather than on a tag push, so a release that forgot the constant fails before it is tagged.
stamp_gate() { "$ROOT/Scripts/check-version-stamp.sh" --source "$1" --changelog "$2"; }
stamp_fixture() { printf 'enum Aethergram {\n    static let name = "Aethergram"\n%s\n}\n' "$1" > "$2"; }

# Proved on the package's own history first: 0.5.0 stamped 2.1.0.
it "the 2.1.0 that v0.5.0 stamped under a 0.5.0 heading is refused"
git -C "$ROOT" show v0.5.0:Sources/AethergramCore/Aethergram.swift > "$TMP/stamp-v0.5.0.swift" 2>/dev/null
git -C "$ROOT" show v0.5.0:CHANGELOG.md > "$TMP/changelog-v0.5.0" 2>/dev/null
OUT="$(stamp_gate "$TMP/stamp-v0.5.0.swift" "$TMP/changelog-v0.5.0" 2>&1)"; GATE_RC=$?
if [ "$GATE_RC" -ne 1 ] || ! printf '%s\n' "$OUT" | grep -qF 'is 2.1.0, but the top heading is "## 0.5.0 '; then
    printf '%s\n' "$OUT"
    fail "the stamp gate exited $GATE_RC rather than 1, or did not name the two versions v0.5.0 shipped"
else
    pass
fi

# A heading's version is its first word, whole: one with a suffix or a fourth part names no release.
it "a constant behind the heading, one ahead of it, or a heading naming no release is refused"
MISSING=""
heading_fixture "## Unreleased" "$TMP/changelog-unreleased"
heading_fixture "## 0.4.0x $EM 2026-10-01" "$TMP/changelog-suffixed"
heading_fixture "## 0.4.0.1 $EM 2026-10-01" "$TMP/changelog-four-part"
# A tab after the hashes is still the top heading, so the 0.3.2 heading under it is not the one read.
heading_fixture "$(printf '##\t0.4.0 %s 2026-10-01' "$EM")" "$TMP/changelog-tabbed"
for CASE in "0.3.2|$TMP/changelog-good" "0.4.1|$TMP/changelog-good" "0.4.0|$TMP/changelog-unreleased" \
    "0.4.0|$TMP/changelog-suffixed" "0.4.0|$TMP/changelog-four-part" "0.3.2|$TMP/changelog-tabbed" \
    "0.04.0|$TMP/changelog-zero"; do
    STAMP="${CASE%|*}"; AGAINST="${CASE##*|}"
    stamp_fixture "    static let version = \"$STAMP\"" "$TMP/stamp-bad.swift"
    OUT="$(stamp_gate "$TMP/stamp-bad.swift" "$AGAINST" 2>&1)"; GATE_RC=$?
    { [ "$GATE_RC" -eq 1 ] && printf '%s\n' "$OUT" | grep -qF "is $STAMP, but the top heading is"; } \
        || MISSING="$MISSING [$STAMP against ${AGAINST##*/}: exit $GATE_RC, $OUT]"
done
stamp_fixture '    static let version = "0.4.0"' "$TMP/stamp-good.swift"
if [ -n "$MISSING" ]; then
    fail "not refused as expected:$MISSING"
elif ! OUT="$(stamp_gate "$TMP/stamp-good.swift" "$TMP/changelog-good" 2>&1)"; then
    printf '%s\n' "$OUT"
    fail "the same fixture stamping 0.4.0 under a 0.4.0 heading was refused, so the refusals are not about the version"
else
    pass
fi

# The commented case is the one that matters: the text of a declaration inside a comment, beside a
# real one the literal form does not match, must not be read as the constant.
it "a source with no constant, two of them, or one that is not a literal X.Y.Z cannot run the stamp gate"
MISSING=""
NL='
'
for DECLARATION in "" \
    "    static let version = \"0.4.0\"$NL    static let version = \"0.4.1\"" \
    "    /*$NL    static let version = \"0.4.0\"$NL    */$NL    public static let version = \"9.9.9\"" \
    "    /*$NL    static let version = \"0.4.0\"$NL    */$NL    public static$(printf '\t')let version = \"9.9.9\"" \
    '    public static let version = "0.4.0"' \
    '    static let version = "0.4"' \
    '    static let version = "\(major).4.0"' \
    '    static var version: String { "0.4.0" }'; do
    stamp_fixture "$DECLARATION" "$TMP/stamp-unreadable.swift"
    OUT="$(stamp_gate "$TMP/stamp-unreadable.swift" "$TMP/changelog-good" 2>&1)"; GATE_RC=$?
    [ "$GATE_RC" -eq 2 ] || MISSING="$MISSING [$DECLARATION: exit $GATE_RC, $OUT]"
done
if [ -n "$MISSING" ]; then
    fail "exited other than 2:$MISSING"
else
    pass
fi

it "the working tree stamps the release its CHANGELOG's top heading names"
if OUT="$("$ROOT/Scripts/check-version-stamp.sh" 2>&1)"; then
    pass
else
    printf '%s\n' "$OUT"
    fail "Scripts/check-version-stamp.sh refused the working tree"
fi

printf '\nadapter storage\n'

# No erase reaches a file an adapter wrote, so docs/SECURITY.md calls any such write a bug. An early
# build of this one kept a debug copy of every request. grep's 1 is "searched and found none"; 2 is
# "could not search", which must not pass.
disk_gate() { grep -rnE 'FileManager|FileHandle|OutputStream|UserDefaults|\.write\(' "$1"; [ $? -eq 1 ]; }

it "an adapter that writes to disk is refused"
printf 'func keep(_ body: Data) { try? body.write(to: debugURL) }\n' > "$TMP/AdapterWrites.swift"
if disk_gate "$TMP/AdapterWrites.swift" > /dev/null; then
    fail "an adapter writing its request body to a file passed"
elif disk_gate "$TMP/no-such-adapter" > /dev/null 2>&1; then
    fail "a search that read nothing passed"
else
    pass
fi

it "the adapter writes nothing to disk"
if OUT="$(disk_gate "$ROOT/Sources/AethergramTelemetryDeck")"; then
    pass
else
    printf '%s\n' "$OUT"
    fail "the adapter names a file or defaults API"
fi

printf '\nprivacy manifest\n'

# Apple's "collect" is transmitting off the device: the adapter transmits and the core never does, so
# the declaration ships in the adapter's bundle alone. `plutil` comes with the Swift toolchain on
# Linux and with macOS.
MANIFEST="Sources/AethergramTelemetryDeck/PrivacyInfo.xcprivacy"

# `raw` prints a bool as true or false, an array as its count, and a dictionary as its keys sorted,
# one a line; `-expect` refuses a value of another type, so a string "false" is not a bool.
plist_raw() { plutil -extract "$2" raw -expect "$3" -o - "$1" 2>/dev/null; }

# Every reason a manifest is not the adapter's declaration, one a line; nothing when it is. The
# declaration is TelemetryDeck's SDK's at 2.14.1, which sends the same hashed identifier. That SDK's
# UserDefaults reason covers its own reads; this package calls no required-reason API.
manifest_refusals() {
    _m="$1"
    [ -f "$_m" ] || { printf 'no file\n'; return; }
    plutil -lint "$_m" >/dev/null 2>&1 || { printf 'not a valid property list\n'; return; }
    # A key path cannot name the root, so its keys are read from a copy nested one level down.
    _root="$TMP/manifest-root.plist"
    rm -f "$_root"
    _keys="$(plutil -create xml1 "$_root" \
        && plutil -insert m -json "$(plutil -convert json -o - "$_m")" "$_root" \
        && plist_raw "$_root" m dictionary)"
    [ "$_keys" = "$(printf '%s\n' NSPrivacyAccessedAPITypes NSPrivacyCollectedDataTypes \
        NSPrivacyTracking NSPrivacyTrackingDomains)" ] \
        || printf 'the top-level keys are [%s]\n' "$(printf '%s' "$_keys" | tr '\n' ' ')"
    [ "$(plist_raw "$_m" NSPrivacyTracking bool)" = false ] || printf 'NSPrivacyTracking is not false\n'
    [ "$(plist_raw "$_m" NSPrivacyTrackingDomains array)" = 0 ] \
        || printf 'NSPrivacyTrackingDomains is not an empty array\n'
    [ "$(plist_raw "$_m" NSPrivacyAccessedAPITypes array)" = 0 ] \
        || printf 'NSPrivacyAccessedAPITypes is not an empty array\n'
    _count="$(plist_raw "$_m" NSPrivacyCollectedDataTypes array)"
    [ "$_count" = 2 ] \
        || printf 'NSPrivacyCollectedDataTypes holds %s types rather than 2\n' "${_count:-no array of}"
    _i=0
    _types=""
    while [ "$_i" -lt "${_count:-0}" ]; do
        _e="NSPrivacyCollectedDataTypes.$_i"
        _t="$(plist_raw "$_m" "$_e.NSPrivacyCollectedDataType" string)"
        [ -n "$_t" ] || _t="entry $_i"
        [ "$(plist_raw "$_m" "$_e" dictionary)" = "$(printf '%s\n' NSPrivacyCollectedDataType \
            NSPrivacyCollectedDataTypeLinked NSPrivacyCollectedDataTypePurposes \
            NSPrivacyCollectedDataTypeTracking)" ] \
            || printf '%s: the keys are not exactly the four a collected type declares\n' "$_t"
        [ "$(plist_raw "$_m" "$_e.NSPrivacyCollectedDataTypeLinked" bool)" = false ] \
            || printf '%s: NSPrivacyCollectedDataTypeLinked is not false\n' "$_t"
        [ "$(plist_raw "$_m" "$_e.NSPrivacyCollectedDataTypeTracking" bool)" = false ] \
            || printf '%s: NSPrivacyCollectedDataTypeTracking is not false\n' "$_t"
        { [ "$(plist_raw "$_m" "$_e.NSPrivacyCollectedDataTypePurposes" array)" = 1 ] \
            && [ "$(plist_raw "$_m" "$_e.NSPrivacyCollectedDataTypePurposes.0" string)" \
                = NSPrivacyCollectedDataTypePurposeAnalytics ]; } \
            || printf '%s: NSPrivacyCollectedDataTypePurposes is not analytics alone\n' "$_t"
        _types="$_types$_t
"
        _i=$((_i + 1))
    done
    [ "$(printf '%s' "$_types" | LC_ALL=C sort)" = "$(printf '%s\n' NSPrivacyCollectedDataTypeDeviceID \
        NSPrivacyCollectedDataTypeProductInteraction)" ] \
        || printf 'the types are [%s] rather than Device ID and Product Interaction once each\n' \
            "$(printf '%s' "$_types" | paste -s -d ' ' -)"
}

it "a malformed privacy manifest is refused"
printf '<?xml version="1.0"?>\n<plist version="1.0"><dict><key>NSPrivacyTracking</key></dict>\n' > "$TMP/bad.xcprivacy"
if plutil -lint "$TMP/bad.xcprivacy" >/dev/null 2>&1; then
    fail "plutil accepted a manifest with no closing plist element and a key with no value"
else
    pass
fi

it "a manifest declaring a linked type, or a type beyond the two, is refused"
# Copies of the committed manifest, each broken one way, so each refusal is read for its own reason.
if [ -n "$(manifest_refusals "$ROOT/$MANIFEST")" ]; then
    fail "$MANIFEST is itself refused, so refusing a copy of it proves nothing"
else
    cp "$ROOT/$MANIFEST" "$TMP/linked.xcprivacy"
    plutil -replace NSPrivacyCollectedDataTypes.0.NSPrivacyCollectedDataTypeLinked -bool YES "$TMP/linked.xcprivacy"
    cp "$ROOT/$MANIFEST" "$TMP/extra.xcprivacy"
    plutil -insert NSPrivacyCollectedDataTypes -json '{"NSPrivacyCollectedDataType":
        "NSPrivacyCollectedDataTypePurchaseHistory", "NSPrivacyCollectedDataTypeLinked": false,
        "NSPrivacyCollectedDataTypeTracking": false,
        "NSPrivacyCollectedDataTypePurposes": ["NSPrivacyCollectedDataTypePurposeAnalytics"]}' \
        -append "$TMP/extra.xcprivacy"
    LINKED="$(manifest_refusals "$TMP/linked.xcprivacy")"
    EXTRA="$(manifest_refusals "$TMP/extra.xcprivacy")"
    if ! printf '%s\n' "$LINKED" | grep -q 'NSPrivacyCollectedDataTypeLinked is not false'; then
        fail "a type marked linked was not refused as linked: [${LINKED:-accepted}]"
    elif ! printf '%s\n' "$EXTRA" | grep -q 'holds 3 types rather than 2'; then
        fail "a third type was not refused as one beyond the two: [${EXTRA:-accepted}]"
    else
        pass
    fi
fi

it "the privacy manifest declares no linked, tracking, or extra type, and no tracking or required-reason API"
REFUSALS="$(manifest_refusals "$ROOT/$MANIFEST")"
if [ -n "$REFUSALS" ]; then
    fail "$MANIFEST is not the declaration the adapter makes:
$(printf '%s\n' "$REFUSALS" | sed 's/^/           /')"
else
    pass
fi

printf '\nroot package\n'

# What the manifest reads: Linux has no CryptoKit, so there it brings swift-crypto.
if [ "$(uname -s)" = Linux ]; then
    AETHERGRAM_LINUX_TESTS=1
    export AETHERGRAM_LINUX_TESTS
fi

FIXTURE="$ROOT/Tests/Fixtures/ConsumerHost"

# A copy of the package to break on purpose, so a gate is watched refusing before it is trusted.
# The consumer fixture is left out: it is no part of the package, and a local run may have left
# its build directory in it.
copy_package() {
    mkdir -p "$1/Tests" && cp -R "$ROOT/Package.swift" "$ROOT/Sources" "$1/" || return 1
    for _dir in "$ROOT"/Tests/*; do
        [ "$_dir" = "$ROOT/Tests/Fixtures" ] || cp -R "$_dir" "$1/Tests/" || return 1
    done
}

# `swift test` at the root must not run the fixture's suite as its own, or compile its sources.
root_takes_fixture() { swift package --package-path "$1" describe 2>&1 | grep -q 'Tests/Fixtures\|ConsumerHost'; }

it "the root package takes no target or source from the fixture"
BAD="$TMP/root-takes-fixture"
copy_package "$BAD"
mkdir -p "$BAD/Tests/Fixtures" && cp -R "$FIXTURE" "$BAD/Tests/Fixtures/"
rm -rf "$BAD/Tests/Fixtures/ConsumerHost/.build"
printf 'package.targets.append(.target(name: "FixtureProbe", path: "Tests/Fixtures/ConsumerHost/Sources/ConsumerHostExtension"))\n' \
    >> "$BAD/Package.swift"
if ! root_takes_fixture "$BAD"; then
    fail "a manifest with a target inside the fixture was not caught"
elif root_takes_fixture "$ROOT"; then
    swift package --package-path "$ROOT" describe | grep 'Tests/Fixtures\|ConsumerHost'
    fail "the root package describes something under Tests/Fixtures"
else
    pass
fi

printf '\nswift test\n'

# The sum of Swift Testing's summary lines: a toolchain that runs each test product separately
# prints one per product, and a run that matched nothing says 0 or prints none.
tests_run() { printf '%s\n' "$1" | sed -n 's/.*Test run with \([0-9][0-9]*\) tests\{0,1\} .*/\1/p' | awk '{ n += $1 } END { print n + 0 }'; }

# A floor rather than an exact count: suites grow in parallel lanes, and a floor only fails when
# tests go missing. Raise it when the suite grows; lower it only with the tests it lost named.
ROOT_TESTS_FLOOR=206
# Five tests are not compiled on Linux: its Foundation has no background URLSession (two), no
# redirect from a stubbed protocol and no backup flag, and one reads a Mac's model.
[ "$(uname -s)" = Linux ] && ROOT_TESTS_FLOOR=201
root_ran_enough() { [ "$1" -eq 0 ] && [ "$(tests_run "$2")" -ge "$ROOT_TESTS_FLOOR" ] 2>/dev/null; }

summary() { printf 'Test run with %s in 7 suites passed after 0.160 seconds.' "$1"; }
it "a run that reports each test product separately counts every product's tests"
SPLIT_RUN="$(summary "1 test")
$(summary "$((ROOT_TESTS_FLOOR - 1)) tests")"
if root_ran_enough 0 "$SPLIT_RUN"; then
    pass
else
    fail "read $(tests_run "$SPLIT_RUN") tests from two summaries of 1 and $((ROOT_TESTS_FLOOR - 1))"
fi

it "a run one test short of the floor is refused"
if root_ran_enough 0 "$(summary "$((ROOT_TESTS_FLOOR - 1)) tests")"; then
    fail "a run of $((ROOT_TESTS_FLOOR - 1)) tests passed a floor of $ROOT_TESTS_FLOOR"
else
    pass
fi

it "a run that prints no summary counts no tests and fails the floor"
NO_SUMMARY="warning: No matching test cases were run"
if [ "$(tests_run "$NO_SUMMARY")" = 0 ] && ! root_ran_enough 0 "$NO_SUMMARY"; then
    pass
else
    fail "read '$(tests_run "$NO_SUMMARY")' tests from a run with no summary"
fi

it "the package suite passes, running at least $ROOT_TESTS_FLOOR tests"
swift test --package-path "$ROOT" > "$TMP/root-tests.log" 2>&1; GATE_RC=$?
cat "$TMP/root-tests.log"
OUT="$(cat "$TMP/root-tests.log")"
if root_ran_enough "$GATE_RC" "$OUT"; then
    pass
else
    fail "swift test exited $GATE_RC having run $(tests_run "$OUT") tests; ROOT_TESTS_FLOOR is $ROOT_TESTS_FLOOR"
fi

# After the full run, so the build is warm. It exits 0 having run nothing.
it "a package run that executes no test is refused"
OUT="$(swift test --package-path "$ROOT" --filter NoSuchTestProbe 2>&1)"; GATE_RC=$?
if [ "$GATE_RC" -ne 0 ] || [ "$(tests_run "$OUT")" != 0 ]; then
    printf '%s\n' "$OUT"
    fail "the filtered run exited $GATE_RC or did not report 0 tests, so it proves nothing about the floor"
elif root_ran_enough "$GATE_RC" "$OUT"; then
    fail "a run of 0 tests passed the package suite's floor"
else
    pass
fi

if [ -n "$PORTABLE" ]; then
    printf '\nnot run here, they need Xcode\n'
    printf '  --    %s\n' 'iOS builds' 'privacy manifest in the iOS bundle' 'watchOS build' 'consumer fixture' 'API break'
    finish
fi

# Everything from here on needs Xcode.

# The api-break gate builds six versions of the package in a scratch directory of its own and shares
# nothing with the gates below, so it runs beside them: it is half the time the checks take. Its
# lines and its counts are read back at the end. The suite is over by then, because its timed tests
# want the machine quiet.
#
# Proved on the package's own history before it is trusted: 0.3.0 removed `SignalBatch.sessionID`
# and changed `Signal.init`, and 0.3.2 moved nothing. One scratch directory, so each tag builds once.
API="$TMP/api"
api_gate() { "$ROOT/Scripts/check-api-breaks.sh" --scratch "$API" "$@"; }
api_checks() {
    it "the break 0.3.0 made is refused when declared a patch"
    OUT="$(api_gate --base v0.2.1 --head v0.3.0 --release 0.2.2 2>&1)"; GATE_RC=$?
    if [ "$GATE_RC" -ne 1 ]; then
        printf '%s\n' "$OUT"
        fail "the gate exited $GATE_RC rather than 1 on a break declared a patch"
    elif ! printf '%s\n' "$OUT" | grep -q 'SignalBatch.sessionID has been removed' \
        || ! printf '%s\n' "$OUT" | grep -q 'Signal.init(name:parameters:floatValue:recordedAt:) has been removed'; then
        printf '%s\n' "$OUT"
        fail "the gate refused without naming the removed property and initializer"
    else
        pass
    fi

    it "the same break passes, and is still listed, when declared a 0.x minor"
    OUT="$(api_gate --base v0.2.1 --head v0.3.0 --release 0.3.0 2>&1)"; GATE_RC=$?
    if [ "$GATE_RC" -ne 0 ] || ! printf '%s\n' "$OUT" | grep -q 'SignalBatch.sessionID has been removed'; then
        printf '%s\n' "$OUT"
        fail "the gate exited $GATE_RC or did not list the break a minor may make"
    else
        pass
    fi

    it "a commit tagged for its release is compared with the release before it"
    OUT="$(api_gate --head v0.3.0 --release 0.3.0 2>&1)"; GATE_RC=$?
    if [ "$GATE_RC" -ne 0 ] || ! printf '%s\n' "$OUT" | grep -q '^api: v0.2.1 -> '; then
        printf '%s\n' "$OUT"
        fail "the gate exited $GATE_RC or did not compare the tagged v0.3.0 with v0.2.1"
    else
        pass
    fi

    it "a patch that moved nothing reports no break"
    OUT="$(api_gate --base v0.3.1 --head v0.3.2 --release 0.3.2 2>&1)"; GATE_RC=$?
    if [ "$GATE_RC" -ne 0 ] || [ "$(printf '%s\n' "$OUT" | grep -c ': no breaks$')" -ne 2 ]; then
        printf '%s\n' "$OUT"
        fail "the gate exited $GATE_RC or found a break between 0.3.1 and 0.3.2"
    else
        pass
    fi

    it "the working tree breaks nothing its CHANGELOG entry does not allow"
    if OUT="$(api_gate 2>&1)"; then
        printf '%s\n' "$OUT" | sed 's/^/        /'
        pass
    else
        printf '%s\n' "$OUT"
        fail "Scripts/check-api-breaks.sh refused the working tree against the last release"
    fi
}
(
    PASS=0
    FAIL=0
    api_checks
    printf '%s %s\n' "$PASS" "$FAIL" > "$TMP/api-counts"
) > "$TMP/api-checks.log" 2>&1 &
API_PID=$!

printf '\nbuild gates\n'

# `swift test` compiles the host in debug, so the iOS arms, the release arm of `#if DEBUG`, and
# extension safety are proved here instead: an iOS release build with -application-extension, which
# a host's widget or share extension links under. Warnings stay non-fatal until the known iOS 18
# deprecation in EnvironmentSnapshot.swift is gone; -warnings-as-errors waits on that.
IOS_SDK="$(xcrun --sdk iphoneos --show-sdk-path)" || IOS_SDK=""
ios_build() {
    _pkg="$1"; _scratch="$2"; shift 2
    [ -n "$IOS_SDK" ] || { printf 'xcrun found no iphoneos SDK\n'; return 1; }
    swift build --package-path "$_pkg" --scratch-path "$_scratch" \
        -c release --triple arm64-apple-ios18.0 --sdk "$IOS_SDK" -Xswiftc -application-extension \
        --explicit-target-dependency-import-check error "$@"
}
# The core alone, into a scratch path that has never held the adapter's module, so the build proves
# the core compiles with no adapter in reach rather than finding one left over from a full build.
core_gate() { ios_build "$1" "$2" --target AethergramCore; }
package_gate() { ios_build "$1" "$2" --target Aethergram; }

it "the core builds for iOS release with no adapter in reach"
if OUT="$(core_gate "$ROOT" "$TMP/ios" 2>&1)"; then
    pass
else
    printf '%s\n' "$OUT"
    fail "the core did not build alone for iOS release"
fi

it "the package builds for iOS release as extension-safe"
if OUT="$(package_gate "$ROOT" "$TMP/ios" 2>&1)"; then
    pass
else
    printf '%s\n' "$OUT"
    fail "the package did not build for iOS release with -application-extension"
fi

# Apple reads an SDK's manifest out of the bundle it ships in, so it is checked where the build put
# it rather than only where it is committed.
ADAPTER_BUNDLE="Aethergram_AethergramTelemetryDeck.bundle"

it "the privacy manifest ships in the adapter's iOS bundle, and no other bundle carries one"
SOURCED="$(cd "$ROOT" && find Sources -name '*.xcprivacy')"
BUNDLED="$(find "$TMP/ios" -path "*/$ADAPTER_BUNDLE/PrivacyInfo.xcprivacy" 2>/dev/null | head -n 1)"
ELSEWHERE="$(find "$TMP/ios" -name '*.xcprivacy' ! -path "*/$ADAPTER_BUNDLE/*" 2>/dev/null)"
if [ "$SOURCED" != "$MANIFEST" ]; then
    fail "Sources holds [$(printf '%s' "$SOURCED" | tr '\n' ' ')] rather than $MANIFEST alone"
elif [ -z "$BUNDLED" ]; then
    fail "the iOS build produced no $ADAPTER_BUNDLE carrying PrivacyInfo.xcprivacy"
elif ! cmp -s "$ROOT/$MANIFEST" "$BUNDLED"; then
    fail "the bundled manifest differs from $MANIFEST"
elif [ -n "$ELSEWHERE" ]; then
    fail "the iOS build carries a manifest outside $ADAPTER_BUNDLE: [$(printf '%s' "$ELSEWHERE" | tr '\n' ' ')]"
else
    pass
fi

it "a core that imports the adapter is refused"
BAD="$TMP/core-imports-adapter"
copy_package "$BAD"
printf 'import AethergramTelemetryDeck\n' > "$BAD/Sources/AethergramCore/ImportsAdapter.swift"
OUT="$(core_gate "$BAD" "$BAD.build" 2>&1)"; GATE_RC=$?
if [ "$GATE_RC" -eq 0 ]; then
    fail "a core importing the adapter built"
elif ! printf '%s\n' "$OUT" | grep -q 'AethergramTelemetryDeck'; then
    printf '%s\n' "$OUT"
    fail "the core build failed for a reason other than the import"
else
    pass
fi

it "the iOS arm, the release arm, and extension-unsafe API are each compiled"
BAD="$TMP/unbuilt-arms"
copy_package "$BAD"
printf '#if os(iOS)\nlet iosArmProbe: Int = iosArmMarker\n#endif\n' > "$BAD/Sources/AethergramCore/IOSArm.swift"
printf '#if !DEBUG\nlet releaseArmProbe: Int = releaseArmMarker\n#endif\n' > "$BAD/Sources/AethergramCore/ReleaseArm.swift"
printf '#if os(iOS)\nimport UIKit\n@MainActor func extensionProbe() -> Any { UIApplication.shared }\n#endif\n' \
    > "$BAD/Sources/AethergramCore/ExtensionUnsafe.swift"
OUT="$(package_gate "$BAD" "$BAD.build" 2>&1)"; GATE_RC=$?
# Whole-module release reports every file's error in one pass, so one build proves all three; a
# missing marker names the arm the gate does not reach.
MISSING=""
for MARKER in iosArmMarker releaseArmMarker 'unavailable in application extensions'; do
    printf '%s\n' "$OUT" | grep -q "$MARKER" || MISSING="$MISSING [$MARKER]"
done
if [ "$GATE_RC" -eq 0 ] || [ -n "$MISSING" ]; then
    fail "the build gate exited $GATE_RC and never reached:$MISSING"
else
    pass
fi

# watchOS is declared but nothing else compiles it. The triple's version is the manifest's floor,
# so an API newer than the floor fails here.
WATCH_SDK="$(xcrun --sdk watchos --show-sdk-path)" || WATCH_SDK=""
watch_gate() {
    [ -n "$WATCH_SDK" ] || { printf 'xcrun found no watchos SDK\n'; return 1; }
    swift build --package-path "$1" --scratch-path "$2" \
        -c release --triple arm64_32-apple-watchos11.0 --sdk "$WATCH_SDK" -Xswiftc -application-extension \
        --explicit-target-dependency-import-check error --target Aethergram
}

it "the package builds for watchOS release at its floor"
if OUT="$(watch_gate "$ROOT" "$TMP/watchos" 2>&1)"; then
    pass
else
    printf '%s\n' "$OUT"
    fail "the package did not build for watchOS 11 release"
fi

it "the watchOS arm is compiled"
BAD="$TMP/unbuilt-watch-arm"
copy_package "$BAD"
printf '#if os(watchOS)\nlet watchArmProbe: Int = watchArmMarker\n#endif\n' > "$BAD/Sources/AethergramCore/WatchArm.swift"
OUT="$(watch_gate "$BAD" "$BAD.build" 2>&1)"; GATE_RC=$?
if [ "$GATE_RC" -eq 0 ] || ! printf '%s\n' "$OUT" | grep -q 'watchArmMarker'; then
    fail "the watchOS gate exited $GATE_RC and never reached the watchOS arm"
else
    pass
fi

printf '\nconsumer fixture\n'

# A package of its own that depends on this one by path and imports the umbrella alone, in a module
# with no upcoming-feature flag: it compiles what a host writes. The build goes to a scratch path,
# never into the tree.
fixture_gate() { ios_build "$1" "$2" --target ConsumerHostExtension; }

it "the fixture builds for iOS release as extension-safe"
if OUT="$(fixture_gate "$FIXTURE" "$TMP/fixture-ios" 2>&1)"; then
    pass
else
    printf '%s\n' "$OUT"
    fail "the fixture did not build for iOS release with -application-extension"
fi

it "the fixture build compiles the host's code"
BAD="$TMP/unbuilt-fixture"
copy_package "$BAD"
mkdir -p "$BAD/Tests/Fixtures" && cp -R "$FIXTURE" "$BAD/Tests/Fixtures/"
rm -rf "$BAD/Tests/Fixtures/ConsumerHost/.build"
printf 'let hostProbe: Int = hostMarker\n' > "$BAD/Tests/Fixtures/ConsumerHost/Sources/ConsumerHostExtension/HostProbe.swift"
OUT="$(fixture_gate "$BAD/Tests/Fixtures/ConsumerHost" "$BAD.build" 2>&1)"; GATE_RC=$?
if [ "$GATE_RC" -eq 0 ] || ! printf '%s\n' "$OUT" | grep -q 'hostMarker'; then
    fail "the fixture build exited $GATE_RC and never reached the host's code"
else
    pass
fi

printf '\napi-break gate\n'
wait "$API_PID"
cat "$TMP/api-checks.log"
it "the api-break gate ran to its end"
if read -r API_PASS API_FAIL 2>/dev/null < "$TMP/api-counts"; then
    PASS=$((PASS + API_PASS))
    FAIL=$((FAIL + API_FAIL))
    pass
else
    fail "it stopped before it counted its results"
fi

finish
