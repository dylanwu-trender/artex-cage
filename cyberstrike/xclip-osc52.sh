#!/bin/sh
# OSC 52 clipboard shim standing in for xclip inside the cage.
#
# The Strix TUI copies through the Go atotto/clipboard library, which shells out
# to `xclip -in -selection clipboard` and feeds the text on stdin. There is no X
# server reachable from this isolated container, so the real xclip fails. This
# shim instead emits an OSC 52 escape sequence that the user's terminal
# emulator intercepts and writes to their local clipboard - no host access, so
# the cage stays intact.
#
# Copy:  xclip -in  -selection clipboard   (text on stdin)   -> emit OSC 52
# Paste: xclip -out -selection clipboard                     -> empty, exit 0
#        (terminals almost never honour an OSC 52 read, and the TUI keeps its
#        own in-process paste buffer.)

mode=in
for arg in "$@"; do
    case "$arg" in
        -o|-out|-output) mode=out ;;
        -i|-in|-input) mode=in ;;
    esac
done

if [ "$mode" = "out" ]; then
    exit 0
fi

payload=$(base64 | tr -d '\n')
seq=$(printf '\033]52;c;%s\a' "$payload")

# OSC 52: ESC ] 52 ; c ; <base64> BEL. Prefer the controlling terminal so the
# sequence reaches the user's emulator even when stdout is a pipe. /dev/tty may
# exist yet not be openable (e.g. `docker exec` without a TTY), so fall back to
# stderr rather than letting the redirect error out.
if { printf '%s' "$seq" > /dev/tty; } 2>/dev/null; then
    :
else
    printf '%s' "$seq" >&2
fi

exit 0
