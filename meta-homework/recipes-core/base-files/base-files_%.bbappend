do_install:append() {
    printf '%s %s\n' "${HOMEWORK_SERVER_IP}" "${HOMEWORK_SERVER_DOMAIN}" >> ${D}${sysconfdir}/hosts
}
