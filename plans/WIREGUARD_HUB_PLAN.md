# WireGuard hub on the VPS for remote Meshtastic access

## Context

The Pi's `meshtastic-serial2tcp` bridge listens on TCP 4403 without transport authentication, so port forwarding it from the Fritzbox would expose an unauthenticated serial bridge. Remote access should therefore go through an authenticated WireGuard tunnel, and the service itself must not listen on a public VPS address.

The chosen topology is a Pi-initiated spoke: the Pi dials a WireGuard hub on the VPS, and Mac/phone clients join the same hub. A small relay on the VPS accepts TCP 4403 only on the VPS's WireGuard address (`10.8.0.1`) and connects to the Pi's WireGuard address (`10.8.0.2:4403`). This needs no Fritzbox port forwarding, no IP forwarding/NAT on the VPS, and exposes only the two tunnel ends. Existing LAN access to the Pi remains unchanged.

## Approach

### 1. Add the Pi's WireGuard module and local secret wiring

1. Create tracked `wireguard.nix.example` with this content:

   ```nix
   { ... }:

   # Copy to wireguard.nix (git-ignored), chmod 600, and fill in the values.
   # The private key is embedded in the immutable image's Nix store, like wifi.env;
   # treat the SD image as a secret.
   {
     networking.wireguard.interfaces.wg0 = {
       ips = [ "10.8.0.2/32" ];
       privateKey = "REPLACE_WITH_PI_PRIVATE_KEY";
       peers = [
         {
           publicKey = "REPLACE_WITH_VPS_PUBLIC_KEY";
           endpoint = "REPLACE_WITH_VPS_PUBLIC_IP:51820";
           allowedIPs = [ "10.8.0.1/32" ];
           persistentKeepalive = 25;
         }
       ];
     };
   }
   ```

   Do not set `listenPort` on the Pi and do not add firewall or trusted-interface changes. The peer starts the handshake outbound behind the Fritzbox, `persistentKeepalive = 25` keeps the NAT mapping open, and the existing `networking.firewall.allowedTCPPorts = [ 4403 ]` in `meshtastic.nix` already admits TCP 4403 arriving on `wg0`. Restricting the peer to `10.8.0.1/32` means the Pi routes only the VPS tunnel address into `wg0`, not the internet or whole LAN.

2. Add `wireguard.nix` to `.gitignore`. This file is the local copy of the example and contains the Pi private key.

3. In `configuration.nix`, add `./wireguard.nix` to `imports` alongside `./meshtastic.nix`. Keep `meshtastic.nix` unchanged.

4. Update `build.sh` after the existing `wifi.env` existence check and before staging secrets:
   - Require `wireguard.nix`; if missing, print `error: wireguard.nix missing (cp wireguard.nix.example wireguard.nix, then fill in the WireGuard keys and VPS endpoint)` and exit 1.
   - Reject unfilled templates: if `grep -q 'REPLACE_WITH_' wireguard.nix`, print an error saying placeholders remain and exit 1.
   - Stage both local files with `git add -f -- wifi.env wireguard.nix`.
   - Change the existing cleanup trap to unstage both: `git rm --cached --quiet -- wifi.env wireguard.nix 2>/dev/null || true`.

   The existence and placeholder checks must happen before staging either file, so a failed check leaves no secret staged.

### 2. Add the VPS and client configuration artifacts

Create a `wireguard/` directory with these tracked files.

`wireguard/wg0-vps.conf.example` — template for `/etc/wireguard/wg0.conf`:

```ini
[Interface]
Address = 10.8.0.1/32
ListenPort = 51820
PrivateKey = REPLACE_WITH_VPS_PRIVATE_KEY

[Peer]
# Raspberry Pi meshtastic-pi (roams; no Endpoint on the server)
PublicKey = REPLACE_WITH_PI_PUBLIC_KEY
AllowedIPs = 10.8.0.2/32

[Peer]
# MacBook
PublicKey = REPLACE_WITH_MAC_PUBLIC_KEY
AllowedIPs = 10.8.0.3/32

[Peer]
# Phone
PublicKey = REPLACE_WITH_PHONE_PUBLIC_KEY
AllowedIPs = 10.8.0.4/32
```

`wireguard/meshtastic-proxy.service` — VPS relay, bound only to the tunnel address:

```ini
[Unit]
Description=Meshtastic TCP relay from WireGuard to Raspberry Pi
BindsTo=wg-quick@wg0.service
After=wg-quick@wg0.service

[Service]
ExecStart=/usr/bin/socat TCP-LISTEN:4403,bind=10.8.0.1,reuseaddr,fork TCP:10.8.0.2:4403
Restart=always
RestartSec=2
DynamicUser=yes
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes

[Install]
WantedBy=multi-user.target
```

