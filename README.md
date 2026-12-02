# Mender OTA on Raspberry Pi 4 with Yocto (scarthgap) and a local k3s server

This repository builds a Yocto (scarthgap) image for Raspberry Pi 4 with the Mender client, runs an Open Source Mender Server on a local k3s cluster (k3d) on the same Mac, and performs an A/B rootfs update over the air (release-1 → release-2).

Everything stays on your laptop: the server name `mender.homework.test` is resolved with `/etc/hosts`, and TLS uses a local CA created in Step 1. No public DNS or public root CA is involved.

```
Raspberry Pi 4 (wlan0) ──Wi-Fi──┐
                                ├── same Wi-Fi network (tested: iPhone hotspot, 172.20.10.0/28)
Mac (Wi-Fi, static IP) ─Wi-Fi───┘
 └─ Docker Desktop
     ├─ k3d cluster "mender" (k3s) ── Traefik :443 ── Mender Server + SeaweedFS
     └─ container "homework-build" ── kas / bitbake (Yocto build)
```

Design decisions and trade-offs are in [docs/DECISIONS.md](docs/DECISIONS.md).

## Contents

- [Prerequisites](#prerequisites)
- [Directories](#directories)
- [Configuration values](#configuration-values)
- [Step 1: Local CA and name resolution (Mac)](#step-1-local-ca-and-name-resolution-mac)
- [Step 2: Build the device image (release-1)](#step-2-build-the-device-image-release-1)
- [Step 3: Mender Server on k3d (Mac)](#step-3-mender-server-on-k3d-mac)
- [Step 4: Flash the SD card and connect the device](#step-4-flash-the-sd-card-and-connect-the-device)
- [Step 5: OTA update to release-2](#step-5-ota-update-to-release-2)
- [Troubleshooting](#troubleshooting)
- [Known limitations](#known-limitations)

## Prerequisites

### Tested environment

| Item | Version |
| --- | --- |
| Mac | Apple Silicon (M1, 8 GB RAM), macOS |
| Docker Desktop | CPU 8, memory 6 GB, swap 4 GB, disk limit 256 GB |
| Yocto | scarthgap (openembedded-core / bitbake / meta-yocto at yocto-5.0.21) |
| kas | 5.5 (installed in the build container) |
| Helm | v4.3.2 |
| k3d / k3s | k3d v5.9.0, k3s v1.35.5+k3s1 |
| Charts | seaweedfs 4.55.0, mender 8.5.4 (Helm chart versions, the latest stable on 2026-11-30; pinned so you get the same result) |

The steps target macOS. Intel Macs should also work (Docker builds natively for the host), but were not tested.

### Hardware

- Raspberry Pi 4 Model B and its power supply
- microSD card (4 GB or larger) and a card reader for the Mac
- A way to log in to the Pi: a USB serial cable, or a display and a keyboard

### Network

The device connects over **Wi-Fi only**. The image configures `wlan0` (wpa_supplicant + systemd-networkd DHCP). Wired Ethernet is not configured.

- The Mac and the Pi must join the same Wi-Fi network, and clients on that network must be able to reach each other (no client isolation).
- The Mac's IP on that network is built into the device image (`/etc/hosts`). Give the Mac a fixed address (for example, macOS System Settings › Wi-Fi › Details › TCP/IP › "Using DHCP with manual address") and keep it until Step 5 is finished.
- The Pi needs internet access to sync its clock (it has no RTC; TLS fails with a wrong clock).

### Tools on the Mac

```zsh
brew install k3d kubectl helm gettext openssl@3
```

`gettext` provides `envsubst`. `openssl@3` is needed only if `openssl version` shows LibreSSL.

### Restarts

Do Steps 3 to 5 without restarting Docker Desktop or the Mac (see [Step 3](#step-3-mender-server-on-k3d-mac)). Restarting during Step 1 or 2 is fine.

## Directories

Clone the repository to `~/mender-homework`. The commands below use this path, and the build container mounts it at `/repo`.

```zsh
git clone https://github.com/tomoki-ucd/mender-homework.git ~/mender-homework
```

The other directories are created by the steps that first use them. They are outside the repository because they hold keys, secrets or large images.

| Path | Contents | Created in |
| --- | --- | --- |
| `~/mender-homework` | This repository | Above |
| `~/homework-ca` | CA and server keys and certificates | Step 1 (`make-ca.sh`) |
| `~/homework-server` | Rendered Helm values with S3 keys | Step 3.4 |
| `~/homework-images` | `.sdimg` and `.mender` copied from the build | Step 4.1 |
| Docker volume `homework-work` | Yocto downloads, sstate and build directory | Step 2.1 |

## Configuration values

| Value | Default | Where it is used |
| --- | --- | --- |
| Server domain | `mender.homework.test` | `/etc/hosts`, certificates, kas file, Helm values |
| Mac IP on the Wi-Fi network | `172.20.10.14` | `HOMEWORK_SERVER_IP` in `kas/homework-rpi4.yml` (set in Step 2) |
| Wi-Fi SSID and passphrase | — | `wpa_supplicant-wlan0.conf` (generated in Step 2, not committed) |
| Wi-Fi country code | `JP` | `wpa_supplicant-wlan0.conf` (set in Step 2) |

- `172.20.10.14` is the last host address of the iPhone hotspot network (172.20.10.0/28) used for testing, chosen to avoid the addresses DHCP hands out first. On another network, Step 2.2 replaces it with your Mac's IP.
- Change the country code to your own (ISO 3166, for example `US` or `DE`). With a wrong code, the Pi may not be allowed to use your access point's channel and cannot connect.

## Step 1: Local CA and name resolution (Mac)

`scripts/make-ca.sh` creates `~/homework-ca` (mode 700, outside the repository) and writes:

| File | Use |
| --- | --- |
| `ca.crt` | CA certificate. `nameConstraints` limit it to names under `homework.test`. Trusted by the Mac (below) and built into the image (Step 2.2) |
| `ca.key` | CA private key. Stays on the Mac |
| `server.crt`, `server.key` | Certificate and key for `mender.homework.test`, signed by the CA. Used by the k3s ingress (Step 3.2) |

The CA is created only if `ca.key` does not exist yet; the server certificate is reissued on every run. `server.csr`, `server.ext` and `ca.srl` are intermediate files.

```zsh
cd ~/mender-homework
openssl version
bash scripts/make-ca.sh
```

If `openssl version` shows LibreSSL and the script fails on `-addext`, run it with Homebrew OpenSSL 3:

```zsh
PATH="$(brew --prefix openssl@3)/bin:$PATH" bash scripts/make-ca.sh
```

Trust the CA on the Mac and resolve the server name to the Mac itself:

```zsh
sudo security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain ~/homework-ca/ca.crt
echo "127.0.0.1 mender.homework.test" | sudo tee -a /etc/hosts
```

Check:

```zsh
openssl x509 -in ~/homework-ca/server.crt -noout -issuer -ext subjectAltName
grep homework /etc/hosts
```

Expected: issuer `CN=Mender Homework Lab CA`, SAN `DNS:mender.homework.test`, and exactly one `mender.homework.test` line in `/etc/hosts`.

## Step 2: Build the device image (release-1)

The build uses [kas](https://kas.readthedocs.io/). From one YAML file (`kas/homework-rpi4.yml` and the files it includes), `kas build` clones the layer repositories at pinned commits, generates `bblayers.conf` and `local.conf`, and runs `bitbake` for the image. Since scarthgap, meta-mender-community provides kas configurations instead of Google Repo manifests, and the Mender Hub guide [Raspberry Pi 4 Model B - Yocto 5.0 "scarthgap" and later](https://hub.mender.io/t/raspberry-pi-4-model-b-yocto-5-0-scarthgap-and-later/7024) builds with kas. This project follows that setup.

### 2.1 Build container and volume (Mac)

`DOCKER_DEFAULT_PLATFORM` must be unset (or your Mac's native platform), otherwise the build runs under emulation and becomes extremely slow. Check it:

```zsh
echo "${DOCKER_DEFAULT_PLATFORM:-(unset)}"
```

If it prints anything other than `(unset)` or `linux/arm64`, unset it in this terminal:

```zsh
unset DOCKER_DEFAULT_PLATFORM
```

`docker/Dockerfile` builds an Ubuntu 22.04 image (a host OS supported by scarthgap) with the Yocto host packages, kas 5.5 (the latest stable on 2026-11-29), and a non-root user `builder` with UID 1000 (bitbake refuses to run as root; 1000 is the usual UID of the first user). Its git configuration trusts the bind-mounted `/repo` (`safe.directory`) and rewrites `git://` URLs to `https://`: some upstream kas files use `git://`, and `git.openembedded.org` is served through Cloudflare, which refuses the git protocol (TCP 9418). The pinned commits are the same either way.

```zsh
cd ~/mender-homework
docker build -t homework-builder:scarthgap -f docker/Dockerfile docker/

docker volume create homework-work
docker run --rm -u root -v homework-work:/work homework-builder:scarthgap \
  sh -c 'mkdir -p /work/downloads /work/sstate-scarthgap /work/build && chown -R 1000:1000 /work'
```

Build outputs (downloads, sstate, build) live in the `homework-work` volume on a case-sensitive Linux filesystem. The repository is bind-mounted at `/repo`.

### 2.2 Files that are not committed

Copy the CA certificate into the layer. The file name must be `server.crt`: meta-mender's `mender-server-certificate` recipe installs only that name (see Mender docs, [Building for production](https://docs.mender.io/operating-system-updates-yocto-project/build-for-production)). The content is the **CA** certificate, so the server certificate can be reissued without rebuilding the image. The `files/` directory is not in git because its only file is not committed, so create it first.

```zsh
CERT_DIR=~/mender-homework/meta-homework/recipes-mender/mender-server-certificate/files
mkdir -p "$CERT_DIR"
cp ~/homework-ca/ca.crt "$CERT_DIR/server.crt"
```

Set the Mac's Wi-Fi IP in the kas file. macOS has no `wlan0`: wired and Wi-Fi interfaces are both named `en0`, `en1`, …, and on Macs with an Ethernet port, Wi-Fi is usually `en1`. So look up the Wi-Fi device name instead of assuming `en0`:

```zsh
WIFI_IF=$(networksetup -listallhardwareports | awk '/Wi-Fi/{getline; print $2}')
MAC_IP=$(ipconfig getifaddr "$WIFI_IF"); echo "$WIFI_IF $MAC_IP"
sed -i '' "s/^\(    HOMEWORK_SERVER_IP = \).*/\1\"$MAC_IP\"/" ~/mender-homework/kas/homework-rpi4.yml
grep HOMEWORK_SERVER_IP ~/mender-homework/kas/homework-rpi4.yml
```

The `echo` should print the interface and an address (for example `en0 172.20.10.14`). An empty address means the Mac is not on Wi-Fi.

Start the build container:

```zsh
docker run -it --name homework-build \
  -v homework-work:/work -v ~/mender-homework:/repo \
  homework-builder:scarthgap bash
```

The device's Wi-Fi settings go into `wpa_supplicant-wlan0.conf`, which stores a PSK derived from your SSID and passphrase instead of the passphrase itself. The PSK is computed with `wpa_passphrase`, a Linux tool that macOS does not have, so run the following inside the build container. The file is written to `/repo`, so it appears in your repository on the Mac. Change `country=JP` to your country code if needed. The passphrase is asked twice and not shown.

```bash
cd /repo/meta-homework/recipes-connectivity/wifi-config/files
read -p "SSID: " S
read -sp "Passphrase: " P; echo
read -sp "Passphrase (again): " P2; echo
if [ "$P" = "$P2" ]; then
  { printf 'ctrl_interface=/var/run/wpa_supplicant\nupdate_config=0\ncountry=JP\n\n'
    wpa_passphrase "$S" "$P" | grep -v '#psk'; } > wpa_supplicant-wlan0.conf
  chmod 600 wpa_supplicant-wlan0.conf
else
  echo "Passphrases do not match. Run these commands again."
fi
unset P P2
```

The generated file looks like this:

```
ctrl_interface=/var/run/wpa_supplicant
update_config=0
country=JP

network={
	ssid="YOUR_SSID"
	psk=<64 hex digits>
}
```

The PSK ends up in the image and in the `.mender` artifact. Do not publish them.

### 2.3 Build (container)

Start a tmux session, so the build keeps running if you leave the terminal:

```bash
tmux new -A -s build
```

In the tmux session, run the build:

```bash
cd /work
kas build /repo/kas/homework-rpi4.yml 2>&1 | tee ~/build-$(date +%F-%H%M).log
```

The first build takes several hours. Detach with `Ctrl-b d`, reattach with `tmux attach -t build`. After detaching, do not type `exit`: that shell is the container's main process, and exiting it stops the container and the build. To leave the container running, press `Ctrl-p` `Ctrl-q`, and re-enter later with `docker exec -it homework-build bash`.

The build is done when the log ends with `Tasks Summary: ... all succeeded.` If it fails with `cc1plus: Killed`, set `BB_NUMBER_THREADS` and `PARALLEL_MAKE` in the kas file to `2` / `-j 2` and run the same command again.

Check:

```bash
D=/work/build/tmp/deploy/images/raspberrypi4-64
ls -lL $D/core-image-base-raspberrypi4-64.sdimg $D/core-image-base-raspberrypi4-64.mender
grep -E 'bcm43455|wpa-supplicant|wifi-config|mender-server-certificate|mender-auth|mender-update' \
  $D/core-image-base-raspberrypi4-64.manifest
```

Expected output (dates and sizes vary):

```
-rw-r--r-- 1 builder builder 1056964608 Dec  2 17:22 .../core-image-base-raspberrypi4-64.sdimg
-rw-r--r-- 1 builder builder   68277760 Dec  2 17:22 .../core-image-base-raspberrypi4-64.mender
linux-firmware-rpidistro-bcm43455 all 20240709-2~bpo12+1+rpt30+c9d3ae6584-r0
mender-auth cortexa72 5.0.3-r0
mender-server-certificate all 0.1-r0
mender-update cortexa72 5.0.3-r0
wifi-config all 1.0-r0
wpa-supplicant cortexa72 2.10-r0
wpa-supplicant-cli cortexa72 2.10-r0
wpa-supplicant-passphrase cortexa72 2.10-r0
wpa-supplicant-plugins cortexa72 2.10-r0
```

The `.sdimg` (about 1 GB) is the full SD card image for Step 4. The `.mender` (about 65 MB) is the rootfs update artifact. The manifest lines are `<package> <architecture> <version>`; all of the packages above must be present.

When the build has finished, type `exit` to close the tmux session, then `exit` again to leave the container. Stop it to free memory for the server:

```zsh
docker stop homework-build
```

## Step 3: Mender Server on k3d (Mac)

> **Do not restart Docker Desktop or the Mac until Step 5 is finished.** The MongoDB bundled with the Mender chart keeps its data in the Pod only. A restart deletes the admin user, the accepted device and the uploaded releases. Turn off Docker Desktop's automatic updates for this period, because an update restarts it.

### 3.1 Cluster

Create a single-node k3s cluster in Docker and publish port 443 on the Mac to its Traefik ingress:

```zsh
k3d cluster create mender --servers 1 --agents 0 \
  --image rancher/k3s:v1.35.5-k3s1 \
  -p "443:443@loadbalancer"
kubectl get nodes
lsof -nP -iTCP:443 -sTCP:LISTEN
```

Expected (abridged):

```
NAME                  STATUS   ROLES           AGE   VERSION
k3d-mender-server-0   Ready    control-plane   9s    v1.35.5+k3s1
COMMAND    PID   USER   ...  TYPE ...  NAME
com.docke  2514  you    ...  IPv6 ...  TCP *:443 (LISTEN)
```

`*:443` means port 443 listens on all interfaces, so the device can reach it from the Wi-Fi network.

Only port 443 is published. There is no plain-HTTP entry point.

### 3.2 Traefik upload timeouts and TLS secret

```zsh
cd ~/mender-homework/server
kubectl apply -f traefik-timeouts.yml
kubectl create secret tls mender-ingress-tls \
  --cert="$HOME/homework-ca/server.crt" --key="$HOME/homework-ca/server.key"
```

Wait until Traefik is recreated with the new arguments:

```zsh
kubectl -n kube-system get deploy traefik -o yaml | grep respondingTimeouts
```

Repeat until it prints three lines (`idleTimeout`, `readTimeout`, `writeTimeout`). It can take up to a minute.

### 3.3 SeaweedFS (S3-compatible storage)

```zsh
helm repo add seaweedfs https://seaweedfs.github.io/seaweedfs/helm
helm repo add mender https://charts.mender.io
helm repo update
helm upgrade --install seaweedfs seaweedfs/seaweedfs --version 4.55.0 \
  --wait --timeout 10m -f ~/mender-homework/server/seaweedfs.yml
```

`--wait` prints nothing until all Pods are ready. Watch progress in another terminal with `kubectl get pods -w`.

### 3.4 Mender Server

Render the Helm values from the template `server/mender-values.yml.tmpl`. The output contains the S3 keys, so it is written outside the repository. Run these commands in one terminal session, because the `export`ed variables are used by `envsubst`.

```zsh
export MENDER_SERVER_DOMAIN="mender.homework.test"
export MENDER_SERVER_URL="https://${MENDER_SERVER_DOMAIN}"
export STORAGE_BUCKET="mender-artifacts"
export STORAGE_ENDPOINT="http://seaweedfs-s3:8333"
export AWS_ACCESS_KEY_ID=$(kubectl get secret seaweedfs-s3-secret -o jsonpath='{.data.admin_access_key_id}' | base64 -d)
export AWS_SECRET_ACCESS_KEY=$(kubectl get secret seaweedfs-s3-secret -o jsonpath='{.data.admin_secret_access_key}' | base64 -d)

mkdir -p ~/homework-server && chmod 700 ~/homework-server
envsubst < ~/mender-homework/server/mender-values.yml.tmpl > ~/homework-server/mender-values.yml
grep -n '\${' ~/homework-server/mender-values.yml || echo "all variables expanded"
unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY
```

`mongo:8.0.28` is the MongoDB image that the Mender chart 8.5.4 uses. On a slow connection, pull it first. Otherwise the pre-install migration Jobs can give up before MongoDB starts (see [Troubleshooting](#troubleshooting)).

```zsh
docker exec k3d-mender-server-0 crictl pull mongo:8.0.28
```

Install:

```zsh
helm upgrade --install mender mender/mender --version 8.5.4 \
  --wait --timeout 20m -f ~/homework-server/mender-values.yml
```

This takes about 20 minutes on the first run and prints nothing until it finishes. Watch progress in another terminal with `kubectl get pods -w`: the `*-migration` Jobs run one by one, then the services start. Some Pods show `Error` or `CrashLoopBackOff` a few times while MongoDB or NATS is still starting; they recover on their own. Do not interrupt `helm` with `Ctrl-C`; the release would be recorded as `failed`.

### 3.5 Verify name resolution and TLS

```zsh
WIFI_IF=$(networksetup -listallhardwareports | awk '/Wi-Fi/{getline; print $2}')
curl -sS -o /dev/null -w '%{http_code}\n' https://mender.homework.test/ui/
curl -sS -o /dev/null -w '%{http_code}\n' --cacert ~/homework-ca/ca.crt \
  --resolve mender.homework.test:443:$(ipconfig getifaddr "$WIFI_IF") https://mender.homework.test/ui/
```

Both should print `200` (without `-k`). The first uses the Mac keychain and `/etc/hosts`. The second checks the same path the device uses: the Mac's Wi-Fi address, trusting only `ca.crt`.

### 3.6 Admin user

```zsh
read "U?admin email: "; read -s "P?password (8+ chars): "; echo
kubectl exec deploy/mender-useradm -- useradm create-user --username "$U" --password "$P"
unset P
```

Open `https://mender.homework.test/ui` in a browser and log in with this user.

## Step 4: Flash the SD card and connect the device

### 4.1 Copy and flash (Mac)

Copy the image:

```zsh
mkdir -p ~/homework-images && cd ~/homework-images
docker cp -L homework-build:/work/build/tmp/deploy/images/raspberrypi4-64/core-image-base-raspberrypi4-64.sdimg ./release-1.sdimg
```

Find the SD card by its size:

```zsh
diskutil list external physical
```

Set `N` to its number (for example `/dev/disk4` → `N=4`), and check the name and size:

```zsh
N=4
diskutil info /dev/disk${N:?} | grep -E 'Device / Media Name|Disk Size'
```

> [!CAUTION]
> **A wrong number overwrites another disk.** Check the name and size before writing.

Write the image:

```zsh
diskutil unmountDisk /dev/disk${N:?}
sudo dd if=release-1.sdimg of=/dev/rdisk${N:?} bs=1m
sync
diskutil eject /dev/disk${N:?}
```

If macOS says the disk is not readable, choose **Ignore**.

### 4.2 Boot and check (Pi)

Connect the serial cable (or a display and keyboard) before powering on the Pi. For serial, use any terminal program at 115200 baud; for example, with tio:

```zsh
brew install tio
tio --list
tio /dev/cu.usbserial-XXXX
```

Replace `XXXX` with the name shown by `tio --list`. Quit with `Ctrl-t` `q`.

Turn on the Wi-Fi network first, then power on the Pi. Log in as `root` (no password; the image uses `debug-tweaks`).

```sh
date                                   # correct time
ip addr show wlan0                     # address on the Wi-Fi network
ping -c3 <Mac IP>
grep mender.homework.test /etc/hosts   # <Mac IP> mender.homework.test
journalctl -u mender-authd -n 30       # no TLS or connection errors
mount | grep ' / '                     # /dev/mmcblk0p2 (rootfs A)
mender-update show-artifact            # release-1
```

### 4.3 Accept the device (Mender UI)

In the Mender Server UI (`https://mender.homework.test/ui`), open **Devices** and set the status filter to **Pending**. The Pi appears within a minute, identified by its `eth0` MAC address (not `wlan0`).

![Pending device](docs/images/pending.png)

Click the device, then **Accept** in **Authorization sets**.

Right after Accept, the UI may show `There was an error retrieving the configuration for device ... device does not exist`. Wait 10–30 seconds and reload; the device appears under **Accepted** with its inventory.

![device does not exist after Accept](docs/images/device_not_exist.png)

On the Pi, check that the client now talks to the server:

```sh
journalctl -u mender-updated -n 10
```

Expected: `Inventory data submitted successfully` and `No update available`. `Unauthorized` errors before these lines are normal (logged before Accept). The client retries with growing intervals, so this can take up to about 4 minutes after Accept.

## Step 5: OTA update to release-2

release-2 changes the artifact name and adds `htop`, so the update is visible on the device.

### 5.1 Build release-2 (container)

On the Mac:

```zsh
cd ~/mender-homework
sed -i '' -e 's/ mender-server-certificate"/ mender-server-certificate htop"/' \
          -e 's/MENDER_ARTIFACT_NAME = "release-1"/MENDER_ARTIFACT_NAME = "release-2"/' kas/homework-rpi4.yml
grep -E 'IMAGE_INSTALL|MENDER_ARTIFACT_NAME|HOMEWORK_SERVER_IP' kas/homework-rpi4.yml
docker start -ai homework-build
```

The `grep` should show `release-2`, `htop`, and the same `HOMEWORK_SERVER_IP` as release-1. If release-2 cannot reach the server after the update, Mender rolls it back to release-1.

In the container:

```bash
cd /work
kas build /repo/kas/homework-rpi4.yml 2>&1 | tee ~/build-$(date +%F-%H%M).log
grep -E '^htop ' /work/build/tmp/deploy/images/raspberrypi4-64/core-image-base-raspberrypi4-64.manifest
```

The Mender Server shares Docker Desktop's memory. If the build fails with `cc1plus: Killed`, lower the parallelism to 2 (Step 2.3). Do not stop the k3d cluster.

### 5.2 Upload and deploy (Mac, Mender UI)

On the Mac, copy the update artifact out of the build container:

```zsh
cd ~/homework-images
docker cp -L homework-build:/work/build/tmp/deploy/images/raspberrypi4-64/core-image-base-raspberrypi4-64.mender ./release-2.mender
```

In the Mender Server UI (`https://mender.homework.test/ui`):

1. **Releases** › **Upload** › select `~/homework-images/release-2.mender`. When the upload finishes, `release-2` appears in the list of releases.
2. **Deployments** › **Create a deployment**: target group **All devices**, release `release-2` (it shows "compatible with 1 device type", which is `raspberrypi4-64`) › **Create deployment**.

![Create a deployment](docs/images/deployment.png)

The client checks for deployments periodically (see Step 5.3), then downloads the artifact, writes it to the inactive rootfs (B), reboots into it, and commits after it reaches the server again.

### 5.3 Verify (Pi)

The client checks for new deployments every 30 minutes by default (`MENDER_UPDATE_POLL_INTERVAL_SECONDS = "1800"` in meta-mender). To start the deployment now, run on the Pi:

```sh
mender-update check-update
journalctl -u mender-updated -f
```

The log shows the download, the write to rootfs B and the reboot. After the reboot and the deployment shows **Success**:

```sh
mender-update show-artifact     # release-2
mount | grep ' / '              # /dev/mmcblk0p3 (rootfs B)
htop                            # starts (q to quit); "not found" on release-1
```

| | Before | After |
| --- | --- | --- |
| Artifact | release-1 | release-2 |
| Root partition | `mmcblk0p2` (A) | `mmcblk0p3` (B) |
| `htop` | not found | runs |

In the Mender Server UI, **Deployments** › **Finished** shows `release-2` with one device in **Success**.

![Finished deployment](docs/images/deployment_finished.png)

## Troubleshooting

| Step | Symptom | Cause | Fix |
| --- | --- | --- | --- |
| 1 | `-addext` error from `openssl` | macOS LibreSSL | Use Homebrew `openssl@3` (Step 1) |
| 2 | Clone fails: `git.openembedded.org ... Connection refused` | Upstream kas files use `git://`, which the server refuses | Already handled by `insteadOf` in the Dockerfile. Rebuild the Docker image if you changed it |
| 2 | Parse error: `server.crt` or `wpa_supplicant-wlan0.conf` not found | Uncommitted files missing | Step 2.2 |
| 2 | `cc1plus: Killed` | Out of memory | Lower `BB_NUMBER_THREADS` / `PARALLEL_MAKE` to 2 |
| 3 | `another operation (install/upgrade/rollback) is in progress` | An interrupted `helm` left the release in `pending-install` | `helm uninstall <name>`, then run the step again |
| 3 | `failed pre-install: ... mender-deployments-migration ... failed: 6/1` | MongoDB image pull slower than the Job's retry limit | Wait for `crictl images \| grep mongo`, then `helm uninstall mender`, delete leftover `mender` Jobs, and install again |
| 3 | workflows Pods in `CrashLoopBackOff` | NATS not ready yet | Wait until NATS is ready |
| 4 | Device never shows as Pending | Clock, Wi-Fi, Mac IP, `/etc/hosts` or CA | Step 4.2 checks and `journalctl -u mender-authd` |
| 4 | `device does not exist` right after Accept | Registration in other services is asynchronous | Wait and reload |
| 5 | Deployment does nothing | Same artifact name as installed | Check `MENDER_ARTIFACT_NAME` is `release-2` |
| any | Users, devices or releases disappeared | Docker Desktop or the Mac restarted; MongoDB is not persistent | Repeat Step 3.6, accept the device, upload again |

## Known limitations

This is a local test setup, not a production configuration. See [docs/DECISIONS.md](docs/DECISIONS.md) for the reasoning.

- `debug-tweaks`: root login without a password.
- The Wi-Fi PSK and the Mac's IP are built into the image.
- Artifacts are not signed.
- The bundled MongoDB has no persistence; NATS runs with the chart default of 3 replicas on a single node.
- Only meta-openembedded, meta-raspberrypi and meta-mender stay at the commits pinned by meta-mender-community; openembedded-core, bitbake and meta-yocto are overridden to yocto-5.0.21 (required by host `tar` with the CVE-2025-45582 fix).
