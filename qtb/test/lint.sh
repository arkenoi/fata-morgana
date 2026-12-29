#!/bin/bash
# lint.sh -- checks on the source tree itself; runs nothing of it.
#
#   - every shell script passes shellcheck (warnings and errors; the
#     components' own runners are stricter for their scripts)
#   - every Python file compiles without a warning
#   - no script names a directory of one particular build machine: paths come
#     from QTB_BUILD, QTB_DL and QTB_REFS (DESIGN.md section 11)
#   - no build products: no ELF file, archive or image, no byte code, log or
#     editor's copy, nothing above 1 MiB
#
# Prints one line per check; exit status 0 only if all passed.
set -euo pipefail
cd "$(dirname "$0")/.."
for tool in shellcheck python3 file; do
    command -v "$tool" > /dev/null || { echo "lint.sh: $tool not found" >&2; exit 1; }
done

fail=0
# result DESCRIPTION OUTPUT: passed if there is no output
result() {
    if [ -z "$2" ]; then
        echo "ok   $1"
    else
        fail=$((fail + 1))
        echo "FAIL $1"
        printf '%s\n' "$2" | head -n 40 | sed 's/^/     /'
    fi
}

shell_files=() python_files=()
while IFS= read -r -d '' f; do
    first=$(head -c 80 "$f" | head -n 1 | tr -d '\0')
    if [[ $f == *.sh || $first =~ ^'#!'.*/(ba)?sh( |$) ]]; then
        shell_files+=("$f")
    elif [[ $f == *.py || $first =~ ^'#!'.*python3 ]]; then
        python_files+=("$f")
    fi
done < <(find . -type f -print0 | sort -z)

result "shellcheck, ${#shell_files[@]} scripts" \
    "$(shellcheck -x -P SCRIPTDIR -S warning -f gcc "${shell_files[@]}" 2>&1 || true)"
result "Python without warnings, ${#python_files[@]} files" "$(python3 -I -W error -c '
import sys
for path in sys.argv[1:]:
    try:
        with open(path, encoding="utf-8") as source:
            compile(source.read(), path, "exec")
    except (SyntaxError, SyntaxWarning, UnicodeDecodeError) as error:
        print("{}: {}".format(path, error))
' "${python_files[@]}" 2>&1)"
# The brackets keep the patterns from finding this file. Two paths are nobody's
# in particular, and docs/install.md names them: /home/user is the home
# directory in every qube, and /root/.cache/qtb-build is the default QTB_BUILD
# of a build started with sudo.
result "no path of a particular machine" \
    "$(grep -rnP '/tmp/\S*/[s]cratchpad|/home/[u]ser/qtb(?!-)|/[r]oot/\.(?!cache/qtb-build)' . || true)"
result "no compiled file, archive or image" \
    "$(find . \( -name __pycache__ -o -name '*.pyc' -o -name '*.log' -o -name '*~' -o -name '*.orig' -o -name '*.rej' \
           -o -name '*.sw?' -o -name '*.img' -o -name '*.deb' -o -name '*.tar*' -o -type f -size +1024k \) -print
       find . -type f ! -name '*.md' -exec file {} + | grep -E ': +(ELF|gzip|XZ|Zstandard|EROFS|current ar)' || true)"
echo "SUMMARY passed=$((4 - fail)) failed=$fail"
[ "$fail" = 0 ]