`wireguard/client.conf.example` — template for one client (use `.3` for the Mac and `.4` for the phone):

```ini
[Interface]
PrivateKey = REPLACE_WITH_CLIENT_PRIVATE_KEY
Address = 10.8.0.3/32

[Peer]
PublicKey = REPLACE_WITH_VPS_PUBLIC_KEY
Endpoint = REPLACE_WITH_VPS_PUBLIC_IP:51820
AllowedIPs = 10.8.0.1/32
```

Use split tunneling (`AllowedIPs = 10.8.0.1/32`), not `0.0.0.0/0`; normal internet traffic stays outside the tunnel.

`wireguard/README.md` — concise operator guide containing, in order:

1. **Topology**: Pi dials the VPS; clients dial the VPS; only `10.8.0.1:4403` is served on the VPS, and it relays to `10.8.0.2:4403`. No Fritzbox forwarding, no VPS forwarding/NAT. State that TCP 4403 must never be opened publicly or bound to `0.0.0.0`.
2. **VPS prerequisites**: Debian/Ubuntu-style systemd host with a public IPv4 and installed `wireguard-tools` and `socat` (`sudo apt update && sudo apt install -y wireguard-tools socat`). Verify `sudo modprobe wireguard`.
3. **Key generation**: document generating a keypair as `wg genkey` and deriving its public key with `wg pubkey`. Show protected file creation, e.g. `sudo install -d -m 0700 /etc/wireguard` followed by `sudo sh -c 'umask 077; wg genkey > /etc/wireguard/vps.key; wg pubkey < /etc/wireguard/vps.key > /etc/wireguard/vps.pub'`. Generate separate pairs for Pi, Mac, and phone. The Pi private key + VPS public key + VPS public IP go into the local (git-ignored) `wireguard.nix`; VPS private key + Pi/Mac/phone public keys go into `/etc/wireguard/wg0.conf`; each client private key + VPS public key + VPS public IP go into that client's WireGuard config. State that non-VPS private keys should be removed from the VPS after copying them into their final locations.
4. **VPS setup**: install the filled `wg0.conf` at `/etc/wireguard/wg0.conf` with mode `0600`; install `meshtastic-proxy.service` at `/etc/systemd/system/meshtastic-proxy.service` with mode `0644`; run `sudo systemctl daemon-reload`, `sudo systemctl enable --now wg-quick@wg0.service meshtastic-proxy.service`.
5. **VPS firewall**: allow UDP 51820 from the internet, allow TCP 4403 on `wg0` only, and do not open TCP 4403 publicly. For UFW, give these exact commands:

   ```sh
   sudo ufw allow 51820/udp
   sudo ufw allow in on wg0 to 10.8.0.1 port 4403 proto tcp
   ```

   If the provider has its own cloud firewall, also allow UDP 51820 there and leave TCP 4403 closed. For firewalld, state the equivalent policy: public zone allows UDP 51820; `wg0` is assigned to a zone that allows TCP 4403 (not the public zone).
6. **Client setup**: save each client config in the WireGuard app, activate it, then from the repo run `./meshtastic.sh --host 10.8.0.1 --info`; in the phone Meshtastic app use TCP host `10.8.0.1` and port `4403`. Mention that clients must hold a configured WireGuard peer; sharing the same private key across devices is not intended.
7. **Operational checks**: include the checks from the Verification section below (`wg show`, `ss -ltn`, public TCP 4403 refusal, `meshtastic --info` with tunnel on/off).

### 3. Document the new local requirement and link the guide

Update root `README.md`:

- Add `wireguard.nix.example` and `wireguard/` to the layout table.
- Under Requirements, add the `wireguard.nix` local copy requirement (from the example, `chmod 600`, filled with Pi private key, VPS public key, and VPS public IPv4 endpoint). Note the key is embedded in the image like `wifi.env`.
- After the Meshtastic section, add a short "Remote access over WireGuard" subsection linking `wireguard/README.md`, showing `./meshtastic.sh --host 10.8.0.1 --info` as the remote-client command, and noting that no Fritzbox port forward or VPS routing/NAT is needed.

## Critical files & anchors

