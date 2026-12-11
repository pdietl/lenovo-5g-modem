# lenovo-5g-modem

Getting the Foxconn T99W696 5G modem in a ThinkPad T16 Gen 5 working on Linux,
and understanding what it does once it works.

Hardware: Foxconn T99W696 (Qualcomm SDX62), PCI `17cb:0308`, MBIM over PCIe/MHI.
Carrier: T-Mobile, a business line with a static IPv4; the Google Fi findings
below were measured on a Fi eSIM. Verified on Ubuntu 26.04, kernel 7.0, ModemManager 1.25.95.

## The two things that matter

**1. The modem is FCC-locked, and Lenovo's unlock tool deliberately refuses to
unlock it on a US SIM.** The radio never powers up, so the modem is invisible to
the network. Lenovo state this is a business decision — they did not pursue US
carrier certification for Linux — not a hardware limitation. Windows is
unaffected because its driver has no such check. `fcc-unlock/` replaces the
policy check while keeping Lenovo's own unlock code.

**2. A Google Fi data-only eSIM cannot register 5G standalone; a voice+data line
can.** With a data-only eSIM the modem is limited to EN-DC (an LTE anchor with a
5G secondary carrier). Swap in a voice+data SIM and the same modem, in the same
place, registers 5G SA on a 100 MHz carrier and roughly doubles its throughput.
There is nothing to fix locally for this. See [docs/FINDINGS.md](docs/FINDINGS.md).

## Contents

| Path | What it is |
| --- | --- |
| [`fcc-unlock/`](fcc-unlock/) | FCC unlock tool, ModemManager hook, and installer. **Required** for the modem to work at all. |
| [`gnome-extension/`](gnome-extension/) | GNOME Shell indicator showing cellular signal and access technology (`LTE` / `5G` / `5G SA`), which the built-in indicator does not. |
| [`patches/`](patches/) | `qmicli` patch adding NR5G SA/NSA band preference setters, needed to pin the modem to a single 5G band, and ModemManager patches fixing the shutdown hang below and the modem lost to a suspend during modem setup (see [docs/FINDINGS.md](docs/FINDINGS.md)). `test-suspend-during-probe.sh` reproduces the latter without suspending. |
| [`modemmanager-package/`](modemmanager-package/) | Rebuilds Ubuntu's ModemManager package with the ModemManager patches and an unreleased upstream fix, and prints the install and offline-rollback commands. `install-guard.sh` adds an apt hook that warns once an upgrade has replaced the rebuild. |
| [`routing/`](routing/) | Fallback routing policy and installer: cellular stays connected but loses to any working link, per address family, and connections opened over cellular keep leaving over cellular once another link takes the default back. |
| [`firewall/`](firewall/) | Drops unsolicited inbound traffic on the cellular link, which a line with a public address needs; every other interface keeps its policy. `test.sh` proves it without a cellular link. |
| [`resume-reconnect/`](resume-reconnect/) | Re-activates cellular after suspend; NetworkManager can leave it blocked from autoconnect. |
| [`shutdown-hang/`](shutdown-hang/) | Bounds ModemManager's stop timeout; the daemon can fail to exit when stopped while the modem re-probes, delaying every reboot. |
| [`docs/FINDINGS.md`](docs/FINDINGS.md) | Why the modem behaves as it does, with the measurements behind each claim. |
| [`docs/fcc-unlock-protocol.md`](docs/fcc-unlock-protocol.md) | The unlock protocol, for replacing the vendor blob with pure `qmicli`. |
| [`docs/diagnostics.md`](docs/diagnostics.md) | Command cookbook, and the measurement traps worth avoiding. |
| [`docs/references.md`](docs/references.md) | The sources that led to the solution, and what each one contributed. |

## Quick start

```sh
cd fcc-unlock && sudo ./install.sh
```

That builds the unlock helper, installs it, and installs the ModemManager hook
that runs it whenever the modem powers on. The unlock is volatile and must be
redone on every modem power-on, which is what the hook is for.

Then create a connection. T-Mobile's APN is `fast.t-mobile.com`:

```sh
nmcli connection add type gsm ifname '*' con-name 'T-Mobile' gsm.apn fast.t-mobile.com
```

`ifname '*'` and leaving `gsm.sim-id` unset matter: NetworkManager otherwise pins
the profile to the ICCID it first activated on and then silently refuses the
other SIM after a slot switch.

Then apply the routing policy, which keeps cellular connected as a fallback
that only carries traffic when nothing else works:

```sh
cd routing && sudo ./install.sh
```

Then the firewall, since a line with a public IPv4 puts the machine on the
internet with nothing in front of it:

```sh
cd firewall && sudo ./install.sh && sudo ./test.sh
```

Then the resume hook, since suspend can leave the connection blocked from
autoconnecting (see [docs/FINDINGS.md](docs/FINDINGS.md)):

```sh
cd resume-reconnect && sudo ./install.sh
```

Then the shutdown bound, without which every reboot waits out ModemManager's
full stop timeout (see [docs/FINDINGS.md](docs/FINDINGS.md)):

```sh
cd shutdown-hang && sudo ./install.sh
```

Optionally, the patched ModemManager, without which a suspend that lands while
the modem is being set up (booting with the lid closed does it) loses the modem
until the next resume. The build prints the commands to install it and to roll
it back; the guard warns after any upgrade that replaces it:

```sh
sudo apt-get build-dep modemmanager && modemmanager-package/build
sudo modemmanager-package/install-guard.sh
```

## Status

Working: FCC unlock at boot and across modem power cycles, LTE and 5G data,
IPv4 and IPv6, 5G SA on a voice+data SIM.

Not solved, and not solvable here: 5G SA on a data-only eSIM. The network
rejects the registration, and Google Fi support confirms data-only profiles
are provisioned NSA-only, with no 5GS/N1 registration rights, by design.
