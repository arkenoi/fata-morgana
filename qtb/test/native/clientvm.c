/*
 * qrexec-client-vm for test/native: the stand-in of guest/socks/tests
 * (fake-qrexec-client-vm.c, whose main() is renamed to fake_main() by the
 * build), told where the other side is. qtb-socks starts its child with a
 * fixed environment, so the address cannot come from outside.
 *
 * The other side is a socket of the harness, on which each connection is
 * handed to a qtb-muxd in front of the canned SOCKS stub. Both run outside
 * of the guest's CPUs: they stand for another qube.
 */
#include <stdlib.h>

int fake_main(int argc, char **argv);

int main(int argc, char **argv)
{
    if (setenv("QTB_FAKE_MUX_SOCK", "/dev/qtb-native/muxd.sock", 1) != 0)
        return 1;
    return fake_main(argc, argv);
}