- `configuration.nix` — `imports` at the top; add only `./wireguard.nix`.
- `build.sh` — `wifi.env` guard/staging/trap near lines 13–22; mirror for `wireguard.nix` before any staging.
- `meshtastic.nix` — leaves the service on `0.0.0.0:4403` and keeps `networking.firewall.allowedTCPPorts = [ 4403 ]`; make no edits here.
- `wireguard.nix.example` — new tracked template imported only after the user copies it to ignored `wireguard.nix`.
- `wireguard/wg0-vps.conf.example`, `wireguard/meshtastic-proxy.service`, `wireguard/client.conf.example` — new VPS/client artifacts; names and bind addresses are load-bearing.

## Verification

### Repo and build wiring (run after the last repo edit)

1. Guard paths: with `wireguard.nix` absent, `./build.sh` must exit before starting podman with the missing-file message. Copy `wireguard.nix.example` to `wireguard.nix`; `./build.sh` must exit with the placeholder message.
2. Type/evaluation check with a throwaway `wireguard.nix` using the sample NixOS keys (`privateKey = "yAnz5TF+lXXJte14tji3zlMNq+hd2rYUIgJBgB3fBmk="`, peer `publicKey = "xTIBA5rboUvnH4htodjb6e697QjLERt1NAB4mZqp8Dg="`) and the documentation endpoint `203.0.113.10:51820`, keeping `ips`, `allowedIPs`, and `persistentKeepalive` exactly as in the example. Stage the flake inputs and local secrets:
   ```sh
   git add -- flake.nix flake.lock configuration.nix meshtastic.nix
   git add -f -- wifi.env wireguard.nix
   ```
   Ensure the podman machine is running, then evaluate inside the same Nix image used by `build.sh`:
   ```sh
   podman run --rm --security-opt label=disable -v "$PWD:/work" -w /work \
     docker.io/nixos/nix:latest \
     nix --extra-experimental-features 'nix-command flakes' eval \
     --option sandbox false --json \
     '.#nixosConfigurations.pi3.config.networking.wireguard.interfaces.wg0.peers'
   ```
   Expected JSON: one peer with `allowedIPs` exactly `["10.8.0.1/32"]`, `persistentKeepalive` `25`, and the sample endpoint. Also verify `networking.wireguard.enable` evaluates to `true`.
   Remove the throwaway `wireguard.nix` and unstage both secrets (`git rm --cached --quiet -- wifi.env wireguard.nix`), so no dummy image or dummy config is left behind. Do not run `./build.sh` against the throwaway values: it would overwrite `images/`.

The full image build and flash happen after the user supplies real VPS/key values; the unchanged base system is still built by `build.sh`.

### End-to-end acceptance (requires the filled real config, live VPS, and flashed Pi)

1. After boot, on the VPS `sudo wg show wg0` shows the Pi peer with a recent handshake and the Pi's public endpoint (not `(none)`/never). This proves Pi → VPS UDP 51820 works through the Fritzbox NAT.
2. On the VPS, `ss -ltn | grep ':4403'` shows only `10.8.0.1:4403`, never `0.0.0.0:4403` or `[::]:4403`.
3. From an external network without WireGuard, `nc -vz -G 3 <VPS_PUBLIC_IP> 4403` fails. This proves 4403 is not publicly exposed.
4. With the Mac WireGuard peer active, `./meshtastic.sh --host 10.8.0.1 --info` exits 0 and prints the node's info. With the peer inactive, the same command fails to connect. This proves the tunnel is the access gate.
5. On the home LAN, `./meshtastic.sh --host meshtastic-pi.fritz.box --info` still works unchanged (LAN access was not broken).
6. In the phone WireGuard app and then the Meshtastic TCP connection, host `10.8.0.1`, port `4403` shows the node. Internet access from the client still works while the tunnel is on, confirming split tunneling.

## Assumptions & contingencies

- The VPS has a public IPv4 address and runs systemd with a Debian/Ubuntu-style package manager. The documented firewall commands use UFW; on firewalld, enforce the same ingress policy (UDP 51820 public, TCP 4403 only on `wg0`) instead of copying the UFW commands.
- `wg0` and UDP 51820 are free on the VPS. If either is already used, use `wg1` and another free UDP port consistently in the VPS interface/unit (`BindsTo`/`After` and firewall rule), Pi `endpoint`, and all client configs.
- The tunnel addresses `10.8.0.1/.2/.3/.4` are unused on the VPS and Pi. If they conflict, substitute `10.88.0.1/.2/.3/.4` consistently; the per-peer `/32` pattern stays unchanged.
- The Pi keeps its existing global TCP 4403 firewall opening so LAN access continues. Tightening LAN access is not part of this change; never compensate by binding the VPS relay or opening TCP 4403 publicly.
