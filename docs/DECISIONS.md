# Design decisions and trade-offs

This document explains the key technical decisions behind the setup in the [README](../README.md): what was chosen, what else was considered, why, and what it costs. The setup is a local test environment on one Mac, not a production design. Where a decision would be different in production, that is stated.

Each key decision uses the same four points:

- **Decision**: what this setup does
- **Alternatives**: what else was considered
- **Why**: the reason for the choice
- **Cost / risk**: what is given up, or what can go wrong

## Contents

- [Key decisions](#key-decisions)
  1. [Yocto release: scarthgap](#1-yocto-release-scarthgap-50-lts)
  2. [Core layers overridden to yocto-5.0.21](#2-override-openembedded-core-bitbake-and-meta-yocto-to-yocto-5021)
  3. [Image: core-image-base](#3-image-core-image-base-instead-of-core-image-minimal)
  4. [Wi-Fi instead of wired Ethernet](#4-wi-fi-instead-of-wired-ethernet)
  5. [Trust: local CA, the device ships only the CA certificate](#5-trust-a-local-ca-and-the-device-ships-only-the-ca-certificate)
  6. [Server: k3s through k3d](#6-server-k3s-through-k3d)
  7. [debug-tweaks](#7-debug-tweaks)

## Key decisions

### 1. Yocto release: scarthgap (5.0 LTS)

- **Decision**: Build on scarthgap.
- **Alternatives**: kirkstone (4.0 LTS), wrynose (6.0 LTS).
- **Why**: kirkstone reached end of LTS support in April 2026, and the kirkstone branch of meta-mender is no longer maintained. wrynose is the newest LTS, but the Raspberry Pi 4 kas configuration in meta-mender-community and the Mender Hub guide for Raspberry Pi 4 are written for scarthgap. I preferred a combination that was already documented, to finish within the deadline.
- **Cost / risk**: scarthgap is supported until April 2028, two years less than wrynose. Moving to wrynose is future work.

### 2. Override openembedded-core, bitbake and meta-yocto to yocto-5.0.21

- **Decision**: Keep meta-mender-community's kas configuration, but override the three core repositories from yocto-5.0.15 (its pinned version) to yocto-5.0.21.
- **Alternatives**: Downgrade `tar` on the build host. Upgrade only pseudo with a bbappend.
- **Why**: With yocto-5.0.15, `do_package` fails in many recipes (`tar: Cannot mkdir: Bad address`). Ubuntu's `tar` with the CVE-2025-45582 fix opens directories with `openat2()`, which the pseudo in 5.0.15 cannot intercept. yocto-5.0.21 includes a pseudo with `openat2()` support. Downgrading `tar` would remove a security fix. Upgrading only pseudo might not match the rest of the 5.0.15 recipes.
- **Cost / risk**: meta-openembedded, meta-raspberrypi and meta-mender stay at the commits from the 5.0.15 era. They are all scarthgap, but the combination is not tested upstream. The upgrade already required two adjustments, both found when `do_rootfs` failed:
  - In 5.0.21, `/etc/hosts` is provided by `base-files`, not `netbase`. My bbappend that appended to it from `netbase` created a second `/etc/hosts`, and the two packages clashed. The bbappend now targets `base-files`.
  - The `mender-server-certificate` post-install script in meta-mender `scarthgap-v2025.11` (the revision meta-mender-community pins together with yocto-5.0.15) calls `update-ca-certificates` in a way the yocto-5.0.21 version no longer supports. The bbappend replaces the script (see 5). This one is a direct result of mixing old and new layers.

  If something else breaks, this mix is the first suspect.

### 3. Image: core-image-base instead of core-image-minimal

- **Decision**: Build `core-image-base`. meta-mender-community's default target is `core-image-minimal`.
- **Alternatives**:
  - `core-image-minimal`, with the Wi-Fi driver package (`kernel-module-brcmfmac`) added explicitly.
  - `core-image-minimal`, with the Wi-Fi driver built into the kernel (`CONFIG_BRCMFMAC=y`) through a kernel configuration fragment.
- **Why**: core-image-minimal boots, but has no Wi-Fi driver. Step by step:
  1. Wi-Fi needs two parts: the **driver** `brcmfmac`, which runs in the Linux kernel, and the **firmware** (`linux-firmware-rpidistro-bcm43455`), which runs on the Wi-Fi chip.
  2. The Raspberry Pi kernel configuration builds `brcmfmac` as a module (`CONFIG_BRCMFMAC=m`), not into the kernel image. Yocto packages it separately as `kernel-module-brcmfmac`, so it must be installed in the root filesystem.
  3. The BSP layer meta-raspberrypi lists `kernel-modules` (and the Wi-Fi firmware) in `MACHINE_EXTRA_RRECOMMENDS`, the variable for what full hardware support needs. It does not list them in `MACHINE_ESSENTIAL_EXTRA_RRECOMMENDS`, the variable for what booting needs.
  4. In openembedded-core, `packagegroup-core-boot` (in every image) reads only `MACHINE_ESSENTIAL_EXTRA_RRECOMMENDS`. `MACHINE_EXTRA_RRECOMMENDS` is read by `packagegroup-machine-base`, part of `packagegroup-base`, which only core-image-base includes (through `packagegroup-base-extended`).
  5. So core-image-minimal has no Wi-Fi driver. The firmware is added in this setup's own `IMAGE_INSTALL`, so it would be there, but unused. This device connects only over Wi-Fi (see 4), so it needs core-image-base.

  Verified: the resolved `IMAGE_INSTALL` of the two images differs only in `packagegroup-base-extended`, and the core-image-base manifest contains `kernel-modules` and `kernel-module-brcmfmac`.
- **Cost / risk**: A larger image, because all kernel modules and the other base packages are included, not only the Wi-Fi driver. Either alternative would be smaller, but then each hardware dependency must be found and maintained by hand, or the kernel configuration must be maintained.

### 4. Wi-Fi instead of wired Ethernet

- **Decision**: The device connects over Wi-Fi only (wpa_supplicant + systemd-networkd with DHCP on `wlan0`). The Mac and the Pi join the same Wi-Fi network. I used an iPhone hotspot.
- **Alternatives**: Wired Ethernet through a router.
- **Why**: I often work away from home and could not rely on a home router.
- **Cost / risk**: Wi-Fi adds work that Ethernet would not need:
  - The Wi-Fi configuration, firmware and driver must be in the image (see 3). The firmware needs a license flag (`synaptics-killswitch`).
  - The PSK is built into the image and into every `.mender` artifact.
  - The server name is resolved through `/etc/hosts` in the image, so the Mac needs a fixed IP on the Wi-Fi network, and an IP change means rebuilding the image.
  - Wired Ethernet is not configured. I did not add an Ethernet configuration, because I could not test it in time.

### 5. Trust: a local CA, and the device ships only the CA certificate

- **Decision**: `scripts/make-ca.sh` creates a CA restricted with `nameConstraints` to `homework.test`, and a server certificate for `mender.homework.test` signed by it. The image contains only the CA certificate (the public part), installed in the system trust store under the file name meta-mender expects (`server.crt`). The CA private key never leaves the Mac. On the server, the certificate and key are stored as a Kubernetes TLS secret, and Traefik terminates TLS.
- **Alternatives**:
  - Put the server certificate itself (self-signed) on the device.
  - cert-manager, as in the Mender documentation (with Let's Encrypt, which needs a public domain).
- **Why**:
  - The homework requires domains and trust to stay on the laptop, with no public root CA.
  - Because the device trusts the CA, not a specific server certificate, the server certificate can be reissued by signing it with the same CA. The devices need no change. With the server certificate on the device, every reissue would mean rebuilding the image and updating every device.
  - `nameConstraints` limits the damage if the CA key leaks: it cannot sign valid certificates for other domains.
  - The certificate already exists, so a secret is enough. Without cert-manager, there is one component and one step less.
- **Cost / risk**:
  - The CA private key sits unencrypted in `~/homework-ca` on the Mac. In production, it would be protected (for example, an HSM or an offline CA).
  - Server certificate renewal is manual. The secret is base64-encoded, not encrypted. In production: cert-manager with a public or internal CA, and an external secret store.
  - Clients that do not support `nameConstraints` reject the CA.
  - The recipe's post-install script (`pkg_postinst`) runs `update-ca-certificates` to add the certificate to the trust bundle (`/etc/ssl/certs/ca-certificates.crt`). It runs during `do_rootfs` on the build host, so it must be told that the root is the rootfs being built (`$D`), not `/`. The two layers disagree on how:

    | Layer | How the root is passed |
    | --- | --- |
    | meta-mender `scarthgap-v2025.11` (`mender-server-certificate.bb`) | Environment variable: `SYSROOT="$D" $D${sbindir}/update-ca-certificates` |
    | openembedded-core yocto-5.0.21 (`update-ca-certificates`, and its own `ca-certificates` recipe) | Option: `update-ca-certificates --sysroot $D`. The `SYSROOT` variable is ignored |

    So the root was not passed, the script tried to process the build host's `/etc/ssl/certs`, and `do_rootfs` failed with `Postinstall scriptlets of ['mender-server-certificate'] have failed`. The bbappend replaces the function with the same call as openembedded-core's `ca-certificates` recipe: `--sysroot $D` when `$D` is set (`do_rootfs`), no option when it is empty (installing on the device).

### 6. Server: k3s through k3d

- **Decision**: Run k3s as Docker containers with k3d, one server node, publishing only port 443 on all interfaces (`-p "443:443@loadbalancer"`).
- **Alternatives**: k3s installed directly on Linux (the Mender documentation's path). Another local Kubernetes.
- **Why**: k3s runs on Linux only, and the workstation is macOS. k3d reuses the Docker Desktop already used for the Yocto build. Publishing port 443 on all interfaces lets the device reach the server over Wi-Fi. Not publishing port 80 avoids a plain-HTTP entry point.
- **Cost / risk**:
  - A single node gives no redundancy.
  - k3s's bundled Traefik has short default timeouts that cut off large artifact uploads. They are raised to 7200 seconds with a `HelmChartConfig`, because k3s reverts direct edits to Traefik.

### 7. debug-tweaks

- **Decision**: Build the image with `EXTRA_IMAGE_FEATURES += "debug-tweaks"`, together with the dropbear SSH server.
- **Alternatives**: A root password or an SSH public key in the image. No interactive login at all.
- **Why**: To log in quickly on the serial console and over SSH while checking the device during the tests (network, `/etc/hosts`, Mender client state, root partition), without managing credentials.
- **Cost / risk**: root can log in without a password, also over SSH, by anyone on the same Wi-Fi network. The same applies to every device updated with these artifacts. In production: remove `debug-tweaks`, and use SSH keys or no interactive login.
