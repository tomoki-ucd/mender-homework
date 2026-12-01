# Mender OTA on Raspberry Pi 4 with Yocto (scarthgap) and a local k3s server

This repository builds a Yocto (scarthgap) image for Raspberry Pi 4 with the Mender client, runs an Open Source Mender Server on a local k3s cluster (k3d) on the same Mac, and performs an A/B rootfs update over the air (release-1 → release-2).

Everything stays on your laptop: the server name `mender.homework.test` is resolved with `/etc/hosts`, and TLS uses a local CA created in Step 1. No public DNS or public root CA is involved.

```
Raspberry Pi 4 (wlan0) ──Wi-Fi──┐
                                ├── same Wi-Fi network (tested: iPhone hotspot, 172.20.10.0/28)
Mac (en0, static IP) ───Wi-Fi───┘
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
| Charts | seaweedfs 4.55.0, mender 8.5.4 |

The steps target macOS. Intel Macs should also work (Docker builds natively for the host), but were not tested.

### Hardware

- Raspberry Pi 4 Model B and its power supply
- microSD card (4 GB or larger) and a card reader for the Mac
- Optional: USB-TTL serial cable (3.3 V) to watch the boot log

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

> **Do not restart Docker Desktop or the Mac between Step 3 and Step 5.** The MongoDB bundled with the Mender chart keeps its data in the Pod only. A restart deletes the admin user, the accepted device and the uploaded releases.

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

## Step 1: Local CA and name resolution (Mac)

Create a CA that can only sign names under `homework.test`, and a server certificate for `mender.homework.test`. The script creates `~/homework-ca` (mode 700) and writes the keys there, outside the repository. Running it again keeps the existing CA.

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

### 2.1 Build container and volume (Mac)

`DOCKER_DEFAULT_PLATFORM` must be unset (or your Mac's native platform), otherwise the build runs under emulation and becomes extremely slow.

```zsh
echo "${DOCKER_DEFAULT_PLATFORM:-(unset)}"
unset DOCKER_DEFAULT_PLATFORM

cd ~/mender-homework
docker build -t homework-builder:scarthgap -f docker/Dockerfile docker/

docker volume create homework-work
docker run --rm -u root -v homework-work:/work homework-builder:scarthgap \
  sh -c 'mkdir -p /work/downloads /work/sstate-scarthgap /work/build && chown -R 1000:1000 /work'
```

Build outputs (downloads, sstate, build) live in the `homework-work` volume on a case-sensitive Linux filesystem. The repository is bind-mounted at `/repo`.

### 2.2 Files that are not committed

Copy the CA certificate into the layer. The file name must be `server.crt` (expected by meta-mender), but the content is the **CA** certificate, so the server certificate can be reissued without rebuilding the image. The `files/` directory is not in git because its only file is not committed, so create it first.

```zsh
CERT_DIR=~/mender-homework/meta-homework/recipes-mender/mender-server-certificate/files
mkdir -p "$CERT_DIR"
cp ~/homework-ca/ca.crt "$CERT_DIR/server.crt"
```

Set the Mac's IP in the kas file:

```zsh
MAC_IP=$(ipconfig getifaddr en0); echo "$MAC_IP"
sed -i '' "s/^\(    HOMEWORK_SERVER_IP = \).*/\1\"$MAC_IP\"/" ~/mender-homework/kas/homework-rpi4.yml
grep HOMEWORK_SERVER_IP ~/mender-homework/kas/homework-rpi4.yml
```

Start the build container:

```zsh
docker run -it --name homework-build \
  -v homework-work:/work -v ~/mender-homework:/repo \
  homework-builder:scarthgap bash
```

Inside the container, generate the Wi-Fi configuration (`wpa_passphrase` is not available on macOS). Change `country=JP` to your country code if needed.

```bash
cd /repo/meta-homework/recipes-connectivity/wifi-config/files
read -p "SSID: " S; read -sp "Passphrase: " P; echo
{ printf 'ctrl_interface=/var/run/wpa_supplicant\nupdate_config=0\ncountry=JP\n\n'
  wpa_passphrase "$S" "$P" | grep -v '#psk'; } > wpa_supplicant-wlan0.conf
