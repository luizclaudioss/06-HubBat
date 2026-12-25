#!/usr/bin/env bash
# Scans a pull request's diff for things this macOS app should never do, so a reviewer knows exactly
# which lines to read carefully before merging. It reads the diff as text and never runs PR code.
#
#   usage: scripts/pr-safety.sh <diff-file>          (exit 1 when anything is flagged)
#
# This is a tripwire, not a guarantee: a clean result still needs a human review of the diff.
set -u
diff_file="$1"
summary="${GITHUB_STEP_SUMMARY:-/dev/stdout}"

# The app only talks to HID/Bluetooth devices and macOS system APIs. Anything below is out of place
# in its source and must be justified in the PR.
findings=$(awk '
function flag(cat, text) {
    gsub(/\t/, " ", text)
    printf "%s\t%d\t%s\t%s\n", file, line, cat, substr(text, 1, 160)
}
/^diff --git / { file = $0; sub(/^.* b\//, "", file); next }
/^\+\+\+ / {
    file = substr($0, 5); sub(/^b\//, "", file)
    if (file ~ /^(\.github\/|macos\/|scripts\/)/ || file == "Makefile" || file == "build-macos.sh")
        printf "%s\t0\tsensitive file\tchanges the build, release or check pipeline\n", file
    next
}
/^Binary files / || /^GIT binary patch/ { printf "%s\t0\tbinary file\t%s\n", (file == "" ? "?" : file), $0; next }
/^@@ / { match($0, /\+[0-9]+/); line = substr($0, RSTART + 1, RLENGTH - 1) - 1; next }
/^-/ { next }
/^\+/ {
    line++
    text = substr($0, 2)
    if (file == "macos/Makefile.macos") {  # adding a driver or test is expected; flag other edits
        if (text !~ /^[[:space:]]*(tests\/|src\/drivers\/)/) flag("build command changed", text)
        next
    }
    # Any code file can run: the app itself, or tests and scripts during CI.
    if (file !~ /\.(c|cc|cpp|cxx|h|hpp|hxx|m|mm|sh|py|js|ts|cs|rs|go)$/) next
    if (text ~ /(NSURLSession|CFNetwork|CFHTTPMessage|getaddrinfo|gethostbyname|[^a-zA-Z_]socket[ \t]*\(|https?:\/\/)/ && text !~ /^[ \t]*\/\//)
        flag("network access", text)
    if (text ~ /(NSTask|posix_spawn|[^a-zA-Z_]exec[vlpe]*[ \t]*\(|[^a-zA-Z_]system[ \t]*\(|[^a-zA-Z_]popen[ \t]*\()/)
        flag("runs other programs", text)
    if (text ~ /(dlopen|dlsym|[^a-zA-Z_]mmap[ \t]*\(|mprotect|task_for_pid|mach_vm_|__asm|[^a-zA-Z_]asm[ \t]*\()/)
        flag("code loading / memory tricks", text)
    if (text ~ /(CGEventTapCreate|CGEventCreate|NSPasteboard|CGWindowListCreateImage|CGDisplayCreateImage|SCStream)/)
        flag("reads input, clipboard or screen", text)
    if (text ~ /(LaunchAgents|LaunchDaemons|SMAppService|LSSharedFileList|crontab)/)
        flag("persistence / startup changes", text)
    if (text ~ /(unlink[ \t]*\(|removeItemAt|moveItemAt|copyItemAt|CCCrypt|SecKeyEncrypt)/)
        flag("deletes, moves or encrypts files", text)
    # Count hex byte runs and long quoted base64-like literals portably across awk implementations.
    hexrun = 0
    rest = text
    while (match(rest, /0x[0-9A-Fa-f][0-9A-Fa-f],/)) { hexrun++; rest = substr(rest, RSTART + RLENGTH) }
    if (hexrun >= 40 || (text ~ /["\047]/ && text ~ /[A-Za-z0-9+\/=]{120,}/))
        flag("long encoded blob (possible hidden payload)", text)
}
' "$diff_file")

{
    echo "## PR safety check"
    echo
    if [ -z "$findings" ]; then
        echo "No red flags found. This is not a guarantee: still read the diff before merging."
    else
        echo "These lines need a careful look before merging. Some may be fine (for example an"
        echo "existing call moved around), but each one must be explained by the PR."
        echo
        echo "| File | Line | Why | Code |"
        echo "|---|---|---|---|"
        printf '%s\n' "$findings" | while IFS=$'\t' read -r f l c t; do
            t="${t//|/\\|}"
            printf '| `%s` | %s | %s | `%s` |\n' "$f" "$l" "$c" "$t"
            [ -n "${GITHUB_ACTIONS:-}" ] && echo "::warning file=$f,line=$l::$c" >&2
        done
    fi
} >> "$summary"

[ -z "$findings" ]
