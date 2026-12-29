# Builds the static test init and wraps it into an uncompressed newc cpio
# (the kernel is built without any initramfs decompressor on purpose).
#
#   make                 -> $(OUT)/init, $(OUT)/ovl-lower.erofs and
#                           $(OUT)/test-initramfs.cpio, with
#                           OUT = $(BUILD_DIR)/test-init
#   make OUT=/some/dir
#
# musl-gcc gives a ~100 KB binary; plain "gcc -static" (glibc, ~800 KB) is the
# fallback. Either works: the file avoids <linux/...> headers.
# Needs cpio and, for the overlay probe's lower layer, mkfs.erofs (erofs-utils).

# As ../build.sh: the kernel build directory lies next to the project's
# build directory. One of QTB_BUILD, BUILD_DIR and OUT must be given.
ifdef QTB_BUILD
BUILD_DIR ?= $(dir $(patsubst %/,%,$(QTB_BUILD)))kernel
endif
ifdef BUILD_DIR
OUT ?= $(BUILD_DIR)/test-init
endif
ifndef OUT
$(error set QTB_BUILD (the project's build directory), BUILD_DIR or OUT)
endif
CC_STATIC := $(shell command -v musl-gcc >/dev/null 2>&1 && echo musl-gcc || echo gcc)
CFLAGS  ?= -O2 -Wall -Wextra -Werror -static -s

all: $(OUT)/test-initramfs.cpio

$(OUT)/init: init.c
	mkdir -p $(OUT)
	$(CC_STATIC) $(CFLAGS) -o $@ $<

# Lower layer of the overlay probe (init.c, qtb.ovl) for boots without an
# erofs root: a 68 KiB erofs image that init copies into /dev/ram0.
$(OUT)/ovl-lower.erofs: mk-ovl-seed.sh
	mkdir -p $(OUT)
	./mk-ovl-seed.sh image $@

# The cpio holds /init, the same binary again as /sbin/poweroff (the kernel's
# static usermode helper target) and /ovl-lower.erofs. /dev/console comes from
# the kernel's built-in default initramfs; /proc /sys /dev are made by init.
$(OUT)/test-initramfs.cpio: $(OUT)/init $(OUT)/ovl-lower.erofs
	rm -rf $(OUT)/root && mkdir -p $(OUT)/root/sbin
	cp $(OUT)/init $(OUT)/root/init
	ln $(OUT)/root/init $(OUT)/root/sbin/poweroff
	cp $(OUT)/ovl-lower.erofs $(OUT)/root/ovl-lower.erofs
	cd $(OUT)/root && printf 'init\nsbin\nsbin/poweroff\novl-lower.erofs\n' | cpio --quiet -o -H newc -R 0:0 > $@
	@ls -l $(OUT)/init $(OUT)/ovl-lower.erofs $@

clean:
	rm -rf $(OUT)

.PHONY: all clean
