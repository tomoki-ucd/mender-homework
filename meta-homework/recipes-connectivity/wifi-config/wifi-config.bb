SUMMARY = "Lab Wi-Fi: wpa_supplicant@wlan0 + systemd-networkd DHCP"
LICENSE = "MIT"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/MIT;md5=0835ade698e0bcf8506ecda2f7b4f302"

SRC_URI = "file://wpa_supplicant-wlan0.conf file://25-wlan.network"
S = "${WORKDIR}"

inherit allarch
RDEPENDS:${PN} = "wpa-supplicant"

do_install() {
    install -Dm 0600 ${WORKDIR}/wpa_supplicant-wlan0.conf \
        ${D}${sysconfdir}/wpa_supplicant/wpa_supplicant-wlan0.conf
    install -Dm 0644 ${WORKDIR}/25-wlan.network \
        ${D}${sysconfdir}/systemd/network/25-wlan.network
    install -d ${D}${sysconfdir}/systemd/system/multi-user.target.wants
    ln -sf ${systemd_system_unitdir}/wpa_supplicant@.service \
        ${D}${sysconfdir}/systemd/system/multi-user.target.wants/wpa_supplicant@wlan0.service
}

FILES:${PN} += "${sysconfdir}"
