#!/bin/bash
# build-print.sh OUTPUT
cd "$(dirname "$0")" ; { cat lq-print-head.sh ; echo '#INSIDE' ; sed -e '/^#USBPRINTER$/{r usbprinter.py' -e 'd}' lq-print-inside.sh ; } >"$1" ; chmod 755 "$1" ; bash -n "$1"