unset P; chmod 600 wpa_supplicant-wlan0.conf
```

The PSK ends up in the image and in the `.mender` artifact. Do not publish them.

### 2.3 Build (container)

```bash
tmux new -s build
cd /work
kas build /repo/kas/homework-rpi4.yml 2>&1 | tee ~/build-$(date +%F-%H%M).log
```

The first build takes several hours. Detach with `Ctrl-b d`, reattach with `tmux attach -t build`. If you close the terminal, re-enter with `docker exec -it homework-build bash`.

The build is done when the log ends with `Tasks Summary: ... all succeeded.` If it fails with `cc1plus: Killed`, set `BB_NUMBER_THREADS` and `PARALLEL_MAKE` in the kas file to `2` / `-j 2` and run the same command again.

Check:

```bash
D=/work/build/tmp/deploy/images/raspberrypi4-64
ls -l $D/*.sdimg $D/*.mender
grep -E 'bcm43455|wpa-supplicant|wifi-config|mender-server-certificate|mender-auth|mender-update' $D/*.manifest
```

Leave the container with `exit` and stop it to free memory for the server:

```zsh
docker stop homework-build
```

## Step 3: Mender Server on k3d (Mac)

### 3.1 Cluster

```zsh
k3d cluster create mender --servers 1 --agents 0 \
  --image rancher/k3s:v1.35.5-k3s1 \
  -p "443:443@loadbalancer"
kubectl get nodes
lsof -nP -iTCP:443 -sTCP:LISTEN
```

`lsof` should show port 443 listening on `*`, so the device can reach it from the Wi-Fi network.

Only port 443 is published. There is no plain-HTTP entry point.

### 3.2 Traefik upload timeouts and TLS secret

```zsh
cd ~/mender-homework/server
kubectl apply -f traefik-timeouts.yml
kubectl create secret tls mender-ingress-tls \
  --cert="$HOME/homework-ca/server.crt" --key="$HOME/homework-ca/server.key"
```

Wait until Traefik is recreated with the new arguments (3 lines):

```zsh
kubectl -n kube-system get deploy traefik -o yaml | grep respondingTimeouts
```

### 3.3 SeaweedFS (S3-compatible storage)

```zsh
helm repo add seaweedfs https://seaweedfs.github.io/seaweedfs/helm
helm repo add mender https://charts.mender.io
helm repo update
helm install seaweedfs seaweedfs/seaweedfs --version 4.55.0 \
  --wait --timeout 10m -f ~/mender-homework/server/seaweedfs.yml
```

`--wait` prints nothing until all Pods are ready. Watch progress in another terminal with `kubectl get pods -w`.

### 3.4 Mender Server

Render the Helm values from the template. The output contains the S3 keys, so it is written outside the repository. Run these commands in one terminal session, because the `export`ed variables are used by `envsubst`.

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

On a slow connection, pull the MongoDB image first. Otherwise the pre-install migration Jobs can give up before MongoDB starts (see [Troubleshooting](#troubleshooting)).

```zsh
docker exec k3d-mender-server-0 crictl pull mongo:8.0.28
```

Install:

```zsh
helm upgrade --install mender mender/mender --version 8.5.4 \
  --wait --timeout 20m -f ~/homework-server/mender-values.yml
```

This takes about 20 minutes on the first run and prints nothing until it finishes. In `kubectl get pods -w` you will see the `*-migration` Jobs run one by one, then the services start. Some Pods show `Error` or `CrashLoopBackOff` a few times while MongoDB or NATS is still starting; they recover on their own.

### 3.5 Verify name resolution and TLS

```zsh
curl -sS -o /dev/null -w '%{http_code}\n' https://mender.homework.test/ui/
curl -sS -o /dev/null -w '%{http_code}\n' --cacert ~/homework-ca/ca.crt \
  --resolve mender.homework.test:443:$(ipconfig getifaddr en0) https://mender.homework.test/ui/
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

```zsh
mkdir -p ~/homework-images && cd ~/homework-images
docker cp -L homework-build:/work/build/tmp/deploy/images/raspberrypi4-64/core-image-base-raspberrypi4-64.sdimg ./release-1.sdimg
diskutil list external physical
diskutil unmountDisk /dev/diskN
sudo dd if=release-1.sdimg of=/dev/rdiskN bs=1m
sync
diskutil eject /dev/diskN
```

Find the SD card in the `diskutil list` output by its size and replace `N` with its number (for example `/dev/disk4` → `N` = 4). A wrong number overwrites another disk. If macOS says the disk is not readable, choose **Ignore**.

### 4.2 Boot and check (Pi)

Turn on the Wi-Fi network first, then power on the Pi. Log in as `root` (no password; the image uses `debug-tweaks`) on the serial console or a screen and keyboard.

```sh
date                                   # correct time
ip addr show wlan0                     # address on the Wi-Fi network
ping -c3 <Mac IP>
grep mender.homework.test /etc/hosts   # <Mac IP> mender.homework.test
journalctl -u mender-authd -n 30       # no TLS or connection errors
mount | grep ' / '                     # /dev/mmcblk0p2 (rootfs A)
mender-update show-artifact            # release-1
```

### 4.3 Accept the device (UI)

In **Devices**, set the status filter to **Pending**. The Pi appears within a minute, identified by its `eth0` MAC address (not `wlan0`). Click **Accept**.

Right after Accept, the UI may show `device does not exist`. Wait 10–30 seconds and reload; the device appears under **Accepted** with its inventory.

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

Do not change `HOMEWORK_SERVER_IP`. An image that cannot reach the server is rolled back.

In the container:

```bash
cd /work
kas build /repo/kas/homework-rpi4.yml 2>&1 | tee ~/build-$(date +%F-%H%M).log
grep -E '^htop ' /work/build/tmp/deploy/images/raspberrypi4-64/*.manifest
```

The Mender Server shares Docker Desktop's memory. If the build fails with `cc1plus: Killed`, lower the parallelism to 2 (Step 2.3). Do not stop the k3d cluster.

### 5.2 Upload and deploy (Mac, UI)

```zsh
cd ~/homework-images
docker cp -L homework-build:/work/build/tmp/deploy/images/raspberrypi4-64/core-image-base-raspberrypi4-64.mender ./release-2.mender
```

1. **Releases** › **Upload** › `release-2.mender`. Check that the device type is `raspberrypi4-64`.
2. **Deployments** › **Create a deployment** › release `release-2`, target your device › **Create**.

The client polls the server periodically, so the deployment starts after a short delay. The device downloads the artifact, writes it to the inactive rootfs (B), reboots into it, and commits after it reaches the server again.

### 5.3 Verify (Pi)

After the deployment shows **Success**:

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

## Troubleshooting

| Step | Symptom | Cause | Fix |
| --- | --- | --- | --- |
| 1 | `-addext` error from `openssl` | macOS LibreSSL | Use Homebrew `openssl@3` (Step 1) |
| 2 | Clone fails: `git.openembedded.org ... Connection refused` | Upstream kas files use `git://` | Already handled by `insteadOf` in the Dockerfile. Rebuild the Docker image if you changed it |
| 2 | Parse error: `server.crt` or `wpa_supplicant-wlan0.conf` not found | Uncommitted files missing | Step 2.2 |
| 2 | `cc1plus: Killed` | Out of memory | Lower `BB_NUMBER_THREADS` / `PARALLEL_MAKE` to 2 |
| 3 | SeaweedFS Pods `Pending` | Wrong StorageClass | `seaweedfs.yml` uses `local-path`, the k3s default |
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
- The k3s API is published on `0.0.0.0`.
- Only meta-openembedded, meta-raspberrypi and meta-mender stay at the commits pinned by meta-mender-community; openembedded-core, bitbake and meta-yocto are overridden to yocto-5.0.21 (required by host `tar` with the CVE-2025-45582 fix).
