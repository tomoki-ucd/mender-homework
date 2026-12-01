FILESEXTRAPATHS:prepend := "${THISDIR}/files:"
SRC_URI:append = " file://server.crt"

# The ca-certificates in yocto-5.0.21 takes the root via --sysroot and ignores
# the SYSROOT environment variable used by this meta-mender revision.
# Call it the same way as openembedded-core's ca-certificates postinst does.
pkg_postinst:${PN} () {
    [ -n "$D" ] && sysroot_args="--sysroot $D"
    $D${sbindir}/update-ca-certificates $sysroot_args
}
