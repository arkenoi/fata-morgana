# The "browser" of files.py: what is copied into the session it "downloads".
b=/gvp/bin/busybox
$b mkdir -p "$HOME/Downloads"
(
    while $b sleep 0.2; do
        for f in "$HOME"/QubesIncoming/*/*; do
            n=${f##*/}
            if [ ! -f "$f" ] || [ -e "$HOME/Downloads/$n" ]; then continue; fi
            # not one that is still coming in
            size=$($b stat -c %s "$f")
            $b sleep 1
            if [ "$($b stat -c %s "$f")" != "$size" ]; then continue; fi
            # as a browser does it: under another name until it is complete
            $b cp "$f" "$HOME/Downloads/$n.part"
            $b sleep 1.5
            $b mv "$HOME/Downloads/$n.part" "$HOME/Downloads/$n"
        done
    done
) &
exec /gvp/lib/ld-linux-x86-64.so.2 --library-path /gvp/lib /gvp/bin/qtb-pattern -g 1400x900+0+0 -t 'Tor Browser'
